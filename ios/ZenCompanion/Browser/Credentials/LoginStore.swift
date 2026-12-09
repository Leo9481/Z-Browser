import CryptoKit
import Foundation
import LocalAuthentication
import Observation
import Security

/// A password Z-Browser saved, without the password itself: lists and
/// suggestions read only this, so showing them never unlocks anything.
struct SavedLogin: Identifiable, Hashable {
    /// Where it was saved, e.g. "accounts.google.com".
    let host: String
    let username: String
    let createdAt: Date?

    var id: String { host + "\u{1F}" + username }

    /// The site it's offered on, with all its subdomains.
    var site: String { BrowsingData.site(of: host) ?? host }

    var displayName: String {
        username.isEmpty ? String(localized: "No username") : username
    }
}

/// A saved password as a backup carries it.
struct SavedLoginBackupItem: Codable {
    let host: String
    let username: String
    let password: String
    /// The reader's note on the login; absent in older backups.
    var note: String? = nil
}

/// Saved passwords, as Keychain internet-password items on this iPhone only.
/// Each one is locked by the Keychain itself: iOS hands a password over only
/// after Face ID, Touch ID or the passcode (the unlock the reader just gave
/// is passed along, so it doesn't ask twice). Nothing in the app can read
/// one without the owner. The list holds only sites and usernames.
///
/// Two lists share this shape, apart by their Keychain label: the full
/// logins Z-Browser fills, and the ones kept only until they're moved to
/// another password app.
@MainActor
@Observable
final class LoginStore {
    /// The logins Full mode saves and fills.
    static let shared = LoginStore(label: "Z-Browser")
    /// "To move": logins kept for an export, never filled.
    static let toMove = LoginStore(label: toMoveLabel)

    /// Reads both lists now (each is read once, when first used), so a
    /// Face ID prompt comes before a page that shows them, not during it.
    static func loadBoth() {
        _ = shared
        _ = toMove
    }

    private(set) var logins: [SavedLogin] = [] {
        didSet {
            if label == Self.toMoveLabel {
                UserDefaults.standard.set(logins.count, forKey: Self.toMoveCountKey)
            }
        }
    }

    private static let toMoveLabel = "Z-Browser to move"
    /// How many logins are waiting to be moved, remembered, so Settings can
    /// say so without reading the Keychain: listing locked passwords makes
    /// iOS ask for Face ID.
    nonisolated static let toMoveCountKey = "logins.toMoveCount"
    /// Each login's keyed hash of its password (see `fingerprint`).
    @ObservationIgnored private var fingerprints: [String: Data] = [:]

    private let label: String

    private init(label: String) {
        self.label = label
        reload()
    }

    private func match(host: String? = nil, username: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrLabel as String: label,
        ]
        if let host { query[kSecAttrServer as String] = host }
        if let username { query[kSecAttrAccount as String] = username }
        return query
    }

    func reload() {
        var query = match()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        // Names only. A context that may not ask makes iOS list no locked
        // passwords at all (the list came back empty), and listing them may
        // ask for Face ID: one shared context means it asks once, not once
        // for each list and each read.
        query[kSecUseAuthenticationContext as String] = Self.listContext
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            logins = []
            fingerprints = [:]
            return
        }
        // Any other failure keeps the list as it was: an empty one would
        // look like nothing is saved, and "already saved" checks would miss.
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return }
        var prints: [String: Data] = [:]
        var unprotected: [SavedLogin] = []
        let hasPasscode = DeviceOwner.hasPasscode
        logins = items.compactMap { item -> SavedLogin? in
            guard let host = item[kSecAttrServer as String] as? String else { return nil }
            let login = SavedLogin(
                host: host,
                username: item[kSecAttrAccount as String] as? String ?? "",
                createdAt: item[kSecAttrCreationDate as String] as? Date
            )
            let comment = item[kSecAttrComment as String] as? String
            let byCode = comment?.hasPrefix(Self.codeOnlyMark) == true
            // Already locked by iOS: never tried again (reading it to lock it
            // would only ask for Face ID, at every launch).
            let locked = item[kSecAttrAccessControl as String] != nil
            let text = byCode ? String(comment!.dropFirst(Self.codeOnlyMark.count)) : comment
            if let text, let print = Data(base64Encoded: text), !print.isEmpty {
                prints[login.id] = print
                // Kept with the code alone: locked by iOS once it can be.
                if byCode && hasPasscode && !locked { unprotected.append(login) }
            } else if !locked && (!byCode || hasPasscode) {
                unprotected.append(login)
            }
            return login
        }
        .sorted { ($0.site, $0.host, $0.username) < ($1.site, $1.host, $1.username) }
        fingerprints = prints
        if !unprotected.isEmpty, hasPasscode, lockOlderLogins(unprotected) { reload() }
    }

    // MARK: Locking

    /// The Keychain's lock on each password: the owner, by Face ID, Touch
    /// ID or the passcode, on this iPhone, only while it has a passcode.
    private static func lock() -> SecAccessControl? {
        SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, nil)
    }

    /// For listing names only (`reload`), never for reading a password.
    private static let listContext = LAContext()

    /// For reads that must never ask: a lock that would ask fails instead.
    private static func silentContext() -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }

    /// Saves one login locked, with its password's keyed hash beside it.
    private func add(host: String, username: String, password: String) -> Bool {
        guard let entry = entry(host: host, username: username, password: password) else { return false }
        return SecItemAdd(entry as CFDictionary, nil) == errSecSuccess
    }

    /// The Keychain item for a login, locked; nil when no lock can be made.
    /// The hash goes in the comment, as text: internet-password items take
    /// only their own attributes (a generic item's would refuse the save).
    /// On an iPhone without a passcode iOS can't lock it: it's kept on this
    /// iPhone only, behind the Z-Browser code, and marked so that it gets
    /// the lock once a passcode is set.
    private func entry(host: String, username: String, password: String) -> [String: Any]? {
        var entry = match(host: host, username: username)
        entry[kSecValueData as String] = Data(password.utf8)
        entry[kSecAttrProtocol as String] = kSecAttrProtocolHTTPS
        let print = Self.fingerprintKey.map { Self.fingerprint(password, key: $0).base64EncodedString() }
        if DeviceOwner.hasPasscode, let lock = Self.lock() {
            entry[kSecAttrAccessControl as String] = lock
            if let print { entry[kSecAttrComment as String] = print }
        } else if ZBrowserCode.shared.isSet {
            entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            entry[kSecAttrComment as String] = Self.codeOnlyMark + (print ?? "")
        } else {
            return nil
        }
        return entry
    }

    /// Starts the comment of a password kept with the Z-Browser code alone.
    nonisolated static let codeOnlyMark = "code:"

    /// Passwords saved before they were locked by the Keychain get the
    /// lock, once, without asking (they can still be read freely until
    /// then). Whether any changed.
    private func lockOlderLogins(_ older: [SavedLogin]) -> Bool {
        guard Self.fingerprintKey != nil else { return false }
        var changed = false
        for login in older {
            var query = match(host: login.host, username: login.username)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecUseAuthenticationContext as String] = Self.silentContext()
            var item: CFTypeRef?
            // Already locked (and so not readable without asking): left be.
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                  let data = item as? Data else { continue }
            SecItemDelete(match(host: login.host, username: login.username) as CFDictionary)
            if add(host: login.host, username: login.username, password: String(decoding: data, as: UTF8.self)) {
                changed = true
            } else {
                // Put back as it was rather than lose it.
                var entry = match(host: login.host, username: login.username)
                entry[kSecValueData as String] = data
                entry[kSecAttrProtocol as String] = kSecAttrProtocolHTTPS
                entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
                SecItemAdd(entry as CFDictionary, nil)
            }
        }
        return changed
    }

    // MARK: Telling passwords apart without reading them

    /// Where `fingerprintKey` is kept; never in a backup.
    nonisolated static let fingerprintService = "io.github.leo9481.zenbrowser.logins"
    private static let fingerprintAccount = "fingerprint-key"
    private static var loadedFingerprintKey: SymmetricKey?

    /// A random key on this iPhone only, for `fingerprint`. Made only when
    /// there's surely none yet: a read that fails for another reason (the
    /// Keychain still locked after a restart) gives nil for now and is
    /// tried again later, never a new key over the one in use, which would
    /// make every saved password look changed.
    private static var fingerprintKey: SymmetricKey? {
        if let loadedFingerprintKey { return loadedFingerprintKey }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: fingerprintService,
            kSecAttrAccount as String: fingerprintAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            guard let data = result as? Data, data.count == 32 else { return nil }
            loadedFingerprintKey = SymmetricKey(data: data)
        case errSecItemNotFound:
            let key = SymmetricKey(size: .bits256)
            query.removeValue(forKey: kSecReturnData as String)
            query.removeValue(forKey: kSecMatchLimit as String)
            query[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            // Added, never updated: one already there is kept.
            guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { return nil }
            loadedFingerprintKey = key
        default:
            return nil
        }
        return loadedFingerprintKey
    }

    /// A keyed hash of a password, kept beside it unlocked, so a sign-in can
    /// be checked against the saved one (save, update or nothing to do)
    /// without unlocking the password. Without the key, which never leaves
    /// this iPhone, it tells nothing about the password.
    nonisolated static func fingerprint(_ password: String, key: SymmetricKey) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(password.utf8), using: key))
    }

    /// The logins offered on [host]: its owner's domain (never a neighbour
    /// on shared hosting), the exact host first.
    func logins(forHost host: String) -> [SavedLogin] {
        let host = host.lowercased()
        return logins
            .filter { WebAuthn.offers(savedHost: $0.host, onHost: host) }
            .sorted { ($0.host == host ? 0 : 1, $0.username) < ($1.host == host ? 0 : 1, $1.username) }
    }

    /// The password itself, after the reader confirmed it's them.
    func password(for login: SavedLogin) async -> String? {
        await passwords(for: [login]).first ?? nil
    }

    /// Several passwords with one unlock (a backup, an export). The Keychain
    /// is read off the main thread: it can wait for Face ID.
    func passwords(for logins: [SavedLogin]) async -> [String?] {
        guard !logins.isEmpty else { return [] }
        guard let context = await DeviceOwner.keychainContext() else { return logins.map { _ in nil } }
        let queries: [[String: Any]] = logins.map { login in
            var query = match(host: login.host, username: login.username)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecUseAuthenticationContext as String] = context
            return query
        }
        return await Task.detached(priority: .userInitiated) {
            queries.map { query -> String? in
                var item: CFTypeRef?
                guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                      let data = item as? Data else { return nil }
                return String(data: data, encoding: .utf8)
            }
        }.value
    }

    /// Adds the login, or replaces the password of the same one. Removing
    /// the old one first needs no unlock; reading or changing it would.
    @discardableResult
    func save(host: String, username: String, password: String) -> Bool {
        let host = host.lowercased()
        // Made before the old one goes, so a lock that can't be made (no
        // passcode) leaves the saved password as it was.
        guard let entry = entry(host: host, username: username, password: password) else { return false }
        SecItemDelete(match(host: host, username: username) as CFDictionary)
        let saved = SecItemAdd(entry as CFDictionary, nil) == errSecSuccess
        reload()
        return saved
    }

    func delete(_ login: SavedLogin) {
        SecItemDelete(match(host: login.host, username: login.username) as CFDictionary)
        SecItemDelete(noteMatch(login.id) as CFDictionary)
        reload()
    }

    func deleteAll() {
        SecItemDelete(match() as CFDictionary)
        for login in logins { SecItemDelete(noteMatch(login.id) as CFDictionary) }
        reload()
    }

    // MARK: Notes

    /// Where notes are kept: an item of their own beside each login, locked
    /// like its password. Never swept into a backup as such: they travel
    /// with their login.
    nonisolated static let notesService = "io.github.leo9481.zenbrowser.loginnotes"

    private func noteMatch(_ id: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.notesService,
            kSecAttrAccount as String: label + "\u{1F}" + id,
        ]
    }

    /// The login's note, after the same unlock as its password; "" when
    /// there's none.
    func note(for login: SavedLogin) async -> String? {
        await notes(for: [login]).first ?? nil
    }

    private func notes(for logins: [SavedLogin]) async -> [String?] {
        guard !logins.isEmpty else { return [] }
        guard let context = await DeviceOwner.keychainContext() else { return logins.map { _ in nil } }
        let queries: [[String: Any]] = logins.map { login in
            var query = noteMatch(login.id)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecUseAuthenticationContext as String] = context
            return query
        }
        return await Task.detached(priority: .userInitiated) {
            queries.map { query -> String? in
                var item: CFTypeRef?
                switch SecItemCopyMatching(query as CFDictionary, &item) {
                case errSecSuccess: return (item as? Data).map { String(decoding: $0, as: UTF8.self) } ?? ""
                case errSecItemNotFound: return ""
                default: return nil
                }
            }
        }.value
    }

    /// Replaces the login's note; an empty one removes it.
    @discardableResult
    func setNote(_ text: String, for login: SavedLogin) -> Bool {
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var entry = noteMatch(login.id)
        if !note.isEmpty {
            entry[kSecValueData as String] = Data(note.utf8)
            if DeviceOwner.hasPasscode, let lock = Self.lock() {
                entry[kSecAttrAccessControl as String] = lock
            } else if ZBrowserCode.shared.isSet {
                entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            } else {
                return false
            }
        }
        SecItemDelete(noteMatch(login.id) as CFDictionary)
        guard !note.isEmpty else { return true }
        return SecItemAdd(entry as CFDictionary, nil) == errSecSuccess
    }

    /// How a copy of usernames went.
    struct CopyResult: Equatable {
        var added = 0
        var alreadyHere = 0
        var failed = 0
    }

    /// Adds usernames without a password, ready for one at the next sign-in.
    /// A login already here is left as it is.
    @discardableResult
    func addUsernames(_ usernames: [SavedUsername]) -> CopyResult {
        let existing = Set(logins.map(\.id))
        var result = CopyResult()
        for name in usernames {
            if existing.contains(name.host + "\u{1F}" + name.username) {
                result.alreadyHere += 1
            } else if save(host: name.host, username: name.username, password: "") {
                result.added += 1
            } else {
                result.failed += 1
            }
        }
        return result
    }

    /// The host of a website typed by hand: "example.com",
    /// "https://example.com/login" and "Example.com/" all give
    /// "example.com". Nil for anything else.
    nonisolated static func host(typed text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }
        let url = URL(string: trimmed.contains("://") ? trimmed : "https://" + trimmed)
        guard let host = url?.host, host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") else { return nil }
        return host
    }

    /// Whether the login has a password, told without unlocking it: a
    /// username copied over without one has none yet.
    func hasPassword(_ login: SavedLogin) -> Bool {
        guard let key = Self.fingerprintKey, let print = fingerprints[login.id] else { return true }
        return print != Self.fingerprint("", key: key)
    }

    /// Whether this exact login is saved.
    func contains(host: String, username: String) -> Bool {
        let host = host.lowercased()
        return logins.contains { $0.host == host && $0.username == username }
    }

    // MARK: What a sign-in form sent

    enum Offer: Equatable {
        case save
        case update
        case none
    }

    /// Whether to offer saving what a form sent: new account, a changed
    /// password for a known one, or nothing to do.
    nonisolated static func offer(username: String, password: String, known: [String: String]) -> Offer {
        guard !password.isEmpty else { return .none }
        guard let current = known[username] else { return .save }
        return current == password ? .none : .update
    }

    /// What's saved for this exact host, by username, for `offer`, without
    /// unlocking anything: "" when the login has no password yet, [sent]
    /// when its password is the one just sent, and something else when it
    /// differs. Told apart by each password's keyed hash.
    func knownPasswords(host: String, sent: String) -> [String: String] {
        let key = Self.fingerprintKey
        let sentPrint = key.map { Self.fingerprint(sent, key: $0) }
        let emptyPrint = key.map { Self.fingerprint("", key: $0) }
        var known: [String: String] = [:]
        for login in logins where login.host == host.lowercased() {
            let print = fingerprints[login.id]
            if print != nil, print == emptyPrint {
                known[login.username] = ""
            } else if print != nil, print == sentPrint {
                known[login.username] = sent
            } else {
                // Different, or not known: offered as an update.
                known[login.username] = sent + "\u{1}"
            }
        }
        return known
    }

    // MARK: Backups

    func backupItems() async -> [SavedLoginBackupItem] {
        let list = logins
        let found = await passwords(for: list)
        let notes = await notes(for: list)
        return zip(list, zip(found, notes)).compactMap { login, values in
            values.0.map {
                SavedLoginBackupItem(host: login.host, username: login.username, password: $0, note: values.1.flatMap { $0.isEmpty ? nil : $0 })
            }
        }
    }

    /// The number restored; a login already here keeps its password.
    @discardableResult
    func restore(_ items: [SavedLoginBackupItem]) -> Int {
        let existing = Set(logins.map(\.id))
        var restored = 0
        for item in items where !existing.contains(item.host.lowercased() + "\u{1F}" + item.username) {
            if save(host: item.host, username: item.username, password: item.password) {
                restored += 1
                if let note = item.note { setNote(note, for: SavedLogin(host: item.host.lowercased(), username: item.username, createdAt: nil)) }
            }
        }
        return restored
    }

    // MARK: Importing a CSV file

    /// What a CSV file held: the logins found, and the rows left out (no
    /// website, an app's address, no password).
    struct CSVLogins {
        var logins: [SavedLoginBackupItem] = []
        var skipped = 0
    }

    /// How an import went.
    struct ImportResult: Equatable {
        var added = 0
        var alreadyHere = 0
        var skipped = 0
        var failed = 0
    }

    /// Reads a passwords file exported by Chrome, Safari, Firefox,
    /// Bitwarden, 1Password and others: a header row naming the columns,
    /// then one login a row. Columns are found by name, in any order.
    /// Nil when there's no website or password column.
    nonisolated static func logins(csv text: String) -> CSVLogins? {
        let rows = csvRows(text)
        guard let header = rows.first else { return nil }
        let names = header.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        func column(_ choices: [String]) -> Int? {
            for choice in choices { if let index = names.firstIndex(of: choice) { return index } }
            return nil
        }
        guard let urlColumn = column(["url", "login_uri", "website", "web site", "origin", "uri", "hostname", "login url"]),
              let passwordColumn = column(["password", "login_password"]) else { return nil }
        let userColumn = column(["username", "login_username", "user name", "login", "user", "email", "e-mail"])
        let noteColumn = column(["note", "notes", "extra", "comments", "comment"])
        var result = CSVLogins()
        var seen = Set<String>()
        for row in rows.dropFirst() {
            // Blank lines are no rows at all.
            if row.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) { continue }
            func value(_ index: Int?) -> String {
                guard let index, index < row.count else { return "" }
                return row[index]
            }
            let address = value(urlColumn).trimmingCharacters(in: .whitespacesAndNewlines)
            let password = value(passwordColumn)
            let username = value(userColumn).trimmingCharacters(in: .whitespacesAndNewlines)
            // Apps' addresses (android://…) and other schemes are no website.
            let scheme = address.range(of: "://").map { address[..<$0.lowerBound].lowercased() }
            guard scheme == nil || scheme == "http" || scheme == "https",
                  let host = host(typed: address), !password.isEmpty else {
                result.skipped += 1
                continue
            }
            guard seen.insert(host + "\u{1F}" + username).inserted else { continue }
            let note = value(noteColumn).trimmingCharacters(in: .whitespacesAndNewlines)
            result.logins.append(SavedLoginBackupItem(host: host, username: username, password: password, note: note.isEmpty ? nil : note))
        }
        return result
    }

    /// The rows and fields of CSV text: commas between fields, quotes
    /// around ones holding commas, quotes or line breaks ("" for a quote).
    nonisolated static func csvRows(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var characters = Substring(text)
        if characters.first == "\u{FEFF}" { characters = characters.dropFirst() }
        var iterator = characters.makeIterator()
        var pending: Character?
        func next() -> Character? {
            if let character = pending { pending = nil; return character }
            return iterator.next()
        }
        while let character = next() {
            if quoted {
                if character == "\"" {
                    let following = next()
                    if following == "\"" {
                        field.append("\"")
                    } else {
                        quoted = false
                        pending = following
                    }
                } else {
                    field.append(character)
                }
                continue
            }
            switch character {
            case "\"" where field.isEmpty:
                quoted = true
            case ",":
                row.append(field)
                field = ""
            // "\r\n" is one Character in Swift.
            case "\n", "\r\n", "\r":
                row.append(field)
                rows.append(row)
                row = []
                field = ""
            default:
                field.append(character)
            }
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    /// Saves imported logins. One already here keeps its password, unless
    /// it has none yet (a username copied over without one).
    func importLogins(_ found: CSVLogins) -> ImportResult {
        var result = ImportResult(skipped: found.skipped)
        let emptyPrint = Self.fingerprintKey.map { Self.fingerprint("", key: $0) }
        let saved = Set(logins.map(\.id))
        for item in found.logins {
            let id = item.host + "\u{1F}" + item.username
            let here = saved.contains(id)
            if here, fingerprints[id] == nil || fingerprints[id] != emptyPrint {
                result.alreadyHere += 1
                continue
            }
            // Made before the old one goes, so a failure keeps the username.
            guard let entry = entry(host: item.host, username: item.username, password: item.password) else {
                result.failed += 1
                continue
            }
            if here { SecItemDelete(match(host: item.host, username: item.username) as CFDictionary) }
            switch SecItemAdd(entry as CFDictionary, nil) {
            case errSecSuccess:
                result.added += 1
                if let note = item.note { setNote(note, for: SavedLogin(host: item.host, username: item.username, createdAt: nil)) }
            case errSecDuplicateItem:
                // In the Keychain though not in the list read: already here.
                result.alreadyHere += 1
            default:
                result.failed += 1
            }
        }
        reload()
        return result
    }
}
