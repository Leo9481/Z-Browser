import AudioToolbox
import AVFoundation
import Photos
import ReplayKit
import SwiftUI
import UIKit

/// Records the browser's own screen into a video in Photos. It can do less
/// work than the system recorder: by default 30 frames a second and a
/// smaller picture (about 720p), so pages stay smooth while it runs. It
/// records only Z-Browser, with the page's sound and, if asked, the
/// microphone; it stops when the app goes to the background.
@MainActor
@Observable
final class ScreenRecording {
    static let shared = ScreenRecording()
    private static let microphoneKey = "screenRecording.microphone"
    private static let resolutionKey = "screenRecording.resolution"
    private static let frameRateKey = "screenRecording.frameRate"
    private static let formatKey = "screenRecording.format"

    /// The video's short side. Screen size records what the screen shows,
    /// pixel for pixel.
    enum Resolution: Int, CaseIterable, Identifiable {
        case p720 = 720, p1080 = 1080, screen = 0
        var id: Int { rawValue }
        var label: String {
            self == .screen ? String(localized: "Screen size") : "\(rawValue)p"
        }
    }

    /// HEVC files are about a third smaller; H.264 plays everywhere.
    enum Format: String, CaseIterable, Identifiable {
        case hevc, h264
        var id: String { rawValue }
        var label: String { self == .hevc ? "HEVC" : "H.264" }
    }

    static let frameRates = [30, 60]

    private(set) var isRecording = false
    /// Waiting for iOS's own "Allow screen recording" question.
    private(set) var isStarting = false
    private(set) var startedAt: Date?
    /// The small stop button over the page.
    var pillOffset: CGSize = .zero
    var includesMicrophone: Bool {
        didSet { UserDefaults.standard.set(includesMicrophone, forKey: Self.microphoneKey) }
    }
    var resolution: Resolution {
        didSet { UserDefaults.standard.set(resolution.rawValue, forKey: Self.resolutionKey) }
    }
    var frameRate: Int {
        didSet { UserDefaults.standard.set(frameRate, forKey: Self.frameRateKey) }
    }
    var format: Format {
        didSet { UserDefaults.standard.set(format.rawValue, forKey: Self.formatKey) }
    }

    /// "720p · 30 fps · HEVC", for the menu.
    var qualitySummary: String {
        "\(resolution.label) · \(frameRate) fps · \(format.label)"
    }

    @ObservationIgnored private var writer: RecordingWriter?

    private init() {
        let defaults = UserDefaults.standard
        includesMicrophone = defaults.bool(forKey: Self.microphoneKey)
        resolution = defaults.object(forKey: Self.resolutionKey) == nil
            ? .p720
            : Resolution(rawValue: defaults.integer(forKey: Self.resolutionKey)) ?? .p720
        frameRate = Self.frameRates.contains(defaults.integer(forKey: Self.frameRateKey))
            ? defaults.integer(forKey: Self.frameRateKey) : 30
        format = defaults.string(forKey: Self.formatKey).flatMap(Format.init(rawValue:)) ?? .hevc
    }

    /// Starts recording. [report] shows a notice when something goes wrong.
    func start(report: @escaping (String) -> Void) {
        guard !isRecording, !isStarting else { return }
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            report(String(localized: "Screen recording isn't available right now. If iOS is recording the screen, stop that first."))
            return
        }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("Z-Browser recording \(UUID().uuidString).mp4")
        let writer = RecordingWriter(
            file: file, microphone: includesMicrophone,
            shortSide: resolution.rawValue, frameRate: frameRate, format: format
        )
        self.writer = writer
        isStarting = true
        recorder.isMicrophoneEnabled = includesMicrophone
        recorder.startCapture(handler: { buffer, type, error in
            guard error == nil else { return }
            writer.append(buffer, type: type)
        }, completionHandler: { error in
            Task { @MainActor in
                self.isStarting = false
                if let error {
                    self.writer = nil
                    writer.discard()
                    let declined = (error as NSError).domain == RPRecordingErrorDomain
                        && (error as NSError).code == RPRecordingErrorCode.userDeclined.rawValue
                    report(declined
                        ? String(localized: "Screen recording wasn't allowed, so nothing was recorded.")
                        : String(localized: "The recording couldn't start: \(error.localizedDescription)"))
                    return
                }
                self.isRecording = true
                self.startedAt = .now
            }
        })
    }

    /// Stops and saves the video to Photos. [report] says how it went.
    func stop(report: @escaping (String) -> Void) {
        guard isRecording, let writer else { return }
        isRecording = false
        startedAt = nil
        self.writer = nil
        // Saving can take a moment; it carries on if the app leaves the screen.
        let task = UIApplication.shared.beginBackgroundTask(withName: "Save screen recording")
        RPScreenRecorder.shared().stopCapture { _ in
            writer.finish { file in
                Task { @MainActor in
                    defer { UIApplication.shared.endBackgroundTask(task) }
                    guard let file else {
                        report(String(localized: "The recording was too short or couldn't be saved."))
                        return
                    }
                    report(await Self.saveToPhotos(file))
                }
            }
        }
    }

    private static func saveToPhotos(_ file: URL) async -> String {
        defer { try? FileManager.default.removeItem(at: file) }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return String(localized: "Z-Browser can't add to Photos, so the recording was lost. Allow it in Settings → Privacy & Security → Photos.")
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: file)
            }
            return String(localized: "Screen recording saved to Photos.")
        } catch {
            return String(localized: "The recording couldn't be saved to Photos: \(error.localizedDescription)")
        }
    }
}

/// Writes ReplayKit's frames and sound into an .mp4. ReplayKit calls it from
/// its own queue; everything here runs on one serial queue of its own.
private final class RecordingWriter: @unchecked Sendable {
    private let file: URL
    private let microphone: Bool
    /// The video's short side in pixels; 0 keeps the screen's own.
    private let shortSide: Int
    private let frameRate: Int
    private let format: ScreenRecording.Format
    private let queue = DispatchQueue(label: "ScreenRecording.writer")
    private var writer: AVAssetWriter?
    private var video: AVAssetWriterInput?
    private var appAudio: AudioTrack?
    private var micAudio: AudioTrack?
    private var lastFrameTime: CMTime?
    private var finished = false

    init(file: URL, microphone: Bool, shortSide: Int, frameRate: Int, format: ScreenRecording.Format) {
        self.file = file
        self.microphone = microphone
        self.shortSide = shortSide
        self.frameRate = frameRate
        self.format = format
    }

    func append(_ buffer: CMSampleBuffer, type: RPSampleBufferType) {
        guard CMSampleBufferDataIsReady(buffer) else { return }
        queue.async { [self] in
            guard !finished else { return }
            switch type {
            case .video: appendVideo(buffer)
            case .audioApp: appendAudio(buffer, to: appAudio)
            case .audioMic: appendAudio(buffer, to: micAudio)
            @unknown default: break
            }
        }
    }

    private func appendVideo(_ buffer: CMSampleBuffer) {
        let time = CMSampleBufferGetPresentationTimeStamp(buffer)
        if writer == nil {
            guard let image = CMSampleBufferGetImageBuffer(buffer) else { return }
            guard setUp(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image),
                        orientation: Self.orientation(of: buffer)) else { return }
            writer?.startSession(atSourceTime: time)
        }
        // The chosen frame rate: frames in between are left out. A little
        // under the exact gap, so a frame that comes early still counts.
        if let last = lastFrameTime,
           CMTimeSubtract(time, last).seconds < 0.9 / Double(frameRate) {
            return
        }
        guard let video, video.isReadyForMoreMediaData else { return }
        if video.append(buffer) { lastFrameTime = time }
    }

    private func appendAudio(_ buffer: CMSampleBuffer, to track: AudioTrack?) {
        // Sound before the first frame has nowhere to go.
        guard lastFrameTime != nil, writer?.status == .writing, let track else { return }
        track.append(buffer)
    }

    private func setUp(width: Int, height: Int, orientation: CGImagePropertyOrientation) -> Bool {
        guard let writer = try? AVAssetWriter(outputURL: file, fileType: .mp4) else { return false }
        let scale = shortSide == 0 ? 1 : min(1, CGFloat(shortSide) / CGFloat(min(width, height)))
        // Even sizes, as the encoder wants.
        let outWidth = Int((CGFloat(width) * scale / 2).rounded()) * 2
        let outHeight = Int((CGFloat(height) * scale / 2).rounded()) * 2
        // About 0.2 bits a pixel per frame for H.264, a third less for HEVC:
        // 720p at 30 fps comes to about 6 Mbit/s.
        let bitsPerPixel = format == .hevc ? 0.13 : 0.2
        let bitRate = Int(Double(outWidth * outHeight * frameRate) * bitsPerPixel)
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitRate,
            AVVideoExpectedSourceFrameRateKey: frameRate,
            AVVideoMaxKeyFrameIntervalKey: frameRate * 2,
        ]
        if format == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: format == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: outWidth,
            AVVideoHeightKey: outHeight,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: compression,
        ])
        video.expectsMediaDataInRealTime = true
        // ReplayKit's frames stay upright for the phone held straight; a
        // sideways phone is turned in the video instead.
        switch orientation {
        case .right: video.transform = CGAffineTransform(rotationAngle: .pi / 2)
        case .left: video.transform = CGAffineTransform(rotationAngle: -.pi / 2)
        case .down: video.transform = CGAffineTransform(rotationAngle: .pi)
        default: break
        }
        guard writer.canAdd(video) else { return false }
        writer.add(video)

        func audioInput(channels: Int) -> AVAssetWriterInput {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: channels == 1 ? 64_000 : 128_000,
            ])
            input.expectsMediaDataInRealTime = true
            return input
        }
        let app = audioInput(channels: 2)
        if writer.canAdd(app) { writer.add(app); appAudio = AudioTrack(app) }
        if microphone {
            let mic = audioInput(channels: 1)
            if writer.canAdd(mic) { writer.add(mic); micAudio = AudioTrack(mic) }
        }
        guard writer.startWriting() else { return false }
        self.writer = writer
        self.video = video
        return true
    }

    private static func orientation(of buffer: CMSampleBuffer) -> CGImagePropertyOrientation {
        guard let number = CMGetAttachment(buffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
              let orientation = CGImagePropertyOrientation(rawValue: number.uint32Value)
        else { return .up }
        return orientation
    }

    /// Closes the file; [done] gets it, or nil when nothing was recorded.
    func finish(_ done: @escaping (URL?) -> Void) {
        queue.async { [self] in
            finished = true
            guard let writer, writer.status == .writing, lastFrameTime != nil else {
                writer?.cancelWriting()
                try? FileManager.default.removeItem(at: file)
                done(nil)
                return
            }
            video?.markAsFinished()
            appAudio?.input.markAsFinished()
            micAudio?.input.markAsFinished()
            writer.finishWriting { [file] in
                done(writer.status == .completed ? file : nil)
            }
        }
    }

    /// Throws the recording away (it never started).
    func discard() {
        queue.async { [self] in
            finished = true
            writer?.cancelWriting()
            try? FileManager.default.removeItem(at: file)
        }
    }
}

/// One sound track of the video. Its sound keeps the format the first sound
/// had: when it changes midway, as when a microphone turns on and iOS
/// switches the sound to another rate or channel count, it is converted
/// back. Handing the writer a new format would stop the whole recording.
private final class AudioTrack {
    let input: AVAssetWriterInput
    private var target: AudioStreamBasicDescription?
    private var targetDescription: CMAudioFormatDescription?
    private var converter: AudioConverterRef?
    private var converterSource: AudioStreamBasicDescription?

    init(_ input: AVAssetWriterInput) { self.input = input }

    deinit {
        if let converter { AudioConverterDispose(converter) }
    }

    func append(_ buffer: CMSampleBuffer) {
        guard input.isReadyForMoreMediaData,
              let description = CMSampleBufferGetFormatDescription(buffer),
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
        else { return }
        guard let target else {
            self.target = format
            targetDescription = description
            input.append(buffer)
            return
        }
        if Self.same(format, target) {
            input.append(buffer)
        } else if let converted = convert(buffer, from: format, to: target) {
            input.append(converted)
        }
    }

    private static func same(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
        a.mSampleRate == b.mSampleRate && a.mFormatID == b.mFormatID && a.mFormatFlags == b.mFormatFlags
            && a.mChannelsPerFrame == b.mChannelsPerFrame && a.mBitsPerChannel == b.mBitsPerChannel
            && a.mBytesPerFrame == b.mBytesPerFrame
    }

    private func convert(
        _ buffer: CMSampleBuffer,
        from source: AudioStreamBasicDescription,
        to target: AudioStreamBasicDescription
    ) -> CMSampleBuffer? {
        guard source.mFormatID == kAudioFormatLinearPCM, target.mFormatID == kAudioFormatLinearPCM,
              target.mBytesPerFrame > 0, source.mSampleRate > 0, let targetDescription
        else { return nil }
        if converterSource.map({ !Self.same($0, source) }) ?? true {
            if let converter { AudioConverterDispose(converter) }
            converter = nil
            var from = source
            var to = target
            var made: AudioConverterRef?
            guard AudioConverterNew(&from, &to, &made) == noErr, let made else { return nil }
            converter = made
            converterSource = source
        }
        guard let converter else { return nil }

        // The sound in, as the converter reads it.
        var size = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            buffer, bufferListSizeNeededOut: &size, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil
        )
        guard size > 0 else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let inList = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            buffer, bufferListSizeNeededOut: nil, bufferListOut: inList, bufferListSize: size,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block
        ) == noErr else { return nil }
        let frames = UInt32(CMSampleBufferGetNumSamples(buffer))

        // Room for the sound out.
        let capacity = Int(Double(frames) * target.mSampleRate / source.mSampleRate) + 64
        let planar = target.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let outList = AudioBufferList.allocate(maximumBuffers: planar ? Int(target.mChannelsPerFrame) : 1)
        defer {
            for item in outList { free(item.mData) }
            free(outList.unsafeMutablePointer)
        }
        for index in 0..<outList.count {
            let bytes = capacity * Int(target.mBytesPerFrame)
            outList[index] = AudioBuffer(
                mNumberChannels: planar ? 1 : target.mChannelsPerFrame,
                mDataByteSize: UInt32(bytes),
                mData: malloc(bytes)
            )
        }

        var feed = ConverterFeed(list: inList, frames: frames)
        var produced = UInt32(capacity)
        // The block holds the sound in; it must live until the converter is done.
        let status = withExtendedLifetime(block) {
            withUnsafeMutablePointer(to: &feed) { pointer in
                AudioConverterFillComplexBuffer(converter, converterInput, pointer, &produced, outList.unsafeMutablePointer, nil)
            }
        }
        guard status == noErr || status == ConverterFeed.empty, produced > 0 else { return nil }
        for index in 0..<outList.count {
            outList[index].mDataByteSize = produced * target.mBytesPerFrame
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(target.mSampleRate)),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(buffer),
            decodeTimeStamp: .invalid
        )
        var out: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: targetDescription,
            sampleCount: CMItemCount(produced), sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &out
        ) == noErr, let out,
            CMSampleBufferSetDataBufferFromAudioBufferList(
                out, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: 0, bufferList: outList.unsafePointer
            ) == noErr
        else { return nil }
        return out
    }
}

/// One buffer of sound handed to the converter, once.
private struct ConverterFeed {
    /// "Nothing more for now": the converter keeps its place for the next buffer.
    static let empty: OSStatus = 0x6E6F_6D72 // 'nomr'
    let list: UnsafeMutablePointer<AudioBufferList>
    let frames: UInt32
    var given = false
}

private let converterInput: AudioConverterComplexInputDataProc = { _, packets, data, _, context in
    guard let feed = context?.assumingMemoryBound(to: ConverterFeed.self) else { return ConverterFeed.empty }
    if feed.pointee.given {
        packets.pointee = 0
        return ConverterFeed.empty
    }
    feed.pointee.given = true
    let source = UnsafeMutableAudioBufferListPointer(feed.pointee.list)
    let destination = UnsafeMutableAudioBufferListPointer(data)
    for index in 0..<min(source.count, destination.count) {
        destination[index] = source[index]
    }
    packets.pointee = feed.pointee.frames
    return noErr
}

/// The record switch in the browser menu, with the microphone choice under
/// it while nothing is recording.
struct ScreenRecordingMenuRows: View {
    @Bindable private var recording = ScreenRecording.shared
    let ink: Color
    /// Starts recording; the menu closes first, so it isn't in the video.
    let onStart: () -> Void
    let onStop: () -> Void

    var body: some View {
        let isOn = recording.isRecording || recording.isStarting
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: isOn ? "record.circle.fill" : "record.circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(recording.isRecording ? Color.red : Color.primary)
                    .frame(width: 24)
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Record screen")
                        .zenFont(16, weight: .medium, design: .rounded)
                    if let startedAt = recording.startedAt {
                        Text(startedAt, style: .timer)
                            .zenFont(13, design: .rounded)
                            .monospacedDigit()
                            .foregroundStyle(Color.primary.opacity(0.6))
                    } else {
                        Text("Only Z-Browser, smoother than iOS's recorder")
                            .zenFont(13, design: .rounded)
                            .foregroundStyle(Color.primary.opacity(0.6))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(get: { isOn }, set: { $0 ? onStart() : onStop() }))
                    .labelsHidden()
                    .tint(.red)
                    .disabled(recording.isStarting)
                    .accessibilityLabel(Text("Record screen"))
            }
            .foregroundStyle(Color.primary)
            .frame(minHeight: 44)

            if !isOn {
                HStack(spacing: 12) {
                    Image(systemName: recording.includesMicrophone ? "mic.fill" : "mic.slash")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 24)
                        .contentTransition(.symbolEffect(.replace))
                    Text("Include microphone")
                        .zenFont(15, weight: .medium, design: .rounded)
                    Spacer(minLength: 8)
                    Toggle("Include microphone", isOn: $recording.includesMicrophone)
                        .labelsHidden()
                        .tint(ink)
                }
                .foregroundStyle(Color.primary)
                .frame(minHeight: 44)

                HStack(spacing: 12) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 24)
                    Text("Quality")
                        .zenFont(15, weight: .medium, design: .rounded)
                    Spacer(minLength: 8)
                    Menu {
                        Picker("Resolution", selection: $recording.resolution) {
                            ForEach(ScreenRecording.Resolution.allCases) { Text(verbatim: $0.label).tag($0) }
                        }
                        .pickerStyle(.inline)
                        Picker("Frame rate", selection: $recording.frameRate) {
                            ForEach(ScreenRecording.frameRates, id: \.self) { Text(verbatim: "\($0) fps").tag($0) }
                        }
                        .pickerStyle(.inline)
                        Picker("Format", selection: $recording.format) {
                            ForEach(ScreenRecording.Format.allCases) { Text(verbatim: $0.label).tag($0) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Text(verbatim: recording.qualitySummary)
                            .zenFont(14, weight: .semibold, design: .rounded)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .accessibilityLabel(Text("Quality"))
                    .accessibilityValue(Text(verbatim: recording.qualitySummary))
                }
                .foregroundStyle(Color.primary)
                .frame(minHeight: 44)
            }
        }
    }
}

/// While recording: a small red button with the time over the page. Tap
/// it to stop; drag it out of the way. It shows in the video too.
struct ScreenRecordingPill: View {
    @Bindable private var recording = ScreenRecording.shared
    var hidden: Bool
    let onStop: () -> Void
    @State private var drag: CGSize = .zero
    @State private var area: CGSize = .zero

    private static let size = CGSize(width: 92, height: 36)
    private static let topInset: CGFloat = 64

    private var isShown: Bool { recording.isRecording && !hidden }

    var body: some View {
        ZStack(alignment: .top) {
            if isShown, let startedAt = recording.startedAt {
                pill(startedAt)
                    .offset(clamped(CGSize(
                        width: recording.pillOffset.width + drag.width,
                        height: recording.pillOffset.height + drag.height
                    )))
                    .padding(.top, Self.topInset)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { area = $0 }
        .animation(.spring(duration: 0.25, bounce: 0), value: isShown)
    }

    private func pill(_ startedAt: Date) -> some View {
        // A tap stops, a drag only moves it: not a Button, which would also
        // fire when a drag ends under the finger.
        HStack(spacing: 6) {
            Image(systemName: "stop.fill")
                .font(.system(size: 11, weight: .bold))
            Text(startedAt, style: .timer)
                .zenFont(14, weight: .semibold, design: .rounded)
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color.red, in: Capsule())
        .shadow(color: .black.opacity(0.2), radius: 8, y: 2)
        .contentShape(Capsule())
        .onTapGesture(perform: onStop)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Stop recording"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, onStop)
        .gesture(
            DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .onChanged { drag = $0.translation }
                .onEnded { value in
                    recording.pillOffset = clamped(CGSize(
                        width: recording.pillOffset.width + value.translation.width,
                        height: recording.pillOffset.height + value.translation.height
                    ))
                    drag = .zero
                }
        )
    }

    /// Keeps the whole pill on screen.
    private func clamped(_ offset: CGSize) -> CGSize {
        guard area.width > 0, area.height > 0 else { return offset }
        let maxX = max(0, (area.width - Self.size.width) / 2 - 8)
        let minY = -Self.topInset + 8
        let maxY = max(minY, area.height - Self.topInset - Self.size.height - 8)
        return CGSize(
            width: min(max(offset.width, -maxX), maxX),
            height: min(max(offset.height, minY), maxY)
        )
    }
}
