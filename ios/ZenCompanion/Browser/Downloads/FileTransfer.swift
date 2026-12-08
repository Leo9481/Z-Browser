import Foundation

/// Fetches one file over HTTPS into a file on disk, in up to several pieces at
/// once when the server allows ranges, as desktop download managers do. The
/// pieces' progress is kept, so a pause, a dropped connection or a quit picks
/// up where it stopped instead of starting over.
///
/// Called from URLSession's queue; every shared value sits behind the lock.
final class FileTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// One range of the file: `start` up to `end` (inclusive, nil: to the end),
    /// `done` bytes of it written.
    struct Piece: Codable, Equatable {
        var start: Int64
        var end: Int64?
        var done: Int64

        var isComplete: Bool {
            guard let end else { return false }
            return start + done > end
        }

        var remaining: Int64? { end.map { $0 - (start + done) + 1 } }
    }

    /// What's kept on disk next to the partial file.
    struct Progress: Codable, Equatable {
        var pieces: [Piece] = []
        var totalBytes: Int64 = -1
        /// The server answers ranges, so pieces can be fetched apart.
        var acceptsRanges = false
        var validator: String?
    }

    enum Outcome {
        case finished
        /// Stopped on purpose (pause or cancel).
        case stopped
        case failed(Error)
    }

    /// Smaller files aren't worth splitting.
    static let minimumSplit: Int64 = 4 * 1024 * 1024

    private let url: URL
    private let headers: RequestHeaders
    private let file: URL
    private let connections: Int
    private let configuration: URLSessionConfiguration
    private let onDone: (Outcome) -> Void

    private let lock = NSLock()
    private var progress: Progress
    private var session: URLSession?
    private var handle: FileHandle?
    /// Which piece each running request writes.
    private var pieceForTask: [Int: Int] = [:]
    private var stopping = false
    private var ended = false

    init(
        url: URL,
        headers: RequestHeaders,
        file: URL,
        progress: Progress,
        connections: Int,
        configuration: URLSessionConfiguration,
        onDone: @escaping (Outcome) -> Void
    ) {
        self.url = url
        self.headers = headers
        self.file = file
        self.progress = progress
        self.connections = max(1, min(8, connections))
        self.configuration = configuration
        self.onDone = onDone
    }

    /// Bytes written so far, and the progress to keep.
    var snapshot: (received: Int64, progress: Progress) {
        lock.lock()
        defer { lock.unlock() }
        return (progress.pieces.reduce(0) { $0 + $1.done }, progress)
    }

    func start() {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        configuration.httpMaximumConnectionsPerHost = max(configuration.httpMaximumConnectionsPerHost, connections)
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        lock.lock()
        self.session = session
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: file)
        let fresh = progress.pieces.isEmpty
        if fresh {
            // The first request asks for everything from the start; its answer
            // tells whether ranges work and how big the file is.
            progress.pieces = [Piece(start: 0, end: nil, done: 0)]
        } else if !progress.acceptsRanges {
            // No ranges: nothing to resume from, start over.
            progress.pieces = [Piece(start: 0, end: nil, done: 0)]
            // The throwing kind: the old one stops the app on a disk error.
            do {
                try handle?.truncate(atOffset: 0)
            } catch {
                try? handle?.close()
                handle = nil
            }
        }
        let pending = progress.pieces.indices.filter { !progress.pieces[$0].isComplete }
        lock.unlock()
        guard handle != nil else {
            end(.failed(CocoaError(.fileWriteUnknown)))
            return
        }
        if pending.isEmpty {
            end(.finished)
            return
        }
        // No more at once than the connections allowed: a server that
        // takes only one would turn the others away (503) on every resume.
        for index in pending.prefix(connections) { request(piece: index) }
    }

    /// Pause or cancel: the requests stop, the progress stays.
    func stop() {
        lock.lock()
        stopping = true
        let session = self.session
        lock.unlock()
        session?.invalidateAndCancel()
        end(.stopped)
    }

    // MARK: - Requests

    private func request(piece index: Int) {
        lock.lock()
        guard let session, !stopping else { lock.unlock(); return }
        let piece = progress.pieces[index]
        var request = headers.request(url)
        let from = piece.start + piece.done
        if let end = piece.end {
            request.setValue("bytes=\(from)-\(end)", forHTTPHeaderField: "Range")
        } else {
            request.setValue("bytes=\(from)-", forHTTPHeaderField: "Range")
        }
        if from > 0, let validator = progress.validator {
            request.setValue(validator, forHTTPHeaderField: "If-Range")
        }
        let task = session.dataTask(with: request)
        pieceForTask[task.taskIdentifier] = index
        lock.unlock()
        task.resume()
    }

    /// A redirect gets its new address's headers (cookies included), and
    /// isn't followed out of HTTPS.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(headers.redirected(request))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        lock.lock()
        guard let index = pieceForTask[dataTask.taskIdentifier] else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        let piece = progress.pieces[index]
        var split = false
        switch http.statusCode {
        case 206:
            progress.acceptsRanges = true
            if let total = Self.total(fromContentRange: http.value(forHTTPHeaderField: "Content-Range")) {
                progress.totalBytes = total
            }
            if progress.validator == nil {
                progress.validator = http.value(forHTTPHeaderField: "ETag")
                    ?? http.value(forHTTPHeaderField: "Last-Modified")
            }
            // The very first answer: now the file can be cut into pieces.
            split = progress.pieces.count == 1 && piece.end == nil && piece.start == 0
        case 200:
            // The whole file from the start: earlier pieces don't count.
            progress.acceptsRanges = false
            let length = http.expectedContentLength
            progress.totalBytes = length > 0 ? length : -1
            if progress.pieces.count > 1 || piece.start + piece.done > 0 {
                for other in pieceForTask.keys where other != dataTask.taskIdentifier {
                    session.getAllTasks { $0.first { $0.taskIdentifier == other }?.cancel() }
                }
                pieceForTask = [dataTask.taskIdentifier: 0]
                progress.pieces = [Piece(start: 0, end: nil, done: 0)]
                do {
                    try handle?.truncate(atOffset: 0)
                } catch {
                    lock.unlock()
                    completionHandler(.cancel)
                    fail(error)
                    return
                }
            }
        case 416 where progress.totalBytes > 0 && piece.start + piece.done >= progress.totalBytes:
            // Asked past the end: that piece is complete already.
            progress.pieces[index].end = progress.totalBytes - 1
            lock.unlock()
            completionHandler(.cancel)
            return
        default:
            lock.unlock()
            completionHandler(.cancel)
            fail(HTTPError(status: http.statusCode))
            return
        }
        if split { splitFirstPiece() }
        lock.unlock()
        completionHandler(.allow)
        if split { requestNewPieces() }
    }

    /// Cuts the file into equal pieces; the first request keeps the first one.
    /// Lock held.
    private func splitFirstPiece() {
        let total = progress.totalBytes
        guard connections > 1, total >= Self.minimumSplit else {
            if total > 0 { progress.pieces[0].end = total - 1 }
            return
        }
        let count = Int64(connections)
        let size = (total + count - 1) / count
        var pieces: [Piece] = []
        var start: Int64 = 0
        while start < total {
            pieces.append(Piece(start: start, end: min(total, start + size) - 1, done: 0))
            start += size
        }
        pieces[0].done = progress.pieces[0].done
        progress.pieces = pieces
    }

    private func requestNewPieces() {
        lock.lock()
        let running = Set(pieceForTask.values)
        let waiting = progress.pieces.indices.filter { !running.contains($0) && !progress.pieces[$0].isComplete }
        let free = max(0, connections - running.count)
        lock.unlock()
        for index in waiting.prefix(free) { request(piece: index) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !stopping, let index = pieceForTask[dataTask.taskIdentifier], let handle else {
            lock.unlock()
            return
        }
        var chunk = data
        var pieceDone = false
        if let remaining = progress.pieces[index].remaining {
            if remaining <= 0 {
                lock.unlock()
                dataTask.cancel()
                return
            }
            if Int64(chunk.count) >= remaining {
                chunk = chunk.prefix(Int(remaining))
                pieceDone = true
            }
        }
        let offset = progress.pieces[index].start + progress.pieces[index].done
        do {
            guard let at = UInt64(exactly: offset) else { throw CocoaError(.fileWriteUnknown) }
            try handle.seek(toOffset: at)
            try handle.write(contentsOf: chunk)
            progress.pieces[index].done += Int64(chunk.count)
        } catch {
            lock.unlock()
            fail(error)
            return
        }
        lock.unlock()
        // The server may keep sending past the piece's end; it isn't needed.
        if pieceDone { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard let index = pieceForTask.removeValue(forKey: task.taskIdentifier) else {
            lock.unlock()
            return
        }
        if stopping {
            lock.unlock()
            return
        }
        // An open-ended piece is complete when its request ends cleanly.
        if error == nil, progress.pieces.indices.contains(index), progress.pieces[index].end == nil {
            let piece = progress.pieces[index]
            progress.pieces[index].end = piece.start + piece.done - 1
            if progress.totalBytes <= 0 { progress.totalBytes = piece.start + piece.done }
        }
        let complete = progress.pieces.allSatisfy(\.isComplete)
        let pieceComplete = progress.pieces.indices.contains(index) && progress.pieces[index].isComplete
        let othersRunning = !pieceForTask.isEmpty
        lock.unlock()

        if complete, !othersRunning {
            end(.finished)
        } else if pieceComplete, !complete {
            // A connection is free: the next waiting piece takes it.
            requestNewPieces()
        } else if !pieceComplete, let error, (error as? URLError)?.code != .cancelled {
            fail(error)
        } else if !pieceComplete, error == nil {
            // Ended early without an error: the connection closed. Ask again.
            fail(URLError(.networkConnectionLost))
        }
    }

    // MARK: - Ending

    private func fail(_ error: Error) {
        lock.lock()
        stopping = true
        let session = self.session
        lock.unlock()
        session?.invalidateAndCancel()
        end(.failed(error))
    }

    private func end(_ outcome: Outcome) {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil
        let session = self.session
        self.session = nil
        lock.unlock()
        if case .finished = outcome { session?.finishTasksAndInvalidate() }
        onDone(outcome)
    }

    /// `bytes 0-99/1234` → 1234.
    static func total(fromContentRange value: String?) -> Int64? {
        guard let value, let slash = value.lastIndex(of: "/") else { return nil }
        return Int64(value[value.index(after: slash)...].trimmingCharacters(in: .whitespaces))
    }
}

/// A server's refusal, with a reason a reader can act on.
struct HTTPError: LocalizedError {
    let status: Int

    var errorDescription: String? {
        switch status {
        case 401, 403: String(localized: "The site refused the download (\(status)). Open the page again and start it from there.")
        case 404, 410: String(localized: "The file isn\u{2019}t there any more (\(status)).")
        case 429: String(localized: "The site is limiting downloads (429). Try again later, or use fewer connections.")
        default: String(localized: "The server answered with an error (\(status)).")
        }
    }

    /// Worth trying again by itself: the server was busy, not refusing.
    var isTemporary: Bool { status == 408 || status == 429 || status >= 500 }
}
