import AVFoundation
import CoreMedia
import Foundation

/// Turns an MPEG-TS file (what most HLS streams are made of) into an MP4 that
/// Photos, Files and every player open, without re-encoding: the H.264 or
/// HEVC pictures and the AAC sound are copied as they are. FFmpeg would do
/// the same, at a hundred times the size; this reads only what HLS streams
/// carry.
enum TSRemuxer {
    enum Failure: LocalizedError {
        case unreadable
        case noStreams
        case writer(String)

        var errorDescription: String? {
            switch self {
            case .unreadable: String(localized: "The video pieces couldn\u{2019}t be read.")
            case .noStreams: String(localized: "No picture or sound this app can save was found in the stream.")
            case .writer(let reason): reason
            }
        }
    }

    /// Writes `output` from `input`; throws if the stream can't be copied.
    static func remux(_ input: URL, to output: URL) throws {
        do {
            try Job(input: input, output: output, audioCookie: true).run()
        } catch {
            // Some AAC streams only go in without the configuration bytes.
            try? FileManager.default.removeItem(at: output)
            try Job(input: input, output: output, audioCookie: false).run()
        }
    }

    /// Where the first `00 00 01` (or `00 00 00 01`) starts.
    static func firstStartCode(_ d: [UInt8]) -> Int? {
        var i = 0
        while i + 2 < d.count {
            if d[i] == 0, d[i + 1] == 0, d[i + 2] == 1 {
                return i > 0 && d[i - 1] == 0 ? i - 1 : i
            }
            i += 1
        }
        return nil
    }

    /// The writer copies the cookie into the MP4's `esds` box as it is,
    /// so it must be a whole MPEG-4 ES descriptor around the
    /// AudioSpecificConfig: given the config alone, players find no
    /// sound.
    static func audioCookie(objectType: Int, rateIndex: Int, channels: Int) -> [UInt8] {
        // AudioSpecificConfig: object type, rate index, channels.
        let config = UInt16(objectType) << 11 | UInt16(rateIndex) << 7 | UInt16(channels) << 3
        let specific: [UInt8] = [0x05, 0x02, UInt8(config >> 8), UInt8(config & 0xFF)]
        // Decoder config: AAC (0x40), audio stream (0x15), no buffer
        // size or bit rates given.
        let decoder: [UInt8] = [0x04, UInt8(13 + specific.count), 0x40, 0x15] + [UInt8](repeating: 0, count: 11) + specific
        let sync: [UInt8] = [0x06, 0x01, 0x02]
        let body: [UInt8] = [0x00, 0x00, 0x00] + decoder + sync
        return [0x03, UInt8(body.count)] + body
    }

    // MARK: - The work

    private enum Codec { case h264, hevc, aac }

    private struct Sample {
        var data: [UInt8]
        var pts: Int64
        var dts: Int64
        var isSync: Bool
        var duration: Int64 = 0
    }

    private final class Track {
        let pid: Int
        let codec: Codec
        var pes: [UInt8] = []
        var pesStarted = false
        var lastPTS: Int64?
        var format: CMFormatDescription?
        var input: AVAssetWriterInput?
        var parameterSets: [UInt8: [UInt8]] = [:]
        /// The picture being gathered: PES packets needn't line up with
        /// pictures, so it ends only when the next one starts.
        var unit: [UInt8] = []
        var unitPTS: Int64?
        var unitDTS: Int64 = 0
        var pending: Sample?
        var queue: [Sample] = []
        var queueStart = 0
        var lastDTS: Int64 = .min
        // AAC
        var carry: [UInt8] = []
        var nextAudioPTS: Double?
        var sampleRate: Double = 0
        var objectType = 2
        var sampleRateIndex = 4
        var channels = 2
        var firstPTS: Int64?
        var finished = false

        init(pid: Int, codec: Codec) {
            self.pid = pid
            self.codec = codec
        }

        var defaultDuration: Int64 {
            codec == .aac ? Int64((1024 * 90_000 / max(sampleRate, 8000)).rounded()) : 3003
        }

        var queued: Int { queue.count - queueStart }
    }

    private final class Job {
        let input: URL
        let output: URL
        let audioCookie: Bool
        var tracks: [Int: Track] = [:]
        var pmtPID: Int?
        var writer: AVAssetWriter?
        /// Only gathering formats: samples aren't kept.
        var scanning = true

        init(input: URL, output: URL, audioCookie: Bool) {
            self.input = input
            self.output = output
            self.audioCookie = audioCookie
        }

        func run() throws {
            // First pass, at most 40 MB: which streams there are and how
            // they're coded, which the writer needs before the first sample.
            try read(limit: 40 * 1024 * 1024) { [unowned self] in
                self.tracks.values.allSatisfy { $0.format != nil && $0.firstPTS != nil } && !self.tracks.isEmpty
            }
            let usable = tracks.values.filter { $0.format != nil && $0.firstPTS != nil }
            guard !usable.isEmpty else { throw Failure.noStreams }
            tracks = Dictionary(uniqueKeysWithValues: usable.map { ($0.pid, $0) })

            try? FileManager.default.removeItem(at: output)
            let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
            writer.shouldOptimizeForNetworkUse = true
            for track in usable.sorted(by: { $0.codec != .aac && $1.codec == .aac }) {
                let input = AVAssetWriterInput(
                    mediaType: track.codec == .aac ? .audio : .video,
                    outputSettings: nil,
                    sourceFormatHint: track.format
                )
                input.expectsMediaDataInRealTime = false
                guard writer.canAdd(input) else { throw Failure.writer("Can\u{2019}t add a track.") }
                writer.add(input)
                track.input = input
            }
            guard writer.startWriting() else {
                throw Failure.writer(writer.error?.localizedDescription ?? "Can\u{2019}t start writing.")
            }
            let start = usable.compactMap(\.firstPTS).min() ?? 0
            writer.startSession(atSourceTime: CMTime(value: start, timescale: 90_000))
            self.writer = writer

            // Second pass: every sample, in the order the file has them.
            for track in usable {
                track.pes = []
                track.pesStarted = false
                track.lastPTS = nil
                track.unit = []
                track.unitPTS = nil
                track.carry = []
                track.nextAudioPTS = nil
            }
            scanning = false
            try read(limit: nil, stop: { false })
            for track in tracks.values {
                if var last = track.pending {
                    last.duration = track.defaultDuration
                    track.queue.append(last)
                    track.pending = nil
                }
            }
            try pump(draining: true)
            for track in tracks.values where !track.finished {
                track.finished = true
                track.input?.markAsFinished()
            }
            let done = DispatchSemaphore(value: 0)
            writer.finishWriting { done.signal() }
            done.wait()
            guard writer.status == .completed else {
                throw Failure.writer(writer.error?.localizedDescription ?? "Writing failed.")
            }
        }

        // MARK: Reading packets

        func read(limit: Int?, stop: () -> Bool) throws {
            guard let handle = try? FileHandle(forReadingFrom: input) else { throw Failure.unreadable }
            defer { try? handle.close() }
            var total = 0
            var leftover: [UInt8] = []
            pmtPID = nil
            while true {
                guard let chunk = try handle.read(upToCount: 188 * 8192), !chunk.isEmpty else { break }
                var bytes = leftover
                bytes.append(contentsOf: chunk)
                var offset = 0
                // Find the first sync byte (a file may start mid-packet).
                while offset < bytes.count, bytes[offset] != 0x47 { offset += 1 }
                while offset + 188 <= bytes.count {
                    if bytes[offset] != 0x47 {
                        offset += 1
                        continue
                    }
                    try packet(bytes, at: offset)
                    offset += 188
                }
                leftover = Array(bytes[offset...])
                total += chunk.count
                if let limit, total >= limit { break }
                if stop() { break }
            }
            // The last PES of each stream has no next start to end it.
            for track in tracks.values where track.pesStarted && !track.pes.isEmpty {
                try finishPES(track)
            }
            for track in tracks.values where track.codec != .aac {
                try finishPicture(track)
            }
        }

        private func packet(_ b: [UInt8], at o: Int) throws {
            let start = b[o + 1] & 0x40 != 0
            let pid = Int(b[o + 1] & 0x1F) << 8 | Int(b[o + 2])
            let control = (b[o + 3] >> 4) & 0x3
            var payload = o + 4
            if control == 2 || control == 3 {
                payload += 1 + Int(b[o + 4])
            }
            guard control == 1 || control == 3, payload < o + 188 else { return }
            let end = o + 188
            if pid == 0 {
                if start { parsePAT(b, from: payload, to: end) }
            } else if pid == pmtPID {
                if start { parsePMT(b, from: payload, to: end) }
            } else if let track = tracks[pid] {
                if start {
                    if track.pesStarted, !track.pes.isEmpty { try finishPES(track) }
                    track.pes = Array(b[payload..<end])
                    track.pesStarted = true
                } else if track.pesStarted {
                    track.pes.append(contentsOf: b[payload..<end])
                }
            }
        }

        private func parsePAT(_ b: [UInt8], from: Int, to: Int) {
            let s = from + 1 + Int(b[from])
            guard s + 8 < to, b[s] == 0x00 else { return }
            let length = Int(b[s + 1] & 0x0F) << 8 | Int(b[s + 2])
            var i = s + 8
            let end = min(to, s + 3 + length - 4)
            while i + 4 <= end {
                let program = Int(b[i]) << 8 | Int(b[i + 1])
                let pid = Int(b[i + 2] & 0x1F) << 8 | Int(b[i + 3])
                if program != 0 {
                    pmtPID = pid
                    return
                }
                i += 4
            }
        }

        private func parsePMT(_ b: [UInt8], from: Int, to: Int) {
            // The streams are settled by the first pass.
            guard scanning else { return }
            let s = from + 1 + Int(b[from])
            guard s + 12 < to, b[s] == 0x02 else { return }
            let length = Int(b[s + 1] & 0x0F) << 8 | Int(b[s + 2])
            let infoLength = Int(b[s + 10] & 0x0F) << 8 | Int(b[s + 11])
            var i = s + 12 + infoLength
            let end = min(to, s + 3 + length - 4)
            var hasVideo = tracks.values.contains { $0.codec != .aac }
            var hasAudio = tracks.values.contains { $0.codec == .aac }
            while i + 5 <= end {
                let type = b[i]
                let pid = Int(b[i + 1] & 0x1F) << 8 | Int(b[i + 2])
                let esLength = Int(b[i + 3] & 0x0F) << 8 | Int(b[i + 4])
                // The first picture and the first sound only.
                if tracks[pid] == nil {
                    switch type {
                    case 0x1B where !hasVideo: tracks[pid] = Track(pid: pid, codec: .h264); hasVideo = true
                    case 0x24 where !hasVideo: tracks[pid] = Track(pid: pid, codec: .hevc); hasVideo = true
                    case 0x0F where !hasAudio: tracks[pid] = Track(pid: pid, codec: .aac); hasAudio = true
                    default: break
                    }
                }
                i += 5 + esLength
            }
        }

        // MARK: PES

        private func finishPES(_ track: Track) throws {
            let p = track.pes
            track.pes = []
            guard p.count > 9, p[0] == 0, p[1] == 0, p[2] == 1 else { return }
            let flags = p[7]
            let headerLength = Int(p[8])
            let dataStart = 9 + headerLength
            guard dataStart <= p.count else { return }
            var pts: Int64?
            var dts: Int64?
            if flags & 0x80 != 0, p.count >= 14 { pts = timestamp(p, at: 9) }
            if flags & 0x40 != 0, p.count >= 19 { dts = timestamp(p, at: 14) }
            if let raw = pts { pts = unwrap(raw, track: track) }
            if let raw = dts, let last = track.lastPTS { dts = unwrapNear(raw, reference: last) }
            let data = Array(p[dataStart...])
            switch track.codec {
            case .h264, .hevc:
                try videoPES(track, data: data, pts: pts, dts: dts)
            case .aac:
                try audio(track, data: data, pts: pts)
            }
        }

        private func timestamp(_ p: [UInt8], at i: Int) -> Int64 {
            let a = Int64(p[i] >> 1 & 0x07) << 30
            let b = Int64(p[i + 1]) << 22 | Int64(p[i + 2] >> 1) << 15
            let c = Int64(p[i + 3]) << 7 | Int64(p[i + 4] >> 1)
            return a | b | c
        }

        /// Timestamps are 33 bits and wrap after about 26 hours.
        private func unwrap(_ raw: Int64, track: Track) -> Int64 {
            guard let last = track.lastPTS else {
                track.lastPTS = raw
                return raw
            }
            let value = unwrapNear(raw, reference: last)
            track.lastPTS = value
            return value
        }

        private func unwrapNear(_ raw: Int64, reference: Int64) -> Int64 {
            let wrap: Int64 = 1 << 33
            var value = raw + (reference / wrap) * wrap
            if value - reference > wrap / 2 { value -= wrap }
            if reference - value > wrap / 2 { value += wrap }
            return value
        }

        // MARK: Video

        /// Some servers (Kick's, for one) start a PES packet with the last
        /// bytes of the picture before: everything up to the first start
        /// code still belongs to it. A packet without a time carries on the
        /// picture being gathered.
        private func videoPES(_ track: Track, data: [UInt8], pts: Int64?, dts: Int64?) throws {
            guard let pts else {
                if track.unitPTS != nil { track.unit.append(contentsOf: data) }
                return
            }
            let first = TSRemuxer.firstStartCode(data) ?? data.count
            if track.unitPTS != nil { track.unit.append(contentsOf: data[..<first]) }
            guard first < data.count else { return }
            try finishPicture(track)
            track.unit = Array(data[first...])
            track.unitPTS = pts
            track.unitDTS = dts ?? pts
        }

        private func finishPicture(_ track: Track) throws {
            let data = track.unit
            let pts = track.unitPTS
            track.unit = []
            track.unitPTS = nil
            guard let pts, !data.isEmpty else { return }
            try video(track, data: data, pts: pts, dts: track.unitDTS)
        }

        private func video(_ track: Track, data: [UInt8], pts: Int64, dts: Int64) throws {
            var sample: [UInt8] = []
            sample.reserveCapacity(data.count + 16)
            var isSync = false
            for unit in nalUnits(data) where !unit.isEmpty {
                let head = unit[unit.startIndex]
                let type: UInt8
                if track.codec == .h264 {
                    type = head & 0x1F
                    switch type {
                    case 7, 8:
                        if track.parameterSets[type] == nil { track.parameterSets[type] = Array(unit) }
                        continue
                    case 9: continue
                    case 5: isSync = true
                    default: break
                    }
                } else {
                    type = (head >> 1) & 0x3F
                    switch type {
                    case 32, 33, 34:
                        if track.parameterSets[type] == nil { track.parameterSets[type] = Array(unit) }
                        continue
                    case 35: continue
                    case 16...21: isSync = true
                    default: break
                    }
                }
                let length = UInt32(unit.count)
                sample.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
                sample.append(contentsOf: unit)
            }
            if track.format == nil { track.format = videoFormat(track) }
            guard track.format != nil, !sample.isEmpty else { return }
            if track.firstPTS == nil {
                // A file is written from its first whole picture.
                guard isSync else { return }
                track.firstPTS = pts
            }
            guard !scanning else { return }
            if track.lastDTS == .min, !isSync { return }
            try queue(track, Sample(data: sample, pts: pts, dts: dts, isSync: isSync))
        }

        /// Splits Annex B (`00 00 01` start codes) into units.
        private func nalUnits(_ d: [UInt8]) -> [ArraySlice<UInt8>] {
            var units: [ArraySlice<UInt8>] = []
            var i = 0
            var start = -1
            let n = d.count
            while i + 2 < n {
                if d[i] == 0, d[i + 1] == 0, d[i + 2] == 1 {
                    if start >= 0 {
                        var end = i
                        if end > start, d[end - 1] == 0 { end -= 1 }
                        units.append(d[start..<end])
                    }
                    i += 3
                    start = i
                } else {
                    i += 1
                }
            }
            if start >= 0, start < n { units.append(d[start..<n]) }
            return units
        }

        private func videoFormat(_ track: Track) -> CMFormatDescription? {
            var format: CMFormatDescription?
            if track.codec == .h264 {
                guard let sps = track.parameterSets[7], let pps = track.parameterSets[8] else { return nil }
                let status = sps.withUnsafeBufferPointer { s in
                    pps.withUnsafeBufferPointer { p in
                        let pointers = [s.baseAddress!, p.baseAddress!]
                        let sizes = [sps.count, pps.count]
                        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: pointers,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &format
                        )
                    }
                }
                return status == noErr ? format : nil
            }
            guard let vps = track.parameterSets[32], let sps = track.parameterSets[33], let pps = track.parameterSets[34] else { return nil }
            let status = vps.withUnsafeBufferPointer { v in
                sps.withUnsafeBufferPointer { s in
                    pps.withUnsafeBufferPointer { p in
                        let pointers = [v.baseAddress!, s.baseAddress!, p.baseAddress!]
                        let sizes = [vps.count, sps.count, pps.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: pointers,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &format
                        )
                    }
                }
            }
            return status == noErr ? format : nil
        }

        // MARK: Audio

        private static let sampleRates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

        private func audio(_ track: Track, data: [UInt8], pts: Int64?) throws {
            if track.carry.isEmpty, let pts { track.nextAudioPTS = Double(pts) }
            track.carry.append(contentsOf: data)
            var i = 0
            let c = track.carry
            while i + 7 <= c.count {
                guard c[i] == 0xFF, c[i + 1] & 0xF0 == 0xF0 else {
                    i += 1
                    continue
                }
                let protectionAbsent = c[i + 1] & 0x01 == 1
                let profile = Int(c[i + 2] >> 6) & 0x3
                let rateIndex = Int(c[i + 2] >> 2) & 0xF
                let channels = Int(c[i + 2] & 0x1) << 2 | Int(c[i + 3] >> 6)
                let length = Int(c[i + 3] & 0x3) << 11 | Int(c[i + 4]) << 3 | Int(c[i + 5] >> 5)
                let header = protectionAbsent ? 7 : 9
                guard length > header, rateIndex < Self.sampleRates.count else {
                    i += 1
                    continue
                }
                guard i + length <= c.count else { break }
                if track.format == nil {
                    track.objectType = profile + 1
                    track.sampleRateIndex = rateIndex
                    track.channels = max(1, channels)
                    track.sampleRate = Self.sampleRates[rateIndex]
                    track.format = audioFormat(track)
                }
                let frame = Array(c[(i + header)..<(i + length)])
                let at = track.nextAudioPTS ?? Double(pts ?? 0)
                let framePTS = Int64(at.rounded())
                if track.firstPTS == nil { track.firstPTS = framePTS }
                track.nextAudioPTS = at + 1024 * 90_000 / max(track.sampleRate, 8000)
                if !scanning {
                    try queue(track, Sample(data: frame, pts: framePTS, dts: framePTS, isSync: true))
                }
                i += length
            }
            track.carry = Array(c[i...])
        }

        private func audioFormat(_ track: Track) -> CMFormatDescription? {
            var description = AudioStreamBasicDescription(
                mSampleRate: track.sampleRate,
                mFormatID: kAudioFormatMPEG4AAC,
                mFormatFlags: UInt32(track.objectType),
                mBytesPerPacket: 0,
                mFramesPerPacket: 1024,
                mBytesPerFrame: 0,
                mChannelsPerFrame: UInt32(track.channels),
                mBitsPerChannel: 0,
                mReserved: 0
            )
            let cookie = TSRemuxer.audioCookie(objectType: track.objectType, rateIndex: track.sampleRateIndex, channels: track.channels)
            var format: CMFormatDescription?
            let status = cookie.withUnsafeBufferPointer { bytes in
                CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault,
                    asbd: &description,
                    layoutSize: 0,
                    layout: nil,
                    magicCookieSize: audioCookie ? bytes.count : 0,
                    magicCookie: audioCookie ? bytes.baseAddress : nil,
                    extensions: nil,
                    formatDescriptionOut: &format
                )
            }
            return status == noErr ? format : nil
        }

        // MARK: Writing

        /// Holds each sample until the next one says how long it lasts.
        private func queue(_ track: Track, _ next: Sample) throws {
            var sample = next
            if sample.dts <= track.lastDTS { sample.dts = track.lastDTS + 1 }
            track.lastDTS = sample.dts
            if var previous = track.pending {
                let gap = sample.dts - previous.dts
                previous.duration = gap > 0 && gap < 90_000 * 10 ? gap : track.defaultDuration
                track.queue.append(previous)
            }
            track.pending = sample
            try pump(draining: false)
        }

        /// Hands queued samples to the writer as it takes them. The writer
        /// interleaves the tracks and waits for the one that's behind, so a
        /// track only waits while the other still has samples to give.
        private func pump(draining: Bool) throws {
            guard let writer else { return }
            let list = Array(tracks.values)
            var idle = 0
            while true {
                var progressed = false
                for track in list {
                    guard let input = track.input else { continue }
                    while track.queued > 0, input.isReadyForMoreMediaData {
                        let sample = track.queue[track.queueStart]
                        track.queueStart += 1
                        guard let buffer = makeBuffer(sample, track: track), input.append(buffer) else {
                            throw Failure.writer(writer.error?.localizedDescription ?? "A sample couldn\u{2019}t be written.")
                        }
                        progressed = true
                    }
                    if track.queueStart > 4096 {
                        track.queue.removeFirst(track.queueStart)
                        track.queueStart = 0
                    }
                }
                if writer.status == .failed {
                    throw Failure.writer(writer.error?.localizedDescription ?? "Writing failed.")
                }
                if draining {
                    // A track with nothing left is finished, so the writer
                    // stops waiting for it to interleave the other.
                    for track in list where track.queued == 0 && !track.finished {
                        track.finished = true
                        track.input?.markAsFinished()
                    }
                }
                let waiting = list.contains { $0.queued > 0 && $0.input != nil }
                if !waiting { return }
                if !draining, !progressed {
                    // The writer wants the other track's next samples, which
                    // are further on in the file: read on.
                    return
                }
                if progressed {
                    idle = 0
                } else {
                    idle += 1
                    if idle > 20_000 { throw Failure.writer("The writer stopped taking samples.") }
                    usleep(500)
                }
            }
        }

        private func makeBuffer(_ sample: Sample, track: Track) -> CMSampleBuffer? {
            guard let format = track.format else { return nil }
            var block: CMBlockBuffer?
            let size = sample.data.count
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: size,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: size,
                flags: 0,
                blockBufferOut: &block
            ) == noErr, let block else { return nil }
            let copied = sample.data.withUnsafeBytes { bytes in
                CMBlockBufferReplaceDataBytes(
                    with: bytes.baseAddress!,
                    blockBuffer: block,
                    offsetIntoDestination: 0,
                    dataLength: size
                )
            }
            guard copied == noErr else { return nil }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: max(1, sample.duration), timescale: 90_000),
                presentationTimeStamp: CMTime(value: sample.pts, timescale: 90_000),
                decodeTimeStamp: track.codec == .aac ? .invalid : CMTime(value: sample.dts, timescale: 90_000)
            )
            var sampleSize = size
            var buffer: CMSampleBuffer?
            guard CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: block,
                formatDescription: format,
                sampleCount: 1,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize,
                sampleBufferOut: &buffer
            ) == noErr, let buffer else { return nil }
            if track.codec != .aac, !sample.isSync,
               let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
               CFArrayGetCount(attachments) > 0 {
                let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(
                    dictionary,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
            return buffer
        }
    }
}
