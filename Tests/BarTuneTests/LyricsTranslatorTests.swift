@testable import BarTune
import XCTest

final class LyricsTranslatorTests: XCTestCase {
    func testParsesGoogleTranslateSinglePayload() throws {
        let json = """
        [[["Hello world\\n","こんにちは世界\\n",null,null,10],["Good night","おやすみ",null,null,10]],null,"ja"]
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let parsed = LyricsTranslationParser.parseTranslatedText(from: data)
        XCTAssertEqual(parsed, "Hello world\nGood night")
    }

    func testAppliesTranslatedLinesPreservingTimestamps() {
        let original = [
            LyricLine(
                id: 0,
                timestamp: 10.0,
                duration: 3.5,
                text: "こんにちは世界",
                words: [WordTimestamp(timestamp: 10.0, duration: 1.5, text: "こんにちは")]
            ),
            LyricLine(id: 1, timestamp: 14.0, duration: 2.0, text: "♪"),
        ]
        let applied = LyricsTranslationParser.applyTranslatedLines(["Hello world", ""], to: original)
        XCTAssertEqual(applied.count, 2)
        XCTAssertEqual(applied[0].text, "Hello world")
        XCTAssertEqual(applied[0].timestamp, 10.0, accuracy: 0.001)
        XCTAssertEqual(applied[0].duration, 3.5)
        XCTAssertTrue(applied[0].words.isEmpty)
        XCTAssertEqual(applied[1].text, "♪")
    }

    @MainActor
    func testTranslateLyricsToggleSwitchesDisplayedLine() {
        let ud = InMemoryUserDefaults()

        let state = LyricsState(userDefaults: ud)
        state.romanizeJapanese = false
        let track = TrackInfo(id: "tr:1", title: "Song", artist: "Artist", album: "", duration: 120, artworkURL: nil)
        let original = [LyricLine(id: 0, timestamp: 1.0, duration: 4.0, text: "おはよう")]
        let translated = [LyricLine(id: 0, timestamp: 1.0, duration: 4.0, text: "Good morning")]

        state.setTrack(track, lyrics: original)
        state.updatePlayback(isPlaying: true, position: 2.0)
        XCTAssertEqual(state.currentText, "おはよう")

        state.setTranslatedLines(translated)
        XCTAssertEqual(state.currentText, "おはよう") // Toggle is off by default

        state.translateLyrics = true
        XCTAssertEqual(state.currentText, "Good morning")

        state.translateLyrics = false
        XCTAssertEqual(state.currentText, "おはよう")
    }

    func testFailedWordTimedBatchPreservesSourceAndRetries() async {
        final class StubState: @unchecked Sendable {
            private let lock = NSLock()
            var callCount = 0

            func nextCall() -> Int {
                lock.lock()
                defer { lock.unlock() }
                callCount += 1
                return callCount
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneTranslatorTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let stubState = StubState()
        let translator = LyricsTranslator(diskCache: diskCache) { request in
            let url = try XCTUnwrap(request.url)
            if stubState.nextCall() == 1 {
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil))
                return (Data(), response)
            }
            let json = #"[[["hello","hola",null,null,10]],null,"es"]"#
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(json.utf8), response)
        }

        let source = [
            LyricLine(
                id: 0,
                timestamp: 1.0,
                duration: 2.0,
                text: "hola",
                words: [WordTimestamp(timestamp: 1.0, duration: 2.0, text: "hola")]
            ),
        ]
        let trackId = "spotify:track:hola"
        let cacheKey = LyricsTranslator.cacheKey(trackId: trackId, targetLanguage: .english, lines: source)

        let first = await translator.translate(lines: source, trackId: trackId, targetLanguage: .english)
        XCTAssertEqual(first, source, "Failed batch must preserve original word-timed lines verbatim")
        XCTAssertNil(diskCache.load(trackId: cacheKey), "Failed translation must not be written to disk cache")

        let second = await translator.translate(lines: source, trackId: trackId, targetLanguage: .english)
        XCTAssertEqual(second.map(\.text), ["hello"])
        XCTAssertEqual(diskCache.load(trackId: cacheKey)?.map(\.text), ["hello"])
    }

    func testPartialBatchFailureDoesNotCacheHalfTranslatedResult() async {
        final class StubState: @unchecked Sendable {
            private let lock = NSLock()
            var callCount = 0

            func nextCall() -> Int {
                lock.lock()
                defer { lock.unlock() }
                callCount += 1
                return callCount
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneTranslatorPartialTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let stubState = StubState()

        let translator = LyricsTranslator(diskCache: diskCache) { request in
            let url = try XCTUnwrap(request.url)
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let query = components?.queryItems?.first(where: { $0.name == "q" })?.value ?? ""
            // Batches run concurrently, so pick the failing request by content, not arrival order:
            // the 1-line trailing batch fails with 503 the first time only.
            if query == "linea 25", stubState.nextCall() == 1 {
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil))
                return (Data(), response)
            }
            let inputLines = query.components(separatedBy: "\n")
            let translated = inputLines.map { "EN:\($0)" }.joined(separator: "\n")
            let escaped = translated.replacingOccurrences(of: "\n", with: "\\n")
            let json = #"[[["\#(escaped)","src",null,null,10]],null,"es"]"#
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(json.utf8), response)
        }

        let source = (0..<26).map { index in
            LyricLine(
                id: index,
                timestamp: Double(index),
                duration: 1.0,
                text: "linea \(index)",
                words: [WordTimestamp(timestamp: Double(index), duration: 1.0, text: "linea \(index)")]
            )
        }
        let trackId = "spotify:track:partial"
        let cacheKey = LyricsTranslator.cacheKey(trackId: trackId, targetLanguage: .english, lines: source)

        let first = await translator.translate(lines: source, trackId: trackId, targetLanguage: .english)
        XCTAssertEqual(first.last, source.last, "Failed trailing batch must preserve original word-timed line")
        XCTAssertNil(diskCache.load(trackId: cacheKey), "Partially failed translation must not be cached")

        let second = await translator.translate(lines: source, trackId: trackId, targetLanguage: .english)
        XCTAssertEqual(second.count, 26)
        XCTAssertEqual(second.last?.text, "EN:linea 25")
        XCTAssertEqual(diskCache.load(trackId: cacheKey)?.count, 26)
    }

    func testCancellingLastWaiterStopsQueuedBatchesAndCacheWrite() async {
        final class StubState: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0

            var callCount: Int {
                lock.lock()
                defer { lock.unlock() }
                return count
            }

            func recordCall() {
                lock.lock()
                defer { lock.unlock() }
                count += 1
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneTranslatorCancelTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let stubState = StubState()

        // Each batch stays blocked until its worker is cancelled, then answers in full. A request that
        // is never cancelled fails instead of succeeding, so a slow runner can't start the 5th batch early.
        let translator = LyricsTranslator(diskCache: diskCache) { request in
            stubState.recordCall()
            let deadline = Date().addingTimeInterval(10)
            while !Task.isCancelled {
                guard Date() < deadline else { throw URLError(.timedOut) }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            let url = try XCTUnwrap(request.url)
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let query = components?.queryItems?.first(where: { $0.name == "q" })?.value ?? ""
            let inputLines = query.components(separatedBy: "\n")
            let escaped = inputLines.map { "EN:\($0)" }.joined(separator: "\\n")
            let json = #"[[["\#(escaped)","src",null,null,10]],null,"es"]"#
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(json.utf8), response)
        }

        // 5 batches of 25 lines: 4 start at once, the 5th only after one of them finishes.
        let source = (0..<125).map { LyricLine(id: $0, timestamp: Double($0), duration: 1.0, text: "linea \($0)") }
        let trackId = "spotify:track:cancel"
        let cacheKey = LyricsTranslator.cacheKey(trackId: trackId, targetLanguage: .english, lines: source)

        let caller = Task {
            await translator.translate(lines: source, trackId: trackId, targetLanguage: .english)
        }
        while stubState.callCount < 4 {
            await Task.yield()
        }
        caller.cancel()
        _ = await caller.value

        XCTAssertEqual(stubState.callCount, 4, "No batch may start after the last waiter is cancelled")
        XCTAssertNil(diskCache.load(trackId: cacheKey), "A cancelled translation must not be cached")
    }

    @MainActor
    func testFailedBatchLinesKeepWordTimingOnScreen() async {
        let defaults = InMemoryUserDefaults()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneTranslatorWordTimingTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // The first batch (25 lines) translates; the second batch (1 line) fails.
        let translator = LyricsTranslator(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            let url = try XCTUnwrap(request.url)
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "q" }?.value ?? ""
            let inputLines = query.components(separatedBy: "\n")
            guard inputLines.count > 1 else {
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil))
                return (Data(), response)
            }
            let escaped = inputLines.map { "EN:\($0)" }.joined(separator: "\\n")
            let json = #"[[["\#(escaped)","src",null,null,10]],null,"es"]"#
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(json.utf8), response)
        }
        let source = (0..<26).map { index in
            LyricLine(
                id: index,
                timestamp: Double(index),
                duration: 1.0,
                text: "linea \(index)",
                words: [
                    WordTimestamp(timestamp: Double(index), duration: 0.5, text: "linea "),
                    WordTimestamp(timestamp: Double(index) + 0.5, duration: 0.5, text: "\(index)"),
                ]
            )
        }
        let track = TrackInfo(id: "spotify:track:word-timing", title: "Song", artist: "Artist", album: "", duration: 26, artworkURL: nil)
        let state = LyricsState(userDefaults: defaults)
        state.setTrack(track, lyrics: source)
        state.translateLyrics = true

        let translated = await translator.translate(lines: source, trackId: track.id, targetLanguage: .english)
        XCTAssertTrue(state.setTranslatedLines(translated, sourceLines: source))

        state.updatePlayback(isPlaying: true, position: 0.2)
        XCTAssertEqual(state.activeLine?.text, "EN:linea 0")
        state.updatePlayback(isPlaying: true, position: 25.2)
        XCTAssertEqual(state.activeLine?.text, "linea 25")
        XCTAssertEqual(state.activeLine?.words, source.last?.words, "A line shown untranslated must keep its word cues")
    }

    @MainActor
    func testFailedTranslationOfJapaneseSongShowsSourceLinesNotRomaji() async {
        let defaults = InMemoryUserDefaults()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneTranslatorJapaneseFallbackTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Every batch fails, so the translator hands back the source lines unchanged.
        let translator = LyricsTranslator(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }
        let source = [
            LyricLine(
                id: 0,
                timestamp: 0,
                duration: 2,
                text: "こんにちは世界",
                words: [
                    WordTimestamp(timestamp: 0, duration: 1, text: "こんにちは"),
                    WordTimestamp(timestamp: 1, duration: 1, text: "世界"),
                ]
            ),
            LyricLine(id: 1, timestamp: 2, duration: 2, text: "ありがとう"),
        ]
        let track = TrackInfo(id: "spotify:track:japanese-fallback", title: "Song", artist: "Artist", album: "", duration: 4, artworkURL: nil)
        let state = LyricsState(userDefaults: defaults)
        state.romanizeJapanese = true
        state.setTrack(track, lyrics: source)
        state.translateLyrics = true

        let translated = await translator.translate(lines: source, trackId: track.id, targetLanguage: .english)
        XCTAssertEqual(translated, source)
        XCTAssertTrue(state.setTranslatedLines(translated, sourceLines: source))

        state.updatePlayback(isPlaying: true, position: 0.5)
        XCTAssertEqual(state.activeLine?.text, "こんにちは世界", "A failed translation must fall back to the source lines")
        XCTAssertEqual(state.activeLine?.words, source[0].words)

        // Audio sync shifts the source timing; the fallback must survive it.
        state.applyAudioSyncedLines(source.map {
            LyricLine(id: $0.id, timestamp: $0.timestamp + 0.5, duration: $0.duration, text: $0.text, words: $0.words)
        })
        state.updatePlayback(isPlaying: true, position: 2.7)
        XCTAssertEqual(state.activeLine?.text, "ありがとう")
    }

    func testCacheReusesTranslationOnlyForMatchingSourceText() async {
        final class StubState: @unchecked Sendable {
            private let lock = NSLock()
            var callCount = 0

            func nextCall() {
                lock.lock()
                defer { lock.unlock() }
                callCount += 1
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneTranslatorSourceKeyTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stubState = StubState()
        let translator = LyricsTranslator(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            stubState.nextCall()
            let url = try XCTUnwrap(request.url)
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let query = components?.queryItems?.first(where: { $0.name == "q" })?.value ?? ""
            let json = #"[[["EN:\#(query)","src",null,null,10]],null,"es"]"#
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(json.utf8), response)
        }

        let trackId = "spotify:track:source-key"
        let original = [LyricLine(id: 0, timestamp: 1.0, duration: 2.0, text: "hola")]
        let retimed = [LyricLine(id: 0, timestamp: 1.5, duration: 2.5, text: "hola")]
        let replaced = [LyricLine(id: 0, timestamp: 1.5, duration: 2.5, text: "adios")]

        let first = await translator.translate(lines: original, trackId: trackId, targetLanguage: .english)
        XCTAssertEqual(first.map(\.text), ["EN:hola"])

        let timingOnly = await translator.translate(lines: retimed, trackId: trackId, targetLanguage: .english)
        XCTAssertEqual(timingOnly.map(\.text), ["EN:hola"])
        XCTAssertEqual(stubState.callCount, 1, "Timing-only changes must reuse the cached translation")

        let changed = await translator.translate(lines: replaced, trackId: trackId, targetLanguage: .english)
        XCTAssertEqual(changed.map(\.text), ["EN:adios"], "Changed source text must not reuse another source's translation")
        XCTAssertEqual(stubState.callCount, 2)
    }

    @MainActor
    func testActiveTranslationUsesAlignedBoundaries() {
        let ud = InMemoryUserDefaults()

        let track = TrackInfo(id: "tr:sync", title: "Song", artist: "Artist", album: "", duration: 120, artworkURL: nil)
        let original = [
            LyricLine(id: 0, timestamp: 1.0, duration: 3.0, text: "一"),
            LyricLine(id: 1, timestamp: 5.0, duration: 3.0, text: "二"),
        ]
        let translated = [
            LyricLine(id: 0, timestamp: 1.0, duration: 3.0, text: "One"),
            LyricLine(id: 1, timestamp: 5.0, duration: 3.0, text: "Two"),
        ]
        let aligned = [
            LyricLine(id: 0, timestamp: 1.0, duration: 4.5, text: "一"),
            LyricLine(id: 1, timestamp: 8.0, duration: 3.5, text: "二"),
        ]

        // Case 1: translation arrives before audio alignment
        let state = LyricsState(userDefaults: ud)
        state.romanizeJapanese = false
        state.romanizeChinese = false
        state.translateLyrics = true
        state.setTrack(track, lyrics: original)
        state.offsetSeconds = 0.0
        state.setTranslatedLines(translated)
        state.applyAudioSyncedLines(aligned)

        state.updatePlayback(isPlaying: true, position: 6.0)
        XCTAssertEqual(state.currentText, "One")
        XCTAssertEqual(state.activeLine?.timestamp, 1.0)
        XCTAssertEqual(state.activeLine?.duration, 4.5)

        state.updatePlayback(isPlaying: true, position: 8.0)
        XCTAssertEqual(state.currentText, "Two")
        XCTAssertEqual(state.activeLine?.timestamp, 8.0)
        XCTAssertEqual(state.activeLine?.duration, 3.5)

        // Case 2: translation arrives after audio alignment (e.g. cached or in-flight with old timestamps)
        let stateAfter = LyricsState(userDefaults: ud)
        stateAfter.romanizeJapanese = false
        stateAfter.romanizeChinese = false
        stateAfter.translateLyrics = true
        stateAfter.setTrack(track, lyrics: original)
        stateAfter.offsetSeconds = 0.0
        stateAfter.applyAudioSyncedLines(aligned)
        stateAfter.setTranslatedLines(translated)

        stateAfter.updatePlayback(isPlaying: true, position: 6.0)
        XCTAssertEqual(stateAfter.currentText, "One")
        XCTAssertEqual(stateAfter.activeLine?.timestamp, 1.0)
        XCTAssertEqual(stateAfter.activeLine?.duration, 4.5)

        stateAfter.updatePlayback(isPlaying: true, position: 8.0)
        XCTAssertEqual(stateAfter.currentText, "Two")
        XCTAssertEqual(stateAfter.activeLine?.timestamp, 8.0)
        XCTAssertEqual(stateAfter.activeLine?.duration, 3.5)
    }

    @MainActor
    func testAudioSyncTranscriptionReplacementDropsStaleTranslation() {
        let ud = InMemoryUserDefaults()

        let track = TrackInfo(id: "tr:replace", title: "Song", artist: "Artist", album: "", duration: 120, artworkURL: nil)
        let original = [
            LyricLine(id: 0, timestamp: 1.0, duration: 3.0, text: "一"),
            LyricLine(id: 1, timestamp: 5.0, duration: 3.0, text: "二"),
        ]
        let translated = [
            LyricLine(id: 0, timestamp: 1.0, duration: 3.0, text: "One"),
            LyricLine(id: 1, timestamp: 5.0, duration: 3.0, text: "Two"),
        ]
        let replacedSecond = [
            LyricLine(id: 0, timestamp: 1.0, duration: 4.0, text: "一"),
            LyricLine(id: 1, timestamp: 8.0, duration: 3.0, text: "Transcribed line"),
        ]

        let state = LyricsState(userDefaults: ud)
        state.romanizeJapanese = false
        state.romanizeChinese = false
        state.translateLyrics = true
        state.setTrack(track, lyrics: original)
        state.setTranslatedLines(translated)
        state.applyAudioSyncedLines(replacedSecond)

        state.updatePlayback(isPlaying: true, position: 2.0)
        XCTAssertEqual(state.currentText, "One")

        state.updatePlayback(isPlaying: true, position: 8.5)
        XCTAssertEqual(state.currentText, "Transcribed line")

        // A later alignment restoring the original text must restore the genuine translation,
        // not display the earlier replacement fallback as if it were a translation.
        let restored = [
            LyricLine(id: 0, timestamp: 1.0, duration: 4.0, text: "一"),
            LyricLine(id: 1, timestamp: 8.0, duration: 3.0, text: "二"),
        ]
        state.applyAudioSyncedLines(restored)
        state.updatePlayback(isPlaying: true, position: 8.5)
        XCTAssertEqual(state.currentText, "Two")
    }

    @MainActor
    func testSetTranslatedLinesRejectsStaleSourceTextButAcceptsTimingOnlyChanges() {
        let ud = InMemoryUserDefaults()

        let track = TrackInfo(id: "tr:stale", title: "Song", artist: "Artist", album: "", duration: 120, artworkURL: nil)
        let original = [
            LyricLine(id: 0, timestamp: 1.0, duration: 3.0, text: "一"),
            LyricLine(id: 1, timestamp: 5.0, duration: 3.0, text: "二"),
        ]
        let translated = [
            LyricLine(id: 0, timestamp: 1.0, duration: 3.0, text: "One"),
            LyricLine(id: 1, timestamp: 5.0, duration: 3.0, text: "Two"),
        ]

        // Timing-only change while translation was in flight must still apply the translation.
        let timingOnly = [
            LyricLine(id: 0, timestamp: 1.5, duration: 3.5, text: "一"),
            LyricLine(id: 1, timestamp: 6.0, duration: 3.5, text: "二"),
        ]
        let state = LyricsState(userDefaults: ud)
        state.romanizeJapanese = false
        state.romanizeChinese = false
        state.translateLyrics = true
        state.setTrack(track, lyrics: original)
        state.applyAudioSyncedLines(timingOnly)
        XCTAssertTrue(state.setTranslatedLines(translated, sourceLines: original))
        state.updatePlayback(isPlaying: true, position: 6.5)
        XCTAssertEqual(state.currentText, "Two")
        XCTAssertEqual(state.activeLine?.timestamp, 6.0)

        // Text replacement while translation was in flight must be rejected.
        let replaced = [
            LyricLine(id: 0, timestamp: 1.5, duration: 3.5, text: "一"),
            LyricLine(id: 1, timestamp: 6.0, duration: 3.5, text: "Transcribed line"),
        ]
        let stateStale = LyricsState(userDefaults: ud)
        stateStale.romanizeJapanese = false
        stateStale.romanizeChinese = false
        stateStale.translateLyrics = true
        stateStale.setTrack(track, lyrics: original)
        stateStale.applyAudioSyncedLines(replaced)
        XCTAssertFalse(stateStale.setTranslatedLines(translated, sourceLines: original))
        stateStale.updatePlayback(isPlaying: true, position: 6.5)
        XCTAssertEqual(stateStale.currentText, "Transcribed line")
    }

    // MARK: - On-device translation

    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }

        func increment() {
            lock.lock()
            defer { lock.unlock() }
            count += 1
        }
    }

    private struct OnDeviceFailure: Error {}

    private func makeTranslator(
        cacheDirectory: URL,
        googleCalls: CallCounter,
        onDevice: LyricsTranslator.OnDeviceTranslator?
    ) -> LyricsTranslator {
        LyricsTranslator(
            diskCache: LyricsDiskCache(directory: cacheDirectory, maxEntries: 10),
            onDeviceTranslator: onDevice
        ) { request in
            googleCalls.increment()
            let url = try XCTUnwrap(request.url)
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "q" })?.value ?? ""
            let translated = query.components(separatedBy: "\n").map { "GOOGLE:\($0)" }.joined(separator: "\\n")
            let json = #"[[["\#(translated)","src",null,null,10]],null,"es"]"#
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(json.utf8), response)
        }
    }

    private func makeTempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneTranslatorOnDeviceTests-\(UUID().uuidString)", isDirectory: true)
    }

    private let onDeviceSource = [
        LyricLine(id: 0, timestamp: 1.0, duration: 2.0, text: "hola"),
        LyricLine(id: 1, timestamp: 3.0, duration: 2.0, text: "adios"),
    ]

    func testOnDeviceTranslationSkipsGoogleRequest() async {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let googleCalls = CallCounter()
        let onDeviceCalls = CallCounter()
        let translator = makeTranslator(cacheDirectory: tempDir, googleCalls: googleCalls) { texts, target in
            onDeviceCalls.increment()
            XCTAssertEqual(target, .korean)
            return texts.map { "DEVICE:\($0)" }
        }

        let result = await translator.translate(lines: onDeviceSource, trackId: "t:device", targetLanguage: .korean)

        XCTAssertEqual(result.map(\.text), ["DEVICE:hola", "DEVICE:adios"])
        XCTAssertEqual(result.map(\.timestamp), [1.0, 3.0])
        XCTAssertEqual(onDeviceCalls.value, 1)
        XCTAssertEqual(googleCalls.value, 0, "An on-device result must not send lyrics to Google Translate")
    }

    func testUnavailableOnDeviceTranslationFallsBackToGoogle() async {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let googleCalls = CallCounter()
        let onDeviceCalls = CallCounter()
        let translator = makeTranslator(cacheDirectory: tempDir, googleCalls: googleCalls) { _, _ in
            onDeviceCalls.increment()
            return nil
        }

        let result = await translator.translate(lines: onDeviceSource, trackId: "t:nil", targetLanguage: .korean)

        XCTAssertEqual(result.map(\.text), ["GOOGLE:hola", "GOOGLE:adios"])
        XCTAssertEqual(onDeviceCalls.value, 1)
        XCTAssertEqual(googleCalls.value, 1)
    }

    func testCancelledOnDeviceTranslationDoesNotLeakToGoogle() async {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let googleCalls = CallCounter()
        let onDeviceCalls = CallCounter()
        // The stub blocks until the batch is really cancelled, so the only way a Google request
        // can follow it is through the Task.isCancelled check in LyricsTranslator.translateBatch.
        let translator = makeTranslator(cacheDirectory: tempDir, googleCalls: googleCalls) { _, _ in
            onDeviceCalls.increment()
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return nil
        }

        let task = Task {
            await translator.translate(lines: onDeviceSource, trackId: "t:cancel", targetLanguage: .korean)
        }
        // Bounded so a regression that never reaches the stub fails instead of hanging.
        let deadline = Date().addingTimeInterval(10)
        while onDeviceCalls.value == 0 && Date() < deadline {
            await Task.yield()
        }
        task.cancel()
        _ = await task.value

        XCTAssertEqual(onDeviceCalls.value, 1, "The stub must have been entered before cancelling")
        XCTAssertEqual(googleCalls.value, 0, "A cancelled on-device translation must not fall back to Google")
    }

    func testFailingOnDeviceTranslationFallsBackToGoogle() async {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let googleCalls = CallCounter()
        let translator = makeTranslator(cacheDirectory: tempDir, googleCalls: googleCalls) { _, _ in
            throw OnDeviceFailure()
        }

        let result = await translator.translate(lines: onDeviceSource, trackId: "t:throw", targetLanguage: .korean)

        XCTAssertEqual(result.map(\.text), ["GOOGLE:hola", "GOOGLE:adios"])
        XCTAssertEqual(googleCalls.value, 1)
    }

    func testOnDeviceResultWithWrongLineCountFallsBackToGoogle() async {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let googleCalls = CallCounter()
        let translator = makeTranslator(cacheDirectory: tempDir, googleCalls: googleCalls) { _, _ in
            ["DEVICE:only one"]
        }

        let result = await translator.translate(lines: onDeviceSource, trackId: "t:count", targetLanguage: .korean)

        XCTAssertEqual(result.map(\.text), ["GOOGLE:hola", "GOOGLE:adios"])
        XCTAssertEqual(googleCalls.value, 1)
    }

    func testOnDeviceTranslationIsCachedInMemoryAndOnDisk() async {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let googleCalls = CallCounter()
        let onDeviceCalls = CallCounter()
        let onDevice: LyricsTranslator.OnDeviceTranslator = { texts, _ in
            onDeviceCalls.increment()
            return texts.map { "DEVICE:\($0)" }
        }
        let trackId = "t:cache"
        let cacheKey = LyricsTranslator.cacheKey(trackId: trackId, targetLanguage: .korean, lines: onDeviceSource)
        let translator = makeTranslator(cacheDirectory: tempDir, googleCalls: googleCalls, onDevice: onDevice)

        _ = await translator.translate(lines: onDeviceSource, trackId: trackId, targetLanguage: .korean)
        let repeated = await translator.translate(lines: onDeviceSource, trackId: trackId, targetLanguage: .korean)
        XCTAssertEqual(repeated.map(\.text), ["DEVICE:hola", "DEVICE:adios"])
        XCTAssertEqual(onDeviceCalls.value, 1, "A repeat request must come from the memory cache")

        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        XCTAssertEqual(diskCache.load(trackId: cacheKey)?.map(\.text), ["DEVICE:hola", "DEVICE:adios"])

        let relaunched = makeTranslator(cacheDirectory: tempDir, googleCalls: googleCalls, onDevice: onDevice)
        let fromDisk = await relaunched.translate(lines: onDeviceSource, trackId: trackId, targetLanguage: .korean)
        XCTAssertEqual(fromDisk.map(\.text), ["DEVICE:hola", "DEVICE:adios"])
        XCTAssertEqual(onDeviceCalls.value, 1, "A new translator must reuse the on-disk translation")
        XCTAssertEqual(googleCalls.value, 0)
    }

    // MARK: - On-device routing rule (LyricsTranslator.onDeviceSource)

    func testOnDeviceSourceDetectsADifferentLanguage() {
        let source = LyricsTranslator.onDeviceSource(for: ["사랑해", "너를 원해"], target: .english)
        XCTAssertEqual(source?.languageCode, "ko")
    }

    func testOnDeviceSourceReturnsNilWhenDetectionMatchesTarget() {
        XCTAssertNil(LyricsTranslator.onDeviceSource(for: ["Hello world, my dear"], target: .english))
    }

    func testOnDeviceSourceTreatsChineseScriptVariantsAsTheSameLanguage() {
        XCTAssertNil(LyricsTranslator.onDeviceSource(for: ["愛著你", "很想你"], target: .chinese))
    }

    func testOnDeviceSourceReturnsNilForSymbolOnlyPassages() {
        XCTAssertNil(LyricsTranslator.onDeviceSource(for: ["♪"], target: .english))
    }

    func testOnDeviceSourceReturnsNilBelowTheConfidenceFloor() {
        XCTAssertNil(LyricsTranslator.onDeviceSource(for: ["La la la", "Oh oh oh"], target: .english))
    }

    func testGoogleRequestUserAgentReportsTheAppVersion() async {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let translator = LyricsTranslator(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            let userAgent = request.value(forHTTPHeaderField: "User-Agent")
            XCTAssertNotEqual(userAgent, "BarTune/0.2 (macOS)", "The User-Agent must report the app version")
            XCTAssertTrue(userAgent?.hasPrefix("BarTune/") ?? false)
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            let json = #"[[["hello","hola",null,null,10]],null,"en"]"#
            return (Data(json.utf8), response)
        }

        let source = [LyricLine(id: 0, timestamp: 1.0, duration: 2.0, text: "hola")]
        let result = await translator.translate(lines: source, trackId: "t:ua", targetLanguage: .english)
        XCTAssertEqual(result.map(\.text), ["hello"])
    }

    @MainActor
    func testAppDefaultTranslatorWiresOnDeviceTranslation() {
        let appDelegate = AppDelegate(state: LyricsState(userDefaults: InMemoryUserDefaults()))
        XCTAssertNotNil(
            appDelegate.lyricsTranslator.onDeviceTranslator,
            "AppDelegate's default translator must wire LyricsTranslator.appleOnDeviceTranslator"
        )
    }

    func testPartialResultsPublishCompletedChunksBeforeTheRest() async {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let googleCalls = CallCounter()
        let published = PartialResultRecorder()
        let translator = makeTranslator(cacheDirectory: tempDir, googleCalls: googleCalls) { texts, _ in
            texts.map { "DEVICE:\($0)" }
        }
        // 26 lines: two 25-line-chunk batches that run in order on the on-device path.
        let source = (0..<26).map { LyricLine(id: $0, timestamp: Double($0), duration: 1.0, text: "linea \($0)") }
        let expected = (0..<26).map { "DEVICE:linea \($0)" }

        let result = await translator.translate(lines: source, trackId: "t:partial", targetLanguage: .korean) { partial in
            published.record(partial)
        }

        XCTAssertEqual(result.map(\.text), expected)
        XCTAssertEqual(googleCalls.value, 0)
        let publishes = published.all
        XCTAssertEqual(publishes.count, 2, "Each completed chunk must publish a partial result")
        XCTAssertEqual(publishes.first?.first?.text, "DEVICE:linea 0")
        XCTAssertEqual(
            publishes.first?.last?.text,
            "linea 25",
            "The first publish must show not-yet-translated chunks in their source text"
        )
        XCTAssertEqual(publishes.last?.map(\.text), expected)
    }

    private final class PartialResultRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [[LyricLine]] = []

        var all: [[LyricLine]] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func record(_ lines: [LyricLine]) {
            lock.lock()
            stored.append(lines)
            lock.unlock()
        }
    }
}
