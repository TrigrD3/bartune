import AppKit
@testable import BarTune
import QuartzCore
import SwiftUI
import XCTest

@MainActor
final class LyricsOverlayViewTests: XCTestCase {
    func testOverflowingLineScrollsFromStartWhenKaraokeHighlightIsDisabled() throws {
        let suiteName = "com.arya.bartune.tests.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        let state = LyricsState(userDefaults: ud)
        state.karaokeAnimationEnabled = false

        let track = TrackInfo(
            id: "overlay:1",
            title: "Long Line Track",
            artist: "Artist",
            album: "",
            duration: 120,
            artworkURL: nil
        )
        let line = LyricLine(
            id: 0,
            timestamp: 10.0,
            duration: 10.0,
            text: "This is a very long lyric line that overflows the narrow menu bar strip"
        )
        state.setTrack(track, lyrics: [line])
        state.updatePlayback(isPlaying: true, position: 10.0)

        let textWidth: CGFloat = 400
        let availableWidth: CGFloat = 160

        let startProgress = state.liveProgress(at: state.playbackAnchorDate)
        let startOffset = KaraokeSweepSchedule.scrollOffset(
            progress: startProgress,
            textWidth: textWidth,
            availableWidth: availableWidth
        )
        XCTAssertEqual(startProgress, 0.0, accuracy: 0.001)
        XCTAssertEqual(startOffset, 0.0, accuracy: 0.01)

        let midProgress = state.liveProgress(at: state.playbackAnchorDate.addingTimeInterval(5.0))
        let midOffset = KaraokeSweepSchedule.scrollOffset(
            progress: midProgress,
            textWidth: textWidth,
            availableWidth: availableWidth
        )
        // At 50% of 400pt width with 160pt container: -(0.5 * 400 - 160 * 0.45) = -128.0
        XCTAssertEqual(midProgress, 0.5, accuracy: 0.001)
        XCTAssertEqual(midOffset, -128.0, accuracy: 0.01)

        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let view = KaraokeSweepNSView(frame: NSRect(x: 0, y: 0, width: availableWidth, height: 24))
        func applyView(text: String, isPlaying: Bool, width: CGFloat) {
            view.apply(KaraokeSweepView(
                text: text,
                state: state,
                line: line,
                nextTimestamp: 20.0,
                anchorPosition: state.playbackAnchorPosition,
                anchorDate: state.playbackAnchorDate,
                playbackRate: state.playbackRate,
                offsetSeconds: state.offsetSeconds,
                outputLatencyCompensation: state.activeOutputLatencyCompensation,
                clockRevision: state.playbackClockRevision,
                measureFont: font,
                unsungColor: .gray,
                sungColor: .white,
                karaokeEnabled: false,
                isPlaying: isPlaying,
                lowCPUMode: false,
                glowEnabled: false,
                wordPopEnabled: false,
                typingCaretEnabled: false,
                availableWidth: width,
                containerHeight: 24
            ))
        }

        // Overflowing line with karaoke off must still schedule scrollOffset (without sweepMask).
        applyView(text: line.text, isPlaying: true, width: availableWidth)
        let scrollLayer = try XCTUnwrap(view.layer?.sublayers?.first)
        XCTAssertNotNil(scrollLayer.animation(forKey: "scrollOffset"))
        let sweepMask = scrollLayer.sublayers?.first?.sublayers?.last?.sublayers?.first?.mask
        XCTAssertNil(sweepMask?.animation(forKey: "sweepMask"))

        // When text fits or playback is paused, scrollOffset must not animate.
        applyView(text: "Short", isPlaying: true, width: availableWidth)
        XCTAssertNil(scrollLayer.animation(forKey: "scrollOffset"))

        applyView(text: line.text, isPlaying: false, width: availableWidth)
        XCTAssertNil(scrollLayer.animation(forKey: "scrollOffset"))
    }

    func testPreferredFrameRateRangeMatchesSmoothnessMode() {
        let lowCPU = KaraokeSweepView.preferredFrameRateRange(lowCPUMode: true)
        XCTAssertEqual(lowCPU.minimum, 10)
        XCTAssertEqual(lowCPU.preferred, 15)
        XCTAssertEqual(lowCPU.maximum, 30)

        let highPrecision = KaraokeSweepView.preferredFrameRateRange(lowCPUMode: false)
        XCTAssertEqual(highPrecision.minimum, 30)
        XCTAssertEqual(highPrecision.preferred, 60)
        XCTAssertEqual(highPrecision.maximum, 120)
    }

    func testPlaybackClockRevisionIgnoresDeadbandPollsAndBumpsOnReanchor() throws {
        let suiteName = "com.arya.bartune.tests.clockrev.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        let state = LyricsState(userDefaults: ud)
        let track = TrackInfo(id: "rev:1", title: "T", artist: "A", album: "", duration: 100, artworkURL: nil)
        let line = LyricLine(id: 0, timestamp: 10.0, duration: 4.0, text: "hello world")
        state.setTrack(track, lyrics: [line])

        let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)
        state.updatePlayback(isPlaying: true, position: 10.2, playbackRate: 1.0, sampledAt: t0)
        let initialRev = state.playbackClockRevision

        var clockEvents = 0
        let cancellable = state.playbackClockDidChange.sink { _ in clockEvents += 1 }
        defer { cancellable.cancel() }

        // Within clockDeadband (< 0.075s): keepsClock == true -> revision stays unchanged.
        state.updatePlayback(isPlaying: true, position: 10.46, playbackRate: 1.0, sampledAt: t0.addingTimeInterval(0.25))
        XCTAssertEqual(state.playbackClockRevision, initialRev)
        XCTAssertEqual(clockEvents, 0)

        // Seek outside clockDeadband: revision bumps and clock publisher fires.
        state.updatePlayback(isPlaying: true, position: 12.0, playbackRate: 1.0, sampledAt: t0.addingTimeInterval(0.5))
        XCTAssertEqual(state.playbackClockRevision, initialRev &+ 1)
        XCTAssertEqual(clockEvents, 1)

        // Pause: revision bumps and clock publisher fires.
        state.updatePlayback(isPlaying: false, position: 12.0, playbackRate: 1.0, sampledAt: t0.addingTimeInterval(0.6))
        XCTAssertEqual(state.playbackClockRevision, initialRev &+ 2)
        XCTAssertEqual(clockEvents, 2)

        // Repeated idle poll with unchanged position must not bump revision.
        state.updatePlayback(isPlaying: false, position: 12.0, playbackRate: 1.0, sampledAt: t0.addingTimeInterval(0.8))
        XCTAssertEqual(state.playbackClockRevision, initialRev &+ 2)
        XCTAssertEqual(clockEvents, 2)
    }

    func testKaraokeSweepNSViewSchedulesAndFreezesAnimations() throws {
        let suiteName = "com.arya.bartune.tests.sweepview.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        let state = LyricsState(userDefaults: ud)
        let track = TrackInfo(id: "view:1", title: "T", artist: "A", album: "", duration: 100, artworkURL: nil)
        let line = LyricLine(
            id: 0,
            timestamp: 10.0,
            duration: 4.0,
            text: "Hello world",
            words: [
                WordTimestamp(timestamp: 10.0, duration: 1.5, text: "Hello "),
                WordTimestamp(timestamp: 11.5, duration: 2.5, text: "world"),
            ]
        )
        state.setTrack(track, lyrics: [line])
        state.updatePlayback(isPlaying: true, position: 10.2)

        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let view = KaraokeSweepNSView(frame: NSRect(x: 0, y: 0, width: 220, height: 24))

        func makeProps(isPlaying: Bool) -> KaraokeSweepView {
            KaraokeSweepView(
                text: line.text,
                state: state,
                line: line,
                nextTimestamp: 14.5,
                anchorPosition: state.playbackAnchorPosition,
                anchorDate: state.playbackAnchorDate,
                playbackRate: state.playbackRate,
                offsetSeconds: state.offsetSeconds,
                outputLatencyCompensation: state.activeOutputLatencyCompensation,
                clockRevision: state.playbackClockRevision,
                measureFont: font,
                unsungColor: .gray,
                sungColor: .white,
                karaokeEnabled: true,
                isPlaying: isPlaying,
                lowCPUMode: false,
                glowEnabled: true,
                wordPopEnabled: true,
                typingCaretEnabled: true,
                availableWidth: 220,
                containerHeight: 24
            )
        }

        view.apply(makeProps(isPlaying: true))
        let rootSublayers = try XCTUnwrap(view.layer?.sublayers)
        let scrollLayer = try XCTUnwrap(rootSublayers.first)
        XCTAssertFalse(scrollLayer.sublayers?.isEmpty ?? true)

        let sweepAnims = scrollLayer.sublayers?
            .flatMap { $0.sublayers ?? [] }
            .flatMap { $0.sublayers ?? [] }
            .compactMap(\.mask)
            .compactMap { $0.animation(forKey: "sweepMask") as? CAKeyframeAnimation } ?? []
        XCTAssertEqual(sweepAnims.count, 1)
        XCTAssertEqual(sweepAnims.first?.preferredFrameRateRange.preferred, 60)

        // Pausing must strip active animations and freeze cleanly.
        state.updatePlayback(isPlaying: false, position: 11.0)
        view.apply(makeProps(isPlaying: false))
        let remainingSweepAnims = scrollLayer.sublayers?
            .flatMap { $0.sublayers ?? [] }
            .flatMap { $0.sublayers ?? [] }
            .compactMap(\.mask)
            .compactMap { $0.animation(forKey: "sweepMask") } ?? []
        XCTAssertTrue(remainingSweepAnims.isEmpty)
    }

    func testPauseNotificationFreezesRunningSweepWithoutRestart() throws {
        let suiteName = "com.arya.bartune.tests.pauseorder.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        let state = LyricsState(userDefaults: ud)
        let track = TrackInfo(id: "pause:1", title: "T", artist: "A", album: "", duration: 100, artworkURL: nil)
        let line = LyricLine(
            id: 0,
            timestamp: 10.0,
            duration: 4.0,
            text: "Hello world",
            words: [
                WordTimestamp(timestamp: 10.0, duration: 1.5, text: "Hello "),
                WordTimestamp(timestamp: 11.5, duration: 2.5, text: "world"),
            ]
        )
        state.setTrack(track, lyrics: [line])
        state.updatePlayback(isPlaying: true, position: 10.2)

        var statePlayingAtNotification: Bool?
        var activeLineAtNotification: LyricLine?
        let cancellable = state.playbackClockDidChange.sink { _ in
            statePlayingAtNotification = state.isPlaying
            activeLineAtNotification = state.activeLine
        }
        defer { cancellable.cancel() }

        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let view = KaraokeSweepNSView(frame: NSRect(x: 0, y: 0, width: 40, height: 24))
        view.apply(KaraokeSweepView(
            text: line.text,
            state: state,
            line: line,
            nextTimestamp: 14.5,
            anchorPosition: state.playbackAnchorPosition,
            anchorDate: state.playbackAnchorDate,
            playbackRate: state.playbackRate,
            offsetSeconds: state.offsetSeconds,
            outputLatencyCompensation: state.activeOutputLatencyCompensation,
            clockRevision: state.playbackClockRevision,
            measureFont: font,
            unsungColor: .gray,
            sungColor: .white,
            karaokeEnabled: true,
            isPlaying: true,
            lowCPUMode: false,
            glowEnabled: true,
            wordPopEnabled: true,
            typingCaretEnabled: true,
            availableWidth: 40,
            containerHeight: 24
        ))

        let scrollLayer = try XCTUnwrap(view.layer?.sublayers?.first)
        let sweepAnimsBefore = scrollLayer.sublayers?
            .flatMap { $0.sublayers ?? [] }
            .flatMap { $0.sublayers ?? [] }
            .compactMap(\.mask)
            .compactMap { $0.animation(forKey: "sweepMask") } ?? []
        XCTAssertEqual(sweepAnimsBefore.count, 1)
        XCTAssertNotNil(scrollLayer.animation(forKey: "scrollOffset"))

        // Trigger pause via state.updatePlayback without re-applying SwiftUI props first:
        // playbackClockDidChange must fire after state settles and freeze rather than restarting.
        state.updatePlayback(isPlaying: false, position: 11.0)
        XCTAssertEqual(statePlayingAtNotification, false)
        XCTAssertNil(activeLineAtNotification)

        let sweepAnimsAfter = scrollLayer.sublayers?
            .flatMap { $0.sublayers ?? [] }
            .flatMap { $0.sublayers ?? [] }
            .compactMap(\.mask)
            .compactMap { $0.animation(forKey: "sweepMask") } ?? []
        XCTAssertTrue(sweepAnimsAfter.isEmpty)
        XCTAssertNil(scrollLayer.animation(forKey: "scrollOffset"))
        let caretAnims = scrollLayer.sublayers?.compactMap { $0.animation(forKey: "caretX") } ?? []
        XCTAssertTrue(caretAnims.isEmpty)
        let popAnims = scrollLayer.sublayers?.compactMap { $0.animation(forKey: "popTransform") } ?? []
        XCTAssertTrue(popAnims.isEmpty)
    }

    func testWordPopCutoutMaskMatchesLayerBoundsAndCutsOutPoppedWord() throws {
        let suiteName = "com.arya.bartune.tests.cutout.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        let state = LyricsState(userDefaults: ud)
        let track = TrackInfo(id: "cutout:1", title: "T", artist: "A", album: "", duration: 100, artworkURL: nil)
        let line = LyricLine(
            id: 0,
            timestamp: 10.0,
            duration: 4.0,
            text: "Hello world",
            words: [
                WordTimestamp(timestamp: 10.0, duration: 1.5, text: "Hello "),
                WordTimestamp(timestamp: 11.5, duration: 2.5, text: "world"),
            ]
        )
        state.setTrack(track, lyrics: [line])

        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let boundaries = try XCTUnwrap(
            LyricsState.wordBoundaryFractions(words: line.words, lineText: line.text, font: font)
        )
        let view = KaraokeSweepNSView(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        state.updatePlayback(isPlaying: true, position: 10.0)
        view.apply(KaraokeSweepView(
            text: line.text,
            state: state,
            line: line,
            nextTimestamp: 14.5,
            anchorPosition: state.playbackAnchorPosition,
            anchorDate: state.playbackAnchorDate,
            playbackRate: state.playbackRate,
            offsetSeconds: state.offsetSeconds,
            outputLatencyCompensation: state.activeOutputLatencyCompensation,
            clockRevision: state.playbackClockRevision,
            measureFont: font,
            unsungColor: .gray,
            sungColor: .white,
            karaokeEnabled: true,
            isPlaying: true,
            lowCPUMode: false,
            glowEnabled: true,
            wordPopEnabled: true,
            typingCaretEnabled: false,
            availableWidth: 220,
            containerHeight: 24
        ))

        let scrollLayer = try XCTUnwrap(view.layer?.sublayers?.first)
        let baseSweptLayer = try XCTUnwrap(scrollLayer.sublayers?.first)
        let cutoutMask = try XCTUnwrap(baseSweptLayer.mask as? CAShapeLayer)

        XCTAssertEqual(cutoutMask.bounds, baseSweptLayer.bounds)
        XCTAssertGreaterThan(cutoutMask.bounds.width, 0)
        XCTAssertGreaterThan(cutoutMask.bounds.height, 0)
        XCTAssertEqual(cutoutMask.fillRule, .evenOdd)

        let cutoutAnim = try XCTUnwrap(cutoutMask.animation(forKey: "baseCutout") as? CAKeyframeAnimation)
        let paths = try XCTUnwrap(cutoutAnim.values as? [CGPath])
        XCTAssertGreaterThanOrEqual(paths.count, 2)

        let exactWidth = CTLineGetTypographicBounds(
            CTLineCreateWithAttributedString(NSAttributedString(string: line.text, attributes: [.font: font])),
            nil,
            nil,
            nil
        )
        let midY = cutoutMask.bounds.midY
        let word0MidX = CGFloat((boundaries[0] + boundaries[1]) * 0.5) * exactWidth
        let word1MidX = CGFloat((boundaries[1] + boundaries[2]) * 0.5) * exactWidth

        // First frame pops word 0: word 0 is cut out, word 1 and outer margin remain covered.
        let firstPath = paths[0]
        XCTAssertFalse(firstPath.contains(CGPoint(x: word0MidX, y: midY), using: .evenOdd))
        XCTAssertTrue(firstPath.contains(CGPoint(x: word1MidX, y: midY), using: .evenOdd))
        XCTAssertTrue(firstPath.contains(CGPoint(x: -4, y: midY), using: .evenOdd))
        XCTAssertTrue(firstPath.contains(CGPoint(x: exactWidth + 4, y: midY), using: .evenOdd))
    }

    func testWordPopDiscreteMaskAnimationsUseIntervalBoundariesAndClearAfterLastPop() throws {
        let suiteName = "com.arya.bartune.tests.popdiscrete.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        let state = LyricsState(userDefaults: ud)
        let track = TrackInfo(id: "popdiscrete:1", title: "T", artist: "A", album: "", duration: 100, artworkURL: nil)
        let line = LyricLine(
            id: 0,
            timestamp: 10.0,
            duration: 4.0,
            text: "Hello world",
            words: [
                WordTimestamp(timestamp: 10.0, duration: 1.5, text: "Hello "),
                WordTimestamp(timestamp: 11.5, duration: 2.5, text: "world"),
            ]
        )
        state.setTrack(track, lyrics: [line])

        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let boundaries = try XCTUnwrap(
            LyricsState.wordBoundaryFractions(words: line.words, lineText: line.text, font: font)
        )
        let view = KaraokeSweepNSView(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        view.displayMaxFPSOverride = 60
        state.updatePlayback(isPlaying: true, position: 10.0)
        view.apply(KaraokeSweepView(
            text: line.text,
            state: state,
            line: line,
            nextTimestamp: 14.5,
            anchorPosition: state.playbackAnchorPosition,
            anchorDate: state.playbackAnchorDate,
            playbackRate: state.playbackRate,
            offsetSeconds: state.offsetSeconds,
            outputLatencyCompensation: state.activeOutputLatencyCompensation,
            clockRevision: state.playbackClockRevision,
            measureFont: font,
            unsungColor: .gray,
            sungColor: .white,
            karaokeEnabled: true,
            isPlaying: true,
            lowCPUMode: false,
            glowEnabled: true,
            wordPopEnabled: true,
            typingCaretEnabled: false,
            availableWidth: 220,
            containerHeight: 24
        ))

        let scrollLayer = try XCTUnwrap(view.layer?.sublayers?.first)
        let baseSweptLayer = try XCTUnwrap(scrollLayer.sublayers?.first)
        let cutoutMask = try XCTUnwrap(baseSweptLayer.mask as? CAShapeLayer)
        let popTransformLayer = try XCTUnwrap(scrollLayer.sublayers?.first { $0.animation(forKey: "popTransform") != nil })
        let popContentLayer = try XCTUnwrap(popTransformLayer.sublayers?.first)
        let popSpanMask = try XCTUnwrap(popContentLayer.mask)

        let transformAnim = try XCTUnwrap(popTransformLayer.animation(forKey: "popTransform") as? CAKeyframeAnimation)
        let popSpanX = try XCTUnwrap(popSpanMask.animation(forKey: "popSpanX") as? CAKeyframeAnimation)
        let popSpanW = try XCTUnwrap(popSpanMask.animation(forKey: "popSpanW") as? CAKeyframeAnimation)
        let baseCutout = try XCTUnwrap(cutoutMask.animation(forKey: "baseCutout") as? CAKeyframeAnimation)

        let xValues = try XCTUnwrap(popSpanX.values as? [NSNumber]).map(\.doubleValue)
        let wValues = try XCTUnwrap(popSpanW.values as? [NSNumber]).map(\.doubleValue)
        let cutoutPaths = try XCTUnwrap(baseCutout.values as? [CGPath])

        for anim in [popSpanX, popSpanW, baseCutout] {
            XCTAssertEqual(anim.calculationMode, .discrete)
            let values = try XCTUnwrap(anim.values)
            let keyTimes = try XCTUnwrap(anim.keyTimes)
            XCTAssertEqual(keyTimes.count, values.count + 1)
            XCTAssertEqual(anim.duration, transformAnim.duration, accuracy: 1e-9)
        }

        // Intervals: [word0 pop (0..end0), gap (end0..start1), word1 pop (start1..totalDuration), cleared (totalDuration..totalDuration)]
        XCTAssertEqual(xValues.count, 4)
        XCTAssertEqual(wValues.count, 4)
        XCTAssertEqual(cutoutPaths.count, 4)

        let exactWidth = Double(CTLineGetTypographicBounds(
            CTLineCreateWithAttributedString(NSAttributedString(string: line.text, attributes: [.font: font])),
            nil,
            nil,
            nil
        ))
        let word0X = boundaries[0] * exactWidth
        let word0W = (boundaries[1] - boundaries[0]) * exactWidth
        let word1X = boundaries[1] * exactWidth
        let word1W = (boundaries[2] - boundaries[1]) * exactWidth

        XCTAssertEqual(xValues[0], word0X, accuracy: 0.01)
        XCTAssertEqual(wValues[0], word0W, accuracy: 0.01)
        XCTAssertEqual(xValues[1], 0, accuracy: 0.01)
        XCTAssertEqual(wValues[1], 0, accuracy: 0.01)
        XCTAssertEqual(xValues[2], word1X, accuracy: 0.01)
        XCTAssertEqual(wValues[2], word1W, accuracy: 0.01)
        XCTAssertEqual(xValues[3], 0, accuracy: 0.01)
        XCTAssertEqual(wValues[3], 0, accuracy: 0.01)

        let totalDuration = transformAnim.duration
        let expectedTimes = [
            0.0,
            (totalDuration - 1.5) / totalDuration,
            (totalDuration - 0.4) / totalDuration,
            1.0,
            1.0,
        ]
        for anim in [popSpanX, popSpanW, baseCutout] {
            let keyTimes = try XCTUnwrap(anim.keyTimes).map(\.doubleValue)
            XCTAssertEqual(keyTimes.count, expectedTimes.count)
            for (actual, expected) in zip(keyTimes, expectedTimes) {
                XCTAssertEqual(actual, expected, accuracy: 1e-5)
            }
        }

        // Cutout clears after the last pop (both word 0 and word 1 covered).
        let midY = cutoutMask.bounds.midY
        let word0MidX = CGFloat((boundaries[0] + boundaries[1]) * 0.5) * CGFloat(exactWidth)
        let word1MidX = CGFloat((boundaries[1] + boundaries[2]) * 0.5) * CGFloat(exactWidth)
        XCTAssertFalse(cutoutPaths[0].contains(CGPoint(x: word0MidX, y: midY), using: .evenOdd))
        XCTAssertTrue(cutoutPaths[1].contains(CGPoint(x: word0MidX, y: midY), using: .evenOdd))
        XCTAssertTrue(cutoutPaths[1].contains(CGPoint(x: word1MidX, y: midY), using: .evenOdd))
        XCTAssertFalse(cutoutPaths[2].contains(CGPoint(x: word1MidX, y: midY), using: .evenOdd))
        XCTAssertTrue(cutoutPaths[3].contains(CGPoint(x: word0MidX, y: midY), using: .evenOdd))
        XCTAssertTrue(cutoutPaths[3].contains(CGPoint(x: word1MidX, y: midY), using: .evenOdd))
    }

    func testKaraokeSweepNSViewExposesSingleStaticTextAccessibilityElement() throws {
        let suiteName = "com.arya.bartune.tests.a11y.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        let state = LyricsState(userDefaults: ud)
        let track = TrackInfo(id: "a11y:1", title: "T", artist: "A", album: "", duration: 100, artworkURL: nil)
        let line = LyricLine(
            id: 0,
            timestamp: 10.0,
            duration: 4.0,
            text: "Hello world",
            words: [
                WordTimestamp(timestamp: 10.0, duration: 1.5, text: "Hello "),
                WordTimestamp(timestamp: 11.5, duration: 2.5, text: "world"),
            ]
        )
        state.setTrack(track, lyrics: [line])
        state.updatePlayback(isPlaying: true, position: 10.2)

        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let view = KaraokeSweepNSView(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        view.displayMaxFPSOverride = 60

        func makeProps(text: String, activeLine: LyricLine?) -> KaraokeSweepView {
            KaraokeSweepView(
                text: text,
                state: state,
                line: activeLine,
                nextTimestamp: 14.5,
                anchorPosition: state.playbackAnchorPosition,
                anchorDate: state.playbackAnchorDate,
                playbackRate: state.playbackRate,
                offsetSeconds: state.offsetSeconds,
                outputLatencyCompensation: state.activeOutputLatencyCompensation,
                clockRevision: state.playbackClockRevision,
                measureFont: font,
                unsungColor: .gray,
                sungColor: .white,
                karaokeEnabled: true,
                isPlaying: true,
                lowCPUMode: false,
                glowEnabled: true,
                wordPopEnabled: true,
                typingCaretEnabled: true,
                availableWidth: 220,
                containerHeight: 24
            )
        }

        // Empty before any line is applied.
        XCTAssertFalse(view.isAccessibilityElement())
        XCTAssertNil(view.accessibilityLabel())
        XCTAssertNil(view.accessibilityValue())
        XCTAssertNil(view.accessibilityChildren())

        // Active lyric exposes one static-text element and keeps sweep/Word Pop layers out of the tree.
        view.apply(makeProps(text: line.text, activeLine: line))
        XCTAssertTrue(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityRole(), .staticText)
        XCTAssertEqual(view.accessibilityLabel(), "Hello world")
        XCTAssertEqual(view.accessibilityValue() as? String, "Hello world")
        XCTAssertNil(view.accessibilityChildren())

        // Empty line reports nothing to accessibility.
        view.apply(makeProps(text: "", activeLine: nil))
        XCTAssertFalse(view.isAccessibilityElement())
        XCTAssertNil(view.accessibilityRole())
        XCTAssertNil(view.accessibilityLabel())
        XCTAssertNil(view.accessibilityValue())
        XCTAssertNil(view.accessibilityChildren())
    }
}
