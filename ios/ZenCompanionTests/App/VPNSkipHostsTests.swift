import JavaScriptCore
import XCTest

@testable import ZenCompanion

/// The sites that skip the VPN: how hosts are kept, and the script that
/// finds a skipped site's video servers, run in JavaScriptCore with small
/// stand-ins for the page.
final class VPNSkipHostsTests: XCTestCase {
    func testSitesAreKeptByRegistrableDomain() {
        XCTAssertEqual(BrowserVPN.siteKey(of: "www.AnimeSite.example"), "animesite.example")
        XCTAssertEqual(BrowserVPN.siteKey(of: "player.videos.example.com"), "example.com")
        XCTAssertEqual(BrowserVPN.siteKey(of: "news.bbc.co.uk"), "bbc.co.uk")
        // One owner's part of a shared host, never the whole of it.
        XCTAssertEqual(BrowserVPN.siteKey(of: "someone.github.io"), "someone.github.io")
    }

    func testOnlyHostNamesAreTaken() {
        XCTAssertTrue(VPNSkipHosts.isPlausibleHost("cdn-01.videos.example"))
        XCTAssertFalse(VPNSkipHosts.isPlausibleHost("localhost"))
        XCTAssertFalse(VPNSkipHosts.isPlausibleHost(""))
        XCTAssertFalse(VPNSkipHosts.isPlausibleHost("evil.example/path"))
        XCTAssertFalse(VPNSkipHosts.isPlausibleHost("a b.example"))
        XCTAssertFalse(VPNSkipHosts.isPlausibleHost(String(repeating: "a.", count: 130) + "example"))
    }

    // MARK: The script

    private static let stubs = """
    var window = this;
    var posted = [];
    window.webkit = { messageHandlers: { zbVPNSkip: { postMessage: function (m) { posted.push(m); } } } };
    var timers = [];
    function setTimeout(fn) { timers.push(fn); return timers.length; }
    function flush() { var t = timers.splice(0, timers.length); t.forEach(function (f) { f(); }); }
    var location = { href: 'https://player.example/embed/1' };
    function URL(address, base) {
      var m = /^https?:\\/\\/([^\\/?#:]+)/i.exec(address);
      if (!m) throw new TypeError('bad');
      this.hostname = m[1].toLowerCase();
    }
    var listeners = {};
    var hasMedia = false;
    var document = {
      readyState: 'complete',
      addEventListener: function (type, fn) { listeners[type] = fn; },
      querySelector: function () { return hasMedia ? {} : null; }
    };
    var observerCallback = null;
    function PerformanceObserver(fn) { observerCallback = fn; }
    PerformanceObserver.prototype.observe = function () {};
    function load(name, kind) {
      observerCallback({ getEntries: function () { return [{ name: name, initiatorType: kind }]; } });
    }
    """

    private func context(hasMedia: Bool) -> JSContext {
        let context = JSContext()!
        context.exceptionHandler = { _, error in XCTFail("JS: \(error?.toString() ?? "?")") }
        context.evaluateScript(Self.stubs)
        context.evaluateScript("hasMedia = \(hasMedia);")
        context.evaluateScript(VPNSkipHosts.script)
        return context
    }

    private func posted(_ context: JSContext) -> [String] {
        context.evaluateScript("flush();")
        let messages = context.evaluateScript("posted")?.toArray() as? [[String]] ?? []
        return messages.flatMap { $0 }
    }

    func testAFrameWithoutAPlayerReportsNothing() {
        let context = context(hasMedia: false)
        context.evaluateScript("load('https://api.tracker.example/collect', 'fetch');")
        XCTAssertEqual(posted(context), [])
    }

    func testAPlayerReportsItsFrameAndWhereItStreamsFrom() {
        let context = context(hasMedia: true)
        context.evaluateScript("""
        load('https://cdn.stream.example/seg-1.ts', 'xmlhttprequest');
        load('https://cdn.stream.example/seg-2.ts', 'xmlhttprequest');
        load('https://static.scripts.example/app.js', 'script');
        load('https://images.example/poster.jpg', 'img');
        """)
        XCTAssertEqual(posted(context), ["player.example", "cdn.stream.example"])
    }

    func testRequestsBeforeThePlayerAreReportedOnceItAppears() {
        let context = context(hasMedia: false)
        context.evaluateScript("""
        load('https://playlist.example/master', 'fetch');
        listeners.loadstart({ target: { tagName: 'VIDEO' } });
        """)
        XCTAssertEqual(posted(context), ["player.example", "playlist.example"])
    }

    @MainActor
    func testOtherSitesAreOnlyOfferedNeverAdded() {
        let vpn = BrowserVPN.shared
        let site = "zbtest-skipped.com"
        vpn.setSkips(true, host: "www." + site)
        defer { vpn.removeSkippedSite(site) }
        let found = vpn.newCompanions(
            ["cdn.player-zbtest.net", "a.player-zbtest.net", "img." + site, "github.io"],
            toSiteOf: "www." + site
        )
        // One owner each, not the site itself, never a whole shared host.
        XCTAssertEqual(found, ["player-zbtest.net"])
        XCTAssertEqual(vpn.skippedSites[site], [], "asked, not added")
        vpn.declineCompanions(found, toSiteOf: site)
        XCTAssertEqual(vpn.newCompanions(["cdn.player-zbtest.net"], toSiteOf: site), [], "not asked again")
        XCTAssertTrue(vpn.addCompanions(found, toSiteOf: site))
        XCTAssertEqual(vpn.skippedSites[site], ["player-zbtest.net"])
    }
}
