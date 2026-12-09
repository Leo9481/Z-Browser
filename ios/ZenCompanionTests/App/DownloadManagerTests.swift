import XCTest

@testable import ZenCompanion

final class DownloadManagerTests: XCTestCase {
    private let base = URL(string: "https://cdn.example.com/video/master.m3u8")!

    // MARK: - HLS playlists

    func testAMultivariantPlaylistListsItsQualitiesBestFirst() throws {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="audio/en.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Italiano",LANGUAGE="it",URI="audio/it.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="aud"
        360/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2",AUDIO="aud"
        1080/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720,AUDIO="aud"
        https://other.example.com/720.m3u8
        """
        guard case let .multivariant(variants, audio) = try XCTUnwrap(HLSPlaylist.parse(text, base: base)) else {
            return XCTFail("Expected a multivariant playlist")
        }
        XCTAssertEqual(variants.map(\.label), ["1080p", "720p", "360p"])
        XCTAssertEqual(variants[0].url.absoluteString, "https://cdn.example.com/video/1080/index.m3u8")
        XCTAssertEqual(variants[1].url.absoluteString, "https://other.example.com/720.m3u8")
        XCTAssertEqual(variants[0].codecs, "avc1.640028,mp4a.40.2")
        XCTAssertEqual(audio.count, 2)
        let track = try XCTUnwrap(HLSPlaylist.audio(for: variants[0], in: audio))
        XCTAssertEqual(track.name, "English")
        XCTAssertEqual(track.url?.absoluteString, "https://cdn.example.com/video/audio/en.m3u8")
    }

    func testAVariantWithoutResolutionIsLabelledByBandwidth() {
        let variant = HLSPlaylist.Variant(url: base, bandwidth: 2_500_000, resolution: nil, codecs: nil, audioGroup: nil)
        XCTAssertTrue(variant.label.hasSuffix("Mbps"))
        XCTAssertNil(HLSPlaylist.audio(for: variant, in: []))
    }

    func testAMediaPlaylistListsItsPieces() throws {
        let text = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:10
        #EXT-X-MEDIA-SEQUENCE:7
        #EXTINF:9.5,
        seg7.ts
        #EXTINF:10.0,title
        seg8.ts
        #EXTINF:4,
        https://other.example.com/seg9.ts
        #EXT-X-ENDLIST
        """
        guard case let .media(media) = try XCTUnwrap(HLSPlaylist.parse(text, base: base)) else {
            return XCTFail("Expected a media playlist")
        }
        XCTAssertFalse(media.isLive)
        XCTAssertEqual(media.targetDuration, 10)
        XCTAssertEqual(media.segments.map(\.sequence), [7, 8, 9])
        XCTAssertEqual(media.duration, 23.5, accuracy: 0.001)
        XCTAssertEqual(media.segments[0].url.absoluteString, "https://cdn.example.com/video/seg7.ts")
        XCTAssertEqual(media.segments[2].url.absoluteString, "https://other.example.com/seg9.ts")
        XCTAssertFalse(media.usesFragmentedMP4)
        XCTAssertFalse(media.isProtected)
    }

    func testAPlaylistWithoutAnEndIsLive() throws {
        let text = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\na.ts\n#EXTINF:4,\nb.ts\n"
        guard case let .media(media) = try XCTUnwrap(HLSPlaylist.parse(text, base: base)) else {
            return XCTFail("Expected a media playlist")
        }
        XCTAssertTrue(media.isLive)
    }

    func testAESKeysByteRangesAndInitSectionsAreRead() throws {
        let text = """
        #EXTM3U
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-MAP:URI="init.mp4"
        #EXT-X-KEY:METHOD=AES-128,URI="https://keys.example.com/k1",IV=0x000102030405060708090A0B0C0D0E0F
        #EXT-X-BYTERANGE:1000@0
        #EXTINF:6,
        all.m4s
        #EXT-X-BYTERANGE:500
        #EXTINF:6,
        all.m4s
        """
        guard case let .media(media) = try XCTUnwrap(HLSPlaylist.parse(text, base: base)) else {
            return XCTFail("Expected a media playlist")
        }
        XCTAssertFalse(media.isLive)
        XCTAssertTrue(media.usesFragmentedMP4)
        XCTAssertFalse(media.isProtected)
        let first = media.segments[0]
        XCTAssertEqual(first.key.method, .aes128)
        XCTAssertEqual(first.key.url?.absoluteString, "https://keys.example.com/k1")
        XCTAssertEqual(first.key.iv, Data((0..<16).map { UInt8($0) }))
        XCTAssertEqual(first.map?.absoluteString, "https://cdn.example.com/video/init.mp4")
        XCTAssertEqual(first.byteRange?.length, 1000)
        XCTAssertEqual(first.byteRange?.offset, 0)
        // A range without @ starts where the last one ended.
        XCTAssertEqual(media.segments[1].byteRange?.length, 500)
        XCTAssertEqual(media.segments[1].byteRange?.offset, 1000)
    }

    func testDRMIsRecognisedAsProtected() throws {
        let fairPlay = "#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://abc\",KEYFORMAT=\"com.apple.streamingkeydelivery\"\n#EXTINF:6,\na.ts\n#EXT-X-ENDLIST"
        guard case let .media(media) = try XCTUnwrap(HLSPlaylist.parse(fairPlay, base: base)) else {
            return XCTFail("Expected a media playlist")
        }
        XCTAssertTrue(media.isProtected)

        let aesWithSkd = "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"skd://abc\"\n#EXTINF:6,\na.ts\n#EXT-X-ENDLIST"
        guard case let .media(other) = try XCTUnwrap(HLSPlaylist.parse(aesWithSkd, base: base)) else {
            return XCTFail("Expected a media playlist")
        }
        XCTAssertTrue(other.isProtected)
    }

    func testSomethingElseIsNotAPlaylist() {
        XCTAssertNil(HLSPlaylist.parse("<html><body>Not found</body></html>", base: base))
        XCTAssertNotNil(HLSPlaylist.parse("\u{FEFF}#EXTM3U\n#EXT-X-ENDLIST", base: base))
    }

    func testAttributesKeepQuotedCommas() {
        let values = HLSPlaylist.attributes(#"BANDWIDTH=1,CODECS="avc1.64001f,mp4a.40.2",NAME="A, B""#)
        XCTAssertEqual(values["BANDWIDTH"], "1")
        XCTAssertEqual(values["CODECS"], "avc1.64001f,mp4a.40.2")
        XCTAssertEqual(values["NAME"], "A, B")
    }

    func testHexData() {
        XCTAssertEqual(HLSPlaylist.hexData("0x0aFF"), Data([0x0A, 0xFF]))
        XCTAssertNil(HLSPlaylist.hexData("0xABC"))
        XCTAssertNil(HLSPlaylist.hexData("zz"))
    }

    // MARK: - Ranges

    func testTheTotalComesFromContentRange() {
        XCTAssertEqual(FileTransfer.total(fromContentRange: "bytes 0-99/1234"), 1234)
        XCTAssertEqual(FileTransfer.total(fromContentRange: "bytes 0-0/ 5000000"), 5_000_000)
        XCTAssertNil(FileTransfer.total(fromContentRange: "bytes 0-99/*"))
        XCTAssertNil(FileTransfer.total(fromContentRange: nil))
    }

    // MARK: - Live line

    func testTimeLeft() {
        XCTAssertEqual(DownloadFormat.secondsLeft(received: 50, total: 150, bytesPerSecond: 10), 10)
        XCTAssertNil(DownloadFormat.secondsLeft(received: 50, total: -1, bytesPerSecond: 10))
        XCTAssertNil(DownloadFormat.secondsLeft(received: 50, total: 150, bytesPerSecond: 0))
        XCTAssertNil(DownloadFormat.secondsLeft(received: 150, total: 150, bytesPerSecond: 10))
    }

    func testPercentAndDuration() {
        XCTAssertEqual(DownloadFormat.percent(0.426), "42%")
        XCTAssertEqual(DownloadFormat.percent(1.5), "100%")
        XCTAssertEqual(DownloadFormat.duration(65), "1:05")
        XCTAssertEqual(DownloadFormat.duration(3723), "1:02:03")
    }

    func testTheSpeedIsInMegabits() {
        // 1.25 MB a second is 10 Mbps.
        XCTAssertTrue(DownloadFormat.speed(1_250_000).contains("10"))
        XCTAssertTrue(DownloadFormat.speed(1_250_000).contains("Mbps"))
    }

    func testTheSpeedAveragesTheLastSeconds() {
        // Bytes so far, at a time in seconds.
        var speed = DownloadSpeed()
        speed.add(bytes: 0, at: 100)
        speed.add(bytes: 1_000_000, at: 101)
        speed.add(bytes: 2_000_000, at: 102)
        XCTAssertEqual(speed.bytesPerSecond, 1_000_000, accuracy: 1)
        // Samples older than the window drop out.
        speed.add(bytes: 2_000_000, at: 110)
        XCTAssertEqual(speed.bytesPerSecond, 0)
    }

    // MARK: - Page media

    func testMediaKinds() {
        XCTAssertEqual(PageMedia.kind(of: URL(string: "https://a.com/live/index.m3u8?token=1")!), .hls)
        XCTAssertEqual(PageMedia.kind(of: URL(string: "https://a.com/manifest.mpd")!), .dash)
        XCTAssertEqual(PageMedia.kind(of: URL(string: "https://a.com/movie.mp4")!), .video)
        XCTAssertEqual(PageMedia.kind(of: URL(string: "https://a.com/song.mp3")!), .audio)
        XCTAssertNil(PageMedia.kind(of: URL(string: "https://a.com/video/seg-12.mp4")!))
        XCTAssertNil(PageMedia.kind(of: URL(string: "https://a.com/init.mp4")!))
        XCTAssertNil(PageMedia.kind(of: URL(string: "https://a.com/page.html")!))
        XCTAssertNil(PageMedia.kind(of: URL(string: "blob:https://a.com/123")!))
    }

    func testLinkCategories() {
        XCTAssertEqual(PageMedia.category(of: URL(string: "https://a.com/f/report.PDF")!), .document)
        XCTAssertEqual(PageMedia.category(of: URL(string: "https://a.com/app.ipa")!), .app)
        XCTAssertEqual(PageMedia.category(of: URL(string: "https://a.com/x.tar.gz")!), .archive)
        XCTAssertEqual(PageMedia.category(of: URL(string: "https://a.com/photo.webp")!), .image)
        XCTAssertNil(PageMedia.category(of: URL(string: "https://a.com/about")!))
        XCTAssertNil(PageMedia.category(of: URL(string: "https://a.com/index.php")!))
    }

    // MARK: - Requests

    @MainActor
    func testOnlySecureGetRequestsAreTakenOver() {
        XCTAssertTrue(DownloadManager.canTakeOver(URLRequest(url: URL(string: "https://a.com/f.zip")!)))
        XCTAssertFalse(DownloadManager.canTakeOver(URLRequest(url: URL(string: "http://a.com/f.zip")!)))
        var post = URLRequest(url: URL(string: "https://a.com/f.zip")!)
        post.httpMethod = "POST"
        XCTAssertFalse(DownloadManager.canTakeOver(post))
        XCTAssertFalse(DownloadManager.canTakeOver(nil))
    }

    @MainActor
    func testCookiesFollowDomainAndPath() throws {
        func cookie(_ domain: String, path: String = "/", secure: Bool = false) throws -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: "a", .value: "1", .domain: domain, .path: path]
            if secure { properties[.secure] = "TRUE" }
            return try XCTUnwrap(HTTPCookie(properties: properties))
        }
        let url = URL(string: "https://www.example.com/files/a.zip")!
        XCTAssertTrue(DownloadManager.cookie(try cookie(".example.com"), appliesTo: url))
        XCTAssertTrue(DownloadManager.cookie(try cookie("www.example.com"), appliesTo: url))
        XCTAssertFalse(DownloadManager.cookie(try cookie("example.com"), appliesTo: url))
        XCTAssertFalse(DownloadManager.cookie(try cookie(".other.com"), appliesTo: url))
        XCTAssertFalse(DownloadManager.cookie(try cookie(".ample.com"), appliesTo: url))
        XCTAssertTrue(DownloadManager.cookie(try cookie(".example.com", path: "/files"), appliesTo: url))
        XCTAssertFalse(DownloadManager.cookie(try cookie(".example.com", path: "/fil"), appliesTo: url))
        XCTAssertFalse(DownloadManager.cookie(try cookie(".example.com", secure: true), appliesTo: URL(string: "http://www.example.com/")!))
    }

    @MainActor
    func testHeadersGoOnlyWhereTheyApply() throws {
        let session = try XCTUnwrap(HTTPCookie(properties: [.name: "s", .value: "1", .domain: ".example.com", .path: "/"]))
        let headers = RequestHeaders(
            userAgent: "Agent/1",
            page: URL(string: "https://www.example.com/watch?v=1")!,
            cookies: [session]
        )
        let own = headers.fields(for: URL(string: "https://media.example.com/v/index.m3u8")!)
        XCTAssertEqual(own["Cookie"], "s=1")
        XCTAssertEqual(own["User-Agent"], "Agent/1")
        XCTAssertEqual(own["Origin"], "https://www.example.com")
        XCTAssertEqual(own["Referer"], "https://www.example.com/")
        let samePage = headers.fields(for: URL(string: "https://www.example.com/v/a.ts")!)
        XCTAssertEqual(samePage["Referer"], "https://www.example.com/watch?v=1")
        // A piece on another server: no cookies, and only the site as referrer.
        let other = headers.fields(for: URL(string: "https://cdn.other.net/seg1.ts")!)
        XCTAssertNil(other["Cookie"])
        XCTAssertEqual(other["Referer"], "https://www.example.com/")
        XCTAssertEqual(other["User-Agent"], "Agent/1")
    }

    @MainActor
    func testRefererLeavesOutSignInAndFragment() {
        let headers = RequestHeaders(page: URL(string: "https://me:secret@www.example.com/watch?v=1#t=30")!)
        XCTAssertEqual(headers.fields(for: URL(string: "https://www.example.com/a.ts")!)["Referer"], "https://www.example.com/watch?v=1")
    }

    @MainActor
    func testStrictCookiesStayOffOtherSites() throws {
        func cookie(_ name: String, _ policy: HTTPCookieStringPolicy?) throws -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "1", .domain: ".victim.com", .path: "/"]
            if let policy { properties[.sameSitePolicy] = policy.rawValue }
            return try XCTUnwrap(HTTPCookie(properties: properties))
        }
        let jar = [try cookie("strict", .sameSiteStrict), try cookie("lax", .sameSiteLax), try cookie("none", nil)]
        let url = URL(string: "https://www.victim.com/action.m3u8")!
        // What a page's player asks for: no other site's cookies at all.
        let fromOther = RequestHeaders(page: URL(string: "https://evil.example/")!, cookies: jar).fields(for: url)["Cookie"]
        XCTAssertNil(fromOther)
        // A file link opened: Lax and unmarked ones, never Strict.
        let linked = RequestHeaders(page: URL(string: "https://evil.example/")!, cookies: jar, isNavigation: true)
            .fields(for: url)["Cookie"] ?? ""
        XCTAssertFalse(linked.contains("strict="))
        XCTAssertTrue(linked.contains("lax="))
        XCTAssertTrue(linked.contains("none="))
        let fromOwn = RequestHeaders(page: URL(string: "https://victim.com/")!, cookies: jar).fields(for: url)["Cookie"] ?? ""
        XCTAssertTrue(fromOwn.contains("strict="))
    }

    func testOddSequenceNumbersDontStopTheApp() throws {
        for number in ["-5", "9223372036854775807"] {
            let text = "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:\(number)\n#EXTINF:6,\na.ts\n#EXTINF:6,\nb.ts\n#EXT-X-ENDLIST"
            guard case let .media(media) = try XCTUnwrap(HLSPlaylist.parse(text, base: base)) else {
                return XCTFail("Expected a media playlist")
            }
            XCTAssertTrue(media.segments.allSatisfy { $0.sequence >= 0 }, number)
        }
    }

    @MainActor
    func testRedirectsGetTheirOwnHeaders() throws {
        let session = try XCTUnwrap(HTTPCookie(properties: [.name: "s", .value: "1", .domain: ".example.com", .path: "/"]))
        let headers = RequestHeaders(page: URL(string: "https://www.example.com/")!, cookies: [session])
        var first = headers.request(URL(string: "https://www.example.com/file.zip")!)
        first.setValue("bytes=10-", forHTTPHeaderField: "Range")
        XCTAssertEqual(first.value(forHTTPHeaderField: "Cookie"), "s=1")
        // URLSession hands the old headers to the new address.
        var moved = first
        moved.url = URL(string: "https://files.other.net/file.zip")
        let followed = try XCTUnwrap(headers.redirected(moved))
        XCTAssertNil(followed.value(forHTTPHeaderField: "Cookie"))
        XCTAssertEqual(followed.value(forHTTPHeaderField: "Range"), "bytes=10-")
        moved.url = URL(string: "http://files.other.net/file.zip")
        XCTAssertNil(headers.redirected(moved))
    }

    func testPlaylistsListOnlySecureAddresses() throws {
        let text = """
        #EXTM3U
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXTINF:6,
        http://192.168.1.1/admin.ts
        #EXTINF:6,
        file:///var/mobile/a.ts
        #EXTINF:6,
        good.ts
        #EXT-X-ENDLIST
        """
        guard case let .media(media) = try XCTUnwrap(HLSPlaylist.parse(text, base: base)) else {
            return XCTFail("Expected a media playlist")
        }
        XCTAssertEqual(media.segments.map(\.url.absoluteString), ["https://cdn.example.com/video/good.ts"])

        let plainKey = "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"http://keys.example.com/k\"\n#EXTINF:6,\na.ts\n#EXT-X-ENDLIST"
        guard case let .media(locked) = try XCTUnwrap(HLSPlaylist.parse(plainKey, base: base)) else {
            return XCTFail("Expected a media playlist")
        }
        XCTAssertNotEqual(locked.segments.first?.key.method, .aes128)
    }

    /// Players that load their playlist from an address without ".m3u8".
    func testPlaylistAddressesWithoutTheNameAreGuessed() {
        XCTAssertTrue(PageMedia.looksLikePlaylist(URL(string: "https://vixcloud.example/playlist/803138?token=x&b=1")!))
        XCTAssertTrue(PageMedia.looksLikePlaylist(URL(string: "https://a.example.com/get?type=m3u8")!))
        XCTAssertTrue(PageMedia.looksLikePlaylist(URL(string: "https://a.example.com/v/42/master")!))
        XCTAssertFalse(PageMedia.looksLikePlaylist(URL(string: "https://a.example.com/api/stats")!))
        XCTAssertFalse(PageMedia.looksLikePlaylist(URL(string: "https://a.example.com/playlists/42")!))
        XCTAssertFalse(PageMedia.looksLikePlaylist(URL(string: "http://a.example.com/playlist/1")!), "HTTPS only")
    }

    /// A server that turns extra connections away gets one next time.
    /// Kick starts a video packet with the end of the picture before.
    func testAPictureEndsAtTheNextStartCode() {
        XCTAssertEqual(TSRemuxer.firstStartCode([0xBE, 0x1A, 0, 0, 0, 1, 9]), 2)
        XCTAssertEqual(TSRemuxer.firstStartCode([0, 0, 1, 9]), 0)
        XCTAssertEqual(TSRemuxer.firstStartCode([0, 0, 0, 1, 9]), 0)
        XCTAssertNil(TSRemuxer.firstStartCode([0xBE, 0, 0, 3, 1]))
    }

    /// AAC LC, 48 kHz, stereo: a whole ES descriptor, as players expect.
    func testTheSoundCookieIsAWholeDescriptor() {
        let cookie = TSRemuxer.audioCookie(objectType: 2, rateIndex: 3, channels: 2)
        XCTAssertEqual(cookie.count, 27)
        XCTAssertEqual(Array(cookie.prefix(2)), [0x03, 25])
        XCTAssertEqual(Array(cookie[5...8]), [0x04, 17, 0x40, 0x15])
        XCTAssertEqual(Array(cookie[20...23]), [0x05, 0x02, 0x11, 0x90])
        XCTAssertEqual(Array(cookie.suffix(3)), [0x06, 0x01, 0x02])
    }

    func testRefusedConnectionsAreToldApart() {
        XCTAssertTrue(DownloadManager.refusesExtraConnections(HTTPError(status: 503)))
        XCTAssertTrue(DownloadManager.refusesExtraConnections(HTTPError(status: 429)))
        XCTAssertTrue(DownloadManager.refusesExtraConnections(URLError(.networkConnectionLost)))
        XCTAssertFalse(DownloadManager.refusesExtraConnections(HTTPError(status: 500)))
        XCTAssertFalse(DownloadManager.refusesExtraConnections(URLError(.timedOut)))
    }

    func testOnlyPlausibleUserAgentsAreTaken() {
        XCTAssertTrue(PageMedia.isPlausibleUserAgent("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)"))
        XCTAssertFalse(PageMedia.isPlausibleUserAgent(""))
        XCTAssertFalse(PageMedia.isPlausibleUserAgent("Agent\r\nCookie: x=1"))
        XCTAssertFalse(PageMedia.isPlausibleUserAgent(String(repeating: "a", count: 600)))
        XCTAssertFalse(PageMedia.isPlausibleUserAgent("Agent \u{1F600}"))
    }

    @MainActor
    func testTheSummaryChangesOnlyWithStates() {
        func item(_ state: DownloadItem.State) -> DownloadItem {
            DownloadItem(id: UUID(), kind: .file, state: state, url: URL(string: "https://a.com/f")!, fileName: "f", createdAt: Date())
        }
        var items = [item(.running), item(.queued), item(.paused), item(.saved), item(.failed)]
        let summary = DownloadManager.Summary(items)
        XCTAssertEqual(summary.activeCount, 2)
        XCTAssertTrue(summary.canPause)
        XCTAssertTrue(summary.canResume)
        XCTAssertTrue(summary.hasSaved)
        XCTAssertEqual(summary.endedCount, 2)
        XCTAssertFalse(summary.isEmpty)
        // Bytes arriving don't change it, so what shows it doesn't redraw.
        items[0].bytesReceived = 5_000
        XCTAssertEqual(DownloadManager.Summary(items), summary)
        XCTAssertTrue(DownloadManager.Summary([]).isEmpty)
    }

    @MainActor
    func testFileNamesComeFromTheAddress() {
        XCTAssertEqual(DownloadManager.fileName(from: URL(string: "https://a.com/dl/My%20File.zip?x=1")!), "My File.zip")
        XCTAssertEqual(DownloadManager.fileName(from: URL(string: "https://a.com/")!), "a.com")
    }
}
