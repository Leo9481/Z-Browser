import Foundation

/// The parts of an HLS playlist (`.m3u8`) a download needs, read as plain
/// text so it can be tested without a network.
enum HLSPlaylist {
    /// One quality of a stream, from a multivariant ("master") playlist.
    struct Variant: Equatable, Identifiable {
        var id: URL { url }
        let url: URL
        let bandwidth: Int
        /// Width × height, when the playlist says.
        let resolution: (width: Int, height: Int)?
        let codecs: String?
        /// The `AUDIO` group whose playlist carries the sound, when the video
        /// comes without it.
        let audioGroup: String?

        /// "1080p", or "2.5 Mbps" when there's no resolution.
        var label: String {
            if let resolution { return "\(min(resolution.width, resolution.height))p" }
            let megabits = Double(bandwidth) / 1_000_000
            return "\(megabits.formatted(.number.precision(.fractionLength(1)))) Mbps"
        }

        static func == (lhs: Variant, rhs: Variant) -> Bool {
            lhs.url == rhs.url && lhs.bandwidth == rhs.bandwidth
        }
    }

    /// A sound track listed beside the variants (`#EXT-X-MEDIA:TYPE=AUDIO`).
    struct Rendition: Equatable {
        let group: String
        let name: String
        let language: String?
        let url: URL?
        let isDefault: Bool
    }

    /// How a segment is locked.
    struct Key: Equatable {
        enum Method: Equatable {
            case none
            case aes128
            /// Sample-AES or a DRM system (FairPlay): not something a
            /// browser can, or may, unlock.
            case protected
        }

        let method: Method
        let url: URL?
        let iv: Data?
    }

    struct Segment: Equatable {
        let url: URL
        let duration: Double
        /// Its number in the stream (media sequence), for live streams and
        /// the default AES initialisation vector.
        let sequence: Int
        let key: Key
        /// `#EXT-X-BYTERANGE`: length and start within the file.
        let byteRange: (length: Int64, offset: Int64)?
        /// The fMP4 init section it needs (`#EXT-X-MAP`).
        let map: URL?

        static func == (lhs: Segment, rhs: Segment) -> Bool {
            lhs.url == rhs.url && lhs.sequence == rhs.sequence && lhs.duration == rhs.duration
        }
    }

    struct Media: Equatable {
        var segments: [Segment] = []
        var targetDuration: Double = 6
        /// No `#EXT-X-ENDLIST`: a live stream that grows.
        var isLive = true
        var duration: Double { segments.reduce(0) { $0 + $1.duration } }
        /// fMP4 pieces rather than MPEG-TS.
        var usesFragmentedMP4: Bool { segments.contains { $0.map != nil } }
        var isProtected: Bool { segments.contains { $0.key.method == .protected } }
    }

    enum Parsed: Equatable {
        case multivariant(variants: [Variant], audio: [Rendition])
        case media(Media)
    }

    static func isPlaylist(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))).hasPrefix("#EXTM3U")
    }

    static func parse(_ text: String, base: URL) -> Parsed? {
        guard isPlaylist(text) else { return nil }
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) {
            return .multivariant(variants: variants(lines, base: base), audio: renditions(lines, base: base))
        }
        return .media(media(lines, base: base))
    }

    // MARK: - Multivariant

    private static func variants(_ lines: [String], base: URL) -> [Variant] {
        var result: [Variant] = []
        var pending: [String: String]?
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pending = attributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
            } else if let attributes = pending, !line.isEmpty, !line.hasPrefix("#") {
                pending = nil
                guard let url = address(line, base: base) else { continue }
                let bandwidth = Int(attributes["AVERAGE-BANDWIDTH"] ?? attributes["BANDWIDTH"] ?? "") ?? 0
                var resolution: (Int, Int)?
                if let value = attributes["RESOLUTION"] {
                    let parts = value.lowercased().split(separator: "x").compactMap { Int($0) }
                    if parts.count == 2 { resolution = (parts[0], parts[1]) }
                }
                result.append(Variant(
                    url: url,
                    bandwidth: bandwidth,
                    resolution: resolution,
                    codecs: attributes["CODECS"],
                    audioGroup: attributes["AUDIO"]
                ))
            }
        }
        // Best first; the same address listed twice (other codecs) once.
        var seen = Set<URL>()
        return result
            .sorted { ($0.resolution?.height ?? 0, $0.bandwidth) > ($1.resolution?.height ?? 0, $1.bandwidth) }
            .filter { seen.insert($0.url).inserted }
    }

    private static func renditions(_ lines: [String], base: URL) -> [Rendition] {
        lines.compactMap { line in
            guard line.hasPrefix("#EXT-X-MEDIA:") else { return nil }
            let values = attributes(String(line.dropFirst("#EXT-X-MEDIA:".count)))
            guard values["TYPE"] == "AUDIO", let group = values["GROUP-ID"] else { return nil }
            return Rendition(
                group: group,
                name: values["NAME"] ?? group,
                language: values["LANGUAGE"],
                url: values["URI"].flatMap { address($0, base: base) },
                isDefault: values["DEFAULT"] == "YES"
            )
        }
    }

    /// The sound for a variant: the group's default track, or its first.
    static func audio(for variant: Variant, in renditions: [Rendition]) -> Rendition? {
        guard let group = variant.audioGroup else { return nil }
        let tracks = renditions.filter { $0.group == group && $0.url != nil }
        return tracks.first(where: \.isDefault) ?? tracks.first
    }

    // MARK: - Media

    private static func media(_ lines: [String], base: URL) -> Media {
        var media = Media()
        var sequence = 0
        var key = Key(method: .none, url: nil, iv: nil)
        var map: URL?
        var duration: Double?
        var byteRange: (Int64, Int64)?
        var nextRangeStart: Int64 = 0
        for line in lines {
            if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                media.targetDuration = Double(line.dropFirst("#EXT-X-TARGETDURATION:".count)) ?? 6
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                // Never below 0 (it becomes an unsigned number later), and
                // far from the top, so counting on from it can't overflow.
                sequence = min(max(0, Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0), Int(Int32.max))
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                media.isLive = false
            } else if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:VOD") {
                media.isLive = false
            } else if line.hasPrefix("#EXT-X-KEY:") {
                key = parseKey(String(line.dropFirst("#EXT-X-KEY:".count)), base: base)
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let values = attributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                map = values["URI"].flatMap { address($0, base: base) }
            } else if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count).split(separator: ",", maxSplits: 1).first ?? ""
                duration = Double(value.trimmingCharacters(in: .whitespaces)) ?? 0
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let value = line.dropFirst("#EXT-X-BYTERANGE:".count).split(separator: "@")
                let length = Int64(value.first ?? "") ?? 0
                let offset = value.count > 1 ? Int64(value[1]) ?? nextRangeStart : nextRangeStart
                byteRange = (length, offset)
                nextRangeStart = offset + length
            } else if !line.isEmpty, !line.hasPrefix("#"), let length = duration {
                if let url = address(line, base: base) {
                    media.segments.append(Segment(
                        url: url,
                        duration: length,
                        sequence: sequence,
                        key: key,
                        byteRange: byteRange,
                        map: map
                    ))
                }
                sequence += 1
                duration = nil
                byteRange = nil
            }
        }
        return media
    }

    private static func parseKey(_ text: String, base: URL) -> Key {
        let values = attributes(text)
        let method = values["METHOD"]?.uppercased() ?? "NONE"
        let url = values["URI"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
        switch method {
        case "NONE":
            return Key(method: .none, url: nil, iv: nil)
        case "AES-128" where url?.scheme?.lowercased() == "https" || url?.scheme?.lowercased() == "data":
            return Key(method: .aes128, url: url, iv: values["IV"].flatMap(hexData))
        default:
            return Key(method: .protected, url: url, iv: nil)
        }
    }

    /// An address the playlist lists, HTTPS only: a playlist can't send the
    /// download to plain HTTP, the local network or the phone's own files.
    static func address(_ text: String, base: URL) -> URL? {
        guard let url = URL(string: text, relativeTo: base)?.absoluteURL,
              url.scheme?.lowercased() == "https" else { return nil }
        return url
    }

    /// `0x00ff…` → bytes.
    static func hexData(_ text: String) -> Data? {
        var hex = text.lowercased()
        if hex.hasPrefix("0x") { hex.removeFirst(2) }
        guard hex.count % 2 == 0 else { return nil }
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    /// `KEY=value,OTHER="quoted, with commas"` → a dictionary.
    static func attributes(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var key = ""
        var value = ""
        var readingKey = true
        var quoted = false
        func commit() {
            let name = key.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { result[name] = value }
            key = ""
            value = ""
            readingKey = true
        }
        for character in text {
            if readingKey {
                if character == "=" { readingKey = false } else if character != "," { key.append(character) }
            } else if character == "\"" {
                quoted.toggle()
            } else if character == ",", !quoted {
                commit()
            } else {
                value.append(character)
            }
        }
        commit()
        return result
    }
}
