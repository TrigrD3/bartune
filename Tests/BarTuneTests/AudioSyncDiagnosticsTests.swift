import AppKit
@testable import BarTune
import XCTest

final class AudioSyncDiagnosticsTests: XCTestCase {
    private func word(_ text: String, _ start: Double) -> RecognizedAudioWord {
        RecognizedAudioWord(text: text, startTime: start, duration: 0.3, confidence: 0.8)
    }

    @MainActor
    func testRecentWordsTextSaysNoWordsAlignedUntilAWordArrives() {
        let content = AudioSyncDiagnosticsContent(model: AudioSyncDiagnosticsModel(), statusLabel: "Idle")
        var diagnostics = AudioSyncDiagnostics(engine: .lyricsAlignment, trackDescription: "A — B")
        XCTAssertEqual(content.recentWordsText(diagnostics), "No words aligned yet.")
        diagnostics.record(words: [word("hello", 1)], replacing: false)
        XCTAssertTrue(content.recentWordsText(diagnostics).hasSuffix("hello"))
    }

    func testAppendedWordsKeepOnlyTheNewestUpToTheCap() {
        var diagnostics = AudioSyncDiagnostics(engine: .lyricsAlignment, trackDescription: "A — B")
        let first = (0..<150).map { word("a\($0)", Double($0)) }
        let second = (150..<260).map { word("b\($0)", Double($0)) }

        diagnostics.record(words: first, replacing: false)
        diagnostics.record(words: second, replacing: false)

        XCTAssertEqual(diagnostics.resultCount, 2)
        XCTAssertEqual(diagnostics.totalRecognizedWords, 260)
        XCTAssertEqual(diagnostics.recentWords.count, AudioSyncDiagnostics.maxStoredWords)
        XCTAssertEqual(diagnostics.recentWords.first?.text, "a60")
        XCTAssertEqual(diagnostics.recentWords.last?.text, "b259")
    }

    func testReplacingWordsResetsTheTotal() {
        var diagnostics = AudioSyncDiagnostics(engine: .lyricsAlignment, trackDescription: "A — B")
        diagnostics.record(words: [word("one", 1), word("two", 2), word("three", 3)], replacing: true)
        diagnostics.record(words: [word("one", 1), word("two", 2)], replacing: true)

        XCTAssertEqual(diagnostics.totalRecognizedWords, 2)
        XCTAssertEqual(diagnostics.recentWords.map(\.text), ["one", "two"])
    }

    func testAlignmentMarksMatchedLinesAndReportListsThem() {
        let lines = [
            LyricLine(id: 0, timestamp: 10, text: "Hello world from test"),
            LyricLine(id: 1, timestamp: 15, text: "Second line of lyrics"),
        ]
        let words = [word("hello", 10.4), word("world", 10.8), word("from", 11.1), word("test", 11.5)]
        let result = LyricsAudioAligner.align(lines: lines, recognizedWords: words)
        var diagnostics = AudioSyncDiagnostics(engine: .lyricsAlignment, trackDescription: "Artist — Song")
        diagnostics.localeIdentifier = "en-US"

        diagnostics.record(words: words, replacing: true)
        diagnostics.record(alignment: result, sourceLines: lines)

        XCTAssertEqual(result.matchedLineIDs, [0])
        XCTAssertEqual(diagnostics.lineResults.map(\.matched), [true, false])
        XCTAssertEqual(diagnostics.lineResults[0].alignedTimestamp, 10.4, accuracy: 0.001)
        let report = diagnostics.report()
        XCTAssertFalse(report.contains("Locale:"))
        XCTAssertTrue(report.contains("Chunks aligned: 1"))
        XCTAssertTrue(report.contains("Lines matched: 1/2"))
        XCTAssertTrue(report.contains("Measured offset:"))
        XCTAssertTrue(report.contains("✓ 10.00s → 10.40s  Hello world from test"))
        XCTAssertTrue(report.contains("· 15.00s → 15.00s  Second line of lyrics"))
        XCTAssertTrue(report.contains("10.40s  hello  (0.80)"))
        XCTAssertEqual(
            diagnostics.formattedLineResults(),
            "✓ 10.00s → 10.40s  Hello world from test\n· 15.00s → 15.00s  Second line of lyrics"
        )
    }

    // MARK: - Copy Diagnostics feedback

    private static let staleType = NSPasteboard.PasteboardType("org.bartune.tests.stale")

    private func makeTestPasteboard() -> NSPasteboard {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("TestCopyReport.\(UUID().uuidString)"))
        addTeardownBlock { pasteboard.releaseGlobally() }
        pasteboard.setPropertyList("stale", forType: Self.staleType)
        return pasteboard
    }

    @MainActor
    func testDefaultCopiedLabelDurationIsTwoSeconds() {
        XCTAssertEqual(AudioSyncDiagnosticsModel().copiedLabelDuration, .seconds(2))
    }

    @MainActor
    func testCopyReportReplacesThePasteboardAndFlipsTheButtonToCopied() {
        let model = AudioSyncDiagnosticsModel()
        let pasteboard = makeTestPasteboard()

        model.copyReport(statusLabel: "Listening", report: "line one\nline two", to: pasteboard)

        XCTAssertEqual(pasteboard.string(forType: .string), "Status: Listening\nline one\nline two")
        XCTAssertNil(pasteboard.propertyList(forType: Self.staleType))
        XCTAssertTrue(model.reportIsCopied)
    }

    @MainActor
    func testCopiedLabelStaysThroughTheWindowThenReverts() async {
        let duration = Duration.milliseconds(300)
        let model = AudioSyncDiagnosticsModel(copiedLabelDuration: duration)
        model.copyReport(statusLabel: "Listening", report: "report", to: makeTestPasteboard())
        XCTAssertTrue(model.reportIsCopied)

        // The watch ends 100 ms before the reset deadline, clear of poll jitter.
        await assertStaysTrue(for: duration - .milliseconds(100)) { model.reportIsCopied }
        let reverted = await waitUntil(timeout: duration * 4) { !model.reportIsCopied }
        XCTAssertTrue(reverted, "The Copied label must revert after \(duration)")
    }

    @MainActor
    func testSecondClickRestartsTheWindowWithoutStaleTimerResets() async {
        let duration = Duration.milliseconds(300)
        let model = AudioSyncDiagnosticsModel(copiedLabelDuration: duration)
        model.copyReport(statusLabel: "Listening", report: "first", to: makeTestPasteboard())
        await assertStaysTrue(for: duration / 2) { model.reportIsCopied }

        model.copyReport(statusLabel: "Listening", report: "second", to: makeTestPasteboard())

        // The 200 ms watch starts ~150 ms into the first window, so it spans the
        // first click's 300 ms deadline with margin on both sides; a stale reset
        // from the first click would clear the label here.
        await assertStaysTrue(for: duration - .milliseconds(100)) { model.reportIsCopied }
        let reverted = await waitUntil(timeout: duration * 4) { !model.reportIsCopied }
        XCTAssertTrue(reverted)
    }

    @MainActor
    func testStartingANewTrackClearsTheCopiedLabel() {
        let model = AudioSyncDiagnosticsModel()
        model.copyReport(statusLabel: "Listening", report: "report", to: makeTestPasteboard())
        let track = TrackInfo(id: "t", title: "Song", artist: "Artist", album: "Album", duration: 1, artworkURL: nil)

        model.begin(engine: .lyricsAlignment, track: track, totalLines: 1)

        XCTAssertFalse(model.reportIsCopied)
    }
}
