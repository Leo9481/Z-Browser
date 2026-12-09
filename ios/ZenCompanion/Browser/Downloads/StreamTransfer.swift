import AVFoundation
import CommonCrypto
import Foundation

/// Downloads an HLS stream piece by piece and puts the pieces together into
/// one video, as FetchV does on desktop. A finished video (VOD) is fetched
/// with a few pieces at once and picks up where it stopped; a live stream is
/// recorded as it grows until the reader stops it or the stream ends.
///
/// Streams locked with DRM (FairPlay, Sample-AES) are refused: they can't be
/// opened, and aren't meant to be copied.
final class StreamTransfer: @unchecked Sendable {
    struct Report: Equatable {
        var segmentsDone = 0
        var segmentsTotal = 0
        var bytes: Int64 = 0
        /// Seconds of video in hand, for a live recording.
        var seconds: Double = 0
    }

    struct Result {
        let file: URL
        /// Said with the file: kept as .ts, or saved without its sound.
        let note: String?
    }

    enum Failure: LocalizedError {
        case notAPlaylist
        case protected
        case nothingDownloaded
        case unsupportedPieces
        case pieceTooLarge

        var errorDescription: String? {
            switch self {
            case .notAPlaylist: String(localized: "The stream\u{2019}s playlist couldn\u{2019}t be read.")
            case .protected: String(localized: "This video is protected with DRM, so it can\u{2019}t be downloaded.")
            case .nothingDownloaded: String(localized: "No part of the video arrived.")
            case .unsupportedPieces: String(localized: "This stream\u{2019}s format isn\u{2019}t supported yet.")
            case .pieceTooLarge: String(localized: "Part of this stream was far too large to be a piece of video, so the download stopped.")
            }
        }
    }

    private let url: URL
    private let audioURL: URL?
    private let headers: RequestHeaders
    private let folder: URL
    private let connections: Int
    private let session: URLSession
    private let onReport: (Report) -> Void

    private let lock = NSLock()
    private var report = Report()
    private var stopRequested = false
    /// Told the last pieces taken once a stopped recording ends, so a new
    /// one can carry on from the next.
    private var handOff: ((_ lastVideo: Int, _ lastAudio: Int) -> Void)?
    private var keys: [URL: Data] = [:]

    init(
        url: URL,
        audioURL: URL?,
        headers: RequestHeaders,
        folder: URL,
        connections: Int,
        configuration: URLSessionConfiguration,
        onReport: @escaping (Report) -> Void
    ) {
        self.url = url
        self.audioURL = audioURL
        self.headers = headers
        self.folder = folder
        self.connections = max(1, min(8, connections))
        configuration.httpMaximumConnectionsPerHost = max(configuration.httpMaximumConnectionsPerHost, self.connections)
        // Redirects get their own address's headers, and stay on HTTPS.
        self.session = URLSession(configuration: configuration, delegate: RedirectGuard(headers: headers), delegateQueue: nil)
        self.onReport = onReport
    }

    deinit { session.invalidateAndCancel() }

    /// A live recording ends at the next look at the playlist and is saved.
    func stopRecording() {
        lock.lock()
        stopRequested = true
        lock.unlock()
    }

    /// Ends the recording like `stopRecording`, then tells `then` the last
    /// pieces it took, for a recording that carries on from the next.
    func stopRecording(then: @escaping (_ lastVideo: Int, _ lastAudio: Int) -> Void) {
        lock.lock()
        stopRequested = true
        handOff = then
        lock.unlock()
    }

    /// Makes a new recording's folder start after these pieces.
    static func continueRecording(in folder: URL, afterVideo video: Int, audio: Int) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try String(video).write(to: folder.appendingPathComponent("video.last"), atomically: true, encoding: .utf8)
        try String(audio).write(to: folder.appendingPathComponent("audio.last"), atomically: true, encoding: .utf8)
    }

    private var shouldStop: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested
    }

    // MARK: - Running

    /// Fetches what's missing and returns the finished video. Throws
    /// `CancellationError` when paused; the pieces stay for next time.
    /// `finishNow` puts together whatever pieces are in (FetchV's "save the
    /// completed portion").
    func run(finishNow: Bool = false) async throws -> Result {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let video = try await mediaPlaylist(url)
        guard !video.media.isProtected else { throw Failure.protected }
        var audio: (url: URL, media: HLSPlaylist.Media)?
        if let audioURL = audioURL ?? video.audioURL {
            let media = try await mediaPlaylist(audioURL).media
            if !media.isProtected { audio = (audioURL, media) }
        }

        if !finishNow {
            if video.media.isLive {
                try await record(videoURL: video.url, audioURL: audio?.url)
            } else {
                setTotal(video.media.segments.count + (audio?.media.segments.count ?? 0))
                try await fetch(video.media.segments, into: "video")
                if let audio { try await fetch(audio.media.segments, into: "audio") }
            }
        }
        return try await assemble(hasAudio: audio != nil)
    }

    /// A media playlist, following a multivariant playlist to its best
    /// quality (with its separate sound, if any).
    private func mediaPlaylist(_ address: URL) async throws -> (url: URL, media: HLSPlaylist.Media, audioURL: URL?) {
        let text = try await text(address)
        switch HLSPlaylist.parse(text, base: address) {
        case .media(let media):
            return (address, media, nil)
        case .multivariant(let variants, let audio):
            guard let best = variants.first else { throw Failure.notAPlaylist }
            let sound = HLSPlaylist.audio(for: best, in: audio)?.url
            let text = try await self.text(best.url)
            guard case .media(let media) = HLSPlaylist.parse(text, base: best.url) else { throw Failure.notAPlaylist }
            return (best.url, media, sound)
        case nil:
            throw Failure.notAPlaylist
        }
    }

    private func text(_ address: URL) async throws -> String {
        let (data, response) = try await session.data(for: request(address))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw HTTPError(status: http.statusCode)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func request(_ address: URL, range: (length: Int64, offset: Int64)? = nil) -> URLRequest {
        // Each address its own headers: a piece on another server doesn't
        // get the page's cookies.
        var request = headers.request(address)
        if let range {
            request.setValue("bytes=\(range.offset)-\(range.offset + range.length - 1)", forHTTPHeaderField: "Range")
        }
        return request
    }

    // MARK: - Pieces

    private func directory(_ track: String) throws -> URL {
        let url = folder.appendingPathComponent(track, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func name(_ index: Int) -> String { String(format: "%07d.seg", index) }

    /// Every piece not on disk yet, a few at a time.
    private func fetch(_ segments: [HLSPlaylist.Segment], into track: String, numberFrom first: Int = 0) async throws {
        let directory = try directory(track)
        if let map = segments.first?.map {
            let initFile = directory.appendingPathComponent("init.mp4")
            if !FileManager.default.fileExists(atPath: initFile.path) {
                let (data, _) = try await session.data(for: request(map))
                try data.write(to: initFile, options: .atomic)
            }
        }
        var waiting: [(Int, HLSPlaylist.Segment)] = []
        for (offset, segment) in segments.enumerated() {
            let index = first + offset
            let file = directory.appendingPathComponent(Self.name(index))
            if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int64 {
                add(segments: 1, bytes: size, seconds: segment.duration)
            } else {
                waiting.append((index, segment))
            }
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            func launch() {
                guard next < waiting.count else { return }
                let (index, segment) = waiting[next]
                next += 1
                group.addTask { [self] in
                    let file = directory.appendingPathComponent(Self.name(index))
                    let bytes = try await piece(segment, to: file)
                    add(segments: 1, bytes: bytes, seconds: segment.duration)
                }
            }
            for _ in 0..<connections { launch() }
            while try await group.next() != nil {
                try Task.checkCancellation()
                launch()
            }
        }
    }

    /// The most one piece may be. Real ones are a few megabytes; far more
    /// means a broken or hostile server.
    static let pieceLimit: Int64 = 256 * 1024 * 1024

    /// Fetches one piece into `file` (unlocked first when it's AES-128
    /// encrypted) and returns its size. It arrives as a file, not in memory,
    /// so a few at once can't use up the app's memory. A piece that fails
    /// is asked for twice more before the download stops.
    private func piece(_ segment: HLSPlaylist.Segment, to file: URL) async throws -> Int64 {
        var lastError: Error?
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                let (download, response) = try await session.download(for: request(segment.url, range: segment.byteRange))
                defer { try? FileManager.default.removeItem(at: download) }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    let error = HTTPError(status: http.statusCode)
                    if !error.isTemporary { throw error }
                    lastError = error
                } else {
                    let size = (try? FileManager.default.attributesOfItem(atPath: download.path))?[.size] as? Int64 ?? 0
                    guard size <= Self.pieceLimit else { throw Failure.pieceTooLarge }
                    try? FileManager.default.removeItem(at: file)
                    guard segment.key.method == .aes128 else {
                        try FileManager.default.moveItem(at: download, to: file)
                        return size
                    }
                    let data = try await decrypt(Data(contentsOf: download), segment: segment)
                    try data.write(to: file, options: .atomic)
                    return Int64(data.count)
                }
            } catch let error as Failure {
                throw error
            } catch let error as HTTPError where !error.isTemporary {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if (error as? URLError)?.code == .cancelled { throw CancellationError() }
                lastError = error
            }
            try await Task.sleep(for: .seconds(Double(attempt + 1)))
        }
        throw lastError ?? URLError(.unknown)
    }

    private func decrypt(_ data: Data, segment: HLSPlaylist.Segment) async throws -> Data {
        guard let keyURL = segment.key.url else { throw Failure.protected }
        let key: Data
        lock.lock()
        let cached = keys[keyURL]
        lock.unlock()
        if let cached {
            key = cached
        } else {
            let (fetched, _) = try await session.data(for: request(keyURL))
            guard fetched.count == 16 else { throw Failure.protected }
            lock.lock()
            keys[keyURL] = fetched
            lock.unlock()
            key = fetched
        }
        var iv = segment.key.iv ?? Data(count: 16)
        if segment.key.iv == nil {
            // No IV given: the piece's sequence number, big-endian.
            var sequence = UInt64(clamping: segment.sequence).bigEndian
            iv.replaceSubrange(8..<16, with: Data(bytes: &sequence, count: 8))
        }
        guard iv.count == 16 else { throw Failure.protected }
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = output.count
        var written = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count,
                            ivBytes.baseAddress,
                            input.baseAddress, data.count,
                            out.baseAddress, capacity,
                            &written
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw Failure.unsupportedPieces }
        return output.prefix(written)
    }

    // MARK: - Live

    /// Looks at the playlist again every few seconds and takes each new
    /// piece, until the reader stops or the stream ends.
    private func record(videoURL: URL, audioURL: URL?) async throws {
        // Picks up after the last piece already in hand: started again (the
        // VPN changed, a pause, a relaunch), it doesn't take the pieces the
        // playlist still lists a second time.
        var lastVideo = lastRecorded("video")
        var lastAudio = lastRecorded("audio")
        var videoCount = existingCount("video")
        var audioCount = existingCount("audio")
        var failures = 0
        while !shouldStop {
            try Task.checkCancellation()
            var wait = 2.0
            do {
                let text = try await text(videoURL)
                guard case .media(let media) = HLSPlaylist.parse(text, base: videoURL) else { throw Failure.notAPlaylist }
                guard !media.isProtected else { throw Failure.protected }
                let fresh = media.segments.filter { $0.sequence > lastVideo }
                if let newest = media.segments.last?.sequence { lastVideo = max(lastVideo, newest) }
                if !fresh.isEmpty {
                    try await fetch(fresh, into: "video", numberFrom: videoCount)
                    videoCount += fresh.count
                    setLastRecorded(lastVideo, "video")
                }
                if let audioURL {
                    let text = try await self.text(audioURL)
                    if case .media(let audio) = HLSPlaylist.parse(text, base: audioURL) {
                        let freshAudio = audio.segments.filter { $0.sequence > lastAudio }
                        if let newest = audio.segments.last?.sequence { lastAudio = max(lastAudio, newest) }
                        if !freshAudio.isEmpty {
                            try await fetch(freshAudio, into: "audio", numberFrom: audioCount)
                            audioCount += freshAudio.count
                            setLastRecorded(lastAudio, "audio")
                        }
                    }
                }
                failures = 0
                wait = max(1, min(media.targetDuration / 2, 6))
                if !media.isLive { break }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as Failure {
                throw error
            } catch {
                failures += 1
                // The stream is gone for good: keep what's in hand.
                if failures >= 6 { break }
            }
            try await Task.sleep(for: .seconds(wait))
        }
        lock.lock()
        let then = stopRequested ? handOff : nil
        handOff = nil
        lock.unlock()
        then?(lastVideo, lastAudio)
    }

    /// The sequence number of the last piece of a live track recorded, kept
    /// in the download's folder; -1 before the first.
    private func lastRecorded(_ track: String) -> Int {
        let file = folder.appendingPathComponent("\(track).last")
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return -1 }
        return value
    }

    private func setLastRecorded(_ sequence: Int, _ track: String) {
        try? String(sequence).write(to: folder.appendingPathComponent("\(track).last"), atomically: true, encoding: .utf8)
    }

    private func existingCount(_ track: String) -> Int {
        let directory = folder.appendingPathComponent(track, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".seg") }.count
    }

    // MARK: - Putting it together

    /// Joining pieces and turning .ts into MP4 read and write the whole
    /// video, for minutes with a long recording: they run on a queue of
    /// their own, not on the few threads all async work shares.
    private static let fileQueue = DispatchQueue(label: "downloads.assemble", qos: .utility)

    private static func onFileQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            fileQueue.async { continuation.resume(with: Swift.Result { try work() }) }
        }
    }

    private func assemble(hasAudio: Bool) async throws -> Result {
        guard let video = try await Self.onFileQueue({ try self.joined("video") }) else { throw Failure.nothingDownloaded }
        var note: String?
        var videoFile = try await playable(video, name: "video")
        if videoFile.converted == false { note = videoFile.note }
        if hasAudio, let audio = try await Self.onFileQueue({ try self.joined("audio") }) {
            let audioFile = try await playable(audio, name: "audio")
            let merged = folder.appendingPathComponent("merged.mp4")
            do {
                try await Self.merge(video: videoFile.url, audio: audioFile.url, to: merged)
                videoFile = (merged, true, nil)
            } catch {
                note = String(localized: "Saved without its separate sound track, which couldn\u{2019}t be joined to the picture.")
            }
        }
        return Result(file: videoFile.url, note: note)
    }

    /// The track's pieces end to end: an fMP4 init section first, when the
    /// stream has one. Nil when nothing arrived.
    private func joined(_ track: String) throws -> (url: URL, isTS: Bool, isFMP4: Bool)? {
        let directory = folder.appendingPathComponent(track, isDirectory: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".seg") }
            .sorted()
        guard !names.isEmpty else { return nil }
        let initFile = directory.appendingPathComponent("init.mp4")
        let isFMP4 = FileManager.default.fileExists(atPath: initFile.path)
        let first = try FileHandle(forReadingFrom: directory.appendingPathComponent(names[0]))
        let head = (try? first.read(upToCount: 4)) ?? Data()
        try? first.close()
        let isTS = head.first == 0x47
        let ext = isFMP4 ? "mp4" : isTS ? "ts" : Self.packedAudioExtension(head)
        let output = folder.appendingPathComponent("\(track)-joined.\(ext)")
        try? FileManager.default.removeItem(at: output)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }
        if isFMP4 { try writer.write(contentsOf: Data(contentsOf: initFile)) }
        for name in names {
            let piece = try Data(contentsOf: directory.appendingPathComponent(name), options: .mappedIfSafe)
            try writer.write(contentsOf: piece)
        }
        return (output, isTS, isFMP4)
    }

    /// Packed audio pieces (no container): AAC or MP3, after an optional ID3 tag.
    private static func packedAudioExtension(_ head: Data) -> String {
        if head.starts(with: [0x49, 0x44, 0x33]) { return "aac" }
        if head.count >= 2, head[head.startIndex] == 0xFF, head[head.startIndex + 1] & 0xF6 == 0xF0 { return "aac" }
        if head.count >= 2, head[head.startIndex] == 0xFF { return "mp3" }
        return "bin"
    }

    /// A file Photos and Files can play: MPEG-TS becomes MP4; if that fails
    /// the .ts is kept (VLC and Infuse play it).
    private func playable(_ joined: (url: URL, isTS: Bool, isFMP4: Bool), name: String) async throws
        -> (url: URL, converted: Bool, note: String?) {
        guard joined.isTS else { return (joined.url, true, nil) }
        let output = folder.appendingPathComponent("\(name).mp4")
        do {
            try await Self.onFileQueue { try TSRemuxer.remux(joined.url, to: output) }
            try? FileManager.default.removeItem(at: joined.url)
            return (output, true, nil)
        } catch {
            return (joined.url, false, String(localized: "Kept as a .ts video, which VLC and Infuse play; it couldn\u{2019}t be turned into MP4."))
        }
    }

    /// Picture from one file, sound from the other, copied into one MP4.
    static func merge(video: URL, audio: URL, to output: URL) async throws {
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)
        let duration = try await videoAsset.load(.duration)
        let range = CMTimeRange(start: .zero, duration: duration)
        if let track = try await videoAsset.loadTracks(withMediaType: .video).first,
           let target = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try target.insertTimeRange(range, of: track, at: .zero)
        }
        if let track = try await audioAsset.loadTracks(withMediaType: .audio).first,
           let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let audioDuration = try await audioAsset.load(.duration)
            try target.insertTimeRange(CMTimeRange(start: .zero, duration: min(audioDuration, duration)), of: track, at: .zero)
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw StreamTransfer.Failure.unsupportedPieces
        }
        try? FileManager.default.removeItem(at: output)
        if #available(iOS 18, *) {
            try await export.export(to: output, as: .mp4)
        } else {
            export.outputURL = output
            export.outputFileType = .mp4
            await export.export()
            if let error = export.error { throw error }
        }
    }

    // MARK: - Progress

    private func setTotal(_ total: Int) {
        lock.lock()
        report.segmentsTotal = total
        let copy = report
        lock.unlock()
        onReport(copy)
    }

    private func add(segments: Int, bytes: Int64, seconds: Double) {
        lock.lock()
        report.segmentsDone += segments
        report.bytes += bytes
        report.seconds += seconds
        let copy = report
        lock.unlock()
        onReport(copy)
    }
}
