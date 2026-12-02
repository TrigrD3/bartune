@testable import BarTune
import XCTest

final class LyricsAccuracyTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneLyricsAccuracyTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - LyricsMatcher

    func testNormalizeFoldsDiacriticsAndNFKC() {
        XCTAssertEqual(LyricsMatcher.normalize("Café"), LyricsMatcher.normalize("Cafe"))
        XCTAssertEqual(LyricsMatcher.normalize("Ｈｅｌｌｏ　Ｗｏｒｌｄ"), "helloworld")
        XCTAssertEqual(LyricsMatcher.normalize("naïve façade"), "naivefacade")
        XCTAssertEqual(LyricsMatcher.normalize("Beyoncé"), "beyonce")
    }

    func testShortArtistGuardRequiresFourCharsForSubstringMatch() {
        // 1-3 char artists still match on exact or token-split
        XCTAssertTrue(LyricsMatcher.artistMatches(candidateArtists: ["V"], expectedArtist: "V"))
        XCTAssertTrue(LyricsMatcher.artistMatches(candidateArtists: ["IU, SUGA"], expectedArtist: "IU"))
        XCTAssertTrue(LyricsMatcher.artistMatches(candidateArtists: ["Ado feat. Hatsune Miku"], expectedArtist: "Ado"))

        // 3-char artist must NOT match unrelated longer artist via substring
        XCTAssertFalse(LyricsMatcher.artistMatches(candidateArtists: ["Shadow"], expectedArtist: "Ado"))
        XCTAssertFalse(LyricsMatcher.artistMatches(candidateArtists: ["Vance"], expectedArtist: "V"))

        // >= 4 char artists still allow substring match
        XCTAssertTrue(LyricsMatcher.artistMatches(candidateArtists: ["Taylor Swift"], expectedArtist: "Taylor"))
    }

    func testLRCLibSelectionPenalizesNilDurationAndPrefersEnhancedLRC() {
        let track = TrackInfo(
            id: "test:1",
            title: "Midnight",
            artist: "Aurora",
            album: "Sky",
            duration: 200.0,
            artworkURL: nil
        )

        let nilDurationRecord = LyricsFetcher.LRCLibRecord(
            syncedLyrics: "[00:10.00]Nil duration line",
            plainLyrics: nil,
            trackName: "Midnight",
            artistName: "Aurora",
            duration: nil
        )
        let verifiedRecord = LyricsFetcher.LRCLibRecord(
            syncedLyrics: "[00:10.00]Verified duration line",
            plainLyrics: nil,
            trackName: "Midnight",
            artistName: "Aurora",
            duration: 201.5
        )
        let best = LyricsMatcher.selectBestLRCLibRecord([nilDurationRecord, verifiedRecord], for: track)
        XCTAssertEqual(best?.duration, 201.5)

        let lineOnlyCloser = LyricsFetcher.LRCLibRecord(
            syncedLyrics: "[00:10.00]Plain line only",
            plainLyrics: nil,
            trackName: "Midnight",
            artistName: "Aurora",
            duration: 200.0
        )
        let enhancedWithinTwoSeconds = LyricsFetcher.LRCLibRecord(
            syncedLyrics: "[00:10.00]<00:10.00>Word <00:10.50>synced <00:11.00>line",
            plainLyrics: nil,
            trackName: "Midnight",
            artistName: "Aurora",
            duration: 201.5
        )
        let selectedEnhanced = LyricsMatcher.selectBestLRCLibRecord([lineOnlyCloser, enhancedWithinTwoSeconds], for: track)
        XCTAssertEqual(selectedEnhanced?.duration, 201.5)
    }

    func testCrossScriptRomanizedMatchingNetEaseAndLRCLib() {
        let track = TrackInfo(
            id: "test:cross-script",
            title: "Yoru ni Kakeru",
            artist: "YOASOBI",
            album: "The Book",
            duration: 261.0,
            artworkURL: nil
        )
        let candidate = NetEaseSongCandidate(
            id: 99,
            name: "夜に駆ける",
            artists: ["YOASOBI"],
            durationMs: 261_000
        )
        let ranked = LyricsMatcher.rankedNetEaseSongs([candidate], for: track)
        XCTAssertEqual(ranked.map(\.id), [99])

        let krTrack = TrackInfo(
            id: "test:kr-cross",
            title: "Saranghae",
            artist: "Kim",
            album: "Album",
            duration: 180.0,
            artworkURL: nil
        )
        let lrcRecord = LyricsFetcher.LRCLibRecord(
            syncedLyrics: "[00:05.00]사랑해",
            plainLyrics: nil,
            trackName: "사랑해",
            artistName: "Kim",
            duration: 180.5
        )
        XCTAssertNotNil(LyricsMatcher.selectBestLRCLibRecord([lrcRecord], for: krTrack))
    }

    func testUnwantedVariantExpandedKeywordsAndAnnotatedKorean() {
        XCTAssertTrue(LyricsMatcher.isUnwantedVariant(candidateTitle: "Dawn (Acoustic)", expectedTitle: "Dawn"))
        XCTAssertTrue(LyricsMatcher.isUnwantedVariant(candidateTitle: "Dawn - Radio Edit", expectedTitle: "Dawn"))
        XCTAssertTrue(LyricsMatcher.isUnwantedVariant(candidateTitle: "Dawn (伴奏)", expectedTitle: "Dawn"))
        XCTAssertTrue(LyricsMatcher.isUnwantedVariant(candidateTitle: "Dawn カバー", expectedTitle: "Dawn"))
        XCTAssertFalse(LyricsMatcher.isUnwantedVariant(candidateTitle: "Dawn (Acoustic)", expectedTitle: "Dawn (Acoustic)"))

        let koreanAnnotated = [
            LyricLine(id: 0, timestamp: 1, text: "사랑해 / saranghae"),
            LyricLine(id: 1, timestamp: 4, text: "고마워 / gomawo"),
        ]
        XCTAssertTrue(AnnotatedLyrics.isAnnotated(koreanAnnotated))
        XCTAssertEqual(AnnotatedLyrics.clean(koreanAnnotated).map(\.text), ["사랑해", "고마워"])

        XCTAssertEqual(LyricsMatcher.stripTitleDecorations("Song (Remastered 2024) - Live"), "Song")
        XCTAssertEqual(LyricsMatcher.primaryArtist(of: "Artist A feat. Artist B & Artist C"), "Artist A")
    }

    // MARK: - LyricsFetcher

    private final class RequestRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []

        func append(_ item: String) {
            lock.withLock { items.append(item) }
        }

        func snapshot() -> [String] {
            lock.withLock { items }
        }
    }

    private final class CancellationCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var started = 0
        private var cancelled = 0
        private var startWaiters: [(id: UUID, cont: CheckedContinuation<Bool, Never>)] = []
        private var cancelWaiters: [(id: UUID, cont: CheckedContinuation<Bool, Never>)] = []

        func markStarted() {
            let toResume: [CheckedContinuation<Bool, Never>] = lock.withLock {
                started += 1
                guard started >= 2 else { return [] }
                let list = startWaiters.map(\.cont)
                startWaiters.removeAll()
                return list
            }
            for cont in toResume {
                cont.resume(returning: true)
            }
        }

        func waitUntilBothStarted(timeoutSeconds: TimeInterval = 2.0) async -> Bool {
            if lock.withLock({ started >= 2 }) { return true }
            let waiterId = UUID()
            var timerTask: Task<Void, Never>?
            let result = await withCheckedContinuation { cont in
                let shouldResumeNow: Bool = lock.withLock {
                    if started >= 2 { return true }
                    startWaiters.append((waiterId, cont))
                    return false
                }
                if shouldResumeNow {
                    cont.resume(returning: true)
                } else {
                    timerTask = Task {
                        try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                        let timedOut: CheckedContinuation<Bool, Never>? = self.lock.withLock {
                            guard self.started < 2,
                                  let idx = self.startWaiters.firstIndex(where: { $0.id == waiterId })
                            else { return nil }
                            return self.startWaiters.remove(at: idx).cont
                        }
                        timedOut?.resume(returning: false)
                    }
                }
            }
            timerTask?.cancel()
            return result
        }

        func markCancelled() {
            let toResume: [CheckedContinuation<Bool, Never>] = lock.withLock {
                cancelled += 1
                guard cancelled >= 2 else { return [] }
                let list = cancelWaiters.map(\.cont)
                cancelWaiters.removeAll()
                return list
            }
            for cont in toResume {
                cont.resume(returning: true)
            }
        }

        func waitForCancellations(timeoutSeconds: TimeInterval = 2.0) async -> Bool {
            if lock.withLock({ cancelled >= 2 }) { return true }
            let waiterId = UUID()
            var timerTask: Task<Void, Never>?
            let result = await withCheckedContinuation { cont in
                let shouldResumeNow: Bool = lock.withLock {
                    if cancelled >= 2 { return true }
                    cancelWaiters.append((waiterId, cont))
                    return false
                }
                if shouldResumeNow {
                    cont.resume(returning: true)
                } else {
                    timerTask = Task {
                        try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                        let timedOut: CheckedContinuation<Bool, Never>? = self.lock.withLock {
                            guard self.cancelled < 2,
                                  let idx = self.cancelWaiters.firstIndex(where: { $0.id == waiterId })
                            else { return nil }
                            return self.cancelWaiters.remove(at: idx).cont
                        }
                        timedOut?.resume(returning: false)
                    }
                }
            }
            timerTask?.cancel()
            return result
        }

        var cancelledCount: Int {
            lock.withLock { cancelled }
        }
    }

    func testParallelLookupCancelsLRCLibWhenNetEaseYRCSucceeds() async {
        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let recorder = RequestRecorder()
        let lrclibState = CancellationCounter()

        let track = TrackInfo(
            id: "spotify:track:parallel-yrc",
            title: "Dawn",
            artist: "Iris",
            album: "Daybreak",
            duration: 200.0,
            artworkURL: nil
        )

        let fetcher = LyricsFetcher(diskCache: diskCache) { request in
            let url = try XCTUnwrap(request.url)
            recorder.append(url.absoluteString)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))

            if url.host == "music.163.com", url.path == "/api/search/get" {
                let json = #"{"result":{"songs":[{"id":1,"name":"Dawn","duration":200000,"artists":[{"name":"Iris"}]}]}}"#
                return (Data(json.utf8), response)
            }
            if url.host == "music.163.com", url.path == "/api/song/lyric/v1" {
                let bothStarted = await lrclibState.waitUntilBothStarted()
                XCTAssertTrue(bothStarted, "Both LRCLIB requests should start before NetEase YRC resolves")
                let json = #"{"yrc":{"lyric":"[1000,2000](1000,500,0)Dawn"},"lrc":{"lyric":"[00:01.00]Dawn"}}"#
                return (Data(json.utf8), response)
            }
            // Simulate slower LRCLIB responses that should be cancelled once NetEase YRC wins
            lrclibState.markStarted()
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } catch {
                lrclibState.markCancelled()
                throw error
            }
            let lrc = #"{"syncedLyrics":"[00:01.00]LRCLib","trackName":"Dawn","artistName":"Iris","duration":200}"#
            if url.path == "/api/search" {
                return (Data("[\(lrc)]".utf8), response)
            }
            return (Data(lrc.utf8), response)
        }

        let lines = await fetcher.lookupLyrics(for: track)
        let bothCancelled = await lrclibState.waitForCancellations()
        XCTAssertTrue(bothCancelled, "Both LRCLIB requests should observe cancellation")
        XCTAssertEqual(lines?.count, 1)
        XCTAssertFalse(lines?.first?.words.isEmpty ?? true, "NetEase YRC should win")
        let urls = recorder.snapshot()
        XCTAssertTrue(urls.contains { $0.contains("lrclib.net/api/get") }, "LRCLIB exact should be launched concurrently")
        XCTAssertTrue(urls.contains { $0.contains("lrclib.net/api/search") }, "LRCLIB search should be launched concurrently")
        XCTAssertEqual(lrclibState.cancelledCount, 2)
    }

    func testNetEaseCandidateFallbackAndCleanedQueryRetry() async {
        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let queryRecorder = RequestRecorder()
        let songIDRecorder = RequestRecorder()

        let track = TrackInfo(
            id: "spotify:track:retry-fallback",
            title: "Aurora (Remastered)",
            artist: "Luna feat. Sol",
            album: "Night",
            duration: 180.0,
            artworkURL: nil
        )

        let fetcher = LyricsFetcher(diskCache: diskCache) { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))

            if url.host == "music.163.com", url.path == "/api/search/get" {
                let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "s" })?.value ?? ""
                queryRecorder.append(q)
                if q == "Aurora Luna" {
                    let json = """
                    {"result":{"songs":[
                      {"id":10,"name":"Aurora","duration":180000,"artists":[{"name":"Luna"}]},
                      {"id":20,"name":"Aurora","duration":180500,"artists":[{"name":"Luna"}]}
                    ]}}
                    """
                    return (Data(json.utf8), response)
                }
                return (Data(#"{"result":{"songs":[]}}"#.utf8), response)
            }
            if url.host == "music.163.com", url.path == "/api/song/lyric/v1" {
                let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "id" })?.value ?? ""
                songIDRecorder.append(id)
                if id == "10" {
                    return (Data(#"{}"#.utf8), response)
                }
                let json = #"{"yrc":{"lyric":"[1000,2000](1000,500,0)Aurora"}}"#
                return (Data(json.utf8), response)
            }
            let notFound = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), notFound)
        }

        let lines = await fetcher.lookupLyrics(for: track)
        XCTAssertEqual(lines?.first?.text, "Aurora")
        XCTAssertEqual(queryRecorder.snapshot(), ["Aurora (Remastered) Luna feat. Sol", "Aurora Luna"])
        XCTAssertEqual(songIDRecorder.snapshot(), ["10", "20"])
    }

    // MARK: - Romanizer & ForcedAlignmentText

    func testKoreanPalatalizationAspirationAndLiaisonSyllables() {
        XCTAssertEqual(KoreanRomanizer.romanizeLine("같이"), "gachi")
        XCTAssertEqual(KoreanRomanizer.romanizeLine("굳이"), "guji")
        XCTAssertEqual(KoreanRomanizer.romanizeLine("좋고"), "joko")
        XCTAssertEqual(KoreanRomanizer.romanizeLine("입학"), "ipak")

        let kkochi = ForcedAlignmentText.words(for: "꽃이", script: .korean)
        guard kkochi.count == 1 else {
            XCTFail("Expected 1 word for 꽃이")
            return
        }
        let kkochiSyllables = ForcedAlignmentText.syllables(of: kkochi[0], script: .korean)
        XCTAssertEqual(kkochiSyllables.map(\.display), ["꽃", "이"])
        XCTAssertEqual(kkochiSyllables.map(\.letterCount).reduce(0, +), kkochi[0].reading.count)

        let hamnida = ForcedAlignmentText.words(for: "합니다", script: .korean)
        guard hamnida.count == 1 else {
            XCTFail("Expected 1 word for 합니다")
            return
        }
        let hamnidaSyllables = ForcedAlignmentText.syllables(of: hamnida[0], script: .korean)
        XCTAssertEqual(hamnidaSyllables.map(\.display), ["합", "니", "다"])
        XCTAssertEqual(hamnidaSyllables.map(\.letterCount).reduce(0, +), hamnida[0].reading.count)
    }

    func testPureKanaMoraSplittingKeepsKanjiEmpty() {
        let arigatou = ForcedAlignmentText.words(for: "ありがとう", script: .japanese)
        guard arigatou.count == 1 else {
            XCTFail("Expected 1 word for ありがとう")
            return
        }
        let morae = ForcedAlignmentText.syllables(of: arigatou[0], script: .japanese)
        XCTAssertEqual(morae.map(\.display), ["あ", "り", "が", "と", "う"])
        XCTAssertEqual(morae.map(\.letterCount).reduce(0, +), arigatou[0].reading.count)

        let daisuki = ForcedAlignmentText.words(for: "大好き", script: .japanese)
        guard daisuki.count == 1 else {
            XCTFail("Expected 1 word for 大好き")
            return
        }
        XCTAssertTrue(ForcedAlignmentText.syllables(of: daisuki[0], script: .japanese).isEmpty)
        XCTAssertTrue(JapaneseRomanizer.kanaMoraSpans("大好き").isEmpty)
    }

    func testNonDecomposingLatinAndLetterCollapsing() {
        let german = ForcedAlignmentText.words(for: "Straße", script: .latin)
        XCTAssertEqual(german.map(\.reading), ["strasse"])

        let nordic = ForcedAlignmentText.words(for: "øl", script: .latin)
        XCTAssertEqual(nordic.map(\.reading), ["ol"])

        let french = ForcedAlignmentText.words(for: "cœur", script: .latin)
        XCTAssertEqual(french.map(\.reading), ["coeur"])

        let polish = ForcedAlignmentText.words(for: "miłość", script: .latin)
        XCTAssertEqual(polish.map(\.reading), ["milosc"])

        let elongated = ForcedAlignmentText.words(for: "oooooh", script: .latin)
        XCTAssertEqual(elongated.map(\.reading), ["ooh"])
    }

    func testLeadAndBackingDisplaysSupportFullWidthBrackets() {
        let tokens = ["Hello", "（yeah", "oh）", "world"]
        XCTAssertEqual(ForcedAlignmentText.leadDisplays(in: tokens), ["Hello", "", "", "world"])
        XCTAssertEqual(ForcedAlignmentText.backingDisplays(in: tokens), ["yeah", "oh"])
    }

    // MARK: - Aligner Accuracy & Active Frontier

    func testZeroPadNormalizationLeavesLeftPrefixStrictlyZero() async throws {
        final class CapturingModel: CTCAcousticModel, @unchecked Sendable {
            let windowSampleCount = 100
            let frameCount = 10
            let vocabSize = 31
            var capturedWindow: [Float] = []

            func logProbabilities(window: [Float]) -> [Float] {
                capturedWindow = window
                return [Float](repeating: -1.0, count: frameCount * vocabSize)
            }
        }

        let model = CapturingModel()
        let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 1.0, text: "hello")], model: model)
        // 40 active samples (non-zero mean) in a 100-sample window -> 60 left-padded zeros
        let samples = (0..<40).map { Float($0 + 1) }
        _ = try await aligner.transcribe(
            AudioSyncManager.AudioChunkRequest(
                samples: samples,
                sampleRate: 16000,
                chunkStartTime: 0.0,
                playbackRate: 1.0,
                startsNewSpan: true
            )
        )

        guard model.capturedWindow.count == 100 else {
            XCTFail("Expected 100-sample captured window, got \(model.capturedWindow.count)")
            return
        }
        XCTAssertTrue(model.capturedWindow[0..<60].allSatisfy { $0 == 0.0 })

        let active = Array(model.capturedWindow[60..<100])
        let activeMean = active.reduce(0, +) / Float(active.count)
        let activeVar = active.reduce(0) { $0 + $1 * $1 } / Float(active.count)
        XCTAssertEqual(activeMean, 0.0, accuracy: 1e-5)
        XCTAssertEqual(activeVar, 1.0, accuracy: 1e-3)
    }

    func testCTCForcedAlignmentActiveFrontierAndWildcardParity() {
        let vocabSize = 31
        let frameCount = 24
        var logProbs = [Float](repeating: -6.0, count: frameCount * vocabSize)
        for frame in 0..<frameCount {
            logProbs[frame * vocabSize + CTCForcedAlignment.blank] = -0.5
        }
        // Place tokens [4, 5, 6, 7] at frames 3, 8, 14, 19
        let tokens = [4, 5, 6, 7]
        let peakFrames = [3, 8, 14, 19]
        for (token, frame) in zip(tokens, peakFrames) {
            logProbs[frame * vocabSize + token] = -0.05
        }
        // Also place a distractor letter outside token sequence at frame 11 for wildcard
        logProbs[11 * vocabSize + 10] = -0.1

        let spans = CTCForcedAlignment.align(
            logProbs: logProbs,
            vocabSize: vocabSize,
            tokens: tokens,
            allowedFrames: [0...6, 6...11, 12...17, 17...23],
            wildcardPositions: [0, 2, 4]
        )
        XCTAssertNotNil(spans)
        XCTAssertEqual(spans?.map(\.firstFrame), peakFrames)
        XCTAssertEqual(spans?.map(\.lastFrame), peakFrames)

        // Direct wildcard necessity check: frame 2 has no legal blank/token emission, only wildcard token 10.
        var strictLogProbs = [Float](repeating: -.infinity, count: 5 * vocabSize)
        for frame in [0, 1, 3, 4] {
            strictLogProbs[frame * vocabSize + CTCForcedAlignment.blank] = -0.5
        }
        strictLogProbs[0 * vocabSize + 4] = -0.05
        strictLogProbs[2 * vocabSize + 10] = -0.05
        strictLogProbs[4 * vocabSize + 5] = -0.05

        XCTAssertNil(CTCForcedAlignment.align(
            logProbs: strictLogProbs,
            vocabSize: vocabSize,
            tokens: [4, 5],
            allowedFrames: [0...1, 3...4],
            wildcardPositions: []
        ))
        XCTAssertNotNil(CTCForcedAlignment.align(
            logProbs: strictLogProbs,
            vocabSize: vocabSize,
            tokens: [4, 5],
            allowedFrames: [0...1, 3...4],
            wildcardPositions: [1]
        ))
    }

    func testJapaneseKanaMoraSpansPreservesSmallKanaAndLoanwordDigraphs() {
        XCTAssertEqual(JapaneseRomanizer.kanaMoraSpans("ねぇ").map(\.reading), ["ne", "e"])
        XCTAssertEqual(JapaneseRomanizer.kanaMoraSpans("なぁ").map(\.reading), ["na", "a"])
        XCTAssertEqual(JapaneseRomanizer.kanaMoraSpans("さぁ").map(\.reading), ["sa", "a"])
        XCTAssertEqual(JapaneseRomanizer.kanaMoraSpans("てゅ").map(\.reading), ["tyu"])
        XCTAssertEqual(JapaneseRomanizer.kanaMoraSpans("でゅ").map(\.reading), ["dyu"])
        XCTAssertEqual(JapaneseRomanizer.kanaMoraSpans("つぁ").map(\.reading), ["tsa"])
    }

    func testRankedNetEaseSongsRejectsNilDurationCrossScriptCandidate() {
        let track = TrackInfo(
            id: "spotify:track:yoru-nil-dur",
            title: "Yoru ni Kakeru",
            artist: "YOASOBI",
            album: "THE BOOK",
            duration: 260.0,
            artworkURL: nil
        )
        let unknownDurationCrossScript = NetEaseSongCandidate(
            id: 1,
            name: "夜に駆ける",
            artists: ["YOASOBI"],
            durationMs: nil
        )
        let ranked = LyricsMatcher.rankedNetEaseSongs([unknownDurationCrossScript], for: track)
        XCTAssertTrue(ranked.isEmpty)
    }

    // MARK: - Review Fixes Regression Tests

    func testAudioChromaCompetesPeaksAcrossTranspositionsAndPreservesBoundaryFrames() throws {
        // C-only template (40 frames) against a target with an exact C copy at lag 10 and C# copy at lag 60.
        let templateFrames = 10
        let targetFrames = 80
        var template = [Float](repeating: 0, count: templateFrames * AudioChromaProfile.pitchClasses)
        var target = [Float](repeating: 0, count: targetFrames * AudioChromaProfile.pitchClasses)
        for f in 0..<templateFrames {
            template[f * AudioChromaProfile.pitchClasses + 0] = 1.0
            target[(10 + f) * AudioChromaProfile.pitchClasses + 0] = 1.0
            target[(60 + f) * AudioChromaProfile.pitchClasses + 1] = 1.0
        }
        let match = try XCTUnwrap(AudioChromaProfile.bestMatch(
            template: template,
            in: target,
            expectedLagFrames: 35,
            maxLagDeltaFrames: 35,
            allowTransposition: true
        ))
        XCTAssertEqual(match.separatePeak, 1.0, accuracy: 1e-4)
        XCTAssertLessThan(match.similarity - match.separatePeak, 0.04)

        // 48 kHz decimated span of 48001 samples followed by contiguous chunk must not leave a 1-frame gap.
        var profile = AudioChromaProfile()
        let firstChunk = [Float](repeating: 0.2, count: 48001)
        let firstDuration = 48001.0 / 48000.0
        let secondChunk = [Float](repeating: 0.2, count: 24000)
        profile.append(samples: firstChunk, sampleRate: 48000.0, startTime: 0.0, rate: 1.0)
        profile.append(samples: secondChunk, sampleRate: 48000.0, startTime: firstDuration, rate: 1.0)
        XCTAssertEqual(profile.segments.count, 1)
        XCTAssertEqual(profile.segments.first?.start ?? -1, 0.0, accuracy: 1e-6)
        XCTAssertEqual(profile.segments.first?.frames.count, 31 * AudioChromaProfile.pitchClasses)
    }

    func testNetEaseContinuesPastAnnotatedYRCAndSurvivesMalformedLaterCandidate() async {
        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let track = TrackInfo(
            id: "spotify:track:annotated-then-clean",
            title: "Sky",
            artist: "Nova",
            album: "Horizon",
            duration: 180.0,
            artworkURL: nil
        )
        let fetcher = LyricsFetcher(diskCache: diskCache) { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            if url.host == "music.163.com", url.path == "/api/search/get" {
                let json = """
                {"result":{"songs":[
                  {"id":10,"name":"Sky","duration":180000,"artists":[{"name":"Nova"}]},
                  {"id":20,"name":"Sky","duration":180100,"artists":[{"name":"Nova"}]}
                ]}}
                """
                return (Data(json.utf8), response)
            }
            if url.host == "music.163.com", url.path == "/api/song/lyric/v1" {
                let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "id" })?.value ?? ""
                if id == "10" {
                    let annotated = #"{"yrc":{"lyric":"[1000,2000](1000,500,0)夜 / yoru\n[3000,2000](3000,500,0)星 / hoshi"}}"#
                    return (Data(annotated.utf8), response)
                }
                let clean = #"{"yrc":{"lyric":"[1000,2000](1000,500,0)Clear"}}"#
                return (Data(clean.utf8), response)
            }
            let notFound = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), notFound)
        }
        let lines = await fetcher.lookupLyrics(for: track)
        XCTAssertEqual(lines?.first?.text, "Clear")

        // Candidate 10 returns valid LRC, candidate 20 returns malformed JSON -> candidate 10 LRC is preserved.
        let track2 = TrackInfo(
            id: "spotify:track:lrc-then-malformed",
            title: "Star",
            artist: "Nova",
            album: "Horizon",
            duration: 180.0,
            artworkURL: nil
        )
        let songIDRecorder2 = RequestRecorder()
        let fetcher2 = LyricsFetcher(diskCache: diskCache) { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            if url.host == "music.163.com", url.path == "/api/search/get" {
                let json = """
                {"result":{"songs":[
                  {"id":10,"name":"Star","duration":180000,"artists":[{"name":"Nova"}]},
                  {"id":20,"name":"Star","duration":180100,"artists":[{"name":"Nova"}]}
                ]}}
                """
                return (Data(json.utf8), response)
            }
            if url.host == "music.163.com", url.path == "/api/song/lyric/v1" {
                let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "id" })?.value ?? ""
                songIDRecorder2.append(id)
                if id == "10" {
                    return (Data(#"{"lrc":{"lyric":"[00:01.00]KeptLRC"}}"#.utf8), response)
                }
                return (Data("{not-json".utf8), response)
            }
            let notFound = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), notFound)
        }
        let lines2 = await fetcher2.lookupLyrics(for: track2)
        XCTAssertEqual(lines2?.first?.text, "KeptLRC")
        XCTAssertEqual(songIDRecorder2.snapshot(), ["10", "20"])
    }

    func testForcedAlignmentTextScriptResolutionAndSyllables() {
        let jaWords = ForcedAlignmentText.words(for: "駄目駄目 (사랑해)", script: .japanese)
        XCTAssertEqual(jaWords.map(\.reading).joined(), "damedame")

        let koRepeated = ForcedAlignmentText.words(for: "아아아", script: .korean)
        XCTAssertEqual(koRepeated.first?.reading, "aaa")
        let koSyllables = koRepeated.first.map {
            ForcedAlignmentText.syllables(of: $0, script: .korean)
        } ?? []
        XCTAssertEqual(koSyllables.count, 3)

        let elongated = ForcedAlignmentText.words(for: "oooooh", script: .latin)
        XCTAssertEqual(elongated.first?.reading, "ooh")

        let mixedScript = ForcedAlignmentText.resolveLineScript(for: "你好，", trackScript: .korean)
        XCTAssertEqual(mixedScript, .chinese)
        let jaHanScript = ForcedAlignmentText.resolveLineScript(for: "夜", trackScript: .japanese)
        XCTAssertEqual(jaHanScript, .japanese)
    }

    func testMatcherWidthNormalizationAndDeduplication() {
        XCTAssertTrue(LyricsMatcher.isUnwantedVariant(candidateTitle: "Dawn （Ａｃｏｕｓｔｉｃ）", expectedTitle: "Dawn"))

        let track = TrackInfo(
            id: "spotify:track:sayonara",
            title: "Sayonara",
            artist: "Kenshi",
            album: "Single",
            duration: 210.0,
            artworkURL: nil
        )
        let halfwidth = NetEaseSongCandidate(id: 1, name: "ｻﾖﾅﾗ", artists: ["Kenshi"], durationMs: 210_000)
        XCTAssertEqual(LyricsMatcher.rankedNetEaseSongs([halfwidth], for: track).map(\.id), [1])

        let dupTrack = TrackInfo(
            id: "spotify:track:dups",
            title: "Echo",
            artist: "Iris",
            album: "Single",
            duration: 180.0,
            artworkURL: nil
        )
        let candidates = [
            NetEaseSongCandidate(id: 10, name: "Echo", artists: ["Iris"], durationMs: 180_000),
            NetEaseSongCandidate(id: 10, name: "Echo", artists: ["Iris"], durationMs: 180_000),
            NetEaseSongCandidate(id: 10, name: "Echo", artists: ["Iris"], durationMs: 180_000),
            NetEaseSongCandidate(id: 20, name: "Echo", artists: ["Iris"], durationMs: 180_200),
        ]
        XCTAssertEqual(LyricsMatcher.rankedNetEaseSongs(candidates, for: dupTrack).map(\.id), [10, 20])
    }

    func testRomanizerSupplementaryKanjiNFDKanaAndKoreanPalatalization() {
        XCTAssertTrue(JapaneseRomanizer.containsKanji("𠮷かな"))
        XCTAssertTrue(JapaneseRomanizer.kanaMoraSpans("𠮷かな").isEmpty)
        XCTAssertEqual(JapaneseRomanizer.kanaMoraSpans("か\u{3099}く").map(\.reading), ["ga", "ku"])
        XCTAssertEqual(JapaneseRomanizer.kanaMoraSpans("ｶﾞｸ").map(\.reading), ["ga", "ku"])
        XCTAssertEqual(JapaneseRomanizer.kanaMoraSpans("ｺｰﾋｰ").map(\.reading), ["kou", "hii"])
        XCTAssertEqual(KoreanRomanizer.romanizeLine("닫히다"), "dachida")
        XCTAssertEqual(KoreanRomanizer.romanizeLine("입학"), "ipak")

        let nfdHangul = "하\u{1102}\u{1173}\u{11AF}".decomposedStringWithCanonicalMapping
        let nfdWords = ForcedAlignmentText.words(for: nfdHangul, script: .korean)
        XCTAssertEqual(nfdWords.count, 1)
        if let word = nfdWords.first {
            XCTAssertFalse(ForcedAlignmentText.syllables(of: word, script: .korean).isEmpty)
        }
    }
}
