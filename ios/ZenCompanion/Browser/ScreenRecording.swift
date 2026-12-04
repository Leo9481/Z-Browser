import AVFoundation
import Photos
import ReplayKit
import SwiftUI
import UIKit

/// Records the browser's own screen into a video in Photos. It does less
/// work than the system recorder: 30 frames a second and a smaller picture
/// (about 720p), so pages stay smooth while it runs. It records only
/// Z-Browser, with the page's sound and, if asked, the microphone; it stops
/// when the app goes to the background.
@MainActor
@Observable
final class ScreenRecording {
    static let shared = ScreenRecording()
    private static let microphoneKey = "screenRecording.microphone"

    private(set) var isRecording = false
    /// Waiting for iOS's own "Allow screen recording" question.
    private(set) var isStarting = false
    private(set) var startedAt: Date?
    /// The small stop button over the page.
    var pillOffset: CGSize = .zero
    var includesMicrophone: Bool {
        didSet { UserDefaults.standard.set(includesMicrophone, forKey: Self.microphoneKey) }
    }

    @ObservationIgnored private var writer: RecordingWriter?

    private init() {
        includesMicrophone = UserDefaults.standard.bool(forKey: Self.microphoneKey)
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
        let writer = RecordingWriter(file: file, microphone: includesMicrophone)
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
    /// About 720p: the short side of the video, in pixels.
    private static let shortSide: CGFloat = 720
    private static let frameInterval = CMTime(value: 1, timescale: 30)

    private let file: URL
    private let microphone: Bool
    private let queue = DispatchQueue(label: "ScreenRecording.writer")
    private var writer: AVAssetWriter?
    private var video: AVAssetWriterInput?
    private var appAudio: AVAssetWriterInput?
    private var micAudio: AVAssetWriterInput?
    private var lastFrameTime: CMTime?
    private var finished = false

    init(file: URL, microphone: Bool) {
        self.file = file
        self.microphone = microphone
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
        // 30 frames a second: the frames in between are left out.
        if let last = lastFrameTime,
           CMTimeCompare(CMTimeSubtract(time, last), CMTime(value: 30, timescale: 1000)) < 0 {
            return
        }
        guard let video, video.isReadyForMoreMediaData else { return }
        if video.append(buffer) { lastFrameTime = time }
    }

    private func appendAudio(_ buffer: CMSampleBuffer, to input: AVAssetWriterInput?) {
        // Sound before the first frame has nowhere to go.
        guard lastFrameTime != nil, let input, input.isReadyForMoreMediaData else { return }
        input.append(buffer)
    }

    private func setUp(width: Int, height: Int, orientation: CGImagePropertyOrientation) -> Bool {
        guard let writer = try? AVAssetWriter(outputURL: file, fileType: .mp4) else { return false }
        let scale = min(1, Self.shortSide / CGFloat(min(width, height)))
        // Even sizes, as the encoder wants.
        let outWidth = Int((CGFloat(width) * scale / 2).rounded()) * 2
        let outHeight = Int((CGFloat(height) * scale / 2).rounded()) * 2
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outWidth,
            AVVideoHeightKey: outHeight,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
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
        if writer.canAdd(app) { writer.add(app); appAudio = app }
        if microphone {
            let mic = audioInput(channels: 1)
            if writer.canAdd(mic) { writer.add(mic); micAudio = mic }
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
            appAudio?.markAsFinished()
            micAudio?.markAsFinished()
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
