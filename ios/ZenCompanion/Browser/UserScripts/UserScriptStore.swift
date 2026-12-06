import Foundation
import Observation

/// One installed userscript: its code, the code its `@require` lines pull
/// in, and its text `@resource`s, all kept so it runs without the network.
struct UserScript: Codable, Identifiable, Equatable {
    var id: UUID
    var source: String
    var requires: [String]
    var resources: [String: String]
    var enabled: Bool
    var installedAt: Date
    var updatedAt: Date
    /// Where it was installed from, if anywhere: updates fall back to it.
    var installURL: URL?

    /// Read from `source` once, not stored.
    private(set) var metadata: UserScriptMetadata

    init(
        id: UUID = UUID(), source: String, metadata: UserScriptMetadata, requires: [String] = [],
        resources: [String: String] = [:], enabled: Bool = true, installURL: URL? = nil, now: Date = Date()
    ) {
        self.id = id
        self.source = source
        self.metadata = metadata
        self.requires = requires
        self.resources = resources
        self.enabled = enabled
        self.installedAt = now
        self.updatedAt = now
        self.installURL = installURL
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, requires, resources, enabled, installedAt, updatedAt, installURL
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        source = try container.decode(String.self, forKey: .source)
        requires = try container.decodeIfPresent([String].self, forKey: .requires) ?? []
        resources = try container.decodeIfPresent([String: String].self, forKey: .resources) ?? [:]
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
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
        try container.encode(installedAt, forKey: .installedAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(installURL, forKey: .installURL)
    }

    /// The same script as [other] (an update of it): same name and namespace.
    func isSameScript(as other: UserScriptMetadata) -> Bool {
        metadata.name == other.name && metadata.namespace == other.namespace
    }
}

/// A script read from somewhere, not installed yet.
struct UserScriptDraft {
    let source: String
    let metadata: UserScriptMetadata
    let url: URL?
}

enum UserScriptError: LocalizedError {
    case notAUserscript
    case offline
    case download(URL)

    var errorDescription: String? {
        switch self {
        case .notAUserscript:
            return String(localized: "That isn\u{2019}t a userscript: it has no ==UserScript== header with a name.")
        case .offline:
            return String(localized: "The Browser VPN is on but not connected, so nothing was downloaded.")
        case .download(let url):
            return String(localized: "Couldn\u{2019}t download \(url.absoluteString).")
        }
    }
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
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let valuesURL: URL?
    @ObservationIgnored private var valuesSaveTask: Task<Void, Never>?

    init(fileURL: URL? = UserScriptStore.defaultFileURL, valuesURL: URL? = UserScriptStore.defaultValuesURL) {
        self.fileURL = fileURL
        self.valuesURL = valuesURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([UserScript].self, from: data) {
            scripts = saved
        }
        if let valuesURL, let data = try? Data(contentsOf: valuesURL),
           let saved = try? JSONDecoder().decode([UUID: [String: String]].self, from: data) {
            values = saved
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
    /// (each frame checks its own address).
    func scripts(forPageAt url: URL) -> [UserScript] {
        scripts.filter { script in
            guard script.enabled else { return false }
            return !script.metadata.noFrames || script.metadata.runs(on: url)
        }
    }

    func script(_ id: UUID) -> UserScript? {
        scripts.first { $0.id == id }
    }

    func values(for id: UUID) -> [String: String] {
        values[id] ?? [:]
    }

    /// Saves a value (JSON text), or removes it when [json] is nil.
    func setValue(_ json: String?, forKey key: String, script id: UUID) {
        guard script(id) != nil else { return }
        var table = values[id] ?? [:]
        guard table[key] != json else { return }
        table[key] = json
        values[id] = table.isEmpty ? nil : table
        revision += 1
        scheduleValuesSave()
    }

    // MARK: - Managing

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = scripts.firstIndex(where: { $0.id == id }), scripts[index].enabled != enabled else { return }
        scripts[index].enabled = enabled
        changed()
    }

    func delete(_ id: UUID) {
        scripts.removeAll { $0.id == id }
        if values.removeValue(forKey: id) != nil { scheduleValuesSave() }
        changed()
    }

    /// Installs [draft], fetching what it requires. An installed script with
    /// the same name and namespace is replaced, keeping its values and switch.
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
        if let index = scripts.firstIndex(where: { $0.isSameScript(as: draft.metadata) }) {
            let old = scripts[index]
            var script = UserScript(
                id: old.id, source: draft.source, metadata: draft.metadata, requires: requires,
                resources: resources, enabled: old.enabled, installURL: draft.url ?? old.installURL
            )
            script.installedAt = old.installedAt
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

    /// Checks [id] for a newer version and installs it. True when it updated.
    @discardableResult
    func update(_ id: UUID) async throws -> Bool {
        guard let script = script(id) else { return false }
        let meta = script.metadata
        guard let checkURL = meta.updateSource ?? script.installURL else { return false }
        let checked = try await Self.fetch(checkURL)
        guard let latest = UserScriptMetadata.parse(checked),
              Self.isNewer(latest.version, than: meta.version)
        else { return false }
        var full = checked
        // A `.meta.js` address holds only the header: the code is elsewhere.
        if !checked.contains("==/UserScript==") || checkURL.absoluteString.hasSuffix(".meta.js") {
            let codeURL = latest.downloadURL ?? meta.downloadURL ?? script.installURL
                ?? URL(string: checkURL.absoluteString.replacingOccurrences(of: ".meta.js", with: ".user.js"))
            guard let codeURL else { return false }
            full = try await Self.fetch(codeURL)
        }
        let draft = try Self.draft(source: full, url: script.installURL ?? checkURL)
        guard draft.metadata.name == meta.name else { return false }
        try await install(draft)
        return true
    }

    /// Checks every script; the number updated.
    func updateAll() async -> Int {
        var updated = 0
        for script in scripts where script.metadata.updateSource != nil || script.installURL != nil {
            if (try? await update(script.id)) == true { updated += 1 }
        }
        return updated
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
        (try? JSONEncoder().encode(scripts)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// The values file as JSON text: kept in the locked part of a backup,
    /// since scripts may save keys or tokens there.
    func valuesBackupText() -> String? {
        values.isEmpty ? nil : (try? JSONEncoder().encode(values)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Takes the scripts from a backup, when they read back.
    func restore(scriptsText: String?, valuesText: String?) {
        if let data = scriptsText?.data(using: .utf8),
           let restored = try? JSONDecoder().decode([UserScript].self, from: data) {
            scripts = restored
            changed()
        }
        if let data = valuesText?.data(using: .utf8),
           let restored = try? JSONDecoder().decode([UUID: [String: String]].self, from: data) {
            values = restored
            revision += 1
            scheduleValuesSave()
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

    func saveValuesNow() {
        guard let valuesURL, let data = try? JSONEncoder().encode(values) else { return }
        Self.write(data, to: valuesURL)
    }

    private static func write(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        // In Z-Browser's own backups instead of iCloud's.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try? target.setResourceValues(values)
    }

    // MARK: - Network

    private func fetchAll(_ urls: [URL]) async throws -> [String] {
        var texts: [String] = []
        for url in urls { texts.append(try await Self.fetch(url)) }
        return texts
    }

    /// Text at [url], through the Browser VPN while it is on.
    static func fetch(_ url: URL) async throws -> String {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw UserScriptError.download(url)
        }
        guard let session = BrowserVPN.shared.iconSession() else { throw UserScriptError.offline }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        else { throw UserScriptError.download(url) }
        return text
    }
}
