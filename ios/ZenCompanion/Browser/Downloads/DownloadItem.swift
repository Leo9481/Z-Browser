import Foundation

/// One entry of the download manager: a file, a video stream, or a live
/// stream being recorded. Kept on disk between launches (except private
/// ones), so the list and unfinished downloads survive quitting the app.
struct DownloadItem: Identifiable, Codable, Equatable {
    enum Kind: String, Codable {
        /// One file over HTTPS, in up to several pieces at once.
        case file
        /// A video stream (HLS) whose pieces become one video file.
        case stream
        /// A live stream, recorded until the reader stops it.
        case live
    }

    enum State: String, Codable {
        /// Waiting for a free slot.
        case queued
        case running
        case paused
        /// All pieces are in; they're being put together or saved.
        case finishing
        case saved
        case failed
    }

    let id: UUID
    var kind: Kind
    var state: State
    /// What is fetched: the file, or the stream's playlist.
    var url: URL
    /// A separate audio playlist that goes with a video-only stream.
    var audioURL: URL?
    /// The page it came from: its address goes along as the Referer.
    var pageURL: URL?
    var fileName: String
    /// "1080p" for a stream, nil for a file.
    var quality: String?
    var createdAt: Date
    var finishedAt: Date?
    var bytesReceived: Int64 = 0
    /// -1 while unknown. For a stream, an estimate from the pieces so far.
    var totalBytes: Int64 = -1
    /// A stream's pieces: done and in all (0 for a live stream).
    var segmentsDone = 0
    var segmentsTotal = 0
    var failure: String?
    /// Where the saved file is, and how to reach it again when it's outside
    /// the app's own folder.
    var savedURL: URL?
    var scopeBookmark: Data?
    var folderName: String?
    var note: String?
    /// A private tab's download: never written to disk, gone at quit.
    var isPrivate = false
    /// Was running when it stopped by itself (the app went to the
    /// background, the network dropped), so it carries on when it can.
    var resumesByItself = false
    /// Tries left before a network error counts as a failure.
    var retriesUsed = 0
    /// Fewer connections than set in Settings, for a server that turned the
    /// extra ones away (503, 429, or dropped them).
    var connectionLimit: Int?

    var isActive: Bool {
        switch state {
        case .queued, .running, .paused, .finishing: true
        case .saved, .failed: false
        }
    }

    var fraction: Double? {
        if kind == .stream, segmentsTotal > 0 {
            return min(1, Double(segmentsDone) / Double(segmentsTotal))
        }
        guard totalBytes > 0 else { return nil }
        return min(1, max(0, Double(bytesReceived) / Double(totalBytes)))
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, state, url, audioURL, pageURL, fileName, quality, createdAt, finishedAt
        case bytesReceived, totalBytes, segmentsDone, segmentsTotal, failure
        case savedURL, scopeBookmark, folderName, note, resumesByItself, retriesUsed, connectionLimit
    }
}

/// The speed of one running download, measured over the last few seconds so
/// the figure doesn't jump with every chunk.
struct DownloadSpeed: Equatable {
    /// Bytes a second; 0 before there's enough to say.
    private(set) var bytesPerSecond: Double = 0
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    /// How far back the average reaches.
    static let window: TimeInterval = 3

    mutating func add(bytes: Int64, at time: TimeInterval) {
        samples.append((time, bytes))
        samples.removeAll { time - $0.time > Self.window }
        guard let first = samples.first, let last = samples.last, last.time - first.time >= 0.4 else {
            if samples.count <= 1 { bytesPerSecond = 0 }
            return
        }
        bytesPerSecond = max(0, Double(last.bytes - first.bytes) / (last.time - first.time))
    }

    static func == (lhs: DownloadSpeed, rhs: DownloadSpeed) -> Bool {
        lhs.bytesPerSecond == rhs.bytesPerSecond
    }
}

/// The live line under a download: "42% · 12.4 of 80 MB · 18.2 Mbps · 32 s left".
enum DownloadFormat {
    /// Megabytes the way Files counts them (1 MB = 1,000,000 bytes).
    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    /// "12.4 of 80 MB", or "12.4 MB" while the total is unknown.
    static func progress(received: Int64, total: Int64) -> String {
        guard total > 0 else { return size(received) }
        return String(localized: "\(size(received)) of \(size(total))")
    }

    /// Megabits a second, as internet speeds are sold: "18.2 Mbps".
    static func speed(_ bytesPerSecond: Double) -> String {
        let megabits = bytesPerSecond * 8 / 1_000_000
        let number = megabits >= 100
            ? megabits.formatted(.number.precision(.fractionLength(0)))
            : megabits.formatted(.number.precision(.fractionLength(1)))
        return String(localized: "\(number) Mbps")
    }

    /// Seconds left at the current speed, or nil when there's no telling.
    static func secondsLeft(received: Int64, total: Int64, bytesPerSecond: Double) -> Double? {
        guard total > 0, bytesPerSecond > 1, received < total else { return nil }
        return Double(total - received) / bytesPerSecond
    }

    /// "32 s left", "4 min left", "1 h 5 min left".
    static func timeLeft(_ seconds: Double) -> String {
        let whole = Int(seconds.rounded(.up))
        if whole < 60 { return String(localized: "\(whole) s left") }
        if whole < 3600 { return String(localized: "\((whole + 59) / 60) min left") }
        let hours = whole / 3600
        let minutes = (whole % 3600) / 60
        return String(localized: "\(hours) h \(minutes) min left")
    }

    static func percent(_ fraction: Double) -> String {
        "\(Int((min(1, max(0, fraction)) * 100).rounded(.down)))%"
    }

    /// "1:02:03" for a recording's length.
    static func duration(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds))
        let h = whole / 3600, m = (whole % 3600) / 60, s = whole % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// Everything that's known about a running download, joined by dots.
    static func liveLine(_ item: DownloadItem, speed: Double) -> String {
        var parts: [String] = []
        if let fraction = item.fraction { parts.append(percent(fraction)) }
        if item.kind == .stream, item.segmentsTotal > 0 {
            // A stream's total is an estimate from the pieces so far.
            parts.append(item.totalBytes > 0
                ? String(localized: "\(size(item.bytesReceived)) of about \(size(item.totalBytes))")
                : size(item.bytesReceived))
        } else {
            parts.append(progress(received: item.bytesReceived, total: item.totalBytes))
        }
        if speed > 0 { parts.append(Self.speed(speed)) }
        if let left = secondsLeft(received: item.bytesReceived, total: item.totalBytes, bytesPerSecond: speed) {
            parts.append(timeLeft(left))
        }
        return parts.joined(separator: " \u{00B7} ")
    }
}
