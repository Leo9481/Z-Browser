import Foundation
import Network
import Observation
import Security
import WebKit

/// The browser-only VPN: the browser's traffic, and only the browser's, goes
/// through one of the reader's WireGuard servers (Proton VPN configs).
///
/// Servers are grouped in profiles (nearby servers, another country, ...): one profile is in
/// use at a time, and its servers are the fallbacks for each other.
///
/// The tunnel runs in the app (go/zbwg: wireguard-go in user space) behind a
/// SOCKS5 proxy on 127.0.0.1 with a random password, and WebKit's data stores
/// are pointed at that proxy. The profile's servers are tried in order until
/// one carries traffic; a server that stops answering hands over to the next.
/// If none answers, the VPN turns itself off and says so.
///
/// While it is on but not connected, pages don't load at all: the proxy
/// points nowhere rather than letting traffic out without the tunnel.
@MainActor
@Observable
final class BrowserVPN {
    static let shared = BrowserVPN()

    struct Server: Codable, Identifiable, Hashable {
        var id = UUID()
        var name: String
        /// The WireGuard config's text. Holds a private key: Keychain only.
        var config: String
    }

    /// A named set of servers, tried in their order.
    struct Profile: Codable, Identifiable, Hashable {
        var id = UUID()
        var name: String
        var servers: [Server] = []
    }

    enum Status: Equatable {
        case off
        case connecting(String)
        case connected(String)
    }

    private(set) var profiles: [Profile] = []
    /// The profile in use. Kept in UserDefaults: an id, not a secret.
    private(set) var activeProfileID: UUID? {
        didSet { UserDefaults.standard.set(activeProfileID?.uuidString, forKey: Self.profileKey) }
    }
    private(set) var status: Status = .off
    /// Set when every server failed and the VPN turned itself off.
    var allFailedMessage: String?

    var isEnabled: Bool {
        get { enabled }
        set {
            enabled = newValue
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            enabledChanged()
        }
    }

    /// Stored, so views watching `isEnabled` update.
    private var enabled = UserDefaults.standard.bool(forKey: BrowserVPN.enabledKey)

    /// Pages can't use WebRTC while the VPN is on. Its calls go out over
    /// UDP, outside the VPN's proxy, so a page could learn the real IP from
    /// them. On unless the reader allows calls. Pages pick it up from their
    /// next load (`FingerprintShield`).
    var blocksWebRTC = UserDefaults.standard.object(forKey: BrowserVPN.webRTCKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(blocksWebRTC, forKey: Self.webRTCKey) }
    }

    /// Whether pages loading now get WebRTC turned off.
    var blocksWebRTCNow: Bool { isEnabled && blocksWebRTC }

    /// Video streams are fetched by the page while the VPN is on: pages are
    /// told native HLS is missing, so players use Media Source through the
    /// VPN's proxy, not iOS's own player, which may go around it. Off unless
    /// the reader turns it on in Settings (iOS's player keeps AirPlay).
    /// Pages pick it up from their next load (`FingerprintShield`).
    var playsVideoThroughPage = UserDefaults.standard.object(forKey: BrowserVPN.videoKey) as? Bool ?? false {
        didSet { UserDefaults.standard.set(playsVideoThroughPage, forKey: Self.videoKey) }
    }

    /// Whether pages loading now fetch video streams themselves.
    var playsVideoThroughPageNow: Bool { isEnabled && playsVideoThroughPage }

    // MARK: Sites that skip the VPN

    /// Sites that go out directly, not through the VPN, for the ones that
    /// refuse VPN addresses. Each keeps the other sites its video player
    /// was seen loading from (`VPNSkipHosts`), which skip it too, or the
    /// video still wouldn't play. Kept by registrable domain.
    private(set) var skippedSites: [String: [String]] =
        UserDefaults.standard.dictionary(forKey: BrowserVPN.skippedKey) as? [String: [String]] ?? [:] {
        didSet {
            UserDefaults.standard.set(skippedSites, forKey: Self.skippedKey)
            // Open pages move on the notification this posts.
            if isEnabled { applyProxy(port: port) }
        }
    }

    /// The most other sites one skipped site takes along.
    nonisolated static let companionLimit = 30

    /// The key a host is kept under: its registrable domain.
    nonisolated static func siteKey(of host: String) -> String {
        let host = blockingSiteKey(host)
        return WebAuthn.registrableDomain(of: host) ?? host
    }

    /// Whether pages of [host]'s site skip the VPN (set, whether it's on or not).
    func skips(host: String?) -> Bool {
        guard let host, !host.isEmpty, !skippedSites.isEmpty else { return false }
        return skippedSites[Self.siteKey(of: host)] != nil
    }

    /// Whether a page of [host] loading now goes around the VPN.
    func skipsNow(host: String?) -> Bool { isEnabled && skips(host: host) }

    func setSkips(_ skip: Bool, host: String) {
        let site = Self.siteKey(of: host)
        guard !site.isEmpty, skip != (skippedSites[site] != nil) else { return }
        skippedSites[site] = skip ? [] : nil
    }

    /// Stops skipping [site] and the sites it took along.
    func removeSkippedSite(_ site: String) {
        skippedSites[site] = nil
    }

    /// The sites among [hosts] a skipped site's player loads from that
    /// aren't taken along yet, nor turned down this session: the ones to
    /// ask about. A page reports them, so nothing is added without asking.
    func newCompanions(_ hosts: [String], toSiteOf host: String) -> [String] {
        let site = Self.siteKey(of: host)
        guard let list = skippedSites[site] else { return [] }
        var found: [String] = []
        for other in hosts {
            let key = blockingSiteKey(other)
            // A whole shared host (github.io) never; only one owner's part.
            guard let owner = WebAuthn.registrableDomain(of: key), owner != site,
                  !list.contains(owner), !found.contains(owner), skippedSites[owner] == nil,
                  !declinedCompanions.contains(site + " " + owner) else { continue }
            found.append(owner)
        }
        return Array(found.prefix(max(0, Self.companionLimit - list.count)))
    }

    /// Takes [owners] along with [host]'s skipped site, after the reader
    /// said yes; whether any was new.
    @discardableResult
    func addCompanions(_ owners: [String], toSiteOf host: String) -> Bool {
        let site = Self.siteKey(of: host)
        guard var list = skippedSites[site] else { return false }
        var changed = false
        for owner in owners where !list.contains(owner) && owner != site && list.count < Self.companionLimit {
            list.append(owner)
            changed = true
        }
        if changed { skippedSites[site] = list.sorted() }
        return changed
    }

    /// Sites the reader kept on the VPN when asked, by "site owner": not
    /// asked about again until the app restarts.
    private var declinedCompanions: Set<String> = []

    func declineCompanions(_ owners: [String], toSiteOf host: String) {
        let site = Self.siteKey(of: host)
        for owner in owners { declinedCompanions.insert(site + " " + owner) }
    }

    /// Whether requests to [host] skip the VPN now: a skipped site, or one
    /// a skipped site's player loads from.
    func goesDirect(host: String?) -> Bool {
        guard isEnabled, let host, !host.isEmpty, !skippedSites.isEmpty else { return false }
        let key = Self.siteKey(of: host)
        return skippedSites[key] != nil || skippedSites.values.contains { $0.contains(key) }
    }

    /// Every domain the proxy leaves alone, with its subdomains.
    var excludedDomains: [String] {
        let all = Set(skippedSites.keys).union(skippedSites.values.joined())
        return all.sorted().flatMap { [$0, "*." + $0] }
    }

    /// Pages' clocks run in the server's time zone while the VPN is on, so
    /// the time a page sees matches the address it sees. On unless the
    /// reader wants the phone's own time in pages.
    var followsServerTimeZone = UserDefaults.standard.object(forKey: BrowserVPN.timeZoneKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(followsServerTimeZone, forKey: Self.timeZoneKey)
            if followsServerTimeZone, serverTimeZone == nil { lookUpTimeZone() }
        }
    }

    /// The time zone of the server in use, once known (`VPNTimeZone`).
    private(set) var serverTimeZone: String?

    /// The time zone pages loading now get; nil for the phone's own.
    var pageTimeZone: String? { isEnabled && followsServerTimeZone ? serverTimeZone : nil }

    /// Zones already found, by server, so connecting again doesn't ask again.
    private var knownTimeZones: [UUID: String] = [:]

    var activeProfile: Profile? {
        profiles.first { $0.id == activeProfileID } ?? profiles.first
    }

    /// The servers of the profile in use.
    var servers: [Server] { activeProfile?.servers ?? [] }

    /// Profiles that can be switched to: the ones with servers.
    var usableProfiles: [Profile] { profiles.filter { !$0.servers.isEmpty } }

    private static let enabledKey = "browserVPN.enabled"
    private static let profileKey = "browserVPN.profile"
    private static let webRTCKey = "browserVPN.blocksWebRTC"
    private static let timeZoneKey = "browserVPN.followsServerTimeZone"
    /// A new name when it became off by default, so it starts off for all.
    private static let videoKey = "browserVPN.videoThroughPage.v2"
    private static let skippedKey = "browserVPN.skippedSites"
    private let proxyUser = UUID().uuidString
    private let proxyPass = UUID().uuidString
    private var port: Int?
    private var connectTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?
    /// The session `iconSession()` hands out, for the port it was made for
    /// (nil: no tunnel, straight out). One is kept, not one per request.
    private var iconSessionCache: (port: Int?, session: URLSession)?
    /// The same for `suggestionSession()`.
    private var suggestionSessionCache: (port: Int?, session: URLSession)?
    /// The server in use, so a failover starts with the one after it.
    private var currentIndex = 0

    /// The saved profiles couldn't be read (the iPhone not unlocked yet
    /// since it started): nothing is saved over them until they can be.
    private var profilesUnread = false

    private init() {
        let loaded = Self.loadProfiles()
        profiles = loaded.profiles
        profilesUnread = !loaded.readable
        if profilesUnread {
            NotificationCenter.default.addObserver(
                forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated { BrowserVPN.shared.readProfilesAgain() }
            }
        }
        activeProfileID = UserDefaults.standard.string(forKey: Self.profileKey).flatMap(UUID.init(uuidString:))
        if activeProfile?.id != activeProfileID { activeProfileID = activeProfile?.id }
    }

    /// At launch: brings the tunnel up if the VPN was left on.
    func start() {
        guard isEnabled else { return }
        enabledChanged()
    }

    // MARK: - Profiles

    @discardableResult
    func addProfile(name: String) -> Profile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = Profile(name: trimmed.isEmpty ? "Profile \(profiles.count + 1)" : trimmed)
        profiles.append(profile)
        if activeProfileID == nil { activeProfileID = profile.id }
        saveProfiles()
        return profile
    }

    func renameProfile(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = index(of: id) else { return }
        profiles[i].name = trimmed
        saveProfiles()
    }

    func removeProfile(_ id: UUID) {
        guard let i = index(of: id) else { return }
        let wasActive = activeProfile?.id == id
        profiles.remove(at: i)
        saveProfiles()
        if wasActive {
            activeProfileID = profiles.first?.id
            activeServersChanged()
        }
    }

    func moveProfile(_ id: UUID, by offset: Int) {
        guard let i = index(of: id), profiles.indices.contains(i + offset) else { return }
        profiles.swapAt(i, i + offset)
        saveProfiles()
    }

    /// Makes a profile the one in use; reconnects when the VPN is on.
    func selectProfile(_ id: UUID) {
        guard index(of: id) != nil, activeProfile?.id != id else { return }
        activeProfileID = id
        activeServersChanged()
    }

    /// From the browser menu: use this profile, and turn the VPN on.
    func use(_ id: UUID) {
        guard let i = index(of: id), !profiles[i].servers.isEmpty else { return }
        if activeProfile?.id != id {
            activeProfileID = id
            if isEnabled { enabledChanged() }
        }
        if !isEnabled { isEnabled = true }
    }

    private func index(of id: UUID) -> Int? {
        profiles.firstIndex { $0.id == id }
    }

    // MARK: - Servers

    func addServer(to profileID: UUID, name: String, config: String) -> String? {
        let text = config.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains("[Interface]"), text.contains("[Peer]"), text.contains("PrivateKey") else {
            return String(localized: "That isn't a WireGuard config.")
        }
        guard let i = index(of: profileID) else { return "That profile is gone." }
        profiles[i].servers.append(Server(name: name, config: text))
        saveProfiles()
        return nil
    }

    func removeServer(_ serverID: UUID, from profileID: UUID) {
        guard let i = index(of: profileID) else { return }
        profiles[i].servers.removeAll { $0.id == serverID }
        saveProfiles()
        if profileID == activeProfile?.id { activeServersChanged() }
    }

    func renameServer(_ serverID: UUID, in profileID: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = index(of: profileID),
              let j = profiles[i].servers.firstIndex(where: { $0.id == serverID }) else { return }
        profiles[i].servers[j].name = trimmed
        saveProfiles()
    }

    /// A name for a config that came without a file name (pasted or from a
    /// QR code): the device name Proton puts in its "# Key for …" line, else
    /// the endpoint.
    static func suggestedName(for config: String) -> String? {
        let lines = config.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        if let key = lines.first(where: { $0.lowercased().hasPrefix("# key for ") }) {
            let name = key.dropFirst("# key for ".count).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { return name }
        }
        return lines.first { $0.lowercased().hasPrefix("endpoint") }
            .map { $0.split(separator: "=").dropFirst().joined(separator: "=").trimmingCharacters(in: .whitespaces) }
    }

    func moveServer(_ serverID: UUID, in profileID: UUID, by offset: Int) {
        guard let i = index(of: profileID),
              let j = profiles[i].servers.firstIndex(where: { $0.id == serverID }),
              profiles[i].servers.indices.contains(j + offset) else { return }
        profiles[i].servers.swapAt(j, j + offset)
        saveProfiles()
    }

    /// The profile in use changed, or lost servers: reconnect, or turn off
    /// when nothing is left to connect to.
    private func activeServersChanged() {
        if servers.isEmpty {
            if isEnabled { isEnabled = false }
        } else if isEnabled {
            enabledChanged()
        }
    }

    // MARK: - Connecting

    private func enabledChanged() {
        connectTask?.cancel()
        monitorTask?.cancel()
        if isEnabled, !servers.isEmpty {
            allFailedMessage = nil
            // Nothing leaves without the tunnel while it comes up.
            applyProxy(port: nil)
            let previous = connectTask
            connectTask = Task {
                // The old attempt lets go of the tunnel before this one starts.
                await previous?.value
                await connect(startingAt: 0)
            }
        } else {
            status = .off
            port = nil
            serverTimeZone = nil
            removeProxy()
            let previous = connectTask
            connectTask = Task {
                // Stopped after any attempt still starting a tunnel.
                await previous?.value
                await Task.detached { zbwg_stop() }.value
            }
        }
    }

    /// Tries each server in order, from `first` round to the one before it.
    private func connect(startingAt first: Int) async {
        let list = servers
        guard !list.isEmpty else { return }
        for step in 0..<list.count {
            if Task.isCancelled { return }
            let index = (first + step) % list.count
            let server = list[index]
            status = .connecting(server.name)
            if let port = await Self.bringUp(server.config, user: proxyUser, pass: proxyPass) {
                if Task.isCancelled { return }
                currentIndex = index
                // The zone before the proxy: no page loads until it is set,
                // so none starts with the phone's clock.
                serverTimeZone = knownTimeZones[server.id]
                if serverTimeZone == nil, followsServerTimeZone,
                   let found = await VPNTimeZone.lookUp(through: socksConfiguration(port: port)) {
                    knownTimeZones[server.id] = found
                    serverTimeZone = found
                }
                if Task.isCancelled { return }
                self.port = port
                applyProxy(port: port)
                status = .connected(server.name)
                startMonitor()
                return
            }
        }
        if Task.isCancelled { return }
        // None answered: off, and said so.
        if let profile = activeProfile {
            allFailedMessage = String(localized: "None of the VPN servers in \u{201C}\(profile.name)\u{201D} answered, so the browser VPN was turned off. Pages load without it now.")
        } else {
            allFailedMessage = String(localized: "None of the VPN servers answered, so the browser VPN was turned off. Pages load without it now.")
        }
        enabled = false
        UserDefaults.standard.set(false, forKey: Self.enabledKey)
        status = .off
        port = nil
        serverTimeZone = nil
        removeProxy()
        await Task.detached { zbwg_stop() }.value
    }

    /// Starts the tunnel and checks it carries traffic (a name looked up
    /// through it). The proxy's port, or nil. A cancelled attempt (the VPN
    /// turned off, or another profile chosen) stops between checks instead
    /// of finishing them.
    private nonisolated static func bringUp(_ config: String, user: String, pass: String) async -> Int? {
        let port = await Task.detached(priority: .userInitiated) { () -> Int32 in
            let port = config.withCString { c in
                user.withCString { u in pass.withCString { p in
                    zbwg_start(UnsafeMutablePointer(mutating: c), UnsafeMutablePointer(mutating: u), UnsafeMutablePointer(mutating: p))
                } }
            }
            if port <= 0, let error = zbwg_last_error() {
                NSLog("Browser VPN: %@", String(cString: error))
                zbwg_free(error)
            }
            return Int32(port)
        }.value
        guard port > 0 else { return nil }
        for _ in 0..<2 {
            if Task.isCancelled { break }
            let answered = await Task.detached(priority: .userInitiated) {
                "www.apple.com".withCString { zbwg_check(UnsafeMutablePointer(mutating: $0), 5000) }
            }.value
            if answered == 1 { return Int(port) }
        }
        await Task.detached { zbwg_stop() }.value
        return nil
    }

    /// Every 30 seconds: a server whose last handshake is older than three
    /// minutes (or never) has stopped answering; the next one takes over.
    private func startMonitor() {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled, case .connected = self.status else { return }
                let age = await Task.detached { zbwg_last_handshake() }.value
                if age < 0 || age > 180 {
                    // Nothing new may pick up the dead tunnel's port while
                    // the next server comes up.
                    self.port = nil
                    self.serverTimeZone = nil
                    self.applyProxy(port: nil)
                    let next = self.currentIndex + 1
                    let previous = self.connectTask
                    previous?.cancel()
                    self.connectTask = Task {
                        await previous?.value
                        await self.connect(startingAt: next)
                    }
                    return
                }
            }
        }
    }

    /// The switch turned on while connected: the zone for pages from
    /// their next load on.
    private func lookUpTimeZone() {
        guard case .connected = status, let port, servers.indices.contains(currentIndex) else { return }
        let id = servers[currentIndex].id
        if let known = knownTimeZones[id] {
            serverTimeZone = known
            return
        }
        Task { [self] in
            guard let found = await VPNTimeZone.lookUp(through: socksConfiguration(port: port)) else { return }
            knownTimeZones[id] = found
            if case .connected = status, self.port == port { serverTimeZone = found }
        }
    }

    /// A session's settings that go through the tunnel's proxy.
    private func socksConfiguration(port: Int) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            kCFStreamPropertySOCKSProxyHost as String: "127.0.0.1",
            kCFStreamPropertySOCKSProxyPort as String: port,
            kCFStreamPropertySOCKSVersion as String: kCFStreamSocketSOCKSVersion5 as String,
            kCFStreamPropertySOCKSUser as String: proxyUser,
            kCFStreamPropertySOCKSPassword as String: proxyPass,
        ]
        return configuration
    }

    // MARK: - WebKit

    /// Points a data store at the tunnel's proxy (or nowhere, while it comes
    /// up). Called for every store the browser uses.
    func configure(_ store: WKWebsiteDataStore) {
        guard isEnabled else {
            store.proxyConfigurations = []
            return
        }
        store.proxyConfigurations = [proxyConfiguration(port: port)]
    }

    /// A session for the app's own requests on a page's behalf (a site's
    /// icon): through the tunnel while the VPN is on, nil while it is on but
    /// not connected, so nothing leaves without it.
    func iconSession() -> URLSession? {
        if isEnabled, port == nil { return nil }
        let wanted = isEnabled ? port : nil
        if let cached = iconSessionCache, cached.port == wanted { return cached.session }
        iconSessionCache?.session.finishTasksAndInvalidate()
        iconSessionCache = nil
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        if isEnabled, let port {
            configuration.connectionProxyDictionary = [
                kCFStreamPropertySOCKSProxyHost as String: "127.0.0.1",
                kCFStreamPropertySOCKSProxyPort as String: port,
                kCFStreamPropertySOCKSVersion as String: kCFStreamSocketSOCKSVersion5 as String,
                kCFStreamPropertySOCKSUser as String: proxyUser,
                kCFStreamPropertySOCKSPassword as String: proxyPass,
            ]
        }
        let session = URLSession(configuration: configuration)
        iconSessionCache = (wanted, session)
        return session
    }

    /// A session for search suggestions, which carry what's typed in the
    /// address bar: through the tunnel while the VPN is on, nil while it is
    /// on but not connected (no suggestions then, rather than the typing
    /// going out without the VPN). No cookies, no cache, a short wait.
    func suggestionSession() -> URLSession? {
        if isEnabled, port == nil { return nil }
        let wanted = isEnabled ? port : nil
        if let cached = suggestionSessionCache, cached.port == wanted { return cached.session }
        suggestionSessionCache?.session.finishTasksAndInvalidate()
        suggestionSessionCache = nil
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 4
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        if isEnabled, let port {
            configuration.connectionProxyDictionary = [
                kCFStreamPropertySOCKSProxyHost as String: "127.0.0.1",
                kCFStreamPropertySOCKSProxyPort as String: port,
                kCFStreamPropertySOCKSVersion as String: kCFStreamSocketSOCKSVersion5 as String,
                kCFStreamPropertySOCKSUser as String: proxyUser,
                kCFStreamPropertySOCKSPassword as String: proxyPass,
            ]
        }
        let session = URLSession(configuration: configuration)
        suggestionSessionCache = (wanted, session)
        return session
    }

    /// Settings for requests made for userscripts (downloads and
    /// `GM_xmlhttpRequest`): through the tunnel while the VPN is on, nil
    /// while it is on but not connected. No cookies and no cache, so
    /// nothing is shared with pages, site icons or other scripts.
    ///
    /// Requests for [addresses] (a download's own address) go out directly
    /// when one belongs to a site that skips the VPN, or to a site its
    /// player loads from: those servers refuse the VPN.
    func userScriptConfiguration(for addresses: [URL?] = []) -> URLSessionConfiguration? {
        let direct = addresses.contains { goesDirect(host: $0?.host) }
        if isEnabled, port == nil, !direct { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        if isEnabled, let port, !direct {
            configuration.connectionProxyDictionary = [
                kCFStreamPropertySOCKSProxyHost as String: "127.0.0.1",
                kCFStreamPropertySOCKSProxyPort as String: port,
                kCFStreamPropertySOCKSVersion as String: kCFStreamSocketSOCKSVersion5 as String,
                kCFStreamPropertySOCKSUser as String: proxyUser,
                kCFStreamPropertySOCKSPassword as String: proxyPass,
            ]
        }
        return configuration
    }

    private var stores: [WKWebsiteDataStore] {
        [WKWebsiteDataStore.default()] + PrivateBrowsing.liveStores
    }

    /// Posted when the way out changes: the VPN coming on (and, while it
    /// connects, nothing leaving), connected, moved to another server, or
    /// off. Downloads and open pages move to the new route.
    static let routeDidChange = Notification.Name("BrowserVPN.routeDidChange")

    /// Connected, or off: not in between, while nothing may leave.
    var isRouteSettled: Bool { !isEnabled || port != nil }

    private func applyProxy(port: Int?) {
        let configuration = proxyConfiguration(port: port)
        for store in stores { store.proxyConfigurations = [configuration] }
        NotificationCenter.default.post(name: Self.routeDidChange, object: self)
    }

    private func removeProxy() {
        for store in stores { store.proxyConfigurations = [] }
        NotificationCenter.default.post(name: Self.routeDidChange, object: self)
    }

    /// The tunnel's proxy; port 9 (discard, nothing listens) while there's no tunnel.
    private func proxyConfiguration(port: Int?) -> ProxyConfiguration {
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port ?? 9)) ?? 9)
        var configuration = ProxyConfiguration(socksv5Proxy: endpoint)
        configuration.applyCredential(username: proxyUser, password: proxyPass)
        // Sites that skip the VPN go out directly, even while it connects.
        configuration.excludedDomains = excludedDomains
        return configuration
    }

    // MARK: - Keychain

    private static func keychain(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.github.leo9481.zenbrowser.vpn",
            kSecAttrAccount as String: account,
        ]
    }

    private enum Read {
        case found(Data)
        case missing
        /// Locked, or another Keychain error: there may be something.
        case failed
    }

    private static func readKeychain(_ account: String) -> Read {
        var query = keychain(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &item) {
        case errSecSuccess: return (item as? Data).map(Read.found) ?? .failed
        case errSecItemNotFound: return .missing
        default: return .failed
        }
    }

    private static func loadProfiles() -> (profiles: [Profile], readable: Bool) {
        switch readKeychain("profiles") {
        case .found(let data):
            return ((try? JSONDecoder().decode([Profile].self, from: data)) ?? [], true)
        case .failed:
            return ([], false)
        case .missing:
            break
        }
        // A plain server list, from before profiles: one profile holding it.
        switch readKeychain("servers") {
        case .failed:
            return ([], false)
        case .missing:
            return ([], true)
        case .found(let data):
            guard let servers = try? JSONDecoder().decode([Server].self, from: data), !servers.isEmpty else { return ([], true) }
            let profiles = [Profile(name: "My servers", servers: servers)]
            if writeKeychain("profiles", profiles) {
                // If this fails the old list stays behind, unused: "profiles"
                // is read first from now on.
                SecItemDelete(keychain("servers") as CFDictionary)
            }
            return (profiles, true)
        }
    }

    /// Now that the iPhone is unlocked: the profiles, and the tunnel if it
    /// was left on.
    private func readProfilesAgain() {
        guard profilesUnread else { return }
        let loaded = Self.loadProfiles()
        guard loaded.readable else { return }
        profilesUnread = false
        profiles = loaded.profiles
        if activeProfile?.id != activeProfileID { activeProfileID = activeProfile?.id }
        if isEnabled { enabledChanged() }
    }

    private func saveProfiles() {
        // Never over profiles that couldn't be read: that would erase them.
        guard !profilesUnread else { return }
        Self.writeKeychain("profiles", profiles)
    }

    @discardableResult
    private static func writeKeychain(_ account: String, _ profiles: [Profile]) -> Bool {
        guard let data = try? JSONEncoder().encode(profiles) else { return false }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if SecItemUpdate(keychain(account) as CFDictionary, attributes as CFDictionary) == errSecSuccess { return true }
        var entry = keychain(account)
        entry.merge(attributes) { $1 }
        return SecItemAdd(entry as CFDictionary, nil) == errSecSuccess
    }
}
