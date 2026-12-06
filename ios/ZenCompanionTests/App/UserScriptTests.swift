import XCTest
@testable import ZenCompanion

final class UserScriptTests: XCTestCase {
    private let sample = """
    // ==UserScript==
    // @name         Example tweaks
    // @name:it      Ritocchi di esempio
    // @namespace    https://example.org
    // @version      1.2.3
    // @description  Makes example.com nicer
    // @author       Someone
    // @match        https://*.example.com/watch*
    // @include      /^https://other\\.org/.*$/i
    // @exclude      https://www.example.com/watch?private=*
    // @run-at       document-start
    // @grant        GM_getValue
    // @grant        GM_xmlhttpRequest
    // @connect      api.example.net
    // @require      https://cdn.example.org/lib.js
    // @resource     css https://cdn.example.org/style.css
    // @noframes
    // @updateURL    https://example.org/script.meta.js
    // ==/UserScript==
    console.log('hi');
    """

    func testParsesTheHeader() throws {
        let metadata = try XCTUnwrap(UserScriptMetadata.parse(sample))
        XCTAssertEqual(metadata.name, "Example tweaks")
        XCTAssertEqual(metadata.displayName(language: "it"), "Ritocchi di esempio")
        XCTAssertEqual(metadata.displayName(language: "de"), "Example tweaks")
        XCTAssertEqual(metadata.version, "1.2.3")
        XCTAssertEqual(metadata.runAt, .documentStart)
        XCTAssertEqual(metadata.grants, ["GM_getValue", "GM_xmlhttpRequest"])
        XCTAssertEqual(metadata.connects, ["api.example.net"])
        XCTAssertEqual(metadata.requires, [URL(string: "https://cdn.example.org/lib.js")!])
        XCTAssertEqual(metadata.resources["css"], URL(string: "https://cdn.example.org/style.css"))
        XCTAssertTrue(metadata.noFrames)
        XCTAssertFalse(metadata.runsInPage)
        XCTAssertEqual(metadata.updateSource, URL(string: "https://example.org/script.meta.js"))
    }

    func testNoHeaderOrNameIsNotAScript() {
        XCTAssertNil(UserScriptMetadata.parse("console.log(1)"))
        XCTAssertNil(UserScriptMetadata.parse("// ==UserScript==\n// @version 1\n// ==/UserScript=="))
    }

    func testGrantNoneRunsInThePage() throws {
        let metadata = try XCTUnwrap(UserScriptMetadata.parse("// ==UserScript==\n// @name A\n// @grant none\n// ==/UserScript=="))
        XCTAssertTrue(metadata.runsInPage)
        XCTAssertEqual(metadata.runAt, .documentIdle)
    }

    func testMatchRules() throws {
        let metadata = try XCTUnwrap(UserScriptMetadata.parse(sample))
        XCTAssertTrue(metadata.runs(on: URL(string: "https://www.example.com/watch?v=1")!))
        XCTAssertTrue(metadata.runs(on: URL(string: "https://example.com/watch")!))
        XCTAssertTrue(metadata.runs(on: URL(string: "https://m.example.com:8443/watch#t=1")!))
        XCTAssertFalse(metadata.runs(on: URL(string: "https://example.com/feed")!))
        XCTAssertFalse(metadata.runs(on: URL(string: "http://example.com/watch")!))
        XCTAssertFalse(metadata.runs(on: URL(string: "https://notexample.com/watch")!))
        XCTAssertFalse(metadata.runs(on: URL(string: "https://www.example.com/watch?private=1")!))
        XCTAssertTrue(metadata.runs(on: URL(string: "HTTPS://OTHER.ORG/page")!))
    }

    func testIncludeGlobsAndTld() throws {
        let metadata = try XCTUnwrap(UserScriptMetadata.parse("""
        // ==UserScript==
        // @name G
        // @include http*://*.google.tld/search*
        // ==/UserScript==
        """))
        XCTAssertTrue(metadata.runs(on: URL(string: "https://www.google.com/search?q=a")!))
        XCTAssertTrue(metadata.runs(on: URL(string: "https://www.google.co.uk/search?q=a")!))
        XCTAssertFalse(metadata.runs(on: URL(string: "https://www.google.com/maps")!))
    }

    func testNoRulesRunEverywhereAndAllUrls() throws {
        let none = try XCTUnwrap(UserScriptMetadata.parse("// ==UserScript==\n// @name N\n// ==/UserScript=="))
        XCTAssertTrue(none.runs(on: URL(string: "https://anything.test/")!))
        let all = try XCTUnwrap(UserScriptMetadata.parse("// ==UserScript==\n// @name N\n// @match <all_urls>\n// ==/UserScript=="))
        XCTAssertTrue(all.runs(on: URL(string: "http://a.b/c")!))
    }

    func testVersionsCompareByNumber() {
        XCTAssertTrue(UserScriptStore.isNewer("1.10", than: "1.9"))
        XCTAssertTrue(UserScriptStore.isNewer("2", than: "1.9.9"))
        XCTAssertFalse(UserScriptStore.isNewer("1.0", than: "1"))
        XCTAssertFalse(UserScriptStore.isNewer(nil, than: "1"))
        XCTAssertTrue(UserScriptStore.isNewer("0.1", than: nil))
    }

    func testConnectRules() {
        XCTAssertTrue(UserScriptBridge.mayConnect(to: "any.site", connects: [], pageHost: nil))
        XCTAssertTrue(UserScriptBridge.mayConnect(to: "v1.api.example.net", connects: ["api.example.net"], pageHost: nil))
        XCTAssertTrue(UserScriptBridge.mayConnect(to: "page.org", connects: ["api.example.net"], pageHost: "page.org"))
        XCTAssertFalse(UserScriptBridge.mayConnect(to: "evil.net", connects: ["api.example.net"], pageHost: "page.org"))
        XCTAssertFalse(UserScriptBridge.mayConnect(to: "notapi.example.net.evil", connects: ["api.example.net"], pageHost: nil))
    }

    func testInstallLinks() {
        XCTAssertTrue(UserScriptLinks.isInstallLink(URL(string: "https://update.greasyfork.org/scripts/1/Name.user.js")!))
        XCTAssertFalse(UserScriptLinks.isInstallLink(URL(string: "https://greasyfork.org/scripts/1-name")!))
        XCTAssertFalse(UserScriptLinks.isInstallLink(URL(string: "file:///a.user.js")!))
    }

    @MainActor
    func testStoreReplacesTheSameScriptAndKeepsValues() throws {
        let store = UserScriptStore.inMemory()
        let first = store.add(try UserScriptStore.draft(source: sample, url: nil))
        store.setValue("1", forKey: "count", script: first.id)
        store.setEnabled(false, for: first.id)
        let newer = sample.replacingOccurrences(of: "1.2.3", with: "1.3.0")
        let second = store.add(try UserScriptStore.draft(source: newer, url: nil))
        XCTAssertEqual(store.scripts.count, 1)
        XCTAssertEqual(second.id, first.id)
        XCTAssertEqual(second.metadata.version, "1.3.0")
        XCTAssertFalse(second.enabled)
        XCTAssertEqual(store.values(for: first.id)["count"], "1")
        store.delete(first.id)
        XCTAssertTrue(store.scripts.isEmpty)
        XCTAssertTrue(store.values(for: first.id).isEmpty)
    }

    @MainActor
    func testPageScriptsSkipNoFramesScriptsElsewhere() throws {
        let store = UserScriptStore.inMemory()
        store.add(try UserScriptStore.draft(source: sample, url: nil))
        XCTAssertEqual(store.scripts(forPageAt: URL(string: "https://example.com/watch")!).count, 1)
        XCTAssertTrue(store.scripts(forPageAt: URL(string: "https://example.com/feed")!).isEmpty)
    }

    func testBackupRoundTrip() throws {
        let script = UserScript(source: sample, metadata: try XCTUnwrap(UserScriptMetadata.parse(sample)))
        let data = try JSONEncoder().encode([script])
        let back = try JSONDecoder().decode([UserScript].self, from: data)
        XCTAssertEqual(back.first?.metadata.name, "Example tweaks")
        XCTAssertEqual(back.first?.id, script.id)
    }

    func testPageSourceWrapsTheScript() throws {
        let script = UserScript(source: sample, metadata: try XCTUnwrap(UserScriptMetadata.parse(sample)), requires: ["var lib = 1;"])
        let source = UserScriptInjection.source(for: script, values: ["count": "1"], bridged: true)
        XCTAssertTrue(source.contains("console.log('hi');"))
        XCTAssertTrue(source.contains("var lib = 1;"))
        XCTAssertTrue(source.contains("\"count\":\"1\""))
        XCTAssertFalse(source.contains("__INFO__"))
        XCTAssertFalse(source.contains("__VALUES__"))
        XCTAssertTrue(source.hasPrefix("(function () {"))
    }
}
