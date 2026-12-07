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

    func testInstallLinks() {
        XCTAssertTrue(UserScriptLinks.isInstallLink(URL(string: "https://update.greasyfork.org/scripts/1/Name.user.js")!))
        XCTAssertFalse(UserScriptLinks.isInstallLink(URL(string: "https://greasyfork.org/scripts/1-name")!))
        XCTAssertFalse(UserScriptLinks.isInstallLink(URL(string: "file:///a.user.js")!))
        XCTAssertFalse(UserScriptLinks.isInstallLink(URL(string: "http://example.org/a.user.js")!))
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
        XCTAssertTrue(source.hasPrefix("(function (meta, saved, bridged) {"))
    }

    // MARK: - Review fixes

    func testMatchHostCannotBeAQueryOrSignInPart() throws {
        let metadata = try XCTUnwrap(UserScriptMetadata.parse(sample))
        XCTAssertFalse(metadata.runs(on: URL(string: "https://evil.com?x=.example.com/watch")!))
        XCTAssertFalse(metadata.runs(on: URL(string: "https://evil.com#.example.com/watch")!))
        XCTAssertFalse(metadata.runs(on: URL(string: "https://example.com@evil.com/watch")!))
        XCTAssertTrue(metadata.runs(on: URL(string: "HTTPS://WWW.EXAMPLE.COM/watch")!))
        let any = try XCTUnwrap(UserScriptMetadata.parse("// ==UserScript==\n// @name A\n// @match *://*/watch*\n// ==/UserScript=="))
        XCTAssertFalse(any.runs(on: URL(string: "https://evil.com?x=/watch")!))
    }

    func testOverlongIncludeExpressionsAreLeftOut() {
        let long = "/" + String(repeating: "a", count: UserScriptMetadata.maxRegexLength + 1) + "/"
        XCTAssertNil(UserScriptMetadata.includePattern(long))
    }

    func testDataInTheHeaderOrValuesIsNeverPastedIntoTheScript() throws {
        let source = """
        // ==UserScript==
        // @name         __VALUES__ __BRIDGED__ </script>
        // @description  "__VALUES__" '__BRIDGED__' \u{2028}
        // @grant        GM_setValue
        // ==/UserScript==
        GM_log(GM_info.script.description, GM_getValue('k'));
        """
        let script = UserScript(source: source, metadata: try XCTUnwrap(UserScriptMetadata.parse(source)))
        let page = UserScriptInjection.source(for: script, values: ["k": "\"__BRIDGED__ __VALUES__\""], bridged: true)
        // Exactly one copy of each placeholder-like text, as written.
        XCTAssertTrue(page.contains("\"k\":\"\\\"__BRIDGED__ __VALUES__\\\"\""))
        XCTAssertFalse(UserScriptInjection.json(["a": "\u{2028}"]).contains("\u{2028}"))
        XCTAssertTrue(page.hasSuffix(", true);\n"))
        // The prelude itself has no placeholders left to fill.
        XCTAssertFalse(UserScriptInjection.prelude.contains("__INFO__"))
    }

    func testBridgeOnlyAnswersGrantedCalls() throws {
        let style = try XCTUnwrap(UserScriptMetadata.parse("// ==UserScript==\n// @name S\n// @grant GM_addStyle\n// ==/UserScript=="))
        for operation in ["set", "open", "clipboard", "notify", "xhr", "abort"] {
            XCTAssertFalse(UserScriptBridge.allows(operation, for: style), operation)
        }
        let full = try XCTUnwrap(UserScriptMetadata.parse("""
        // ==UserScript==
        // @name F
        // @grant GM_setValue
        // @grant GM.xmlHttpRequest
        // @grant GM_openInTab
        // @grant GM_setClipboard
        // @grant GM_notification
        // ==/UserScript==
        """))
        for operation in ["set", "open", "clipboard", "notify", "xhr", "abort"] {
            XCTAssertTrue(UserScriptBridge.allows(operation, for: full), operation)
        }
        XCTAssertFalse(UserScriptBridge.allows("unknown", for: full))
    }

    func testConnectRulesAndLocalAddresses() {
        XCTAssertTrue(UserScriptNetwork.mayConnect(to: "any.site", connects: [], pageHost: nil))
        XCTAssertTrue(UserScriptNetwork.mayConnect(to: "v1.api.example.net", connects: ["api.example.net"], pageHost: nil))
        XCTAssertTrue(UserScriptNetwork.mayConnect(to: "page.org", connects: ["api.example.net"], pageHost: "page.org"))
        XCTAssertFalse(UserScriptNetwork.mayConnect(to: "evil.net", connects: ["api.example.net"], pageHost: "page.org"))
        XCTAssertFalse(UserScriptNetwork.mayConnect(to: "notapi.example.net.evil", connects: ["api.example.net"], pageHost: nil))
        XCTAssertFalse(UserScriptNetwork.mayConnect(to: "a.b", connects: ["*."], pageHost: nil))
        // Local addresses: never by default, not even with `*`.
        for host in ["localhost", "127.0.0.1", "::1", "[::1]", "10.0.0.5", "172.20.1.1", "192.168.1.1", "169.254.1.1",
                     "fe80::1", "fd00::1", "printer.local", "::ffff:192.168.0.1"] {
            XCTAssertTrue(UserScriptNetwork.isLocal(host), host)
            XCTAssertFalse(UserScriptNetwork.mayConnect(to: host, connects: [], pageHost: nil), host)
            XCTAssertFalse(UserScriptNetwork.mayConnect(to: host, connects: ["*"], pageHost: nil), host)
        }
        XCTAssertFalse(UserScriptNetwork.isLocal("8.8.8.8"))
        XCTAssertFalse(UserScriptNetwork.isLocal("172.32.0.1"))
        XCTAssertFalse(UserScriptNetwork.isLocal("2001:4860::8888"))
        XCTAssertTrue(UserScriptNetwork.mayConnect(to: "127.0.0.1", connects: ["localhost"], pageHost: nil))
        XCTAssertTrue(UserScriptNetwork.mayConnect(to: "::1", connects: ["localhost"], pageHost: nil))
        XCTAssertTrue(UserScriptNetwork.mayConnect(to: "192.168.1.1", connects: ["192.168.1.1"], pageHost: nil))
        XCTAssertTrue(UserScriptNetwork.mayConnect(to: "192.168.1.1", connects: [], pageHost: "192.168.1.1"))
    }

    func testIntegrityHashes() {
        let data = Data("hello".utf8)
        let hex = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        XCTAssertTrue(UserScriptNetwork.matchesIntegrity(data, url: URL(string: "https://a.test/l.js")!))
        XCTAssertTrue(UserScriptNetwork.matchesIntegrity(data, url: URL(string: "https://a.test/l.js#sha256=\(hex)")!))
        XCTAssertTrue(UserScriptNetwork.matchesIntegrity(data, url: URL(string: "https://a.test/l.js#sha256=LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=")!))
        XCTAssertFalse(UserScriptNetwork.matchesIntegrity(data, url: URL(string: "https://a.test/l.js#sha256=00")!))
    }

    func testUpdatesThatAskForMoreAreListed() throws {
        let old = try XCTUnwrap(UserScriptMetadata.parse(sample))
        let same = try XCTUnwrap(UserScriptMetadata.parse(sample.replacingOccurrences(of: "1.2.3", with: "1.3")))
        XCTAssertTrue(old.addedPermissions(in: same).isEmpty)
        let wider = try XCTUnwrap(UserScriptMetadata.parse(sample
            .replacingOccurrences(of: "// @connect      api.example.net", with: "// @connect      *")
            .replacingOccurrences(of: "// @grant        GM_getValue", with: "// @grant        GM_getValue\n// @grant        GM_setClipboard")))
        XCTAssertEqual(Set(old.addedPermissions(in: wider)), ["GM_setClipboard", "@connect *"])
    }

    @MainActor
    func testAnotherSitesScriptWithTheSameNameGetsNoValues() throws {
        let store = UserScriptStore.inMemory()
        let first = store.add(try UserScriptStore.draft(source: sample, url: URL(string: "https://greasyfork.org/a.user.js")))
        store.setValue("\"token\"", forKey: "secret", script: first.id)
        let sameSite = store.add(try UserScriptStore.draft(source: sample, url: URL(string: "https://greasyfork.org/b.user.js")))
        XCTAssertEqual(sameSite.id, first.id)
        XCTAssertEqual(store.values(for: first.id)["secret"], "\"token\"")
        let other = store.add(try UserScriptStore.draft(source: sample, url: URL(string: "https://evil.test/a.user.js")))
        XCTAssertNotEqual(other.id, first.id)
        XCTAssertTrue(store.values(for: other.id).isEmpty)
        XCTAssertTrue(store.values(for: first.id).isEmpty)
        XCTAssertEqual(store.scripts.count, 1)
    }

    @MainActor
    func testPrivateTabsKeepValuesInMemoryAndNeedTheSwitch() throws {
        let store = UserScriptStore.inMemory()
        let script = store.add(try UserScriptStore.draft(source: sample, url: nil))
        let page = URL(string: "https://example.com/watch")!
        XCTAssertTrue(store.scripts(forPageAt: page, isPrivate: true).isEmpty)
        store.setRunsInPrivateTabs(true, for: script.id)
        XCTAssertEqual(store.scripts(forPageAt: page, isPrivate: true).count, 1)
        store.setValue("1", forKey: "a", script: script.id)
        store.setValue("2", forKey: "a", script: script.id, isPrivate: true)
        XCTAssertEqual(store.values(for: script.id)["a"], "1")
        XCTAssertEqual(store.values(for: script.id, isPrivate: true)["a"], "2")
    }

    @MainActor
    func testValueSizeIsCapped() throws {
        let store = UserScriptStore.inMemory()
        let script = store.add(try UserScriptStore.draft(source: sample, url: nil))
        let big = String(repeating: "x", count: UserScriptStore.maxValuesBytesPerScript / 2)
        XCTAssertTrue(store.setValue(big, forKey: "a", script: script.id))
        XCTAssertFalse(store.setValue(big + "yy", forKey: "b", script: script.id))
        XCTAssertNil(store.values(for: script.id)["b"])
    }

    @MainActor
    func testRestoreFromAnOpenBackupTurnsScriptsOffAndSavesValuesAtOnce() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let valuesURL = folder.appendingPathComponent("values.json")
        let store = UserScriptStore(fileURL: folder.appendingPathComponent("scripts.json"), valuesURL: valuesURL)
        let script = UserScript(source: sample, metadata: try XCTUnwrap(UserScriptMetadata.parse(sample)))
        let text = String(data: try JSONEncoder().encode([script]), encoding: .utf8)
        let values = String(data: try JSONEncoder().encode([script.id: ["k": "1"]]), encoding: .utf8)
        store.restore(scriptsText: text, trusted: false, valuesText: values)
        XCTAssertEqual(store.scripts.first?.enabled, false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: valuesURL.path))
        store.restore(scriptsText: text, trusted: true, valuesText: nil)
        XCTAssertEqual(store.scripts.first?.enabled, true)
        try? FileManager.default.removeItem(at: folder)
    }
}
