@testable import BarTune
import XCTest

final class LyricsFetcherTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneLyricsFetcherTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private let sampleTrack = TrackInfo(
        id: "spotify:track:netease-yrc-test",
        title: "Dawn",
        artist: "Iris",
        album: "Daybreak",
        duration: 200.0,
        artworkURL: nil
    )

    func testNetEaseRequestsDisableCookiesAndUseLyricV1Endpoint() async throws {
        let recordedRequests = LockedRequests()
        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)

        let fetcher = LyricsFetcher(diskCache: diskCache) { request in
            recordedRequests.append(request)
            let url = try XCTUnwrap(request.url)

            if url.host == "music.163.com", url.path == "/api/search/get" {
                let json = """
                {
                  "result": {
                    "songs": [
                      {
                        "id": 42,
                        "name": "Dawn",
                        "duration": 200000,
                        "artists": [{"name": "Iris"}]
                      }
                    ]
                  }
                }
                """
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(json.utf8), response)
            }

            if url.host == "music.163.com", url.path == "/api/song/lyric/v1" {
                let json = #"""
                {
                  "code": 200,
                  "lrc": {
                    "version": 1,
                    "lyric": "{\"t\":0,\"c\":[{\"tx\":\"作词 : Iris\"}]}\n[00:01.00]Hello"
                  },
                  "yrc": {
                    "version": 1,
                    "lyric": "{\"t\":0,\"c\":[{\"tx\":\"作词 : Iris\"}]}\n[1000,2000](1000,1000,0)Hel(2000,1000,0)lo"
                  }
                }
                """#
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(json.utf8), response)
            }

            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }

        let lines = await fetcher.fetchLyrics(for: sampleTrack)

        XCTAssertEqual(lines.count, 1)
        let firstLine = try XCTUnwrap(lines.first)
        XCTAssertEqual(firstLine.text, "Hello")
        XCTAssertEqual(firstLine.words.map(\.text), ["Hel", "lo"])

        let requests = recordedRequests.all()
        let netEaseRequests = requests.filter { $0.url?.host == "music.163.com" }
        XCTAssertEqual(netEaseRequests.map { $0.url?.path }, ["/api/search/get", "/api/song/lyric/v1"])
        XCTAssertTrue(
            netEaseRequests.allSatisfy { !$0.httpShouldHandleCookies },
            "NetEase requests must disable cookies so NMTID is never persisted or sent"
        )
        let lyricRequest = try XCTUnwrap(netEaseRequests.last)
        XCTAssertEqual(lyricRequest.url?.query, "id=42&lv=1&yv=1")
    }

    func testPreFixDiskCacheEntryTriggersRefetchAndUpgradesToWordTimedYRC() async throws {
        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let plainLines = [LyricLine(id: 0, timestamp: 1.0, text: "Old plain")]
        diskCache.save(
            trackId: sampleTrack.id,
            lines: plainLines,
            title: sampleTrack.title,
            artist: sampleTrack.artist,
            cacheVersion: nil
        )
        XCTAssertNil(diskCache.loadEntry(trackId: sampleTrack.id)?.cacheVersion)

        let recordedRequests = LockedRequests()
        let fetcher = LyricsFetcher(diskCache: diskCache) { request in
            recordedRequests.append(request)
            let url = try XCTUnwrap(request.url)

            if url.host == "music.163.com", url.path == "/api/search/get" {
                let json = """
                {"result":{"songs":[{"id":42,"name":"Dawn","duration":200000,"artists":[{"name":"Iris"}]}]}}
                """
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(json.utf8), response)
            }
            if url.host == "music.163.com", url.path == "/api/song/lyric/v1" {
                let json = """
                {"yrc":{"lyric":"[1000,2000](1000,1000,0)Up(2000,1000,0)graded"}}
                """
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(json.utf8), response)
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }

        let upgraded = await fetcher.fetchLyrics(for: sampleTrack)
        XCTAssertEqual(upgraded.map(\.text), ["Upgraded"])
        XCTAssertEqual(upgraded.first?.words.map(\.text), ["Up", "graded"])
        XCTAssertFalse(recordedRequests.all().isEmpty)

        let savedEntry = try XCTUnwrap(diskCache.loadEntry(trackId: sampleTrack.id))
        XCTAssertEqual(savedEntry.cacheVersion, CachedLyricsEntry.currentCacheVersion)
        XCTAssertEqual(savedEntry.lines.first?.words.map(\.text), ["Up", "graded"])
    }

    func testPostFixDiskCacheEntryWithEmptyWordsShortCircuitsWithoutRefetch() async {
        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let plainLines = [LyricLine(id: 0, timestamp: 1.0, text: "Plain cached")]
        diskCache.save(
            trackId: sampleTrack.id,
            lines: plainLines,
            title: sampleTrack.title,
            artist: sampleTrack.artist,
            cacheVersion: CachedLyricsEntry.currentCacheVersion
        )

        let recordedRequests = LockedRequests()
        let fetcher = LyricsFetcher(diskCache: diskCache) { request in
            recordedRequests.append(request)
            throw URLError(.notConnectedToInternet)
        }

        let loaded = await fetcher.fetchLyrics(for: sampleTrack)
        XCTAssertEqual(loaded, plainLines)
        XCTAssertTrue(recordedRequests.all().isEmpty, "Post-fix cached entries without YRC words must not re-fetch")
    }

    func testPreFixDiskCacheUpgradeTransientFailureReturnsFallbackWithoutBumpingCacheVersion() async throws {
        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let plainLines = [LyricLine(id: 0, timestamp: 1.0, text: "Fallback line")]
        diskCache.save(
            trackId: sampleTrack.id,
            lines: plainLines,
            title: sampleTrack.title,
            artist: sampleTrack.artist,
            cacheVersion: nil
        )

        let recordedRequests = LockedRequests()
        let failingFetcher = LyricsFetcher(diskCache: diskCache) { request in
            recordedRequests.append(request)
            throw URLError(.notConnectedToInternet)
        }

        let result = await failingFetcher.lookupLyrics(for: sampleTrack)
        XCTAssertEqual(result, plainLines)
        XCTAssertFalse(recordedRequests.all().isEmpty)

        let diskEntryAfterFailure = try XCTUnwrap(diskCache.loadEntry(trackId: sampleTrack.id))
        XCTAssertNil(
            diskEntryAfterFailure.cacheVersion,
            "Transient network failures must not bump cacheVersion on pre-fix disk entries"
        )
        XCTAssertEqual(diskEntryAfterFailure.lines, plainLines)

        let recoveringFetcher = LyricsFetcher(diskCache: diskCache) { request in
            let url = try XCTUnwrap(request.url)
            if url.host == "music.163.com", url.path == "/api/search/get" {
                let json = """
                {"result":{"songs":[{"id":42,"name":"Dawn","duration":200000,"artists":[{"name":"Iris"}]}]}}
                """
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(json.utf8), response)
            }
            if url.host == "music.163.com", url.path == "/api/song/lyric/v1" {
                let json = """
                {"yrc":{"lyric":"[1000,2000](1000,1000,0)Recov(2000,1000,0)ered"}}
                """
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(json.utf8), response)
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }

        let upgraded = await recoveringFetcher.fetchLyrics(for: sampleTrack)
        XCTAssertEqual(upgraded.map(\.text), ["Recovered"])
        XCTAssertEqual(upgraded.first?.words.map(\.text), ["Recov", "ered"])
        XCTAssertEqual(diskCache.loadEntry(trackId: sampleTrack.id)?.cacheVersion, CachedLyricsEntry.currentCacheVersion)
    }

    func testPreFixDiskCacheEntryWithoutYRCOnNetworkStampsCacheVersionOnce() async {
        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let plainLines = [LyricLine(id: 0, timestamp: 1.0, text: "Plain LRCLIB")]
        diskCache.save(
            trackId: sampleTrack.id,
            lines: plainLines,
            title: sampleTrack.title,
            artist: sampleTrack.artist,
            cacheVersion: nil
        )

        let firstRequests = LockedRequests()
        let firstFetcher = LyricsFetcher(diskCache: diskCache) { request in
            firstRequests.append(request)
            let url = try XCTUnwrap(request.url)
            if url.host == "lrclib.net", url.path == "/api/get" {
                let json = #"{"syncedLyrics":"[00:01.00]Plain LRCLIB","trackName":"Dawn","artistName":"Iris","duration":200}"#
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(json.utf8), response)
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }

        let fetched = await firstFetcher.fetchLyrics(for: sampleTrack)
        XCTAssertEqual(fetched.map(\.text), ["Plain LRCLIB"])
        XCTAssertFalse(firstRequests.all().isEmpty)
        XCTAssertEqual(diskCache.loadEntry(trackId: sampleTrack.id)?.cacheVersion, CachedLyricsEntry.currentCacheVersion)

        let secondRequests = LockedRequests()
        let secondFetcher = LyricsFetcher(diskCache: diskCache) { request in
            secondRequests.append(request)
            throw URLError(.notConnectedToInternet)
        }
        let cachedAgain = await secondFetcher.fetchLyrics(for: sampleTrack)
        XCTAssertEqual(cachedAgain.map(\.text), ["Plain LRCLIB"])
        XCTAssertTrue(secondRequests.all().isEmpty)
    }

    func testNetEaseOutageOnFirstLookupAsksNetEaseAgainOnLaterPlay() async throws {
        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let netEaseDown = LockedFlag(true)
        let fetcher = LyricsFetcher(diskCache: diskCache) { request in
            let url = try XCTUnwrap(request.url)
            var body: String?
            switch (url.host, url.path) {
            case ("music.163.com", _) where netEaseDown.value:
                throw URLError(.timedOut)
            case ("music.163.com", "/api/search/get"):
                body = #"{"result":{"songs":[{"id":42,"name":"Dawn","duration":200000,"artists":[{"name":"Iris"}]}]}}"#
            case ("music.163.com", "/api/song/lyric/v1"):
                body = #"{"yrc":{"lyric":"[1000,2000](1000,1000,0)Re(2000,1000,0)tried"}}"#
            case ("lrclib.net", "/api/get"):
                body = #"{"syncedLyrics":"[00:01.00]Line only","trackName":"Dawn","artistName":"Iris","duration":200}"#
            default:
                break
            }
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)
            )
            return (Data((body ?? "").utf8), response)
        }

        let firstPlay = await fetcher.lookupLyrics(for: sampleTrack)
        XCTAssertEqual(firstPlay?.map(\.text), ["Line only"])
        XCTAssertEqual(diskCache.loadEntry(trackId: sampleTrack.id)?.lines.map(\.text), ["Line only"])

        netEaseDown.value = false
        let laterPlay = await fetcher.fetchLyrics(for: sampleTrack)
        XCTAssertEqual(laterPlay.first?.words.map(\.text), ["Re", "tried"])
        let savedEntry = try XCTUnwrap(diskCache.loadEntry(trackId: sampleTrack.id))
        XCTAssertEqual(savedEntry.cacheVersion, CachedLyricsEntry.currentCacheVersion)
        XCTAssertEqual(savedEntry.lines.first?.words.map(\.text), ["Re", "tried"])
    }

    func testNetEaseAnswerWithoutYRCCachesLinesWithoutLaterRefetch() async {
        for lrclibExactDown in [false, true] {
            let diskCache = LyricsDiskCache(
                directory: tempDir.appendingPathComponent(lrclibExactDown ? "exact-down" : "exact-up", isDirectory: true),
                maxEntries: 10
            )
            let synced = "[00:01.00]Line only"
            let fetcher = LyricsFetcher(diskCache: diskCache) { request in
                let url = try XCTUnwrap(request.url)
                var status = 200
                var body: String?
                switch (url.host, url.path) {
                case ("music.163.com", "/api/search/get"):
                    body = #"{"result":{"songs":[{"id":42,"name":"Dawn","duration":200000,"artists":[{"name":"Iris"}]}]}}"#
                case ("music.163.com", "/api/song/lyric/v1"):
                    body = #"{"lrc":{"lyric":"[00:01.00]Line only"}}"#
                case ("lrclib.net", "/api/get"):
                    if lrclibExactDown {
                        status = 503
                    } else {
                        body = #"{"syncedLyrics":"\#(synced)","trackName":"Dawn","artistName":"Iris","duration":200}"#
                    }
                case ("lrclib.net", "/api/search"):
                    body = #"[{"syncedLyrics":"\#(synced)","trackName":"Dawn","artistName":"Iris","duration":200}]"#
                default:
                    status = 404
                }
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
                return (Data((body ?? "").utf8), response)
            }

            let lines = await fetcher.fetchLyrics(for: sampleTrack)
            XCTAssertEqual(lines.map(\.text), ["Line only"], "lrclibExactDown: \(lrclibExactDown)")
            XCTAssertEqual(
                diskCache.loadEntry(trackId: sampleTrack.id)?.cacheVersion,
                CachedLyricsEntry.currentCacheVersion,
                "lrclibExactDown: \(lrclibExactDown)"
            )

            let laterRequests = LockedRequests()
            let laterFetcher = LyricsFetcher(diskCache: diskCache) { request in
                laterRequests.append(request)
                throw URLError(.notConnectedToInternet)
            }
            let cachedAgain = await laterFetcher.fetchLyrics(for: sampleTrack)
            XCTAssertEqual(cachedAgain.map(\.text), ["Line only"], "lrclibExactDown: \(lrclibExactDown)")
            XCTAssertTrue(laterRequests.all().isEmpty, "lrclibExactDown: \(lrclibExactDown)")
        }
    }

    func testConfirmedEmptyMissIsCachedInMemory() async {
        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let requests = LockedRequests()
        let fetcher = LyricsFetcher(diskCache: diskCache) { request in
            requests.append(request)
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }
        let noAlbumTrack = TrackInfo(
            id: "browser:www.youtube.com:NoLyrics|Artist",
            title: "NoLyrics",
            artist: "Artist",
            album: "",
            duration: 200.0,
            artworkURL: nil
        )

        let first = await fetcher.fetchLyrics(for: noAlbumTrack)
        XCTAssertTrue(first.isEmpty)
        let firstCount = requests.all().count
        XCTAssertGreaterThan(firstCount, 0)

        let second = await fetcher.fetchLyrics(for: noAlbumTrack)
        XCTAssertTrue(second.isEmpty)
        XCTAssertEqual(requests.all().count, firstCount, "Confirmed miss should be cached in memory")
    }

    func testLRCLibExactRetryUsesTheCleanedTitleWhenTheRawTitleMisses() async {
        let liveTrack = TrackInfo(
            id: "browser:www.youtube.com:Hotel California (Live 1977)|Eagles",
            title: "Hotel California (Live 1977)",
            artist: "Eagles",
            album: "",
            duration: 404.7,
            artworkURL: nil
        )
        let requests = LockedRequests()
        let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            requests.append(request)
            let url = try XCTUnwrap(request.url)
            let trackName = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "track_name" }?.value
            let duration = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "duration" }?.value
            var body: String?
            if url.host == "lrclib.net", url.path == "/api/get", trackName == "Hotel California", duration == "405" {
                body = #"{"id":18746294,"syncedLyrics":"[01:05.00]Up ahead in the distance","trackName":"Hotel California","artistName":"Eagles","duration":403.6,"instrumental":false}"#
            }
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)
            )
            return (Data((body ?? "").utf8), response)
        }

        let lines = await fetcher.fetchLyrics(for: liveTrack)

        XCTAssertEqual(lines.map(\.text), ["Up ahead in the distance"])
        let exactTitles = requests.all().compactMap { request -> String? in
            guard let url = request.url, url.host == "lrclib.net", url.path == "/api/get" else { return nil }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "track_name" }?.value
        }
        XCTAssertEqual(exactTitles, ["Hotel California (Live 1977)", "Hotel California"])
    }

    func testUndecoratedMissRetriesTheRolesNotDecorations() async {
        let cleanTrack = TrackInfo(
            id: "browser:www.youtube.com:Hotel California|Eagles",
            title: "Hotel California",
            artist: "Eagles",
            album: "",
            duration: 404.7,
            artworkURL: nil
        )
        let requests = LockedRequests()
        let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            requests.append(request)
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }

        let lines = await fetcher.fetchLyrics(for: cleanTrack)

        XCTAssertTrue(lines.isEmpty)
        let exactTitles = requests.all().compactMap { request -> String? in
            guard let url = request.url, url.host == "lrclib.net", url.path == "/api/get" else { return nil }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "track_name" }?.value
        }
        XCTAssertEqual(exactTitles, ["Hotel California", "Eagles"], "An undecorated miss retries the roles, not decorations")
    }

    func testRetriesTheLookupWithArtistAndTitleSwappedWhenThePairMisses() async {
        let swappedTrack = TrackInfo(
            id: "browser:www.youtube.com:Eagles|Hotel California (Live Unplugged)",
            title: "Eagles",
            artist: "Hotel California (Live Unplugged)",
            album: "",
            duration: 427.0,
            artworkURL: nil
        )
        let requests = LockedRequests()
        let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            requests.append(request)
            let url = try XCTUnwrap(request.url)
            let trackName = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "track_name" }?.value
            let duration = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "duration" }?.value
            var body: String?
            if url.host == "lrclib.net", url.path == "/api/get", trackName == "Hotel California", duration == "427" {
                body = #"{"id":18956842,"syncedLyrics":"[01:05.00]On a dark desert highway","trackName":"Hotel California","artistName":"Eagles","duration":428.4,"instrumental":false}"#
            }
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)
            )
            return (Data((body ?? "").utf8), response)
        }

        let lines = await fetcher.fetchLyrics(for: swappedTrack)

        XCTAssertEqual(lines.map(\.text), ["On a dark desert highway"])
        let exactTitles = requests.all().compactMap { request -> String? in
            guard let url = request.url, url.host == "lrclib.net", url.path == "/api/get" else { return nil }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "track_name" }?.value
        }
        XCTAssertEqual(exactTitles, ["Eagles", "Hotel California (Live Unplugged)", "Hotel California"])
    }

    func testIssueTitleRecoversLyricsThroughTheSwappedRetry() async throws {
        let payload = [
            "BROWSER",
            "playing",
            "browser:www.youtube.com:Hotel California (Live Unplugged) - Eagles | 1994 MTV Live|BG's Repair Station",
            "Hotel California (Live Unplugged) - Eagles | 1994 MTV Live",
            "BG's Repair Station",
            "",
            "427.0",
            "30.0",
            "",
        ].joined(separator: "\u{1F}")
        let track = try XCTUnwrap(BrowserMediaParser.parsePayload(payload)?.track)
        let requests = LockedRequests()
        let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            requests.append(request)
            let url = try XCTUnwrap(request.url)
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
            var body: String?
            if url.host == "lrclib.net", url.path == "/api/search" {
                body = "[]"
            } else if url.host == "lrclib.net", url.path == "/api/get",
                      value("track_name") == "Hotel California", value("artist_name") == "Eagles", value("duration") == "427" {
                body = #"{"id":18956842,"syncedLyrics":"[01:05.00]On a dark desert highway","trackName":"Hotel California","artistName":"Eagles","duration":428.4,"instrumental":false}"#
            }
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)
            )
            return (Data((body ?? "").utf8), response)
        }

        let lines = await fetcher.fetchLyrics(for: track)

        XCTAssertEqual(lines.map(\.text), ["On a dark desert highway"])
        let exactPairs = requests.all().compactMap { request -> String? in
            guard let url = request.url, url.host == "lrclib.net", url.path == "/api/get" else { return nil }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let title = query.first { $0.name == "track_name" }?.value ?? ""
            let artist = query.first { $0.name == "artist_name" }?.value ?? ""
            return "\(title) / \(artist)"
        }
        XCTAssertEqual(exactPairs.last, "Hotel California / Eagles")
    }

    func testSkipsTheSwappedRetryWhenTheStrippedTitleIsEmptyOrTheArtist() async {
        for (title, artist, passRequests) in [("(Live)", "Hotel California", 6), ("Eagles (Live)", "Eagles", 6)] {
            let requests = LockedRequests()
            let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
                requests.append(request)
                let url = try XCTUnwrap(request.url)
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
                return (Data(), response)
            }
            let track = TrackInfo(id: "browser:www.youtube.com:\(title)|\(artist)", title: title, artist: artist, album: "", duration: 200, artworkURL: nil)

            let lines = await fetcher.fetchLyrics(for: track)

            XCTAssertTrue(lines.isEmpty)
            XCTAssertEqual(requests.all().count, passRequests, "\(title) / \(artist) must not retry with the roles swapped")
        }
    }

    func testSwappedRetryTransientFailureIsNotCachedAsAMiss() async {
        final class RetryPhases: @unchecked Sendable {
            private let lock = NSLock()
            private var retryTransient = true
            private var netEaseSearches = 0
            func healRetry() {
                lock.lock()
                retryTransient = false
                lock.unlock()
            }
            func isRetryTransient() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return retryTransient
            }
            func recordNetEaseSearch() -> Int {
                lock.lock()
                defer { lock.unlock() }
                netEaseSearches += 1
                return netEaseSearches
            }
        }
        let phases = RetryPhases()
        let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            let url = try XCTUnwrap(request.url)
            let isNetEaseSearch = url.host == "music.163.com" && url.path == "/api/search/get"
            let searchIndex = isNetEaseSearch ? phases.recordNetEaseSearch() : 0
            let trackName = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "track_name" }?.value
            let isRetryPass = trackName == "Iris" || (isNetEaseSearch && searchIndex == 2)
            if isRetryPass, phases.isRetryTransient() {
                throw URLError(.notConnectedToInternet)
            }
            if url.host == "lrclib.net", url.path == "/api/get", trackName == "Iris" {
                let json = #"{"id":1,"syncedLyrics":"[00:01.00]Swapped roles found","trackName":"Iris","artistName":"Dawn","duration":200,"instrumental":false}"#
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(json.utf8), response)
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }
        let track = TrackInfo(id: "browser:www.youtube.com:Iris|Dawn", title: "Dawn", artist: "Iris", album: "", duration: 200, artworkURL: nil)

        let first = await fetcher.lookupLyrics(for: track)
        XCTAssertNil(first, "An unconfirmed swapped retry must stay retryable instead of caching a miss")

        phases.healRetry()
        let second = await fetcher.fetchLyrics(for: track)
        XCTAssertEqual(second.map(\.text), ["Swapped roles found"], "An unconfirmed retry must not be cached as a miss")
    }

    @MainActor
    func testSwappedRetryCancellationIsNotCachedAsAMiss() async {
        final class CancelHarness: @unchecked Sendable {
            private let lock = NSLock()
            private var searches = 0
            private var healed = false
            var retryStarted = false
            func recordNetEaseSearch() -> Bool {
                lock.lock()
                searches += 1
                let isSecond = searches == 2
                if isSecond { retryStarted = true }
                let sleep = isSecond && !healed
                lock.unlock()
                return sleep
            }
            func heal() {
                lock.lock()
                healed = true
                lock.unlock()
            }
        }
        let harness = CancelHarness()
        let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            let url = try XCTUnwrap(request.url)
            let isNetEaseSearch = url.host == "music.163.com" && url.path == "/api/search/get"
            if isNetEaseSearch, harness.recordNetEaseSearch() {
                try await Task.sleep(for: .milliseconds(800))
            }
            let trackName = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "track_name" }?.value
            if url.host == "lrclib.net", url.path == "/api/get", trackName == "Iris" {
                let json = #"{"id":1,"syncedLyrics":"[00:01.00]Swapped roles found","trackName":"Iris","artistName":"Dawn","duration":200,"instrumental":false}"#
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(json.utf8), response)
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }
        let track = TrackInfo(id: "browser:www.youtube.com:Iris|Dawn", title: "Dawn", artist: "Iris", album: "", duration: 200, artworkURL: nil)

        let task = Task { await fetcher.lookupLyrics(for: track) }
        let started = await waitUntil(timeout: .seconds(2)) { harness.retryStarted }
        XCTAssertTrue(started, "The swapped retry must start before the test cancels")
        task.cancel()
        let first = await task.value
        XCTAssertNil(first, "A cancelled swapped retry must stay retryable instead of caching a miss")

        harness.heal()
        let second = await fetcher.fetchLyrics(for: track)
        XCTAssertEqual(second.map(\.text), ["Swapped roles found"], "A cancelled retry must not be cached as a miss")
    }

    func testExactRetryUsesTheCleanedArtistWhenTheRawArtistMisses() async {
        let featuringTrack = TrackInfo(
            id: "browser:www.youtube.com:Hotel California|Eagles feat. Someone",
            title: "Hotel California",
            artist: "Eagles feat. Someone",
            album: "",
            duration: 404.7,
            artworkURL: nil
        )
        let requests = LockedRequests()
        let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            requests.append(request)
            let url = try XCTUnwrap(request.url)
            let artistName = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "artist_name" }?.value
            var body: String?
            if url.host == "lrclib.net", url.path == "/api/get", artistName == "Eagles" {
                body = #"{"id":18746294,"syncedLyrics":"[01:05.00]Up ahead in the distance","trackName":"Hotel California","artistName":"Eagles","duration":403.6,"instrumental":false}"#
            }
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)
            )
            return (Data((body ?? "").utf8), response)
        }

        let lines = await fetcher.fetchLyrics(for: featuringTrack)

        XCTAssertEqual(lines.map(\.text), ["Up ahead in the distance"])
        let exactArtists = requests.all().compactMap { request -> String? in
            guard let url = request.url, url.host == "lrclib.net", url.path == "/api/get" else { return nil }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "artist_name" }?.value
        }
        XCTAssertEqual(exactArtists, ["Eagles feat. Someone", "Eagles"])
    }

    func testCancelledInFlightLookupIsNotJoinedByTheNextCaller() async {
        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let requests = LockedRequests()
        let gate = OpenGate()
        let fetcher = LyricsFetcher(diskCache: diskCache) { request in
            requests.append(request)
            let url = try XCTUnwrap(request.url)
            let searchCalls = requests.all().filter { $0.url?.path == "/api/search/get" }.count
            if url.host == "music.163.com", url.path == "/api/search/get", searchCalls == 1 {
                await gate.wait()
                throw CancellationError()
            }
            let body = url.host == "lrclib.net" && url.path == "/api/get"
                ? #"{"syncedLyrics":"[00:01.00]Line only","trackName":"Dawn","artistName":"Iris","duration":200}"#
                : ""
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: body.isEmpty ? 404 : 200, httpVersion: nil, headerFields: nil)
            )
            return (Data(body.utf8), response)
        }

        let first = Task { await fetcher.lookupLyrics(for: sampleTrack) }
        let entered = await waitUntil {
            requests.all().contains { $0.url?.path == "/api/search/get" }
        }
        XCTAssertTrue(entered)
        first.cancel()
        let second = Task { await fetcher.lookupLyrics(for: sampleTrack) }
        let startedFresh = await waitUntil {
            requests.all().filter { $0.url?.path == "/api/search/get" }.count >= 2
        }
        XCTAssertTrue(startedFresh, "the next caller must start a fresh lookup, not join the cancelled one")
        gate.open()
        let lines = await second.value
        XCTAssertEqual(lines?.map(\.text), ["Line only"], "the fresh lookup must return its own lyrics")
        XCTAssertEqual(requests.all().filter { $0.url?.path == "/api/search/get" }.count, 2)
        _ = await first.value
    }
}

private final class OpenGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?

    func open() {
        lock.lock()
        opened = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if opened {
                lock.unlock()
                continuation.resume()
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}

private final class LockedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []

    func append(_ request: URLRequest) {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
    }

    func all() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool

    init(_ flag: Bool) {
        self.flag = flag
    }

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return flag
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            flag = newValue
        }
    }
}

extension LyricsFetcherTests {
    func testCorroboratingTimingsMarksRowsASecondProviderTimesAlike() {
        let lrclib = [
            LyricLine(id: 0, timestamp: 113.53, text: "That sun in my face (that sun in my face)"),
            LyricLine(id: 1, timestamp: 115.72, text: "And the days go on, and on"),
            LyricLine(id: 2, timestamp: 118.94, text: "Take me to the beach")
        ]
        let netEase = [
            LyricLine(id: 0, timestamp: 113.46, text: "That sun in my face"),
            LyricLine(id: 1, timestamp: 114.80, text: "Sun in my face"),
            LyricLine(id: 2, timestamp: 116.20, text: "And the days go on and on"),
            LyricLine(id: 3, timestamp: 118.93, text: "Take me to the beach")
        ]

        let marked = LyricsFetcher.corroboratingTimings(of: lrclib, with: netEase)

        XCTAssertEqual(marked.map(\.timingCorroborated), [true, false, true])
        XCTAssertEqual(marked.map(\.timestamp), lrclib.map(\.timestamp))
        XCTAssertEqual(LyricsFetcher.corroboratingTimings(of: lrclib, with: nil), lrclib)
    }

    func testFetchedLRCLibLinesAreMarkedWhereNetEaseLRCTimesThemAlike() async {
        let synced = "[00:10.00]Hello there\\n[00:20.00]Far apart"
        for exactMatch in [true, false] {
            let cacheDir = tempDir.appendingPathComponent(exactMatch ? "exact" : "search", isDirectory: true)
            let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: cacheDir, maxEntries: 10)) { request in
                let url = try XCTUnwrap(request.url)
                var body: String?
                switch (url.host, url.path) {
                case ("music.163.com", "/api/search/get"):
                    body = #"{"result":{"songs":[{"id":42,"name":"Dawn","duration":200000,"artists":[{"name":"Iris"}]}]}}"#
                case ("music.163.com", "/api/song/lyric/v1"):
                    body = #"{"lrc":{"lyric":"[00:10.10]Hello there\n[00:21.00]Far apart"}}"#
                case ("lrclib.net", "/api/get") where exactMatch:
                    body = #"{"syncedLyrics":"\#(synced)","trackName":"Dawn","artistName":"Iris","duration":200}"#
                case ("lrclib.net", "/api/search") where !exactMatch:
                    body = #"[{"syncedLyrics":"\#(synced)","trackName":"Dawn","artistName":"Iris","duration":200}]"#
                default:
                    break
                }
                let response = try XCTUnwrap(
                    HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)
                )
                return (Data((body ?? "").utf8), response)
            }

            let lines = await fetcher.fetchLyrics(for: sampleTrack)

            XCTAssertEqual(lines.map(\.timestamp), [10, 20], "exactMatch: \(exactMatch)")
            XCTAssertEqual(lines.map(\.timingCorroborated), [true, false], "exactMatch: \(exactMatch)")
        }
    }

    func testLyricLineCachedWithoutCorroborationFlagDecodesUncorroborated() throws {
        let json = #"{"id":3,"timestamp":12.5,"text":"Hello","words":[]}"#
        let line = try JSONDecoder().decode(LyricLine.self, from: Data(json.utf8))
        XCTAssertEqual(line, LyricLine(id: 3, timestamp: 12.5, text: "Hello"))
        let flagged = LyricLine(id: 3, timestamp: 12.5, text: "Hello", timingCorroborated: true)
        XCTAssertEqual(try JSONDecoder().decode(LyricLine.self, from: JSONEncoder().encode(flagged)), flagged)
    }
}

extension LyricsFetcherTests {
    private static let vocalOriginalBodies = [
        "/api/search/get": #"{"result":{"songs":[{"id":42,"name":"Dawn","duration":200000,"artists":[{"name":"Iris"}]}]}}"#,
        "/api/song/lyric/v1": #"{"yrc":{"lyric":"[1000,2000](1000,1000,0)Hel(2000,1000,0)lo"}}"#,
        "/api/search": #"[{"syncedLyrics":"[00:01.00]Hello","trackName":"Dawn","artistName":"Iris","duration":200}]"#,
    ]

    private func stubbedFetcher(cacheName: String, bodies: [String: String], requests: LockedRequests) -> LyricsFetcher {
        let diskCache = LyricsDiskCache(directory: tempDir.appendingPathComponent(cacheName, isDirectory: true), maxEntries: 10)
        return LyricsFetcher(diskCache: diskCache) { request in
            requests.append(request)
            let url = try XCTUnwrap(request.url)
            let body = bodies[url.path]
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)
            )
            return (Data((body ?? "").utf8), response)
        }
    }

    private func dawnTrack(title: String) -> TrackInfo {
        TrackInfo(id: "spotify:track:\(title)", title: title, artist: "Iris", album: "Daybreak", duration: 200.0, artworkURL: nil)
    }

    func testInstrumentalTitleGetsNoLyricsEvenWhenTheVocalOriginalHasThem() async {
        for (index, title) in ["Dawn (Instrumental)", "Dawn - Instrumental", "Dawn [Instrumental Version]"].enumerated() {
            let requests = LockedRequests()
            let fetcher = stubbedFetcher(cacheName: "instrumental-\(index)", bodies: Self.vocalOriginalBodies, requests: requests)

            let lookup = await fetcher.lookupLyrics(for: dawnTrack(title: title))

            XCTAssertEqual(lookup, [], title)
            XCTAssertTrue(requests.all().isEmpty, "\(title) must not look lyrics up")
        }
    }

    func testKaraokeAndOffVocalTitlesStillGetTheOriginalsLyrics() async {
        for (index, title) in ["Dawn (Karaoke Version)", "Dawn (Off Vocal)"].enumerated() {
            let fetcher = stubbedFetcher(cacheName: "sing-along-\(index)", bodies: Self.vocalOriginalBodies, requests: LockedRequests())

            let lines = await fetcher.fetchLyrics(for: dawnTrack(title: title))

            XCTAssertEqual(lines.map(\.text), ["Hello"], title)
        }
    }

    func testLRCLibExactMatchFlaggedInstrumentalGetsNoLyricsUnlessKaraokeOrOffVocal() async {
        var bodies = Self.vocalOriginalBodies
        bodies["/api/song/lyric/v1"] = #"{"lrc":{"lyric":"[00:01.00]Hello"}}"#
        bodies["/api/get"] = #"{"instrumental":true,"syncedLyrics":null,"plainLyrics":null,"trackName":"Dawn","artistName":"Iris","duration":200}"#

        let requests = LockedRequests()
        let fetcher = stubbedFetcher(cacheName: "flagged", bodies: bodies, requests: requests)
        let first = await fetcher.lookupLyrics(for: sampleTrack)
        XCTAssertEqual(first, [], "LRCLIB search and NetEase line lyrics must not replace an instrumental exact match")
        func exactRequests() -> Int {
            requests.all().filter { $0.url?.path == "/api/get" }.count
        }
        let requestCount = exactRequests()
        let second = await fetcher.lookupLyrics(for: sampleTrack)
        XCTAssertEqual(second, [])
        XCTAssertEqual(exactRequests(), requestCount, "No lyrics for an instrumental is cached")

        for (index, title) in ["Dawn (Karaoke Version)", "Dawn (Off Vocal)"].enumerated() {
            let fetcher = stubbedFetcher(cacheName: "flagged-sing-along-\(index)", bodies: bodies, requests: LockedRequests())

            let lines = await fetcher.fetchLyrics(for: dawnTrack(title: title))

            XCTAssertEqual(lines.map(\.text), ["Hello"], title)
        }
    }
}
