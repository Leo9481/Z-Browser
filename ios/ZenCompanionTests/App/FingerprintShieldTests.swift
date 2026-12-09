import JavaScriptCore
import XCTest

@testable import ZenCompanion

/// Runs the real shield script in JavaScriptCore, with small stand-ins for
/// the WebKit objects it changes.
final class FingerprintShieldTests: XCTestCase {
    private static let stubs = """
    var window = this;
    var location = { hostname: HOST, origin: 'https://' + HOST, ancestorOrigins: [] };
    function WebGLRenderingContext() {}
    WebGLRenderingContext.prototype.getExtension = function getExtension(name) { return { name: name }; };
    WebGLRenderingContext.prototype.getParameter = function getParameter(p) { return 'Apple GPU'; };
    WebGLRenderingContext.prototype.getSupportedExtensions = function getSupportedExtensions() {
      return ['OES_texture_float', 'WEBGL_debug_renderer_info'];
    };
    function AudioBuffer(length) { this.data = new Float32Array(length); }
    AudioBuffer.prototype.getChannelData = function getChannelData(channel) { return this.data; };
    var lastConfig = null;
    // Like WebKit's: a property that can be replaced, not a declaration.
    this.RTCPeerConnection = function RTCPeerConnection(config) { lastConfig = config; };
    RTCPeerConnection.prototype.setConfiguration = function setConfiguration(config) { lastConfig = config; };
    function Navigator() {}
    Object.defineProperty(Navigator.prototype, 'hardwareConcurrency', {
      get: function hardwareConcurrency() { return 6; }, configurable: true, enumerable: true
    });
    var navigator = new Navigator();
    """

    private func context(
        host: String = "a.example", key: UInt32 = 7, addsNoise: Bool = true,
        sendsSignals: Bool = false, blocksWebRTC: Bool = false, timeZone: String? = nil
    ) -> JSContext {
        let context = JSContext()!
        context.exceptionHandler = { _, exception in
            XCTFail("JavaScript error: \(exception?.toString() ?? "?")")
        }
        context.setObject(host, forKeyedSubscript: "HOST" as NSString)
        context.evaluateScript(Self.stubs)
        let settings = FingerprintShield.Settings(
            addsNoise: addsNoise, sendsSignals: sendsSignals, blocksWebRTC: blocksWebRTC, timeZone: timeZone
        )
        context.evaluateScript(FingerprintShield.source(key: key, settings: settings))
        return context
    }

    private func samples(_ context: JSContext) -> [Double] {
        context.evaluateScript("Array.from(new AudioBuffer(1000).getChannelData(0)).slice(0, 50)")
            .toArray().compactMap { ($0 as? NSNumber)?.doubleValue }
    }

    func testSourceFillsInItsSettings() {
        let source = FingerprintShield.source(key: 42, settings: .init(addsNoise: true, blocksWebRTC: true, timeZone: "Europe/Vienna"))
        XCTAssertFalse(source.contains("__ZB_"))
        XCTAssertTrue(source.contains("var KEY = 42;"))
        XCTAssertTrue(source.contains("var ADD_NOISE = true;"))
        XCTAssertTrue(source.contains("var BLOCK_RTC = true;"))
        XCTAssertTrue(source.contains(#"var TIME_ZONE = "Europe\/Vienna";"#) || source.contains(#"var TIME_ZONE = "Europe/Vienna";"#))
        let plain = FingerprintShield.source(key: 1, settings: .init())
        XCTAssertTrue(plain.contains("var ADD_NOISE = false;"), "the extra noise is off by default")
        XCTAssertTrue(plain.contains("var BLOCK_RTC = false;"))
        XCTAssertTrue(plain.contains("var TIME_ZONE = null;"))
        XCTAssertTrue(plain.contains("var SIGNALS = false;"), "the privacy signals are off by default")
    }

    // MARK: - Privacy signals

    func testSignalsWhenChosen() {
        let context = context(sendsSignals: true)
        XCTAssertEqual(context.evaluateScript("navigator.doNotTrack").toString(), "1")
        XCTAssertTrue(context.evaluateScript("navigator.globalPrivacyControl === true").toBool())
        XCTAssertEqual(context.evaluateScript("navigator.hardwareConcurrency").toInt32(), Int32(FingerprintShield.reportedCores))
        // The added getters read like the browser's own.
        let text = context.evaluateScript(
            "Function.prototype.toString.call(Object.getOwnPropertyDescriptor(Navigator.prototype, 'doNotTrack').get)"
        ).toString() ?? ""
        XCTAssertTrue(text.hasPrefix("function doNotTrack("), text)
        XCTAssertEqual(context.evaluateScript(
            "Object.getOwnPropertyDescriptor(Navigator.prototype, 'globalPrivacyControl').get.name"
        ).toString(), "get globalPrivacyControl")
    }

    func testNoSignalsByDefault() {
        let context = context()
        XCTAssertFalse(context.evaluateScript("'doNotTrack' in navigator").toBool())
        XCTAssertFalse(context.evaluateScript("'globalPrivacyControl' in navigator").toBool())
        XCTAssertEqual(context.evaluateScript("navigator.hardwareConcurrency").toInt32(), 6)
    }

    func testHidesTheGraphicsChipName() {
        let context = context()
        XCTAssertTrue(context.evaluateScript("new WebGLRenderingContext().getExtension('WEBGL_debug_renderer_info') === null").toBool())
        XCTAssertTrue(context.evaluateScript("new WebGLRenderingContext().getParameter(0x9246) === null").toBool())
        XCTAssertEqual(context.evaluateScript("new WebGLRenderingContext().getSupportedExtensions().join()").toString(), "OES_texture_float")
        // Other extensions and parameters still work.
        XCTAssertEqual(context.evaluateScript("new WebGLRenderingContext().getExtension('OES_texture_float').name").toString(), "OES_texture_float")
        XCTAssertEqual(context.evaluateScript("new WebGLRenderingContext().getParameter(0x1F01)").toString(), "Apple GPU")
    }

    func testChangedFunctionsStillLookBuiltIn() {
        let context = context()
        let text = context.evaluateScript("Function.prototype.toString.call(WebGLRenderingContext.prototype.getExtension)").toString() ?? ""
        XCTAssertTrue(text.hasPrefix("function getExtension(name)"), text)
        XCTAssertEqual(context.evaluateScript("WebGLRenderingContext.prototype.getExtension.name").toString(), "getExtension")
        XCTAssertFalse(context.evaluateScript("'prototype' in WebGLRenderingContext.prototype.getExtension").toBool())
    }

    func testAudioNoiseIsTinyAndKeyedToTheSite() {
        let first = samples(context(host: "a.example"))
        let again = samples(context(host: "a.example"))
        let otherSite = samples(context(host: "b.example"))
        let otherLaunch = samples(context(host: "a.example", key: 8))

        XCTAssertEqual(first, again, "same site, same launch: same noise")
        XCTAssertNotEqual(first, otherSite)
        XCTAssertNotEqual(first, otherLaunch)
        XCTAssertTrue(first.contains { $0 != 0 })
        XCTAssertTrue(first.allSatisfy { abs($0) <= 1.001e-6 })
    }

    func testNoNoiseWhenTurnedOff() {
        let context = context(addsNoise: false)
        XCTAssertTrue(samples(context).allSatisfy { $0 == 0 })
        // The graphics chip's name is hidden either way.
        XCTAssertTrue(context.evaluateScript("new WebGLRenderingContext().getParameter(0x9246) === null").toBool())
    }

    func testAudioNoiseIsAddedOnce() {
        let context = context()
        let same = context.evaluateScript("""
            var b = new AudioBuffer(10); var x = b.getChannelData(0)[3]; b.getChannelData(0)[3] === x
            """).toBool()
        XCTAssertTrue(same)
    }

    func testWebRTCGathersNoAddressesWhenBlocked() {
        let context = context(blocksWebRTC: true)
        context.evaluateScript("new RTCPeerConnection({ iceServers: [{ urls: 'stun:stun.example:3478' }], bundlePolicy: 'max-bundle' })")
        XCTAssertTrue(context.evaluateScript("lastConfig.iceServers === undefined").toBool())
        XCTAssertEqual(context.evaluateScript("lastConfig.iceTransportPolicy").toString(), "relay")
        XCTAssertEqual(context.evaluateScript("lastConfig.bundlePolicy").toString(), "max-bundle")
        XCTAssertTrue(context.evaluateScript("new RTCPeerConnection() instanceof RTCPeerConnection").toBool())

        context.evaluateScript("new RTCPeerConnection().setConfiguration({ iceServers: [{ urls: 'turn:t.example' }] })")
        XCTAssertTrue(context.evaluateScript("lastConfig.iceServers === undefined").toBool())
    }

    /// A page that changes built-ins after the shield went on can't reach
    /// the real RTCPeerConnection nor slip servers into its settings.
    func testWebRTCBlockHoldsAgainstChangedBuiltIns() {
        let context = context(blocksWebRTC: true)
        XCTAssertTrue(context.evaluateScript("""
            var seen = null, get = WeakMap.prototype.get;
            WeakMap.prototype.get = function (key) { seen = this; return get.call(this, key); };
            String(RTCPeerConnection);
            WeakMap.prototype.get = get;
            seen === null
            """).toBool(), "the shield's own map stays out of reach")

        context.evaluateScript("""
            Object.defineProperty(Object.prototype, 'iceTransportPolicy', {
              set: function () {}, get: function () { return 'all'; }, configurable: true
            });
            Object.defineProperty(Object.prototype, 'iceServers', {
              set: function () {}, get: function () { return [{ urls: 'stun:x.example' }]; }, configurable: true
            });
            new RTCPeerConnection({});
            delete Object.prototype.iceTransportPolicy;
            delete Object.prototype.iceServers;
            """)
        XCTAssertEqual(context.evaluateScript("Object.getOwnPropertyDescriptor(lastConfig, 'iceTransportPolicy').value").toString(), "relay")
        XCTAssertTrue(context.evaluateScript("lastConfig.iceServers === undefined").toBool())

        context.evaluateScript("""
            Object.defineProperty(Array.prototype, '0', {
              set: function () {}, get: function () { return { iceServers: [{ urls: 'stun:y.example' }] }; }, configurable: true
            });
            new RTCPeerConnection({ iceServers: [{ urls: 'stun:z.example' }] });
            delete Array.prototype[0];
            """)
        XCTAssertTrue(context.evaluateScript("lastConfig.iceServers === undefined").toBool())
    }

    func testWebRTCUntouchedWhenNotBlocked() {
        let context = context(blocksWebRTC: false)
        context.evaluateScript("new RTCPeerConnection({ iceServers: [{ urls: 'stun:stun.example:3478' }] })")
        XCTAssertEqual(context.evaluateScript("lastConfig.iceServers.length").toInt32(), 1)
    }

    // MARK: - Streams

    private static let mediaStubs = """
    function HTMLMediaElement() { this.disableRemotePlayback = false; this.given = null; }
    HTMLMediaElement.prototype.canPlayType = function canPlayType(type) { return 'maybe'; };
    Object.defineProperty(HTMLMediaElement.prototype, 'src', {
      get: function src() { return this.given; }, set: function src(v) { this.given = v; }, configurable: true
    });
    function ManagedMediaSource() {}
    var URL = { createObjectURL: function createObjectURL(o) { return 'blob:x/' + Math.random(); } };
    """

    private func mediaContext(streamsInPage: Bool) -> JSContext {
        let context = JSContext()!
        context.exceptionHandler = { _, exception in
            XCTFail("JavaScript error: \(exception?.toString() ?? "?")")
        }
        context.setObject("a.example", forKeyedSubscript: "HOST" as NSString)
        context.evaluateScript(Self.stubs)
        context.evaluateScript(Self.mediaStubs)
        let settings = FingerprintShield.Settings(streamsInPage: streamsInPage)
        context.evaluateScript(FingerprintShield.source(key: 1, settings: settings))
        return context
    }

    func testStreamsGoThroughThePageWithTheVPN() {
        let context = mediaContext(streamsInPage: true)
        XCTAssertEqual(context.evaluateScript("new HTMLMediaElement().canPlayType('application/vnd.apple.mpegURL')").toString(), "")
        XCTAssertEqual(context.evaluateScript("new HTMLMediaElement().canPlayType('audio/x-mpegurl')").toString(), "")
        XCTAssertEqual(context.evaluateScript("new HTMLMediaElement().canPlayType('video/mp4')").toString(), "maybe")
        XCTAssertTrue(context.evaluateScript("MediaSource === ManagedMediaSource").toBool())
        XCTAssertTrue(context.evaluateScript("""
            var v = new HTMLMediaElement(); v.src = URL.createObjectURL(new ManagedMediaSource());
            v.disableRemotePlayback && v.src.indexOf('blob:') === 0
            """).toBool(), "a managed source only opens on an element that can't AirPlay")
        XCTAssertFalse(context.evaluateScript("""
            var p = new HTMLMediaElement(); p.src = 'https://a.example/v.mp4'; p.disableRemotePlayback
            """).toBool())
    }

    func testNativeStreamsWithoutTheVPN() {
        let context = mediaContext(streamsInPage: false)
        XCTAssertEqual(context.evaluateScript("new HTMLMediaElement().canPlayType('application/vnd.apple.mpegurl')").toString(), "maybe")
        XCTAssertTrue(context.evaluateScript("typeof MediaSource === 'undefined'").toBool())
    }

    // MARK: - Clock

    /// Tokyo has no daylight saving time: +9 hours all year.
    func testClockRunsInTheServersZone() {
        let context = context(timeZone: "Asia/Tokyo")
        XCTAssertEqual(context.evaluateScript("new Date(0).getHours()").toInt32(), 9)
        XCTAssertEqual(context.evaluateScript("new Date(0).getTimezoneOffset()").toInt32(), -540)
        XCTAssertEqual(context.evaluateScript("new Date(2026, 0, 1).toISOString()").toString(), "2025-12-31T15:00:00.000Z")
        XCTAssertEqual(context.evaluateScript("Date.parse('2026-01-01T09:00:00')").toDouble(), 1_767_225_600_000)
        XCTAssertEqual(context.evaluateScript("Date.parse('2026-01-01')").toDouble(), 1_767_225_600_000, "a date alone is UTC")
        XCTAssertEqual(context.evaluateScript("Intl.DateTimeFormat().resolvedOptions().timeZone").toString(), "Asia/Tokyo")
        XCTAssertTrue(context.evaluateScript("new Date(0).toString().indexOf('GMT+0900') > 0").toBool())
        XCTAssertTrue(context.evaluateScript("new Date(5) instanceof Date && Date.length === 7").toBool())
    }

    func testSettersKeepTheServersZone() {
        let context = context(timeZone: "Asia/Tokyo")
        XCTAssertEqual(context.evaluateScript("var d = new Date(0); d.setHours(12); d.toISOString()").toString(), "1970-01-01T03:00:00.000Z")
    }

    /// New York jumps from 2:00 to 3:00 on 8 March 2026: 2:30 doesn't exist
    /// and is read with the offset from before the change.
    func testClockChangesFollowTheStandard() {
        let context = context(timeZone: "America/New_York")
        XCTAssertEqual(context.evaluateScript("new Date(2026, 2, 8, 2, 30).toISOString()").toString(), "2026-03-08T07:30:00.000Z")
        XCTAssertEqual(context.evaluateScript("new Date(2026, 10, 1, 1, 30).toISOString()").toString(), "2026-11-01T05:30:00.000Z")
        XCTAssertEqual(context.evaluateScript("new Date(Date.UTC(2026, 6, 1)).getTimezoneOffset()").toInt32(), 240)
    }

    func testClockUntouchedWithoutAZone() {
        let context = context()
        let phone = TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: 0)) / 60
        XCTAssertEqual(context.evaluateScript("new Date(0).getTimezoneOffset()").toInt32(), Int32(-phone))
    }
}
