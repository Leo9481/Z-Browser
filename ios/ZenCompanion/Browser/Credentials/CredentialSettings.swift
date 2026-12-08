import Foundation
import LocalAuthentication
import Observation
import Security

/// Where a new passkey's private key lives.
enum PasskeyStorage: String, Codable, CaseIterable, Identifiable {
    /// In the iPhone's security chip: it can never be copied out, so it
    /// can't be backed up either.
    case secureEnclave
    /// In the Keychain, encrypted by iOS: it can go into a backup made by hand.
    case keychain

    var id: String { rawValue }

    var title: String {
        switch self {
        case .secureEnclave: String(localized: "Secure Enclave")
        case .keychain: String(localized: "Keychain")
        }
    }
}

/// What Z-Browser keeps of the sign-ins made in it.
enum LoginMode: String, Codable, CaseIterable, Identifiable {
    /// Nothing: it never asks to save.
    case off
    /// Usernames only. The passwords stay in Apple Passwords; Z-Browser
    /// fills the username and copies the site's name for the search there.
    case hybrid
    /// Usernames and passwords, filled after Face ID or the passcode.
    case full

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: String(localized: "Off")
        case .hybrid: String(localized: "Hybrid")
        case .full: String(localized: "Full")
        }
    }
}

/// The switches for passkeys, saved passwords and contact info.
@MainActor
@Observable
final class CredentialSettings {
    static let shared = CredentialSettings()

    private enum Keys {
        static let passkeys = "passkeys.enabled"
        static let passkeyStorage = "passkeys.storage"
        static let logins = "logins.saveEnabled"
        static let loginMode = "logins.mode"
        static let usernameAuth = "logins.hybridAuth"
        static let copySiteName = "logins.copySiteName"
        static let contactLock = "contactInfo.locked"
    }

    /// Z-Browser answers the sites' passkey requests.
    var passkeysEnabled: Bool {
        didSet { UserDefaults.standard.set(passkeysEnabled, forKey: Keys.passkeys) }
    }

    /// Where new passkeys go. Existing ones keep their place.
    var passkeyStorage: PasskeyStorage {
        didSet { UserDefaults.standard.set(passkeyStorage.rawValue, forKey: Keys.passkeyStorage) }
    }

    /// What Z-Browser keeps of sign-ins. Off: it never asks. Hybrid and Full
    /// each have their own list, so switching loses nothing.
    var loginMode: LoginMode {
        didSet { UserDefaults.standard.set(loginMode.rawValue, forKey: Keys.loginMode) }
    }

    /// Hybrid mode: filling a username asks for Face ID or the passcode first.
    var usernameAuth: Bool {
        didSet { UserDefaults.standard.set(usernameAuth, forKey: Keys.usernameAuth) }
    }

    /// Hybrid mode: filling a username also copies the site's name, for the
    /// search in Apple Passwords.
    var copySiteName: Bool {
        didSet { UserDefaults.standard.set(copySiteName, forKey: Keys.copySiteName) }
    }

    /// Contact info opens and fills only after Face ID or the passcode.
    var contactLocked: Bool {
        didSet { UserDefaults.standard.set(contactLocked, forKey: Keys.contactLock) }
    }

    private init() {
        let defaults = UserDefaults.standard
        passkeysEnabled = defaults.object(forKey: Keys.passkeys) as? Bool ?? true
        passkeyStorage = defaults.string(forKey: Keys.passkeyStorage).flatMap(PasskeyStorage.init(rawValue:)) ?? .secureEnclave
        // The first version had only an on/off switch for full logins.
        loginMode = defaults.string(forKey: Keys.loginMode).flatMap(LoginMode.init(rawValue:))
            ?? (defaults.bool(forKey: Keys.logins) ? .full : .off)
        usernameAuth = defaults.bool(forKey: Keys.usernameAuth)
        copySiteName = defaults.object(forKey: Keys.copySiteName) as? Bool ?? true
        contactLocked = defaults.bool(forKey: Keys.contactLock)
    }
}

/// The owner's answer to a lock: the Z-Browser code when one is set (after
/// Face ID, if that's on), otherwise Face ID, Touch ID or the iPhone's
/// passcode, asked by iOS itself.
enum DeviceOwner {
    /// Whether the iPhone has a passcode: without one iOS locks nothing, so
    /// passkeys stay off and saved passwords need the Z-Browser code.
    static var hasPasscode: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    /// Whether there's a way to ask the owner, so saved passwords can be
    /// kept: the iPhone's passcode, or else a Z-Browser code.
    @MainActor
    static var canLock: Bool {
        hasPasscode || ZBrowserCode.shared.isSet
    }

    /// Asks with [reason]; false when refused or cancelled.
    @MainActor
    static func confirm(_ reason: String) async -> Bool {
        if ZBrowserCode.shared.isSet {
            let answer = await ZBrowserCode.shared.confirmWithContext(reason)
            if answer.confirmed, let context = answer.faceID { recent = (context, Date()) }
            if answer.confirmed { codeGiven = Date() }
            return answer.confirmed
        }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        do {
            let confirmed = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            if confirmed { recent = (context, Date()) }
            return confirmed
        } catch {
            return false
        }
    }

    /// The last unlock by Face ID, Touch ID or the passcode, and when.
    @MainActor private static var recent: (context: LAContext, at: Date)?

    /// When the Z-Browser code was last given.
    @MainActor private static var codeGiven: Date?

    /// An unlock the Keychain takes for saved passwords, which it only hands
    /// over to the owner: the one just given (for a minute, so reading
    /// several asks once), or else a new one. A new one is asked for only
    /// when the last answer was the Z-Browser code alone, which iOS can't
    /// check; nil when refused.
    @MainActor
    static func keychainContext() async -> LAContext? {
        if !hasPasscode {
            // Passwords kept with the Z-Browser code alone: iOS doesn't lock
            // them, so the code is the lock.
            guard ZBrowserCode.shared.isSet else { return nil }
            if let codeGiven, Date().timeIntervalSince(codeGiven) < 60 { return LAContext() }
            guard await confirm(String(localized: "Unlock your saved passwords")) else { return nil }
            return LAContext()
        }
        if let recent, Date().timeIntervalSince(recent.at) < 60 { return recent.context }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil),
              (try? await context.evaluatePolicy(
                  .deviceOwnerAuthentication,
                  localizedReason: String(localized: "Unlock your saved passwords")
              )) == true else { return nil }
        recent = (context, Date())
        return context
    }
}

/// Small Keychain helpers for the generic-password items of this feature.
enum CredentialKeychain {
    /// Adds the item, or updates it in place: never removed first, so a
    /// failed write leaves the old value rather than nothing.
    static func set(_ data: Data, service: String, account: String, accessible: CFString) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        var entry = base
        entry[kSecValueData as String] = data
        entry[kSecAttrAccessible as String] = accessible
        switch SecItemAdd(entry as CFDictionary, nil) {
        case errSecSuccess:
            return true
        case errSecDuplicateItem:
            let changes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: accessible,
            ]
            return SecItemUpdate(base as CFDictionary, changes as CFDictionary) == errSecSuccess
        default:
            return false
        }
    }

    static func get(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    /// Every item of [service], as (account, data).
    static func all(service: String) -> [(account: String, data: Data)] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let data = item[kSecValueData as String] as? Data else { return nil }
            return (item[kSecAttrAccount as String] as? String ?? "", data)
        }
    }

    static func delete(service: String, account: String? = nil) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        SecItemDelete(query as CFDictionary)
    }
}
