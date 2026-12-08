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
    """

    private func context(host: String = "a.example", key: UInt32 = 7, blocksWebRTC: Bool = false) -> JSContext {
        let context = JSContext()!
        context.exceptionHandler = { _, exception in
            XCTFail("JavaScript error: \(exception?.toString() ?? "?")")
        }
        context.setObject(host, forKeyedSubscript: "HOST" as NSString)
        context.evaluateScript(Self.stubs)
        context.evaluateScript(FingerprintShield.source(key: key, blocksWebRTC: blocksWebRTC))
        return context
    }

    private func samples(_ context: JSContext) -> [Double] {
        context.evaluateScript("Array.from(new AudioBuffer(1000).getChannelData(0)).slice(0, 50)")
            .toArray().compactMap { ($0 as? NSNumber)?.doubleValue }
    }

    func testSourceFillsInItsSettings() {
        let source = FingerprintShield.source(key: 42, blocksWebRTC: true)
        XCTAssertFalse(source.contains("__ZB_"))
        XCTAssertTrue(source.contains("var KEY = 42;"))
        XCTAssertTrue(source.contains("var BLOCK_RTC = true;"))
        XCTAssertTrue(FingerprintShield.source(key: 1, blocksWebRTC: false).contains("var BLOCK_RTC = false;"))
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
        XCTAssertEqual(context.evaluateScript("lastConfig.iceServers.length").toInt32(), 0)
        XCTAssertEqual(context.evaluateScript("lastConfig.iceTransportPolicy").toString(), "relay")
        XCTAssertEqual(context.evaluateScript("lastConfig.bundlePolicy").toString(), "max-bundle")
        XCTAssertTrue(context.evaluateScript("new RTCPeerConnection() instanceof RTCPeerConnection").toBool())

        context.evaluateScript("new RTCPeerConnection().setConfiguration({ iceServers: [{ urls: 'turn:t.example' }] })")
        XCTAssertEqual(context.evaluateScript("lastConfig.iceServers.length").toInt32(), 0)
    }

    func testWebRTCUntouchedWhenNotBlocked() {
        let context = context(blocksWebRTC: false)
        context.evaluateScript("new RTCPeerConnection({ iceServers: [{ urls: 'stun:stun.example:3478' }] })")
        XCTAssertEqual(context.evaluateScript("lastConfig.iceServers.length").toInt32(), 1)
    }
}
