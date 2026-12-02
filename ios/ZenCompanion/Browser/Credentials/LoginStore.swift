import Foundation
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
}

/// Saved passwords, as Keychain internet-password items on this iPhone only.
/// Reading a password needs Face ID or the passcode first (the callers ask);
/// the list holds only sites and usernames.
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
    static let toMove = LoginStore(label: "Z-Browser to move")

    private(set) var logins: [SavedLogin] = []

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
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else {
            logins = []
            return
        }
        logins = items.compactMap { item -> SavedLogin? in
            guard let host = item[kSecAttrServer as String] as? String else { return nil }
            return SavedLogin(
                host: host,
                username: item[kSecAttrAccount as String] as? String ?? "",
                createdAt: item[kSecAttrCreationDate as String] as? Date
            )
        }
        .sorted { ($0.site, $0.host, $0.username) < ($1.site, $1.host, $1.username) }
    }

    /// The logins offered on [host]: its owner's domain (never a neighbour
    /// on shared hosting), the exact host first.
    func logins(forHost host: String) -> [SavedLogin] {
        let host = host.lowercased()
        guard !host.isEmpty else { return [] }
        let scope = WebAuthn.credentialScope(forHost: host)
        return logins
            .filter { BrowsingData.host($0.host, isIn: scope) }
            .sorted { ($0.host == host ? 0 : 1, $0.username) < ($1.host == host ? 0 : 1, $1.username) }
    }

    /// The password itself. Only after the reader confirmed it's them.
    func password(for login: SavedLogin) -> String? {
        var query = match(host: login.host, username: login.username)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Adds the login, or replaces the password of the same one.
    @discardableResult
    func save(host: String, username: String, password: String) -> Bool {
        let host = host.lowercased()
        let base = match(host: host, username: username)
        SecItemDelete(base as CFDictionary)
        var entry = base
        entry[kSecValueData as String] = Data(password.utf8)
        entry[kSecAttrProtocol as String] = kSecAttrProtocolHTTPS
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        let saved = SecItemAdd(entry as CFDictionary, nil) == errSecSuccess
        reload()
        return saved
    }

    func delete(_ login: SavedLogin) {
        SecItemDelete(match(host: login.host, username: login.username) as CFDictionary)
        reload()
    }

    func deleteAll() {
        SecItemDelete(match() as CFDictionary)
        reload()
    }

    /// Adds usernames without a password, ready for one at the next sign-in.
    /// The number added; a login already here is left as it is.
    @discardableResult
    func addUsernames(_ usernames: [SavedUsername]) -> Int {
        let existing = Set(logins.map(\.id))
        var added = 0
        for name in usernames where !existing.contains(name.host + "\u{1F}" + name.username) {
            if save(host: name.host, username: name.username, password: "") { added += 1 }
        }
        return added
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

    /// The known passwords for this exact host, by username.
    func knownPasswords(host: String) -> [String: String] {
        var known: [String: String] = [:]
        for login in logins where login.host == host.lowercased() {
            known[login.username] = password(for: login)
        }
        return known
    }

    // MARK: Backups

    func backupItems() -> [SavedLoginBackupItem] {
        logins.compactMap { login in
            password(for: login).map { SavedLoginBackupItem(host: login.host, username: login.username, password: $0) }
        }
    }

    /// The number restored; a login already here keeps its password.
    @discardableResult
    func restore(_ items: [SavedLoginBackupItem]) -> Int {
        let existing = Set(logins.map(\.id))
        var restored = 0
        for item in items where !existing.contains(item.host.lowercased() + "\u{1F}" + item.username) {
            if save(host: item.host, username: item.username, password: item.password) { restored += 1 }
        }
        return restored
    }
}
