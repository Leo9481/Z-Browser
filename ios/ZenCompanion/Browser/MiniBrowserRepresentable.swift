import SwiftUI
import WebKit

/// Settings › Browser › Appearance: whether, sideways on an iPhone, the page
/// runs behind the Dynamic Island, or stops beside it with its own
/// background filling the strips at the sides.
enum SidewaysPageEdges {
    static let key = "browser.sideways.pageBehindIsland"
    static let defaultBehindIsland = true
}

/// A page beside the one on screen while the address bar is being swiped.
struct PeekingPage {
    let webView: WKWebView?
    let shot: UIImage?
    /// The page's own color, for what the web view does not paint.
    let color: UIColor
}

/// Shows the active page's web view. The web view belongs to the page, not to
/// this view: switching pages moves another live web view in, with its
/// scroll position, form text and running scripts untouched.
///
/// During a swipe the neighbours' live web views sit right beside it, past the
/// edges. The whole host follows the finger, so at the end of a swipe the next
/// page is already exactly where it belongs and nothing has to be swapped.
struct MiniBrowserRepresentable: UIViewRepresentable {
    var model: MiniBrowserModel
    /// Height of the floating chrome over the bottom of the page. The page's
    /// layout viewport is pushed up by this much, so its bottom-most content
    /// and fixed banners stay clear of the glass. Zero while the bar is away.
    var bottomClearance: CGFloat = 0
    /// Whether the page may be pulled to refresh right now. The reader, the
    /// address editor and the error panel take the pull away.
    var pullToRefreshAllowed = true
    var previous: PeekingPage?
    var next: PeekingPage?
    /// The current page's color while it is sliding; nil while it sits still.
    var slidingColor: UIColor?
    /// How far above the host the screen goes on: each sliding page brings its
    /// color for the status bar along.
    var topOverflow: CGFloat = 0
    /// The same for the current page, which loses the strip on its way into
    /// its card: a card is the page alone.
    var currentTopOverflow: CGFloat = 0
    /// Rounded like the screen while the page slides off towards a new one.
    var cornerRadius: CGFloat = 0
    /// While the page flies as a card, with no strip above it, the host
    /// clips its own top corners to this curve.
    var topCornerRadius: CGFloat = 0
    var clipsTop = false
    /// The share of the page's height that shows, from its top, while it
    /// flies to a card shorter than itself; 1 otherwise.
    var visibleShare: CGFloat = 1
    /// Fullscreen: the page's back and forward swipes are off, and a swipe in
    /// from the right edge (top half) calls `onEdgeSwipe` instead; one from
    /// the left edge calls `onLeftEdgeSwipe`.
    var fullscreen = false
    /// The page reaches past the host's sides into the window's safe area.
    var reachesSides = false
    /// While reaching: the page's content goes behind the Dynamic Island too,
    /// instead of keeping clear of it.
    var behindIsland = true
    /// The strips' colour, read from the page's sides; WebKit's own page
    /// background until the page has answered.
    var sideColor: UIColor?
    var onEdgeSwipe: () -> Void = {}
    var onLeftEdgeSwipe: () -> Void = {}

    func makeUIView(context: Context) -> PageHostView {
        let host = PageHostView()
        let edge = UIScreenEdgePanGestureRecognizer(
            target: context.coordinator,
            action: #selector(EdgeSwipeCoordinator.swiped(_:))
        )
        edge.edges = .right
        edge.delegate = context.coordinator
        edge.isEnabled = false
        host.addGestureRecognizer(edge)
        context.coordinator.recognizer = edge
        let leftEdge = UIScreenEdgePanGestureRecognizer(
            target: context.coordinator,
            action: #selector(EdgeSwipeCoordinator.swiped(_:))
        )
        leftEdge.edges = .left
        leftEdge.delegate = context.coordinator
        leftEdge.isEnabled = false
        host.addGestureRecognizer(leftEdge)
        context.coordinator.leftRecognizer = leftEdge
        return host
    }

    func makeCoordinator() -> EdgeSwipeCoordinator { EdgeSwipeCoordinator() }

    func updateUIView(_ host: PageHostView, context: Context) {
        // The window's width class, read where SwiftUI hands it to UIKit: it
        // changes as an iPad goes into Split View or an iPhone Duo opens.
        let wide = context.environment.horizontalSizeClass == .regular
        if model.windowIsWide != wide { model.windowIsWide = wide }
        context.coordinator.onSwipe = onEdgeSwipe
        context.coordinator.onLeftSwipe = onLeftEdgeSwipe
        context.coordinator.recognizer?.isEnabled = fullscreen
        context.coordinator.leftRecognizer?.isEnabled = fullscreen
        host.setReachesSides(reachesSides, behindIsland: behindIsland)
        host.setSideColor(sideColor)
        host.show(
            current: model.webView,
            previous: previous,
            next: next,
            slidingColor: slidingColor,
            topOverflow: topOverflow
        )
        // Carried by the SwiftUI animation that changed it, so the corners
        // round, and the strip goes, in step with the page shrinking into its card.
        if #available(iOS 18.0, *) {
            context.animate {
                host.setCornerRadius(cornerRadius)
                host.setTopClip(clipsTop ? topCornerRadius : nil)
                host.setCurrentTopOverflow(currentTopOverflow)
                host.setVisibleShare(visibleShare, cornerRadius: cornerRadius)
            }
        } else {
            host.setCornerRadius(cornerRadius)
            host.setTopClip(clipsTop ? topCornerRadius : nil)
            host.setCurrentTopOverflow(currentTopOverflow)
            host.setVisibleShare(visibleShare, cornerRadius: cornerRadius)
        }
        for peek in [previous, next] {
            let view = peek?.webView as? MiniBrowserWebView
            view?.setBottomClearance(bottomClearance)
            view?.setPullToRefreshAllowed(pullToRefreshAllowed)
        }
        guard let webView = model.webView as? MiniBrowserWebView else { return }
        if !webView.isUserInteractionEnabled {
            webView.isUserInteractionEnabled = true
        }
        webView.setBottomClearance(bottomClearance)
        webView.setPullToRefreshAllowed(pullToRefreshAllowed)
        if webView.allowsBackForwardNavigationGestures == fullscreen {
            webView.allowsBackForwardNavigationGestures = !fullscreen
        }
        model.applyWebpagePreferences()
        model.applyPageZoom()
    }

    static func dismantleUIView(_ host: PageHostView, coordinator: EdgeSwipeCoordinator) {
        coordinator.recognizer?.isEnabled = false
        host.setVisibleShare(1, cornerRadius: 0)
        host.show(current: nil, previous: nil, next: nil, slidingColor: nil, topOverflow: 0)
        host.setCornerRadius(0)
        host.setTopClip(nil)
        host.setCurrentTopOverflow(0)
    }
}

/// Holds the web view on screen and, during a swipe, its neighbours. All of
/// them are direct subviews: finishing a swipe only changes frames, so the
/// incoming page never leaves the view tree and cannot flash.
final class PageHostView: UIView {
    /// Space between two pages while they slide past each other.
    static let pageGap: CGFloat = 12

    private var current: WKWebView?
    private var previousPeek: PeekingPage?
    private var nextPeek: PeekingPage?
    private let previousShot = UIImageView()
    private let nextShot = UIImageView()
    /// Each page's color, from the top of the screen to the bottom. A page is
    /// a whole screen while it slides, not just the part the web view fills.
    private let currentBacking = UIView()
    private let previousBacking = UIView()
    private let nextBacking = UIView()
    private var topOverflow: CGFloat = 0
    private var currentTopOverflow: CGFloat = 0
    private var reachesSides = false
    private var behindIsland = true
    /// Sideways, with the page kept clear of the Dynamic Island: the strips
    /// beside it, in the colour WebKit gives the page's own background (what
    /// Safari paints there).
    private let leadingStrip = UIView()
    private let trailingStrip = UIView()
    private var sideColorObservation: NSKeyValueObservation?
    /// What the page answered for its sides; nil falls back to WebKit's.
    private var pageSideColor: UIColor?
    private var webKitSideColor: UIColor?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        for strip in [leadingStrip, trailingStrip] {
            strip.isHidden = true
            strip.isUserInteractionEnabled = false
            addSubview(strip)
        }
        for backing in [currentBacking, previousBacking, nextBacking] {
            backing.isHidden = true
            addSubview(backing)
        }
        for shot in [previousShot, nextShot] {
            shot.contentMode = .scaleAspectFill
            shot.clipsToBounds = true
            shot.isHidden = true
            addSubview(shot)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(
        current: WKWebView?,
        previous: PeekingPage?,
        next: PeekingPage?,
        slidingColor: UIColor?,
        topOverflow: CGFloat
    ) {
        let wanted = [current, previous?.webView, next?.webView].compactMap { $0 }
        for view in subviews where view is WKWebView && !wanted.contains(where: { $0 === view }) {
            view.removeFromSuperview()
        }
        // A page in WebKit's own fullscreen (an iPad's YouTube) lives in
        // WebKit's fullscreen window until it comes back by itself: pulling it
        // back here left that window black.
        for view in wanted where view.superview !== self && !Self.isInPageFullscreen(view) {
            view.autoresizingMask = []
            addSubview(view)
        }
        if self.current !== current { watchSideColor(of: current) }
        self.current = current
        previousPeek = previous
        nextPeek = next
        self.topOverflow = topOverflow
        currentBacking.backgroundColor = slidingColor
        currentBacking.isHidden = slidingColor == nil
        previousBacking.backgroundColor = previous?.color
        previousBacking.isHidden = previous == nil
        nextBacking.backgroundColor = next?.color
        nextBacking.isHidden = next == nil
        previousShot.image = previous?.shot
        nextShot.image = next?.shot
        previousShot.isHidden = previous?.shot == nil
        nextShot.isHidden = next?.shot == nil
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// The backing carries the top corners, which sit above the web view; the
    /// web view rounds only the bottom ones. It keeps masking at zero, so the
    /// corners can still animate on their way back to square.
    func setCornerRadius(_ radius: CGFloat) {
        currentBacking.layer.cornerRadius = radius
        currentBacking.layer.cornerCurve = .continuous
        current?.layer.cornerCurve = .continuous
        current?.layer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        current?.layer.masksToBounds = true
        current?.layer.cornerRadius = radius
    }

    /// A flying page has no strip above it, so the host rounds its top
    /// corners itself; nil lets the page and its neighbours reach past it again.
    func setTopClip(_ radius: CGFloat?) {
        layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        layer.cornerCurve = .continuous
        layer.cornerRadius = radius ?? 0
        clipsToBounds = radius != nil
    }

    /// Crops the page from the bottom while it flies to a card shorter than
    /// itself, with the card's rounded bottom corners. A mask only for the
    /// flight: a page at rest has none, so scrolling never pays for one.
    func setVisibleShare(_ share: CGFloat, cornerRadius: CGFloat) {
        guard share < 0.999 else {
            if mask != nil { mask = nil }
            return
        }
        if mask !== cropMask {
            cropMask.backgroundColor = .black
            cropMask.layer.cornerCurve = .continuous
            cropMask.layer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            cropMask.frame = bounds
            mask = cropMask
        }
        cropMask.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height * share)
        cropMask.layer.cornerRadius = cornerRadius
    }

    private let cropMask = UIView()

    /// How far the current page's color reaches up into the status bar.
    /// Called inside the SwiftUI animation, so the strip shrinks with the page.
    func setCurrentTopOverflow(_ overflow: CGFloat) {
        guard overflow != currentTopOverflow else { return }
        currentTopOverflow = overflow
        currentBacking.frame = Self.screen(bounds, overflow: overflow)
    }

    /// The strips follow the page's background as it changes: a new page,
    /// or a site that switches to its dark look.
    private func watchSideColor(of webView: WKWebView?) {
        sideColorObservation = webView?.observe(\.underPageBackgroundColor, options: [.initial, .new]) { [weak self] webView, _ in
            let color = webView.underPageBackgroundColor
            DispatchQueue.main.async {
                self?.webKitSideColor = color
                self?.paintStrips()
            }
        }
    }

    func setSideColor(_ color: UIColor?) {
        guard pageSideColor != color else { return }
        pageSideColor = color
        paintStrips()
    }

    private func paintStrips() {
        let color = pageSideColor ?? webKitSideColor
        leadingStrip.backgroundColor = color
        trailingStrip.backgroundColor = color
    }

    /// WebKit has taken the page into its own fullscreen window, or is on
    /// its way in or out: its place and size are WebKit's meanwhile.
    static func isInPageFullscreen(_ webView: WKWebView) -> Bool {
        webView.fullscreenState != .notInFullscreen
    }

    private static func screen(_ bounds: CGRect, overflow: CGFloat) -> CGRect {
        CGRect(x: 0, y: -overflow, width: bounds.width, height: bounds.height + overflow)
    }

    /// Sideways, at rest: the page reaches out to the screen's edges, past
    /// the safe area the host stays inside. Behind the Dynamic Island the web
    /// view itself does; otherwise it keeps its place, and two strips in the
    /// page's own background fill the sides.
    func setReachesSides(_ reaches: Bool, behindIsland: Bool) {
        guard reaches != reachesSides || behindIsland != self.behindIsland else { return }
        reachesSides = reaches
        self.behindIsland = behindIsland
        setNeedsLayout()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        if reachesSides { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let sides = reachesSides ? (window?.safeAreaInsets ?? .zero) : .zero
        let widens = behindIsland ? sides : .zero
        if let current, !Self.isInPageFullscreen(current) {
            current.frame = CGRect(
                x: -widens.left,
                y: 0,
                width: bounds.width + widens.left + widens.right,
                height: bounds.height
            )
        }
        let strips = behindIsland || current == nil ? .zero : sides
        leadingStrip.frame = CGRect(x: -strips.left, y: 0, width: strips.left, height: bounds.height)
        trailingStrip.frame = CGRect(x: bounds.width, y: 0, width: strips.right, height: bounds.height)
        leadingStrip.isHidden = strips.left <= 0
        trailingStrip.isHidden = strips.right <= 0
        // The neighbours keep the host's width: the swipe moves the host by
        // exactly one of them, so the next page lands where the current one is.
        let step = bounds.width + Self.pageGap
        previousPeek?.webView?.frame = bounds.offsetBy(dx: -step, dy: 0)
        nextPeek?.webView?.frame = bounds.offsetBy(dx: step, dy: 0)
        let screen = Self.screen(bounds, overflow: topOverflow)
        currentBacking.frame = Self.screen(bounds, overflow: currentTopOverflow)
        previousBacking.frame = screen.offsetBy(dx: -step, dy: 0)
        nextBacking.frame = screen.offsetBy(dx: step, dy: 0)
        // Under the live page, which paints over it once it has loaded. Sized
        // by its own proportions, so the picture is not cropped from the top.
        for (shot, dx) in [(previousShot, -step), (nextShot, step)] {
            let ratio = shot.image.map { $0.size.height / max($0.size.width, 1) } ?? 0
            shot.frame = CGRect(x: dx, y: 0, width: bounds.width, height: bounds.width * ratio)
        }
    }
}

/// Tap catcher above the page while the menu is open. A plain UIKit view,
/// removed with the menu, so it cannot leave a SwiftUI gesture on the web view.
struct PageDismissScrim: UIViewRepresentable {
    var onTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTap: onTap)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = true
        view.accessibilityTraits = .button
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped))
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTap = onTap
    }

    final class Coordinator: NSObject {
        var onTap: () -> Void

        init(onTap: @escaping () -> Void) {
            self.onTap = onTap
        }

        @objc func tapped() {
            onTap()
        }
    }
}

// MARK: - Color Parsing Helpers

extension Color {
    init?(hex: String) {
        var hexSanitized = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        hexSanitized = hexSanitized.replacingOccurrences(of: "#", with: "")

        var rgb: UInt64 = 0
        guard Scanner(string: hexSanitized).scanHexInt64(&rgb) else { return nil }

        let length = hexSanitized.count
        guard length == 6 || length == 8 || length == 3 else { return nil }

        if length == 6 {
            let r = Double((rgb & 0xFF0000) >> 16) / 255.0
            let g = Double((rgb & 0x00FF00) >> 8) / 255.0
            let b = Double(rgb & 0x0000FF) / 255.0
            self.init(red: r, green: g, blue: b)
        } else if length == 8 {
            let r = Double((rgb & 0xFF000000) >> 24) / 255.0
            let g = Double((rgb & 0x00FF0000) >> 16) / 255.0
            let b = Double((rgb & 0x0000FF00) >> 8) / 255.0
            let a = Double(rgb & 0x000000FF) / 255.0
            self.init(red: r, green: g, blue: b, opacity: a)
        } else {
            let r = Double((rgb & 0xF00) >> 8) / 15.0
            let g = Double((rgb & 0x0F0) >> 4) / 15.0
            let b = Double(rgb & 0x00F) / 15.0
            self.init(red: r, green: g, blue: b)
        }
    }

    init?(cssRGB: String) {
        let pattern = "rgba?\\(\\s*([0-9.]+)\\s*,\\s*([0-9.]+)\\s*,\\s*([0-9.]+)(?:\\s*,\\s*([0-9.]+))?\\s*\\)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: cssRGB, options: [], range: NSRange(location: 0, length: cssRGB.utf16.count)) else {
            return nil
        }
        guard let rRange = Range(match.range(at: 1), in: cssRGB),
              let gRange = Range(match.range(at: 2), in: cssRGB),
              let bRange = Range(match.range(at: 3), in: cssRGB),
              let r = Double(cssRGB[rRange]),
              let g = Double(cssRGB[gRange]),
              let b = Double(cssRGB[bRange]) else {
            return nil
        }
        var a = 1.0
        if match.numberOfRanges > 4, let aRange = Range(match.range(at: 4), in: cssRGB), let parsedA = Double(cssRGB[aRange]) {
            a = parsedA
        }
        self.init(red: r / 255.0, green: g / 255.0, blue: b / 255.0, opacity: a)
    }
}

/// The fullscreen edge swipe: a swipe in from the right edge, in the top half
/// of the page, brings the exit button back. An edge pan only starts at the
/// edge, so taps and scrolling anywhere on the page pass through untouched.
@MainActor
final class EdgeSwipeCoordinator: NSObject, UIGestureRecognizerDelegate {
    weak var recognizer: UIScreenEdgePanGestureRecognizer?
    weak var leftRecognizer: UIScreenEdgePanGestureRecognizer?
    var onSwipe: () -> Void = {}
    var onLeftSwipe: () -> Void = {}

    @objc func swiped(_ recognizer: UIScreenEdgePanGestureRecognizer) {
        guard recognizer.state == .began else { return }
        if recognizer.edges == .left { onLeftSwipe() } else { onSwipe() }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let view = gestureRecognizer.view else { return false }
        return gestureRecognizer.location(in: view).y < view.bounds.height / 2
    }

    /// The page keeps scrolling while the edge is pulled.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}
