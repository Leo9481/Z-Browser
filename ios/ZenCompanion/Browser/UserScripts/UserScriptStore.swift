import Foundation
import Observation
import UIKit

/// One installed userscript: its code, the code its `@require` lines pull
/// in, and its text `@resource`s, all kept so it runs without the network.
struct UserScript: Codable, Identifiable, Equatable {
    var id: UUID
    var source: String
    var requires: [String]
    var resources: [String: String]
    var enabled: Bool
    /// Off unless the reader turns it on: private tabs keep nothing.
    var runsInPrivateTabs: Bool
    var installedAt: Date
    var updatedAt: Date
    /// Where it was installed from, if anywhere: updates fall back to it.
    var installURL: URL?

    /// Read from `source` once, not stored.
    private(set) var metadata: UserScriptMetadata

    init(
        id: UUID = UUID(), source: String, metadata: UserScriptMetadata, requires: [String] = [],
        resources: [String: String] = [:], enabled: Bool = true, runsInPrivateTabs: Bool = false,
        installURL: URL? = nil, now: Date = Date()
    ) {
        self.id = id
        self.source = source
        self.metadata = metadata
        self.requires = requires
        self.resources = resources
        self.enabled = enabled
        self.runsInPrivateTabs = runsInPrivateTabs
        self.installedAt = now
        self.updatedAt = now
        self.installURL = installURL
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, requires, resources, enabled, runsInPrivateTabs, installedAt, updatedAt, installURL
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        source = try container.decode(String.self, forKey: .source)
        requires = try container.decodeIfPresent([String].self, forKey: .requires) ?? []
        resources = try container.decodeIfPresent([String: String].self, forKey: .resources) ?? [:]
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        runsInPrivateTabs = try container.decodeIfPresent(Bool.self, forKey: .runsInPrivateTabs) ?? false
        installedAt = try container.decodeIfPresent(Date.self, forKey: .installedAt) ?? Date()
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? installedAt
        installURL = try container.decodeIfPresent(URL.self, forKey: .installURL)
        metadata = UserScriptMetadata.parse(source) ?? UserScriptMetadata(name: "Userscript")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(source, forKey: .source)
        try container.encode(requires, forKey: .requires)
        try container.encode(resources, forKey: .resources)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(runsInPrivateTabs, forKey: .runsInPrivateTabs)
        try container.encode(installedAt, forKey: .installedAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(installURL, forKey: .installURL)
    }

    /// The same script as [other] (an update of it): same name and
    /// namespace, from the same site when both say where they came from.
    func isSameScript(as other: UserScriptMetadata, from url: URL?) -> Bool {
        guard metadata.name == other.name, metadata.namespace == other.namespace else { return false }
        return UserScript.sameOrigin(installURL, url)
    }

    /// Same name and namespace, whatever the site.
    func hasSameName(as other: UserScriptMetadata) -> Bool {
        metadata.name == other.name && metadata.namespace == other.namespace
    }

    /// Two install addresses on the same site (or either unknown).
    static func sameOrigin(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return true }
        return a.scheme?.lowercased() == b.scheme?.lowercased()
            && a.host?.lowercased() == b.host?.lowercased()
            && a.port == b.port
    }
}

/// A script read from somewhere, not installed yet.
struct UserScriptDraft: Identifiable {
    let id = UUID()
    let source: String
    let metadata: UserScriptMetadata
    let url: URL?
}

enum UserScriptError: LocalizedError {
    case notAUserscript
    case offline
    case download(URL)
    case notSecure(URL)

    var errorDescription: String? {
        switch self {
        case .notAUserscript:
            return String(localized: "That isn\u{2019}t a userscript: it has no ==UserScript== header with a name.")
        case .offline:
            return String(localized: "The Browser VPN is on but not connected, so nothing was downloaded.")
        case .download(let url):
            return String(localized: "Couldn\u{2019}t download \(url.absoluteString).")
        case .notSecure(let url):
            return String(localized: "\(url.absoluteString) isn\u{2019}t a secure (https) address, so it wasn\u{2019}t downloaded.")
        }
    }
}

/// How a check for an update went.
enum UserScriptUpdate {
    case upToDate
    case updated
    /// The new version asks for more ([added]): it waits for the reader.
    case needsReview(UserScriptDraft, added: [String])
}

/// The installed userscripts and the values each one saves
/// (`GM_setValue`), kept in Application Support.
@MainActor
@Observable
final class UserScriptStore {
    static let shared = UserScriptStore()

    private(set) var scripts: [UserScript] = []
    /// Goes up with every change pages must see: a script added, removed,
    /// switched or updated, or a value saved. Pages pick it up on their
    /// next load.
    private(set) var revision = 0

    /// Each script's saved values, as JSON text by key.
    @ObservationIgnored private var values: [UUID: [String: String]] = [:]
    /// Values saved from private tabs: kept in memory only, never written.
    @ObservationIgnored private var privateValues: [UUID: [String: String]] = [:]
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let valuesURL: URL?
    @ObservationIgnored private var valuesSaveTask: Task<Void, Never>?
    @ObservationIgnored private var updating: Set<UUID> = []
    @ObservationIgnored private var resignObserver: NSObjectProtocol?

    /// Most a script may keep in saved values, in all.
    static let maxValuesBytesPerScript = 10 * 1024 * 1024

    init(fileURL: URL? = UserScriptStore.defaultFileURL, valuesURL: URL? = UserScriptStore.defaultValuesURL) {
        self.fileURL = fileURL
        self.valuesURL = valuesURL
        if let fileURL, let data = try? Data(contentsOf: fileURL) {
            if let saved = try? JSONDecoder().decode([UserScript].self, from: data) {
                scripts = saved
            } else {
                // Kept aside rather than written over by the next save.
                Self.setAside(fileURL)
            }
        }
        if let valuesURL, let data = try? Data(contentsOf: valuesURL) {
            if let saved = try? JSONDecoder().decode([UUID: [String: String]].self, from: data) {
                values = saved
            } else {
                Self.setAside(valuesURL)
            }
        }
        // Values wait a second before they're written: leaving the app
        // writes them at once.
        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    static func inMemory() -> UserScriptStore {
        UserScriptStore(fileURL: nil, valuesURL: nil)
    }

    nonisolated static var defaultFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("userscripts.json")
    }

    nonisolated static var defaultValuesURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("userscript-values.json")
    }

    // MARK: - Pages

    /// The enabled scripts that may run on a page at [url]: those whose
    /// rules match it, and, for frames, those that run in frames at all
    /// (each frame checks its own address). A private tab only gets the
    /// scripts allowed there.
    func scripts(forPageAt url: URL, isPrivate: Bool = false) -> [UserScript] {
        scripts.filter { script in
            guard script.enabled, !isPrivate || script.runsInPrivateTabs else { return false }
            return !script.metadata.noFrames || script.metadata.runs(on: url)
        }
    }

    func script(_ id: UUID) -> UserScript? {
        scripts.first { $0.id == id }
    }

    /// A script's values. A private tab sees the saved ones plus what it
    /// saved itself, which stays in memory.
    func values(for id: UUID, isPrivate: Bool = false) -> [String: String] {
        if isPrivate, let own = privateValues[id] { return own }
        return values[id] ?? [:]
    }

    /// Saves a value (JSON text), or removes it when [json] is nil. From a
    /// private tab it's kept in memory only. False when the script would
    /// keep more than it may.
    @discardableResult
    func setValue(_ json: String?, forKey key: String, script id: UUID, isPrivate: Bool = false) -> Bool {
        guard script(id) != nil else { return false }
        var table = isPrivate ? (privateValues[id] ?? values[id] ?? [:]) : (values[id] ?? [:])
        guard table[key] != json else { return true }
        table[key] = json
        let size = table.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
        if json != nil, size > Self.maxValuesBytesPerScript { return false }
        if isPrivate {
            privateValues[id] = table
        } else {
            values[id] = table.isEmpty ? nil : table
            scheduleValuesSave()
        }
        revision += 1
        return true
    }

    // MARK: - Managing

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = scripts.firstIndex(where: { $0.id == id }), scripts[index].enabled != enabled else { return }
        scripts[index].enabled = enabled
        changed()
    }

    func setRunsInPrivateTabs(_ allowed: Bool, for id: UUID) {
        guard let index = scripts.firstIndex(where: { $0.id == id }), scripts[index].runsInPrivateTabs != allowed else { return }
        scripts[index].runsInPrivateTabs = allowed
        changed()
    }

    func delete(_ id: UUID) {
        scripts.removeAll { $0.id == id }
        privateValues.removeValue(forKey: id)
        if values.removeValue(forKey: id) != nil { saveValuesNow() }
        changed()
    }

    /// The installed script [draft] would replace: same name and
    /// namespace. It may come from another site; the review says so.
    func replaced(by draft: UserScriptDraft) -> UserScript? {
        scripts.first { $0.hasSameName(as: draft.metadata) }
    }

    /// Installs [draft], fetching what it requires. An installed script with
    /// the same name and namespace is replaced, keeping its switches; its
    /// saved values stay only when the new one comes from the same site.
    @discardableResult
    func install(_ draft: UserScriptDraft) async throws -> UserScript {
        let requires = try await fetchAll(draft.metadata.requires)
        var resources: [String: String] = [:]
        for (name, url) in draft.metadata.resources {
            // Text resources only; a picture that won't read as text is left out.
            if let text = try? await Self.fetch(url) { resources[name] = text }
        }
        return add(draft, requires: requires, resources: resources)
    }

    /// The same as `install`, for code already at hand (tests, the importer).
    @discardableResult
    func add(_ draft: UserScriptDraft, requires: [String] = [], resources: [String: String] = [:]) -> UserScript {
        if let index = scripts.firstIndex(where: { $0.hasSameName(as: draft.metadata) }) {
            let old = scripts[index]
            let sameSite = old.isSameScript(as: draft.metadata, from: draft.url)
            var script = UserScript(
                id: sameSite ? old.id : UUID(), source: draft.source, metadata: draft.metadata, requires: requires,
                resources: resources, enabled: old.enabled, runsInPrivateTabs: old.runsInPrivateTabs,
                installURL: draft.url ?? old.installURL
            )
            script.installedAt = old.installedAt
            if !sameSite {
                // Another site's script with the same name: it gets nothing
                // the old one saved.
                privateValues.removeValue(forKey: old.id)
                if values.removeValue(forKey: old.id) != nil { saveValuesNow() }
            }
            scripts[index] = script
            changed()
            return script
        }
        let script = UserScript(
            source: draft.source, metadata: draft.metadata, requires: requires,
            resources: resources, installURL: draft.url
        )
        scripts.append(script)
        changed()
        return script
    }

    /// Reads the script at [url] without installing it.
    static func draft(from url: URL) async throws -> UserScriptDraft {
        let source = try await fetch(url)
        return try draft(source: source, url: url)
    }

    static func draft(source: String, url: URL?) throws -> UserScriptDraft {
        guard let metadata = UserScriptMetadata.parse(source) else { throw UserScriptError.notAUserscript }
        return UserScriptDraft(source: source, metadata: metadata, url: url)
    }

    // MARK: - Updates

    /// Checks [id] for a newer version. One that asks for no more than the
    /// installed one is installed; one that asks for more is handed back.
    func update(_ id: UUID) async throws -> UserScriptUpdate {
        guard let script = script(id), !updating.contains(id) else { return .upToDate }
        updating.insert(id)
        defer { updating.remove(id) }
        let meta = script.metadata
        guard let checkURL = meta.updateSource ?? script.installURL else { return .upToDate }
        let checked = try await Self.fetch(checkURL)
        guard let latest = UserScriptMetadata.parse(checked),
              latest.name == meta.name, latest.namespace == meta.namespace,
              Self.isNewer(latest.version, than: meta.version)
        else { return .upToDate }
        var full = checked
        // A `.meta.js` address holds only the header: the code is elsewhere.
        let headerOnly = checkURL.path.lowercased().hasSuffix(".meta.js")
        if headerOnly || !checked.contains("==/UserScript==") {
            var codeURL = latest.downloadURL ?? meta.downloadURL ?? script.installURL
            if codeURL == nil, headerOnly {
                codeURL = URL(string: checkURL.absoluteString.replacingOccurrences(of: ".meta.js", with: ".user.js"))
            }
            guard let codeURL else { return .upToDate }
            full = try await Self.fetch(codeURL)
        }
        let draft = try Self.draft(source: full, url: script.installURL ?? checkURL)
        // Deleted while it was being checked, or not the same script.
        guard let current = self.script(id), current.hasSameName(as: draft.metadata) else { return .upToDate }
        let added = current.metadata.addedPermissions(in: draft.metadata)
        if !added.isEmpty { return .needsReview(draft, added: added) }
        let requires = try await fetchAll(draft.metadata.requires)
        var resources: [String: String] = [:]
        for (name, url) in draft.metadata.resources {
            if let text = try? await Self.fetch(url) { resources[name] = text }
        }
        guard self.script(id) != nil else { return .upToDate }
        add(draft, requires: requires, resources: resources)
        return .updated
    }

    /// Checks every script: how many updated, and the names of those whose
    /// new version asks for more and waits for the reader.
    func updateAll() async -> (updated: Int, needReview: [String]) {
        var updated = 0
        var needReview: [String] = []
        for script in scripts where script.metadata.updateSource != nil || script.installURL != nil {
            switch (try? await update(script.id)) ?? .upToDate {
            case .updated: updated += 1
            case .needsReview: needReview.append(script.metadata.displayName(language: AppLanguage.current))
            default: break
            }
        }
        return (updated, needReview)
    }

    /// Compares dotted versions number by number (`1.10` is newer than `1.9`).
    nonisolated static func isNewer(_ candidate: String?, than current: String?) -> Bool {
        guard let candidate else { return false }
        guard let current else { return true }
        func parts(_ version: String) -> [Int] {
            version.split(whereSeparator: { !$0.isNumber }).map { Int($0) ?? 0 }
        }
        let new = parts(candidate), old = parts(current)
        for index in 0..<max(new.count, old.count) {
            let a = index < new.count ? new[index] : 0
            let b = index < old.count ? old[index] : 0
            if a != b { return a > b }
        }
        return false
    }

    // MARK: - Backups

    /// The scripts file as JSON text, for a backup.
    func backupText() -> String? {
        guard !scripts.isEmpty else { return nil }
        return (try? JSONEncoder().encode(scripts)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// The values file as JSON text: kept in the locked part of a backup,
    /// since scripts may save keys or tokens there.
    func valuesBackupText() -> String? {
        values.isEmpty ? nil : (try? JSONEncoder().encode(values)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// The scripts in a backup's JSON text, or nil when it doesn't read.
    nonisolated static func scripts(inBackup text: String?) -> [UserScript]? {
        guard let data = text?.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([UserScript].self, from: data)
    }

    /// Takes the scripts from a backup, when they read back. Scripts from
    /// a part nobody could have sealed ([trusted] false) come back turned
    /// off, for the reader to look at before they run.
    func restore(scriptsText: String?, trusted: Bool, valuesText: String?) {
        if var restored = Self.scripts(inBackup: scriptsText) {
            if !trusted {
                for index in restored.indices { restored[index].enabled = false }
            }
            scripts = restored
            changed()
        }
        if let data = valuesText?.data(using: .utf8),
           let restored = try? JSONDecoder().decode([UUID: [String: String]].self, from: data) {
            values = restored
            revision += 1
            // At once: the app is about to close.
            saveValuesNow()
        }
    }

    // MARK: - Saving

    private func changed() {
        revision += 1
        guard let fileURL, let data = try? JSONEncoder().encode(scripts) else { return }
        Self.write(data, to: fileURL)
    }

    /// Values change often (a script may save on every scroll): written
    /// once things settle.
    private func scheduleValuesSave() {
        valuesSaveTask?.cancel()
        valuesSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.saveValuesNow()
        }
    }

    /// Writes a pending values save now.
    func flush() {
        guard valuesSaveTask != nil else { return }
        saveValuesNow()
    }

    func saveValuesNow() {
        valuesSaveTask?.cancel()
        valuesSaveTask = nil
        guard let valuesURL, let data = try? JSONEncoder().encode(values) else { return }
        Self.write(data, to: valuesURL)
    }

    private static func write(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
        else { return }
        // In Z-Browser's own backups instead of iCloud's.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try? target.setResourceValues(values)
    }

    /// A file that no longer reads, moved aside so it isn't lost.
    private static func setAside(_ url: URL) {
        let aside = url.appendingPathExtension("unreadable")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: url, to: aside)
    }

    // MARK: - Network

    private func fetchAll(_ urls: [URL]) async throws -> [String] {
        var texts: [String] = []
        for url in urls { texts.append(try await Self.fetch(url)) }
        return texts
    }

    /// Text at [url]: `https` only, through the Browser VPN while it is
    /// on, at most `UserScriptNetwork.maxDownloadBytes`, and matching the
    /// `#sha256=` (or sha384, sha512) hash in its address when it has one.
    static func fetch(_ url: URL) async throws -> String {
        guard url.scheme?.lowercased() == "https", url.host != nil else { throw UserScriptError.notSecure(url) }
        guard let configuration = BrowserVPN.shared.userScriptConfiguration() else { throw UserScriptError.offline }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        let transfer = UserScriptTransfer(maxBytes: UserScriptNetwork.maxDownloadBytes) { next in
            next.scheme?.lowercased() == "https"
        }
        let (data, response) = try await transfer.run(request, configuration: configuration)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw UserScriptError.download(url)
        }
        guard UserScriptNetwork.matchesIntegrity(data, url: url) else {
            throw UserScriptNetwork.Failure.integrity(url)
        }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw UserScriptError.download(url)
        }
        return text
    }
}
