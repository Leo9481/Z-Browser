import AVFoundation
import Observation
import SwiftUI
import WebKit

/// The back camera's flash for web video calls. Call sites rarely offer it,
/// and while a page has the camera the system's flashlight is greyed out.
///
/// The page's own camera track turns it on (`torch`, where WebKit has it);
/// otherwise the camera itself, through AVFoundation. Either way only while
/// the back camera is in use.
@MainActor
@Observable
final class BackFlash {
    static let shared = BackFlash()

    /// The small button over the page.
    var showsPill = false
    /// Where the button was dragged to, from its home spot.
    var pillOffset: CGSize = .zero

    private init() {}

    /// Turns the flash on or off for the page in [model].
    func set(_ on: Bool, for model: MiniBrowserModel) {
        guard model.isUsingCamera else {
            if on {
                model.showNotice(
                    String(localized: "The flash works while a call uses the back camera."),
                    symbol: "flashlight.off.fill"
                )
            }
            model.backFlashOn = false
            return
        }
        guard let webView = model.webView else { return }
        model.backFlashOn = on
        Task {
            let answer = await Self.askPage(webView, on: on)
            if answer == "ok" { return }
            if answer == "front" {
                Self.setCameraTorch(false)
                if on {
                    model.backFlashOn = false
                    model.showNotice(
                        String(localized: "Switch to the back camera to use the flash."),
                        symbol: "camera.rotate"
                    )
                }
                return
            }
            // The page's track has no torch: the camera itself.
            if !Self.setCameraTorch(on), on {
                model.backFlashOn = false
                model.showNotice(
                    String(localized: "The flash can't be turned on right now."),
                    symbol: "flashlight.off.fill"
                )
            }
        }
    }

    /// The page's camera stopped: so did its flash.
    func cameraStopped(for model: MiniBrowserModel) {
        guard model.backFlashOn else { return }
        model.backFlashOn = false
        Self.setCameraTorch(false)
    }

    // MARK: Page

    static let script = """
    (function () {
      if (window.__zbFlash) return;
      var media = navigator.mediaDevices;
      if (!media || !media.getUserMedia) return;
      var tracks = [];
      Object.defineProperty(window, '__zbFlash', { value: tracks, enumerable: false });
      var original = media.getUserMedia;
      media.getUserMedia = function getUserMedia() {
        return original.apply(this, arguments).then(function (stream) {
          stream.getVideoTracks().forEach(function (track) { tracks.push(track); });
          return stream;
        });
      };
    })();
    """

    static func addScript(to controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(
            source: script,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        ))
    }

    /// "ok": done by the page's track. "front": only the front camera is on.
    /// Anything else: the track can't, try the camera.
    private static func askPage(_ webView: WKWebView, on: Bool) async -> String {
        let body = """
        var tracks = (window.__zbFlash || []).filter(function (t) { return t.readyState === 'live'; });
        if (!tracks.length) return 'none';
        var done = false, back = false, front = false;
        for (var i = 0; i < tracks.length; i++) {
          var track = tracks[i];
          var settings = track.getSettings ? track.getSettings() : {};
          if (settings.facingMode === 'user') { front = true; continue; }
          if (settings.facingMode === 'environment') back = true;
          var caps = track.getCapabilities ? track.getCapabilities() : {};
          if (!caps.torch) continue;
          try {
            await track.applyConstraints({ advanced: [{ torch: on }] });
            done = true;
          } catch (e) {}
        }
        if (done) return 'ok';
        if (front && !back) return 'front';
        return 'none';
        """
        let result = try? await webView.callAsyncJavaScript(body, arguments: ["on": on], in: nil, contentWorld: .page)
        return result as? String ?? "none"
    }

    // MARK: Camera

    @discardableResult
    private static func setCameraTorch(_ on: Bool) -> Bool {
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              camera.hasTorch else { return false }
        if on, !camera.isTorchAvailable { return false }
        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            if on {
                try camera.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
            } else {
                camera.torchMode = .off
            }
            return true
        } catch {
            return false
        }
    }
}

/// The flash's row in the page menu.
struct BackFlashMenuRow: View {
    let model: MiniBrowserModel
    let ink: Color
    /// Shows the flash as a button on the page; the menu closes.
    let onPopOut: () -> Void

    var body: some View {
        // Read here, so the switch always shows the flash as it is.
        let isOn = model.backFlashOn
        HStack(spacing: 12) {
            Image(systemName: isOn ? "flashlight.on.fill" : "flashlight.off.fill")
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 24)
                .contentTransition(.symbolEffect(.replace))
            VStack(alignment: .leading, spacing: 2) {
                Text("Back flash")
                    .zenFont(16, weight: .medium, design: .rounded)
                if !model.isUsingCamera {
                    Text("While a call uses the back camera")
                        .zenFont(13, design: .rounded)
                        .foregroundStyle(Color.primary.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Button(action: onPopOut) {
                Image(systemName: "pip.exit")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Show the flash button on the page"))
            Toggle("", isOn: Binding(get: { isOn }, set: { BackFlash.shared.set($0, for: model) }))
                .labelsHidden()
                .tint(ink)
                .accessibilityLabel(Text("Back flash"))
        }
        .foregroundStyle(Color.primary)
        .frame(minHeight: 44)
    }
}

/// The flash as a small button over the page: white when on, dark when off.
/// Drag it anywhere; × puts it away.
struct BackFlashPill: View {
    @Bindable private var flash = BackFlash.shared
    let model: MiniBrowserModel?
    var hidden: Bool
    @State private var drag: CGSize = .zero
    @State private var area: CGSize = .zero

    private static let size = CGSize(width: 84, height: 44)
    private static let topInset: CGFloat = 120

    private var isShown: Bool { flash.showsPill && !hidden && model != nil }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if isShown, let model {
                pill(model)
                    .offset(clamped(CGSize(
                        width: flash.pillOffset.width + drag.width,
                        height: flash.pillOffset.height + drag.height
                    )))
                    .padding(.top, Self.topInset)
                    .padding(.trailing, 16)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { area = $0 }
        .animation(.spring(duration: 0.25, bounce: 0), value: isShown)
    }

    private func pill(_ model: MiniBrowserModel) -> some View {
        let isOn = model.backFlashOn
        return HStack(spacing: 2) {
            Button {
                BackFlash.shared.set(!isOn, for: model)
            } label: {
                Image(systemName: isOn ? "flashlight.on.fill" : "flashlight.off.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isOn ? Color.black : Color.white)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 36, height: 36)
                    .background(isOn ? Color.white : Color.black.opacity(0.75), in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(isOn ? 0 : 0.25), lineWidth: 0.5))
                    .shadow(color: isOn ? .white.opacity(0.6) : .clear, radius: 8)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .sensoryFeedback(.impact(weight: .light), trigger: isOn)
            .animation(.spring(duration: 0.25, bounce: 0.2), value: isOn)
            .accessibilityLabel(Text("Back flash"))
            .accessibilityValue(isOn ? Text("On") : Text("Off"))

            Button {
                flash.showsPill = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.primary.opacity(0.7))
                    .frame(width: 22, height: 22)
                    .background(Color.primary.opacity(0.1), in: Circle())
                    .frame(width: 32, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Hide the flash button"))
        }
        .padding(.leading, 4)
        .padding(.trailing, 2)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 3)
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .onChanged { drag = $0.translation }
                .onEnded { value in
                    flash.pillOffset = clamped(CGSize(
                        width: flash.pillOffset.width + value.translation.width,
                        height: flash.pillOffset.height + value.translation.height
                    ))
                    drag = .zero
                }
        )
    }

    /// Keeps the whole button on screen. Its home is the top trailing corner.
    private func clamped(_ offset: CGSize) -> CGSize {
        guard area.width > 0, area.height > 0 else { return offset }
        let minX = -(area.width - Self.size.width - 32)
        let minY = -Self.topInset + 8
        let maxY = max(minY, area.height - Self.topInset - Self.size.height - 8)
        return CGSize(
            width: min(max(offset.width, min(0, minX)), 8),
            height: min(max(offset.height, minY), maxY)
        )
    }
}
