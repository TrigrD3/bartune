import AppKit
@testable import BarTune
import XCTest

@MainActor
final class KaraokeSweepScheduleTests: XCTestCase {
    private let sampleLine = LyricLine(
        id: 1,
        timestamp: 10.0,
        duration: 4.0,
        text: "Hello world again",
        words: [
            WordTimestamp(timestamp: 10.0, duration: 0.7, text: "Hello "),
            WordTimestamp(timestamp: 11.0, duration: 1.2, text: "world "),
            WordTimestamp(timestamp: 12.5, duration: 1.5, text: "again"),
        ]
    )

    func testSampledProgressMatchesComputeLineProgressWithinTolerance() throws {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let boundaries = try XCTUnwrap(
            LyricsState.wordBoundaryFractions(words: sampleLine.words, lineText: sampleLine.text, font: font)
        )

        let schedule = KaraokeSweepSchedule(
            line: sampleLine,
            nextTimestamp: 15.0,
            boundaries: boundaries,
            currentPosition: 10.0,
            playbackRate: 1.0,
            isPlaying: true
        )

        XCTAssertFalse(schedule.isStatic)
        XCTAssertEqual(schedule.keyframes.first?.time ?? -1, 0, accuracy: 1e-9)
        XCTAssertEqual(schedule.keyframes.last?.progress ?? -1, 1.0, accuracy: 1e-6)

        // Probe dense and fractional instants across the whole line.
        for i in 0...200 {
            let t = Double(i) * (4.1 / 200.0)
            let expected = LyricsState.computeLineProgress(
                line: sampleLine,
                nextTimestamp: 15.0,
                position: 10.0 + t,
                boundaries: boundaries
            )
            let actual = schedule.progress(at: t)
            XCTAssertEqual(actual, expected, accuracy: 0.002, "mismatch at t=\(t)")
        }
    }

    func testFastShortWordMatchesComputeLineProgressWithinTolerance() {
        let fastLine = LyricLine(
            id: 2,
            timestamp: 5.0,
            duration: 1.0,
            text: "go now",
            words: [
                WordTimestamp(timestamp: 5.0, duration: 0.04, text: "go "),
                WordTimestamp(timestamp: 5.05, duration: 0.5, text: "now"),
            ]
        )
        let schedule = KaraokeSweepSchedule(
            line: fastLine,
            nextTimestamp: 6.5,
            boundaries: nil,
            currentPosition: 5.0,
            playbackRate: 1.5,
            isPlaying: true
        )

        for i in 0...100 {
            let t = Double(i) * (0.6 / 100.0)
            let expected = LyricsState.computeLineProgress(
                line: fastLine,
                nextTimestamp: 6.5,
                position: 5.0 + t * 1.5,
                boundaries: nil
            )
            XCTAssertEqual(schedule.progress(at: t), expected, accuracy: 0.002, "mismatch at t=\(t)")
        }
    }

    func testPlaybackRateCompressesKeyframeTimes() {
        let normal = KaraokeSweepSchedule(
            line: sampleLine,
            nextTimestamp: 15.0,
            boundaries: nil,
            currentPosition: 10.0,
            playbackRate: 1.0,
            isPlaying: true
        )
        let faster = KaraokeSweepSchedule(
            line: sampleLine,
            nextTimestamp: 15.0,
            boundaries: nil,
            currentPosition: 10.0,
            playbackRate: 1.5,
            isPlaying: true
        )

        let normalEnd = normal.keyframes.last?.time ?? 0
        let fasterEnd = faster.keyframes.last?.time ?? 0
        XCTAssertEqual(fasterEnd * 1.5, normalEnd, accuracy: 0.001)

        for wallTime in [0.2, 0.7, 1.5, 2.2] {
            XCTAssertEqual(faster.progress(at: wallTime), normal.progress(at: wallTime * 1.5), accuracy: 0.002)
        }
    }

    func testSlowPlaybackRateMatchesToleranceAndBoundsTinyAndSubnormalRates() {
        let slow = KaraokeSweepSchedule(
            line: sampleLine,
            nextTimestamp: 15.0,
            boundaries: nil,
            currentPosition: 10.0,
            playbackRate: 0.25,
            isPlaying: true
        )
        for i in 0...200 {
            let t = Double(i) * (16.0 / 200.0)
            let expected = LyricsState.computeLineProgress(
                line: sampleLine,
                nextTimestamp: 15.0,
                position: 10.0 + t * 0.25,
                boundaries: nil
            )
            XCTAssertEqual(slow.progress(at: t), expected, accuracy: 0.002, "mismatch at t=\(t)")
        }

        for rate in [Double.leastNonzeroMagnitude, 1e-20, 1e-9] {
            let schedule = KaraokeSweepSchedule(
                line: sampleLine,
                nextTimestamp: 15.0,
                boundaries: nil,
                currentPosition: 10.0,
                playbackRate: rate,
                isPlaying: true
            )
            XCTAssertFalse(schedule.isStatic)
            XCTAssertGreaterThan(schedule.keyframes.count, 1)
            XCTAssertLessThanOrEqual(schedule.keyframes.count, 4096)
            XCTAssertEqual(schedule.keyframes.first?.progress ?? -1, 0.0, accuracy: 1e-6)
            XCTAssertEqual(schedule.keyframes.last?.progress ?? -1, 1.0, accuracy: 1e-6)
        }
    }

    func testStartingMidLineStartsAtCurrentProgress() {
        let startPos = 11.45
        let expectedStart = LyricsState.computeLineProgress(
            line: sampleLine,
            nextTimestamp: 15.0,
            position: startPos,
            boundaries: nil
        )
        let schedule = KaraokeSweepSchedule(
            line: sampleLine,
            nextTimestamp: 15.0,
            boundaries: nil,
            currentPosition: startPos,
            playbackRate: 1.0,
            isPlaying: true
        )

        XCTAssertEqual(schedule.keyframes.first?.time ?? -1, 0, accuracy: 1e-9)
        XCTAssertEqual(schedule.keyframes.first?.progress ?? -1, expectedStart, accuracy: 1e-6)
        XCTAssertEqual(schedule.progress(at: 0), expectedStart, accuracy: 1e-6)
        XCTAssertEqual((schedule.keyframes.last?.time ?? 0) + startPos, 14.0, accuracy: 0.001)
    }

    func testMidWordSeekAtCubicInflectionMatchesComputeLineProgressWithinTolerance() {
        let w0 = String(repeating: "a", count: 21)
        let w1 = String(repeating: "b", count: 7)
        let w2 = String(repeating: "c", count: 9)
        let w3 = String(repeating: "d", count: 13)
        let line = LyricLine(
            id: 20,
            timestamp: 10.0,
            duration: 0.16,
            text: w0 + w1 + w2 + w3,
            words: [
                WordTimestamp(timestamp: 10.00, duration: 0.04, text: w0),
                WordTimestamp(timestamp: 10.04, duration: 0.04, text: w1),
                WordTimestamp(timestamp: 10.08, duration: 0.04, text: w2),
                WordTimestamp(timestamp: 10.12, duration: 0.04, text: w3),
            ]
        )
        let startPos = 10.05 // 10 ms into the second 40 ms word
        let schedule = KaraokeSweepSchedule(
            line: line,
            nextTimestamp: 11.0,
            boundaries: nil,
            currentPosition: startPos,
            playbackRate: 1.0,
            isPlaying: true
        )

        let totalDuration = 0.11
        let steps = 500
        for i in 0...steps {
            let t = totalDuration * Double(i) / Double(steps)
            let expected = LyricsState.computeLineProgress(
                line: line,
                nextTimestamp: 11.0,
                position: startPos + t,
                boundaries: nil
            )
            XCTAssertEqual(schedule.progress(at: t), expected, accuracy: 0.002, "mismatch at t=\(t)")
        }
    }

    func testFlatPauseBetweenWordsCollapsesIntoTwoKeys() {
        let pausedLine = LyricLine(
            id: 3,
            timestamp: 10.0,
            duration: 10.0,
            text: "first second",
            words: [
                WordTimestamp(timestamp: 10.0, duration: 0.5, text: "first "),
                WordTimestamp(timestamp: 18.5, duration: 0.5, text: "second"),
            ]
        )
        let schedule = KaraokeSweepSchedule(
            line: pausedLine,
            nextTimestamp: 20.0,
            boundaries: nil,
            currentPosition: 10.0,
            playbackRate: 1.0,
            isPlaying: true
        )

        // An 8-second flat pause at 30 Hz would be ~240 keys if uncollapsed; collapsed should stay small.
        XCTAssertLessThan(schedule.keyframes.count, 50)
        // Verify the flat hold still evaluates accurately across the whole 8-second pause.
        let pauseProgress = LyricsState.computeLineProgress(line: pausedLine, nextTimestamp: 20.0, position: 14.0)
        XCTAssertEqual(schedule.progress(at: 0.6), pauseProgress, accuracy: 0.001)
        XCTAssertEqual(schedule.progress(at: 4.5), pauseProgress, accuracy: 0.001)
        XCTAssertEqual(schedule.progress(at: 8.4), pauseProgress, accuracy: 0.001)
    }

    func testEmptyWordsLineLinearFallback() {
        let plainLine = LyricLine(id: 4, timestamp: 20.0, duration: 3.0, text: "Plain line without words")
        let schedule = KaraokeSweepSchedule(
            line: plainLine,
            nextTimestamp: 24.0,
            boundaries: nil,
            currentPosition: 20.5,
            playbackRate: 1.0,
            isPlaying: true
        )

        XCTAssertFalse(schedule.isStatic)
        XCTAssertEqual(schedule.progress(at: 0.0), 0.5 / 3.0, accuracy: 0.001)
        XCTAssertEqual(schedule.progress(at: 1.0), 1.5 / 3.0, accuracy: 0.001)
        XCTAssertEqual(schedule.progress(at: 2.5), 1.0, accuracy: 0.001)
        XCTAssertEqual(schedule.keyframes.last?.time ?? 0, 2.5, accuracy: 0.001)
    }

    func testPausedScheduleIsStaticAtCurrentProgress() {
        let schedule = KaraokeSweepSchedule(
            line: sampleLine,
            nextTimestamp: 15.0,
            boundaries: nil,
            currentPosition: 11.5,
            playbackRate: 1.0,
            isPlaying: false
        )

        XCTAssertTrue(schedule.isStatic)
        XCTAssertEqual(schedule.keyframes.count, 1)
        let expected = LyricsState.computeLineProgress(line: sampleLine, nextTimestamp: 15.0, position: 11.5)
        XCTAssertEqual(schedule.progress(at: 0), expected, accuracy: 1e-6)
        XCTAssertEqual(schedule.progress(at: 2.0), expected, accuracy: 1e-6)
    }

    func testDerivedScrollOffsetsAndWaitingIntervalsAndWordPopEvents() throws {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let boundaries = try XCTUnwrap(
            LyricsState.wordBoundaryFractions(words: sampleLine.words, lineText: sampleLine.text, font: font)
        )
        let schedule = KaraokeSweepSchedule(
            line: sampleLine,
            nextTimestamp: 15.0,
            boundaries: boundaries,
            currentPosition: 9.8,
            playbackRate: 1.0,
            isPlaying: true
        )

        // Scroll offsets with overflow must match KaraokeSweepSchedule.scrollOffset across knees.
        let offsets = schedule.scrollOffsets(textWidth: 400, availableWidth: 160, trailingInset: 1.5)
        XCTAssertGreaterThan(offsets.count, 1)
        XCTAssertEqual(offsets.first?.offset ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(offsets.last?.offset ?? 0, -(400 + 1.5 - 160), accuracy: 0.01)

        // No overflow collapses to a single 0 offset.
        let noOverflow = schedule.scrollOffsets(textWidth: 120, availableWidth: 160)
        XCTAssertEqual(noOverflow, [KaraokeSweepSchedule.OffsetKeyframe(time: 0, offset: 0)])

        // Waiting intervals: [0..0.2] (9.8..10.0), [0.9..1.2] (10.7..11.0), [2.4..2.7] (12.2..12.5), [4.2..nil] (14.0..∞)
        XCTAssertEqual(schedule.waitingIntervals.count, 4)
        XCTAssertEqual(schedule.waitingIntervals[0].start, 0.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(schedule.waitingIntervals[0].end), 0.2, accuracy: 1e-6)
        XCTAssertEqual(schedule.waitingIntervals[1].start, 0.9, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(schedule.waitingIntervals[1].end), 1.2, accuracy: 1e-6)
        XCTAssertEqual(schedule.waitingIntervals[2].start, 2.4, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(schedule.waitingIntervals[2].end), 2.7, accuracy: 1e-6)
        XCTAssertEqual(schedule.waitingIntervals[3].start, 4.2, accuracy: 1e-6)
        XCTAssertNil(schedule.waitingIntervals[3].end)

        // Word pop events: 3 words starting at t=0.2, 1.2, 2.7
        XCTAssertEqual(schedule.wordPopEvents.count, 3)
        XCTAssertEqual(schedule.wordPopEvents[0].startTime, 0.2, accuracy: 1e-6)
        XCTAssertEqual(schedule.wordPopEvents[0].peakTime, 0.28, accuracy: 1e-6)
        XCTAssertEqual(schedule.wordPopEvents[0].endTime, 0.60, accuracy: 1e-6)
        XCTAssertEqual(schedule.wordPopEvents[0].peakStrength, 1.0, accuracy: 1e-6)
    }

    func testScheduleKeyIgnoresDeadbandPollUpdatesAndDetectsRealChanges() throws {
        let suiteName = "com.arya.bartune.tests.schedulekey.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        let state = LyricsState(userDefaults: ud)
        let track = TrackInfo(id: "sched:1", title: "T", artist: "A", album: "", duration: 100, artworkURL: nil)
        let line = LyricLine(
            id: 0,
            timestamp: 10.0,
            duration: 4.0,
            text: "one two",
            words: [
                WordTimestamp(timestamp: 10.0, duration: 1.0, text: "one "),
                WordTimestamp(timestamp: 11.5, duration: 1.0, text: "two"),
            ]
        )
        state.setTrack(track, lyrics: [line])

        let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)
        state.updatePlayback(isPlaying: true, position: 10.2, playbackRate: 1.0, sampledAt: t0)

        func makeKey(line overrideLine: LyricLine? = nil) -> KaraokeSweepSchedule.ScheduleKey {
            KaraokeSweepSchedule.ScheduleKey(
                line: overrideLine ?? state.activeLine ?? line,
                nextTimestamp: state.activeLineNextTimestamp,
                anchorPosition: state.playbackAnchorPosition,
                anchorDate: state.playbackAnchorDate,
                playbackRate: state.playbackRate,
                offsetSeconds: state.offsetSeconds,
                outputLatencyCompensation: state.activeOutputLatencyCompensation,
                isPlaying: state.isPlaying,
                boundaries: nil,
                textWidth: 120,
                availableWidth: 200,
                karaokeEnabled: state.karaokeAnimationEnabled,
                glowEnabled: state.karaokeGlowEnabled,
                wordPopEnabled: state.wordPopEnabled,
                typingCaretEnabled: state.typingCaretEnabled,
                lowCPUMode: state.lowCPUMode,
                sweepFrameRate: state.sweepFrameRate,
                displayMaxFPS: 60
            )
        }

        let baseline = makeKey()

        // Poll 0.25s later within deadband (< 0.075s drift): key must stay identical.
        state.updatePlayback(isPlaying: true, position: 10.46, playbackRate: 1.0, sampledAt: t0.addingTimeInterval(0.25))
        XCTAssertEqual(makeKey(), baseline)

        // Seek outside deadband: key must change.
        state.updatePlayback(isPlaying: true, position: 11.8, playbackRate: 1.0, sampledAt: t0.addingTimeInterval(0.5))
        let afterSeek = makeKey()
        XCTAssertNotEqual(afterSeek, baseline)

        // Offset change: key must change.
        state.offsetSeconds = 0.35
        let afterOffset = makeKey()
        XCTAssertNotEqual(afterOffset, afterSeek)

        // Output latency compensation change: key must change.
        state.outputLatencySeconds = 0.08
        state.compensateOutputLatency = true
        let afterLatency = makeKey()
        XCTAssertNotEqual(afterLatency, afterOffset)

        // Rate change: key must change.
        state.updatePlayback(isPlaying: true, position: 11.9, playbackRate: 1.25, sampledAt: t0.addingTimeInterval(0.6))
        let afterRate = makeKey()
        XCTAssertNotEqual(afterRate, afterLatency)

        // Word timing change (identical inputs except line.words): key must change.
        let editedLine = LyricLine(
            id: 0,
            timestamp: 10.0,
            duration: 4.0,
            text: "one two",
            words: [
                WordTimestamp(timestamp: 10.0, duration: 1.5, text: "one "),
                WordTimestamp(timestamp: 11.8, duration: 1.0, text: "two"),
            ]
        )
        let beforeWordEdit = makeKey(line: line)
        let afterWordEdit = makeKey(line: editedLine)
        XCTAssertNotEqual(afterWordEdit, beforeWordEdit)
    }

    func testWaitingIntervalsSortOutOfOrderWordsBeforeMerging() throws {
        let outOfOrderLine = LyricLine(
            id: 21,
            timestamp: 10.0,
            duration: 3.0,
            text: "first second",
            words: [
                WordTimestamp(timestamp: 11.0, duration: 1.0, text: "first "),
                WordTimestamp(timestamp: 10.0, duration: 0.5, text: "second"),
            ]
        )
        let schedule = KaraokeSweepSchedule(
            line: outOfOrderLine,
            nextTimestamp: 14.0,
            boundaries: nil,
            currentPosition: 9.5,
            playbackRate: 1.0,
            isPlaying: true
        )

        XCTAssertEqual(schedule.waitingIntervals.count, 3)
        guard schedule.waitingIntervals.count == 3 else { return }
        XCTAssertEqual(schedule.waitingIntervals[0].start, 0.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(schedule.waitingIntervals[0].end), 0.5, accuracy: 1e-6)
        XCTAssertEqual(schedule.waitingIntervals[1].start, 1.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(schedule.waitingIntervals[1].end), 1.5, accuracy: 1e-6)
        XCTAssertEqual(schedule.waitingIntervals[2].start, 2.5, accuracy: 1e-6)
        XCTAssertNil(schedule.waitingIntervals[2].end)
    }
}
