import Foundation
import Observation
import UIKit
import WebKit

/// Z-Browser's download manager, in the spirit of desktop managers such as
/// JDownloader: a queue that runs a few downloads at once, each file fetched
/// over several connections, pause and resume, retries when the network
/// drops, and a list that survives quitting the app. Video streams found on
/// pages (see `PageMedia`) download and record through it too.
///
/// HTTPS only: iOS doesn't let the app itself fetch plain HTTP, so those
/// files (and ones a page builds itself, or sends with a form) keep going
/// through WebKit's own download, `BrowserDownloads`.
@MainActor
@Observable
final class DownloadManager: NSObject, UIDocumentPickerDelegate {
    static let shared = DownloadManager()

    // MARK: Settings

    static let simultaneousKey = "downloads.simultaneous"
    static let connectionsKey = "downloads.connections"
    static let retryKey = "downloads.autoRetry"
    static let mediaDetectionKey = "downloads.findMedia"

    /// How many downloads run at once; the rest wait their turn.
    var simultaneous: Int = UserDefaults.standard.object(forKey: DownloadManager.simultaneousKey) as? Int ?? 3 {
        didSet {
            UserDefaults.standard.set(simultaneous, forKey: Self.simultaneousKey)
            schedule()
        }
    }

    /// Connections per file (and pieces at once for a stream).
    var connections: Int = UserDefaults.standard.object(forKey: DownloadManager.connectionsKey) as? Int ?? 4 {
        didSet { UserDefaults.standard.set(connections, forKey: Self.connectionsKey) }
    }

    var retriesAutomatically: Bool = UserDefaults.standard.object(forKey: DownloadManager.retryKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(retriesAutomatically, forKey: Self.retryKey) }
    }

    /// Whether pages are watched for videos and streams.
    var findsMedia: Bool = UserDefaults.standard.object(forKey: DownloadManager.mediaDetectionKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(findsMedia, forKey: Self.mediaDetectionKey) }
    }

    // MARK: State

    private(set) var items: [DownloadItem] = [] {
        didSet {
            let new = Summary(items)
            if new != summary { summary = new }
        }
    }
    /// Counts for the menu badge and the panel's buttons. Changes only when
    /// a download's state does, not with every byte, so what shows it
    /// doesn't redraw twice a second.
    private(set) var summary = Summary()

    struct Summary: Equatable {
        var activeCount = 0
        var canPause = false
        var canResume = false
        var hasSaved = false
        var isEmpty = true
        var endedCount = 0

        init() {}

        init(_ items: [DownloadItem]) {
            for item in items {
                switch item.state {
                case .running, .finishing: activeCount += 1; canPause = canPause || item.state == .running
                case .queued: activeCount += 1; canPause = true
                case .paused: canResume = true
                case .saved: hasSaved = true
                default: break
                }
                if !item.isActive { endedCount += 1 }
            }
            isEmpty = items.isEmpty
        }
    }
    /// Bytes a second for each running download.
    private(set) var speeds: [UUID: Double] = [:]
    /// Results shown on the capsule for a few seconds.
    private(set) var recentlyEnded: Set<UUID> = []

    @ObservationIgnored private var transfers: [UUID: FileTransfer] = [:]
    @ObservationIgnored private var streams: [UUID: (transfer: StreamTransfer, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var streamReports: [UUID: StreamTransfer.Report] = [:]
    @ObservationIgnored private var meters: [UUID: DownloadSpeed] = [:]
    /// Request headers, cookies included: memory only, never on disk.
    @ObservationIgnored private var headers: [UUID: RequestHeaders] = [:]
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var lastSave = Date.distantPast
    @ObservationIgnored private var pickers: [ObjectIdentifier: (picker: UIDocumentPickerViewController, id: UUID, folder: URL)] = [:]
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var retryTasks: [UUID: Task<Void, Never>] = [:]
    /// Set while the app's time in the background runs out: pausing frees
    /// room, but nothing new may start just before iOS suspends the app.
    @ObservationIgnored private var suspending = false
    /// The browser's user agent, as pages report it, so the server sees the
    /// same browser that showed the link.
    @ObservationIgnored var userAgent: String?

    var activeCount: Int { summary.activeCount }

    /// What the capsule shows: running downloads, then results fading out.
    var capsuleItems: [DownloadItem] {
        items.filter { $0.state == .running || $0.state == .finishing || recentlyEnded.contains($0.id) }
    }

    private override init() {
        super.init()
        load()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(enteredBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(willTerminate), name: UIApplication.willTerminateNotification, object: nil)
        center.addObserver(self, selector: #selector(vpnRouteChanged), name: BrowserVPN.routeDidChange, object: nil)
        // After the first screen: what was running carries on, but not while
        // the app is still putting its first page up.
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.schedule()
        }
    }

    // MARK: - Adding

    /// Whether WebKit's download can be handed over: an HTTPS GET.
    nonisolated static func canTakeOver(_ request: URLRequest?) -> Bool {
        guard let request, let url = request.url, url.scheme?.lowercased() == "https" else { return false }
        let method = request.httpMethod?.uppercased() ?? "GET"
        return method == "GET" && request.httpBody == nil
    }

    /// A file to fetch. `model` is the page it came from, for its cookies.
    @discardableResult
    func addFile(
        url: URL,
        fileName: String?,
        page: URL?,
        from model: MiniBrowserModel?,
        expectedBytes: Int64 = -1
    ) -> UUID {
        let name = BrowserDownloadPolicy.safeFileName(fileName ?? Self.fileName(from: url))
        var item = DownloadItem(
            id: UUID(),
            kind: .file,
            state: .queued,
            url: url,
            pageURL: page,
            fileName: uniqueName(name),
            createdAt: Date()
        )
        item.totalBytes = expectedBytes
        item.isPrivate = model?.isPrivate ?? false
        return enqueue(item, model: model)
    }

    /// A video stream (HLS). A live one records until stopped.
    @discardableResult
    func addStream(
        url: URL,
        audioURL: URL?,
        title: String,
        quality: String?,
        isLive: Bool,
        page: URL?,
        from model: MiniBrowserModel?
    ) -> UUID {
        let base = BrowserDownloadPolicy.safeFileName(title.isEmpty ? Self.fileName(from: url) : title)
        let stem = (base as NSString).deletingPathExtension
        var item = DownloadItem(
            id: UUID(),
            kind: isLive ? .live : .stream,
            state: .queued,
            url: url,
            audioURL: audioURL,
            pageURL: page,
            fileName: uniqueName(stem + ".mp4"),
            quality: quality,
            createdAt: Date()
        )
        item.isPrivate = model?.isPrivate ?? false
        return enqueue(item, model: model)
    }

    private func enqueue(_ item: DownloadItem, model: MiniBrowserModel?) -> UUID {
        items.insert(item, at: 0)
        save(force: true)
        let id = item.id
        // Taken now: a window opened only for its file closes right after.
        let webView = model?.webView
        let cookies = webView?.configuration.websiteDataStore.httpCookieStore
        Task { @MainActor in
            if let agent = await Self.browserAgent(of: webView) { self.userAgent = agent }
            var headers = await Self.requestHeaders(page: item.pageURL, cookies: cookies, userAgent: self.userAgent)
            headers.isNavigation = item.kind == .file
            self.headers[id] = headers
            self.schedule()
        }
        return id
    }

    /// The headers a browser would send: who's asking, from which page, and
    /// the page's cookies, each request taking only those for its own
    /// address (see `RequestHeaders`).
    static func requestHeaders(page: URL?, cookies store: WKHTTPCookieStore?, userAgent: String?) async -> RequestHeaders {
        var result = RequestHeaders(userAgent: userAgent, page: page)
        if let store {
            let now = Date()
            result.cookies = await store.allCookies().filter { ($0.expiresDate ?? .distantFuture) > now }
        }
        return result
    }

    /// The browser's own user agent, read in a world of the app's own where
    /// the page's scripts can't change it.
    static func browserAgent(of webView: WKWebView?) async -> String? {
        guard let webView,
              let value = try? await webView.evaluateJavaScript("navigator.userAgent", in: nil, contentWorld: .defaultClient),
              let agent = value as? String, PageMedia.isPlausibleUserAgent(agent) else { return nil }
        return agent
    }

    nonisolated static func cookie(_ cookie: HTTPCookie, appliesTo url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if let expires = cookie.expiresDate, expires < Date() { return false }
        if cookie.isSecure, url.scheme != "https" { return false }
        var domain = cookie.domain.lowercased()
        let hostOnly = !domain.hasPrefix(".")
        if domain.hasPrefix(".") { domain.removeFirst() }
        let domainMatches = hostOnly ? host == domain : (host == domain || host.hasSuffix("." + domain))
        guard domainMatches else { return false }
        let path = url.path.isEmpty ? "/" : url.path
        return cookie.path == "/" || path == cookie.path || path.hasPrefix(cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/")
    }

    nonisolated static func fileName(from url: URL) -> String {
        let last = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        return last.isEmpty || last == "/" ? (url.host ?? "download") : last
    }

    /// A name no other download in the list is using.
    private func uniqueName(_ name: String) -> String {
        BrowserDownloadPolicy.uniqueFileName(name) { candidate in
            items.contains { $0.isActive && $0.fileName == candidate }
        }
    }

    // MARK: - Actions

    func pause(_ id: UUID) {
        guard let index = index(id), items[index].state == .running || items[index].state == .queued else { return }
        stopWork(id)
        items[index].state = .paused
        items[index].resumesByItself = false
        speeds[id] = nil
        save(force: true)
        schedule()
    }

    func resume(_ id: UUID) {
        guard let index = index(id), items[index].state == .paused || items[index].state == .failed else { return }
        items[index].state = .queued
        items[index].failure = nil
        items[index].retriesUsed = 0
        save(force: true)
        schedule()
    }

    func pauseAll() {
        for item in items where item.state == .running || item.state == .queued { pause(item.id) }
    }

    func resumeAll() {
        for item in items where item.state == .paused { resume(item.id) }
    }

    /// A live recording ends and is saved.
    func stopRecording(_ id: UUID) {
        streams[id]?.transfer.stopRecording()
    }

    /// Saves what a live recording has so far, and records on in a new
    /// download from the piece after the last one saved: nothing missed,
    /// nothing twice.
    func saveAndKeepRecording(_ id: UUID) {
        guard let index = index(id), items[index].kind == .live, items[index].state == .running,
              let stream = streams[id] else { return }
        let old = items[index]
        stream.transfer.stopRecording { [weak self] lastVideo, lastAudio in
            Task { @MainActor in self?.continueRecording(old, afterVideo: lastVideo, audio: lastAudio) }
        }
    }

    private func continueRecording(_ old: DownloadItem, afterVideo video: Int, audio: Int) {
        let stem = (old.fileName as NSString).deletingPathExtension
        var next = DownloadItem(
            id: UUID(),
            kind: .live,
            state: .queued,
            url: old.url,
            audioURL: old.audioURL,
            pageURL: old.pageURL,
            fileName: uniqueName(stem + ".mp4"),
            quality: old.quality,
            createdAt: Date()
        )
        next.isPrivate = old.isPrivate
        guard (try? StreamTransfer.continueRecording(in: workFolder(next.id), afterVideo: video, audio: audio)) != nil else { return }
        headers[next.id] = headers[old.id]
        items.insert(next, at: 0)
        save(force: true)
        schedule()
    }

    /// Puts together the pieces of a stream that are in, and saves that.
    func saveDownloadedPart(_ id: UUID) {
        guard let index = index(id), items[index].kind != .file else { return }
        if items[index].kind == .live, streams[id] != nil {
            stopRecording(id)
            return
        }
        stopWork(id)
        start(index, finishNow: true)
    }

    /// Stops it and throws away what was fetched; a finished one only leaves
    /// the list (the file stays where it was saved).
    func remove(_ id: UUID) {
        guard let index = index(id) else { return }
        stopWork(id)
        if items[index].isActive || items[index].state == .failed {
            try? FileManager.default.removeItem(at: workFolder(id))
        }
        items.remove(at: index)
        speeds[id] = nil
        headers[id] = nil
        recentlyEnded.remove(id)
        save(force: true)
        schedule()
    }

    func clearFinished() {
        for item in items where item.state == .saved { remove(item.id) }
    }

    private func stopWork(_ id: UUID) {
        retryTasks.removeValue(forKey: id)?.cancel()
        if let transfer = transfers.removeValue(forKey: id) {
            persistProgress(id, transfer.snapshot.progress)
            transfer.stop()
        }
        if let stream = streams.removeValue(forKey: id) {
            stream.task.cancel()
        }
    }

    private func index(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    /// The browser VPN came on, went off or moved to another server. A
    /// download's connections keep the route they started with, so each
    /// running one starts again on the new route, picking up where it was;
    /// while the tunnel comes up they wait, so none carries on outside it.
    @objc private func vpnRouteChanged() {
        for item in items where item.state == .running {
            stopWork(item.id)
            speeds[item.id] = nil
            if let index = index(item.id) { items[index].state = .queued }
        }
        schedule()
    }

    // MARK: - Running

    /// Starts waiting downloads while there's room.
    func schedule() {
        guard !suspending else {
            updateTicker()
            return
        }
        let running = items.filter { $0.state == .running || $0.state == .finishing }.count
        var room = max(1, simultaneous) - running
        for index in items.indices.reversed() where room > 0 && items[index].state == .queued {
            // Headers are still being gathered for a brand-new one.
            if headers[items[index].id] == nil, Date().timeIntervalSince(items[index].createdAt) < 2 { continue }
            if start(index) { room -= 1 }
        }
        updateTicker()
    }

    /// Nil while the browser VPN is on but not connected: nothing may leave
    /// outside it, so downloads wait.
    /// Direct when the download's own address belongs to a site that skips
    /// the VPN (`BrowserVPN.goesDirect`), not merely the page it came from.
    private func configuration(for item: DownloadItem) -> URLSessionConfiguration? {
        guard let configuration = BrowserVPN.shared.userScriptConfiguration(for: [item.url]) else { return nil }
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        return configuration
    }

    @discardableResult
    private func start(_ index: Int, finishNow: Bool = false) -> Bool {
        let item = items[index]
        guard let configuration = configuration(for: item) else { return false }
        let id = item.id
        let folder = workFolder(id)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let requestHeaders = headers[id] ?? RequestHeaders(userAgent: userAgent, page: item.pageURL, isNavigation: item.kind == .file)
        items[index].state = finishNow ? .finishing : .running
        items[index].failure = nil
        meters[id] = DownloadSpeed()

        switch item.kind {
        case .file:
            let transfer = FileTransfer(
                url: item.url,
                headers: requestHeaders,
                file: folder.appendingPathComponent("data.part"),
                progress: loadProgress(id),
                connections: min(connections, item.connectionLimit ?? connections),
                configuration: configuration
            ) { [weak self] outcome in
                Task { @MainActor in self?.fileEnded(id, outcome) }
            }
            transfers[id] = transfer
            transfer.start()
        case .stream, .live:
            let transfer = StreamTransfer(
                url: item.url,
                audioURL: item.audioURL,
                headers: requestHeaders,
                folder: folder,
                connections: min(connections, item.connectionLimit ?? connections),
                configuration: configuration
            ) { [weak self] report in
                Task { @MainActor in self?.streamReports[id] = report }
            }
            let task = Task { @MainActor [weak self] in
                do {
                    let result = try await transfer.run(finishNow: finishNow)
                    self?.streamEnded(id, .success(result))
                } catch {
                    self?.streamEnded(id, .failure(error))
                }
            }
            streams[id] = (transfer, task)
        }
        save(force: true)
        beginContinuedTask()
        return true
    }

    // MARK: - Leaving the app (iOS 26)

    /// iOS 26: asks iOS to keep the downloads going after the app is left
    /// (see `DownloadBackgroundTask`). Earlier versions get the usual short
    /// while.
    private func beginContinuedTask() {
        guard #available(iOS 26.0, *) else { return }
        let task = DownloadBackgroundTask.shared
        if task.onExpired == nil {
            task.onExpired = { [weak self] in
                // Stopped from the Lock Screen or by iOS: in the background
                // they pause, to pick up again when the app comes back.
                guard let self, UIApplication.shared.applicationState != .active else { return }
                self.suspendForBackground()
            }
            task.hasWork = { [weak self] in
                self?.items.contains { $0.state == .running || $0.state == .finishing } ?? false
            }
        }
        task.begin(subtitle: continuedSubtitle)
    }

    private func updateContinuedTask() {
        guard #available(iOS 26.0, *), DownloadBackgroundTask.shared.isRunning else { return }
        let running = items.filter { ($0.state == .running || $0.state == .finishing) && $0.totalBytes > 0 }
        let total = running.reduce(Int64(0)) { $0 + $1.totalBytes }
        let done = running.reduce(Int64(0)) { $0 + min($1.bytesReceived, $1.totalBytes) }
        DownloadBackgroundTask.shared.update(
            fraction: total > 0 ? Double(done) / Double(total) : 0,
            subtitle: continuedSubtitle
        )
    }

    /// What's arriving: the first file's name, and how many more.
    private var continuedSubtitle: String {
        let running = items.filter { $0.state == .running || $0.state == .finishing }
        guard let first = running.first else { return "" }
        return running.count > 1 ? "\(first.fileName) +\(running.count - 1)" : first.fileName
    }

    private func fileEnded(_ id: UUID, _ outcome: FileTransfer.Outcome) {
        guard let transfer = transfers.removeValue(forKey: id), let index = index(id) else { return }
        let snapshot = transfer.snapshot
        persistProgress(id, snapshot.progress)
        items[index].bytesReceived = snapshot.received
        if snapshot.progress.totalBytes > 0 { items[index].totalBytes = snapshot.progress.totalBytes }
        speeds[id] = nil
        switch outcome {
        case .stopped:
            break
        case .finished:
            items[index].state = .finishing
            let part = workFolder(id).appendingPathComponent("data.part")
            let file = workFolder(id).appendingPathComponent(items[index].fileName)
            try? FileManager.default.removeItem(at: file)
            do {
                try FileManager.default.moveItem(at: part, to: file)
                deliver(id, file: file, note: nil)
            } catch {
                failed(id, error)
            }
        case .failed(let error):
            failed(id, error)
        }
        schedule()
    }

    private func streamEnded(_ id: UUID, _ outcome: Result<StreamTransfer.Result, Error>) {
        guard streams.removeValue(forKey: id) != nil, let index = index(id) else { return }
        speeds[id] = nil
        switch outcome {
        case .success(let result):
            items[index].state = .finishing
            let file = workFolder(id).appendingPathComponent(
                ((items[index].fileName as NSString).deletingPathExtension as NSString)
                    .appendingPathExtension(result.file.pathExtension) ?? items[index].fileName
            )
            try? FileManager.default.removeItem(at: file)
            do {
                try FileManager.default.moveItem(at: result.file, to: file)
                items[index].fileName = file.lastPathComponent
                deliver(id, file: file, note: result.note)
            } catch {
                failed(id, error)
            }
        case .failure(let error):
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                // Paused: the pieces stay for the next run.
            } else {
                failed(id, error)
            }
        }
        schedule()
    }

    /// A server that refused (503 busy, 429 too many) or dropped a
    /// connection: often a limit of one connection per download.
    nonisolated static func refusesExtraConnections(_ error: Error) -> Bool {
        if let http = error as? HTTPError { return http.status == 503 || http.status == 429 }
        if let url = error as? URLError { return url.code == .networkConnectionLost }
        return false
    }

    /// A failure that's only the network gets a few more tries by itself.
    private func failed(_ id: UUID, _ error: Error) {
        guard let index = index(id) else { return }
        let temporary: Bool
        if let http = error as? HTTPError {
            temporary = http.isTemporary
        } else if error is URLError {
            temporary = true
        } else {
            temporary = false
        }
        if temporary, retriesAutomatically, items[index].retriesUsed < 5 {
            items[index].retriesUsed += 1
            // Some servers take one connection per download: when they turn
            // the others away, the next tries use just one.
            if Self.refusesExtraConnections(error), connections > 1 {
                items[index].connectionLimit = 1
            }
            items[index].state = .paused
            items[index].resumesByItself = true
            items[index].failure = String(localized: "Connection lost. Trying again\u{2026}")
            let delay = Double(1 << min(items[index].retriesUsed, 5))
            retryTasks[id] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, let index = self.index(id), self.items[index].state == .paused,
                      self.items[index].resumesByItself else { return }
                self.items[index].state = .queued
                self.retryTasks[id] = nil
                self.schedule()
            }
        } else {
            items[index].state = .failed
            items[index].failure = (error as? LocalizedError)?.errorDescription
                ?? BrowserDownloadPolicy.failureReason(error)
            showBriefly(id)
        }
        save(force: true)
    }

    // MARK: - Saving

    /// To the folder chosen in Settings, or the save screen for "Ask".
    private func deliver(_ id: UUID, file: URL, note: String?) {
        if BrowserDownloadFolder.shared.choice == .ask, let presenter = BrowserDownloads.topViewController() {
            let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: false)
            picker.delegate = self
            picker.shouldShowFileExtensions = true
            picker.directoryURL = BrowserDownloadFolder.shared.lastSaveFolder
            pickers[ObjectIdentifier(picker)] = (picker, id, file.deletingLastPathComponent())
            if let index = index(id) { items[index].note = note }
            presenter.present(picker, animated: true)
            return
        }
        Task { @MainActor in
            let saved = await BrowserDownloadFolder.shared.store(file)
            guard let index = self.index(id) else { return }
            if let saved {
                self.items[index].savedURL = saved.url
                self.items[index].scopeBookmark = saved.scope.flatMap { try? $0.bookmarkData() }
                self.items[index].folderName = saved.folderName
                self.items[index].note = saved.note ?? note
                self.finish(id)
            } else {
                self.failed(id, CocoaError(.fileWriteUnknown))
            }
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let choice = pickers.removeValue(forKey: ObjectIdentifier(controller)), let index = index(choice.id) else { return }
        if let file = urls.first {
            BrowserDownloadFolder.shared.lastSaveFolder = file.deletingLastPathComponent()
            items[index].savedURL = file
            items[index].fileName = file.lastPathComponent
            items[index].scopeBookmark = try? file.bookmarkData()
            items[index].folderName = file.deletingLastPathComponent().lastPathComponent
        }
        finish(choice.id)
    }

    /// Cancel in the save screen: the file is thrown away, as before.
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        guard let choice = pickers.removeValue(forKey: ObjectIdentifier(controller)) else { return }
        remove(choice.id)
    }

    private func finish(_ id: UUID) {
        guard let index = index(id) else { return }
        items[index].state = .saved
        items[index].finishedAt = Date()
        items[index].failure = nil
        items[index].resumesByItself = false
        try? FileManager.default.removeItem(at: workFolder(id))
        headers[id] = nil
        showBriefly(id)
        save(force: true)
        schedule()
    }

    private func showBriefly(_ id: UUID) {
        recentlyEnded.insert(id)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            self?.recentlyEnded.remove(id)
        }
    }

    /// The saved file, opened for reading if it's outside the app. The caller
    /// stops accessing `scope` when done.
    func savedFile(_ item: DownloadItem) -> (file: URL, scope: URL?)? {
        guard let file = item.savedURL else { return nil }
        guard let bookmark = item.scopeBookmark else { return (file, nil) }
        var stale = false
        guard let scope = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return (file, nil)
        }
        let opened = scope.startAccessingSecurityScopedResource()
        // A bookmark to the file itself leads straight to it.
        let target = scope.hasDirectoryPath ? file : scope
        return (target, opened ? scope : nil)
    }

    // MARK: - Ticking

    /// Twice a second while something runs: bytes and speeds for the list,
    /// and the list on disk every few seconds.
    private func updateTicker() {
        let running = !transfers.isEmpty || !streams.isEmpty
        if running, ticker == nil {
            ticker = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    self?.tick()
                }
            }
        } else if !running {
            ticker?.cancel()
            ticker = nil
            if #available(iOS 26.0, *) { DownloadBackgroundTask.shared.end() }
        }
    }

    private func tick() {
        let now = Date().timeIntervalSinceReferenceDate
        var changedSpeeds = speeds
        for (id, transfer) in transfers {
            guard let index = index(id) else { continue }
            let snapshot = transfer.snapshot
            if items[index].bytesReceived != snapshot.received { items[index].bytesReceived = snapshot.received }
            if snapshot.progress.totalBytes > 0, items[index].totalBytes != snapshot.progress.totalBytes {
                items[index].totalBytes = snapshot.progress.totalBytes
            }
            meters[id, default: DownloadSpeed()].add(bytes: snapshot.received, at: now)
            changedSpeeds[id] = meters[id]?.bytesPerSecond
        }
        for (id, report) in streamReports {
            guard streams[id] != nil, let index = index(id) else { continue }
            var item = items[index]
            item.bytesReceived = report.bytes
            item.segmentsDone = report.segmentsDone
            item.segmentsTotal = report.segmentsTotal
            if report.segmentsTotal > 0, report.segmentsDone > 0 {
                item.totalBytes = report.bytes * Int64(report.segmentsTotal) / Int64(report.segmentsDone)
            }
            if item.kind == .live { item.note = DownloadFormat.duration(report.seconds) }
            if item != items[index] { items[index] = item }
            meters[id, default: DownloadSpeed()].add(bytes: report.bytes, at: now)
            changedSpeeds[id] = meters[id]?.bytesPerSecond
        }
        if changedSpeeds != speeds { speeds = changedSpeeds }
        if Date().timeIntervalSince(lastSave) > 5 {
            for (id, transfer) in transfers { persistProgress(id, transfer.snapshot.progress) }
            save(force: true)
        }
        updateContinuedTask()
        updateTicker()
    }

    // MARK: - App life

    /// iOS gives a little time after leaving the app; downloads use it, then
    /// pause and carry on when the app comes back.
    @objc private func enteredBackground() {
        guard !transfers.isEmpty || !streams.isEmpty, backgroundTask == .invalid else { return }
        // iOS 26: iOS keeps them going for as long as they need.
        if #available(iOS 26.0, *), DownloadBackgroundTask.shared.isRunning { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Downloads") { [weak self] in
            MainActor.assumeIsolated {
                self?.suspendForBackground()
            }
        }
    }

    private func suspendForBackground() {
        suspending = true
        for item in items where item.state == .running {
            pause(item.id)
            if let index = index(item.id) { items[index].resumesByItself = true }
        }
        save(force: true)
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    @objc private func becameActive() {
        suspending = false
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
        var changed = false
        for index in items.indices where items[index].state == .paused && items[index].resumesByItself && retryTasks[items[index].id] == nil {
            items[index].state = .queued
            changed = true
        }
        if changed { schedule() }
    }

    @objc private func willTerminate() {
        for (id, transfer) in transfers { persistProgress(id, transfer.snapshot.progress) }
        save(force: true)
    }

    // MARK: - Disk

    private static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Downloads", isDirectory: true)
    }

    private func workFolder(_ id: UUID) -> URL {
        Self.root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private static var listFile: URL { root.appendingPathComponent("list.json") }

    private func persistProgress(_ id: UUID, _ progress: FileTransfer.Progress) {
        guard let data = try? JSONEncoder().encode(progress) else { return }
        try? data.write(to: workFolder(id).appendingPathComponent("progress.json"), options: .atomic)
    }

    private func loadProgress(_ id: UUID) -> FileTransfer.Progress {
        let file = workFolder(id).appendingPathComponent("progress.json")
        guard let data = try? Data(contentsOf: file),
              let progress = try? JSONDecoder().decode(FileTransfer.Progress.self, from: data) else {
            return FileTransfer.Progress()
        }
        return progress
    }

    /// One queue, so the list is written in the order it changed: an older
    /// list can't land after a newer one.
    private static let saveQueue = DispatchQueue(label: "downloads.list", qos: .utility)

    private func save(force: Bool) {
        lastSave = Date()
        let kept = items.filter { !$0.isPrivate }
        let root = Self.root
        let file = Self.listFile
        Self.saveQueue.async {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(kept) { try? data.write(to: file, options: .atomic) }
        }
    }

    /// The list from last time. What was running carries on.
    private func load() {
        guard let data = try? Data(contentsOf: Self.listFile),
              var list = try? JSONDecoder().decode([DownloadItem].self, from: data) else { return }
        for index in list.indices {
            switch list[index].state {
            case .running, .finishing:
                list[index].state = .queued
            case .paused where list[index].resumesByItself:
                list[index].state = .queued
            default:
                break
            }
        }
        items = list
        // Folders of downloads no longer in the list.
        let known = Set(list.map(\.id.uuidString))
        let root = Self.root
        Task.detached(priority: .background) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            for name in names where name != "list.json" && !known.contains(name) {
                try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
            }
        }
    }
}
