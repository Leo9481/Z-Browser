import CryptoKit
import Foundation
import LocalAuthentication
import Observation
import Security

/// One passkey Z-Browser made for a site.
struct Passkey: Codable, Identifiable, Hashable {
    let credentialID: Data
    /// The site it belongs to (the relying party), e.g. "google.com".
    let rpID: String
    /// The site's own id for the account; handed back on sign-in.
    let userHandle: Data
    let userName: String
    let userDisplayName: String
    let storage: PasskeyStorage
    let createdAt: Date
    var lastUsedAt: Date?

    var id: String { credentialID.base64URLNoPad }

    /// What the list and the prompts call the account.
    var accountName: String {
        if !userName.isEmpty { return userName }
        if !userDisplayName.isEmpty { return userDisplayName }
        return String(localized: "Unnamed account")
    }
}

/// A Keychain passkey as a backup carries it: its record and its private key.
struct PasskeyBackupItem: Codable {
    let passkey: Passkey
    let privateKey: Data
}

enum PasskeyError: LocalizedError {
    case noPasscode, cancelled, secureEnclaveMissing, notFound, failed

    var errorDescription: String? {
        switch self {
        case .noPasscode: String(localized: "Passkeys need a passcode on this iPhone.")
        case .cancelled: String(localized: "Cancelled.")
        case .secureEnclaveMissing: String(localized: "This device has no Secure Enclave. Store passkeys in the Keychain instead.")
        case .notFound: String(localized: "That passkey is gone.")
        case .failed: String(localized: "The passkey couldn\u{2019}t be used.")
        }
    }
}

/// Z-Browser's passkeys, all on this iPhone.
///
/// Two Keychain items per passkey: its record (site, account, dates), which
/// lists can read, and its key, read only to sign. A Secure Enclave key is
/// stored as the chip's own wrapped blob, which only this iPhone's chip can
/// use; a Keychain key is the raw private key. Both are "this device only"
/// and need a passcode on the iPhone: removing the passcode erases them.
@MainActor
@Observable
final class PasskeyStore {
    static let shared = PasskeyStore()

    nonisolated static let recordService = "io.github.leo9481.zenbrowser.passkeys"
    nonisolated static let keyService = "io.github.leo9481.zenbrowser.passkeys.key"

    private(set) var passkeys: [Passkey] = []

    private init() {
        reload()
    }

    func reload() {
        let decoder = JSONDecoder.backup
        passkeys = CredentialKeychain.all(service: Self.recordService)
            .compactMap { try? decoder.decode(Passkey.self, from: $0.data) }
            .sorted { ($0.rpID, $0.accountName) < ($1.rpID, $1.accountName) }
    }

    func passkeys(for rpID: String) -> [Passkey] {
        let rpID = rpID.lowercased()
        return passkeys.filter { $0.rpID == rpID }
    }

    var secureEnclaveCount: Int { passkeys.filter { $0.storage == .secureEnclave }.count }
    var keychainCount: Int { passkeys.filter { $0.storage == .keychain }.count }

    // MARK: Making one

    /// A new key for [rpID] and [userHandle]. The reader already agreed (with
    /// Face ID or the passcode) before this runs. A passkey for the same
    /// account on the same site is replaced, as the standard asks.
    func create(
        rpID: String,
        userHandle: Data,
        userName: String,
        userDisplayName: String,
        storage: PasskeyStorage
    ) throws -> (Passkey, P256.Signing.PublicKey) {
        guard DeviceOwner.hasPasscode else { throw PasskeyError.noPasscode }
        let keyData: Data
        let publicKey: P256.Signing.PublicKey
        switch storage {
        case .secureEnclave:
            guard SecureEnclave.isAvailable else { throw PasskeyError.secureEnclaveMissing }
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, [.privateKeyUsage, .userPresence], &error
            ) else { throw PasskeyError.failed }
            let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
            keyData = key.dataRepresentation
            publicKey = key.publicKey
        case .keychain:
            let key = P256.Signing.PrivateKey()
            keyData = key.rawRepresentation
            publicKey = key.publicKey
        }

        var credentialID = Data(count: 16)
        let random = credentialID.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard random == errSecSuccess else { throw PasskeyError.noPasscode }
        let passkey = Passkey(
            credentialID: credentialID,
            rpID: rpID.lowercased(),
            userHandle: userHandle,
            userName: userName,
            userDisplayName: userDisplayName,
            storage: storage,
            createdAt: Date(),
            lastUsedAt: nil
        )
        // The new one first: if it can't be saved, the old one stays.
        let replaced = passkeys(for: rpID).filter { $0.userHandle == userHandle }
        try save(passkey, key: keyData)
        for old in replaced { delete(old) }
        return (passkey, publicKey)
    }

    private func save(_ passkey: Passkey, key: Data) throws {
        let record = try JSONEncoder.backup.encode(passkey)
        let accessible = kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        guard CredentialKeychain.set(key, service: Self.keyService, account: passkey.id, accessible: accessible),
              CredentialKeychain.set(record, service: Self.recordService, account: passkey.id, accessible: accessible)
        else {
            CredentialKeychain.delete(service: Self.keyService, account: passkey.id)
            throw PasskeyError.noPasscode
        }
        reload()
    }

    // MARK: Signing

    /// An ES256 signature (DER) of [message]. A Secure Enclave key asks for
    /// Face ID or the passcode itself, showing [reason]; a Keychain key is
    /// read only after the same question.
    func sign(_ message: Data, with passkey: Passkey, reason: String) async throws -> Data {
        // A Keychain key is read only once the owner has answered.
        if passkey.storage == .keychain {
            guard await DeviceOwner.confirm(reason) else { throw PasskeyError.cancelled }
        }
        // With a Z-Browser code, a Secure Enclave key asks for it too. The
        // chip itself only takes Face ID or the iPhone's passcode: when
        // Face ID answered here, the chip is given that answer.
        var faceID: LAContext?
        if passkey.storage == .secureEnclave, ZBrowserCode.shared.isSet {
            let answer = await ZBrowserCode.shared.confirmWithContext(reason)
            guard answer.confirmed else { throw PasskeyError.cancelled }
            faceID = answer.faceID
        }
        guard var keyData = CredentialKeychain.get(service: Self.keyService, account: passkey.id) else {
            throw PasskeyError.notFound
        }
        defer { keyData.resetBytes(in: 0..<keyData.count) }
        let signature: Data
        switch passkey.storage {
        case .secureEnclave:
            signature = try await Task.detached(priority: .userInitiated) { [faceID] in
                let context = faceID ?? LAContext()
                context.localizedReason = reason
                let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: keyData, authenticationContext: context)
                return try key.signature(for: message).derRepresentation
            }.value
        case .keychain:
            let key = try P256.Signing.PrivateKey(rawRepresentation: keyData)
            signature = try key.signature(for: message).derRepresentation
        }
        markUsed(passkey)
        return signature
    }

    private func markUsed(_ passkey: Passkey) {
        var used = passkey
        used.lastUsedAt = Date()
        guard let record = try? JSONEncoder.backup.encode(used) else { return }
        _ = CredentialKeychain.set(
            record, service: Self.recordService, account: passkey.id,
            accessible: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        )
        reload()
    }

    func delete(_ passkey: Passkey) {
        CredentialKeychain.delete(service: Self.keyService, account: passkey.id)
        CredentialKeychain.delete(service: Self.recordService, account: passkey.id)
        reload()
    }

    // MARK: Backups

    /// The Keychain passkeys with their keys, for a backup. Secure Enclave
    /// keys can't leave the chip, so they never appear here.
    func backupItems() -> [PasskeyBackupItem] {
        passkeys.compactMap { passkey in
            guard passkey.storage == .keychain,
                  let key = CredentialKeychain.get(service: Self.keyService, account: passkey.id) else { return nil }
            return PasskeyBackupItem(passkey: passkey, privateKey: key)
        }
    }

    /// Puts a backup's passkeys back; one already here is kept as it is.
    /// The number restored.
    @discardableResult
    func restore(_ items: [PasskeyBackupItem]) -> Int {
        guard DeviceOwner.hasPasscode else { return 0 }
        let existing = Set(passkeys.map(\.id))
        var restored = 0
        for item in items where item.passkey.storage == .keychain && !existing.contains(item.passkey.id) {
            // A damaged entry is skipped: no site, no ID, or a key that doesn't read.
            guard !item.passkey.rpID.isEmpty, !item.passkey.credentialID.isEmpty,
                  (try? P256.Signing.PrivateKey(rawRepresentation: item.privateKey)) != nil else { continue }
            let saved = item.passkey
            let passkey = Passkey(
                credentialID: saved.credentialID,
                rpID: saved.rpID.lowercased(),
                userHandle: saved.userHandle,
                userName: saved.userName,
                userDisplayName: saved.userDisplayName,
                storage: saved.storage,
                createdAt: saved.createdAt,
                lastUsedAt: saved.lastUsedAt
            )
            if (try? save(passkey, key: item.privateKey)) != nil { restored += 1 }
        }
        return restored
    }
}
