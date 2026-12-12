@testable import BarTune
import Combine
import Foundation
import XCTest

final class PerformanceOptimizationTests: XCTestCase {
    @MainActor
    func testOverlayVisibilityStateIsIsolatedFromCursorJitterAndSubThresholdWrites() {
        let defaults = InMemoryUserDefaults()

        let state = LyricsState(userDefaults: defaults)
        var hoverEmissions = 0
        var visibilityEmissions = 0
        var cancellables = Set<AnyCancellable>()

        state.hoverState.objectWillChange.sink { _ in hoverEmissions += 1 }.store(in: &cancellables)
        state.visibilityState.objectWillChange.sink { _ in visibilityEmissions += 1 }.store(in: &cancellables)

        state.cursorLocalX = 40.0
        state.cursorLocalX = 40.1 // Sub-0.25pt jitter should be ignored.
        state.cursorLocalX = 40.2
        XCTAssertEqual(hoverEmissions, 1)
        XCTAssertEqual(visibilityEmissions, 0)

        state.cursorLocalX = 41.0
        XCTAssertEqual(hoverEmissions, 2)
        XCTAssertEqual(visibilityEmissions, 0)

        state.setOverlayHidden(true)
        state.setOverlayHidden(true) // Duplicate value should not re-emit.
        XCTAssertEqual(visibilityEmissions, 1)
    }

    func testEvaluateWordProgressMatchesComputeLineProgress() {
        let words = [
            WordTimestamp(timestamp: 10.0, duration: 0.4, text: "Hel"),
            WordTimestamp(timestamp: 10.4, duration: 0.5, text: "lo "),
            WordTimestamp(timestamp: 10.9, duration: 0.6, text: "world"),
        ]
        let line = LyricLine(id: 0, timestamp: 10.0, duration: 1.5, text: "Hello world", words: words)
        let boundaries = [0.0, 0.28, 0.52, 1.0]
        let (times, shares) = LyricsState.wordProgressKnots(words: words, lineEnd: 11.5, boundaries: boundaries)

        for t in stride(from: 9.8, through: 11.7, by: 0.05) {
            let expected = LyricsState.computeLineProgress(
                line: line,
                nextTimestamp: 12.0,
                position: t,
                boundaries: boundaries
            )
            let actual = LyricsState.evaluateWordProgress(times: times, shares: shares, position: t)
            XCTAssertEqual(actual, expected, accuracy: 1e-12, "Mismatch at t=\(t)")
        }
    }

    func testLyricsDiskCacheTranslationFilenamesAndReadOnlyStats() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTunePerfCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = LyricsDiskCache(directory: tempDir, maxEntries: 1)
        let lines1 = [LyricLine(id: 0, timestamp: 1.0, text: "First")]
        let lines2 = [LyricLine(id: 0, timestamp: 2.0, text: "Second")]
        cache.save(trackId: "track-1", lines: lines1, title: "First", artist: "Artist")
        let trKey = LyricsTranslator.cacheKey(trackId: "track-1", targetLanguage: .english, lines: lines1)
        cache.save(trackId: trKey, lines: [LyricLine(id: 0, timestamp: 1.0, text: "First EN")])

        let filesBeforeStats = try Set(FileManager.default.contentsOfDirectory(atPath: tempDir.path))
        let sourceHash = LyricsDiskCache.cacheKey(for: "track-1")
        let trHash = LyricsDiskCache.cacheKey(for: trKey)
        XCTAssertTrue(filesBeforeStats.contains("\(sourceHash).\(trHash).tr.json"))

        let stats = cache.stats()
        XCTAssertEqual(stats.count, 1)
        let filesAfterStats = try Set(FileManager.default.contentsOfDirectory(atPath: tempDir.path))
        XCTAssertEqual(filesAfterStats, filesBeforeStats, "stats() must be strictly read-only")

        let track1URL = cache.fileURL(forCacheKey: sourceHash)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10)],
            ofItemAtPath: track1URL.path
        )
        cache.save(trackId: "track-2", lines: lines2, title: "Second", artist: "Artist")
        XCTAssertNil(cache.load(trackId: "track-1"))
        XCTAssertNil(cache.load(trackId: trKey), "Evicting primary track must remove its prefixed translation")
    }

    func testBrowserMediaMonitorDoesNotDoubleProbeIdleLastActiveTab() throws {
        let chrome = try XCTUnwrap(BrowserMediaMonitor.browsers.first { $0.bundleId == "com.google.Chrome" })
        let tab1 = BrowserTabDescriptor(windowIndex: 1, tabIndex: 1, url: "https://music.youtube.com/watch?v=1")
        let tab2 = BrowserTabDescriptor(windowIndex: 1, tabIndex: 2, url: "https://music.youtube.com/watch?v=2")

        var probeCount = 0
        var isTab1Playing = true
        let monitor = BrowserMediaMonitor(
            listTabs: { _ in [tab1, tab2] },
            probeTab: { _, tab in
                probeCount += 1
                if tab == tab1, isTab1Playing {
                    return [
                        "BROWSER",
                        "playing",
                        "browser:music.youtube.com:Song|Artist",
                        "Song",
                        "Artist",
                        "Album",
                        "200.0",
                        "10.0",
                        "",
                    ].joined(separator: "\u{1F}")
                }
                return nil
            }
        )

        XCTAssertNotNil(monitor.poll(runningBundleIds: [chrome.bundleId]))
        XCTAssertEqual(probeCount, 1)

        // When tab1 pauses (returns nil), the fallback listTabs scan must skip tab1 instead of probing it twice.
        isTab1Playing = false
        probeCount = 0
        XCTAssertNil(monitor.poll(runningBundleIds: [chrome.bundleId]))
        XCTAssertEqual(probeCount, 2, "Should probe tab1 once (fast-path) and tab2 once, never tab1 twice")
    }

    func testSpectralVocalSeparatorMonoVocalsMatchesStereoAverage() throws {
        final class MaskPredictor: VocalMaskPredicting, @unchecked Sendable {
            let windowFrameCount = 8
            let nbBins = SpectralSTFT.nbBins

            func predictVocalMagnitude(mixMagnitude: [Float]) -> [Float] {
                mixMagnitude.enumerated().map { idx, val in
                    val * (idx.isMultiple(of: 3) ? 0.65 : 0.35)
                }
            }
        }

        let left = (0..<12345).map { 0.4 * sin(2 * Float.pi * 440 * Float($0) / 44100) }
        let right = (0..<12345).map { 0.25 * cos(2 * Float.pi * 880 * Float($0) / 44100) }
        let separator = SpectralVocalSeparator(model: MaskPredictor())

        let stereo = try separator.vocals(left: left, right: right)
        let mono = try separator.monoVocals(left: left, right: right)
        XCTAssertEqual(mono.count, left.count)
        let maxDiff = zip(zip(stereo.left, stereo.right).map { ($0 + $1) * 0.5 }, mono)
            .map { abs($0 - $1) }
            .max() ?? .infinity
        XCTAssertLessThan(maxDiff, 1e-4)
    }

    func testVocalEnvelopeDeltaMatchesDirectAppend() {
        let rate = 16000.0
        let chunkA = (0..<3200).map { 0.3 * sin(2 * Float.pi * 440 * Float($0) / Float(rate)) }
        let chunkB = (3200..<6400).map { 0.5 * sin(2 * Float.pi * 550 * Float($0) / Float(rate)) }
        let sideA = [Float](repeating: 0.05, count: chunkA.count)
        let sideB = [Float](repeating: 0.08, count: chunkB.count)

        var direct = VocalEnvelope()
        direct.append(mid: chunkA, side: sideA, sampleRate: rate, startTime: 0.0, rate: 1.0)
        direct.append(mid: chunkB, side: sideB, sampleRate: rate, startTime: 0.2, rate: 1.0)

        var source = VocalEnvelope()
        var mirrored = VocalEnvelope()
        if let d1 = source.appendReturningDelta(mid: chunkA, side: sideA, sampleRate: rate, startTime: 0.0, rate: 1.0) {
            mirrored.applyDelta(d1)
        }
        if let d2 = source.appendReturningDelta(mid: chunkB, side: sideB, sampleRate: rate, startTime: 0.2, rate: 1.0) {
            mirrored.applyDelta(d2)
        }

        XCTAssertEqual(mirrored.totalFrameCount, direct.totalFrameCount)
        XCTAssertEqual(mirrored.segments, direct.segments)
    }
}
