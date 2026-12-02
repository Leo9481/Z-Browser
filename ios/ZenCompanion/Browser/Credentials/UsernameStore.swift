import Foundation
import Observation
import Security
import UIKit

/// A username Hybrid mode keeps for a site. Its password stays in Apple
/// Passwords (or wherever the reader keeps it).
struct SavedUsername: Codable, Identifiable, Hashable {
    /// Where it was saved, e.g. "accounts.google.com".
    let host: String
    let username: String
    var createdAt: Date = .now

    var id: String { host + "\u{1F}" + username }

    /// The site it's offered on, with all its subdomains.
    var site: String { BrowsingData.site(of: host) ?? host }
}

/// Hybrid mode's own list: usernames by site, apart from Full mode's logins
/// so switching between the two loses nothing. They're no secret, so the
/// automatic backups carry them along with the rest of the Keychain.
@MainActor
@Observable
final class UsernameStore {
    static let shared = UsernameStore()

    nonisolated static let service = "io.github.leo9481.zenbrowser.usernames"

    private(set) var usernames: [SavedUsername] = []

    private init() {
        reload()
    }

    func reload() {
        usernames = CredentialKeychain.all(service: Self.service)
            .compactMap { try? JSONDecoder().decode(SavedUsername.self, from: $0.data) }
            .sorted { ($0.site, $0.host, $0.username) < ($1.site, $1.host, $1.username) }
    }

    /// The usernames offered on [host]: its owner's domain (never a
    /// neighbour on shared hosting), the exact host first.
    func usernames(forHost host: String) -> [SavedUsername] {
        let host = host.lowercased()
        guard !host.isEmpty else { return [] }
        let scope = WebAuthn.credentialScope(forHost: host)
        return usernames
            .filter { BrowsingData.host($0.host, isIn: scope) }
            .sorted { ($0.host == host ? 0 : 1, $0.username) < ($1.host == host ? 0 : 1, $1.username) }
    }

    /// Whether [username] is already kept anywhere on [host]'s site.
    func contains(_ username: String, host: String) -> Bool {
        usernames(forHost: host).contains { $0.username == username }
    }

    @discardableResult
    func save(host: String, username: String) -> Bool {
        let entry = SavedUsername(host: host.lowercased(), username: username)
        guard !username.isEmpty, let data = try? JSONEncoder().encode(entry) else { return false }
        let saved = CredentialKeychain.set(
            data, service: Self.service, account: entry.id,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
        reload()
        return saved
    }

    func delete(_ entry: SavedUsername) {
        CredentialKeychain.delete(service: Self.service, account: entry.id)
        reload()
    }

    // MARK: The search in Apple Passwords

    /// The word to search Apple Passwords for: the site's name without its
    /// ending, "google" for accounts.google.com.
    nonisolated static func searchTerm(forHost host: String) -> String {
        let site = BrowsingData.site(of: host.lowercased()) ?? host.lowercased()
        return site.split(separator: ".").first.map(String.init) ?? site
    }

    /// Copies [term] for this iPhone only (not to the reader's other devices),
    /// gone after two minutes.
    static func copySearchTerm(_ term: String) {
        UIPasteboard.general.setItems(
            [[UIPasteboard.typeAutomatic: term]],
            options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(120)]
        )
    }
}
