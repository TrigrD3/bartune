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
        let lowCPU = KaraokeSweepView.preferredFrameRateRange(lowCPUMode: true, frameRate: .fps120, displayMaxFPS: 120)
        XCTAssertEqual(lowCPU.minimum, 10)
        XCTAssertEqual(lowCPU.preferred, 15)
        XCTAssertEqual(lowCPU.maximum, 30)

        let capped30 = KaraokeSweepView.preferredFrameRateRange(lowCPUMode: false, frameRate: .fps30, displayMaxFPS: 120)
        XCTAssertEqual(capped30.preferred, 30)
        XCTAssertEqual(capped30.maximum, 30)

        let promotion120 = KaraokeSweepView.preferredFrameRateRange(lowCPUMode: false, frameRate: .fps120, displayMaxFPS: 120)
        XCTAssertEqual(promotion120.minimum, 30)
        XCTAssertEqual(promotion120.preferred, 120)
        XCTAssertEqual(promotion120.maximum, 120)
    }

    func testSweepFrameRateIsClampedToWhatTheDisplayCanShow() {
        // 60 Hz: 30 and 60 are offered; 120 is hidden and clamped to 60.
        let onSixtyHertz = KaraokeSweepView.preferredFrameRateRange(lowCPUMode: false, frameRate: .fps120, displayMaxFPS: 60)
        XCTAssertEqual(onSixtyHertz.preferred, 60)
        XCTAssertEqual(onSixtyHertz.maximum, 60)
        XCTAssertTrue(SweepFrameRate.fps30.isSupported(displayMaxFPS: 60))
        XCTAssertTrue(SweepFrameRate.fps60.isSupported(displayMaxFPS: 60))
        XCTAssertFalse(SweepFrameRate.fps120.isSupported(displayMaxFPS: 60))
        XCTAssertEqual(SweepFrameRate.fps120.clamped(toDisplayMaxFPS: 60), .fps60)
        XCTAssertEqual(SweepFrameRate.fps60.effectiveFPS(displayMaxFPS: 60), 60)

        // 120 Hz: all three options are offered and run un-clamped.
        XCTAssertTrue(SweepFrameRate.fps120.isSupported(displayMaxFPS: 120))
        XCTAssertEqual(SweepFrameRate.fps120.effectiveFPS(displayMaxFPS: 120), 120)
        XCTAssertEqual(SweepFrameRate.fps60.effectiveFPS(displayMaxFPS: 120), 60)
        XCTAssertEqual(SweepFrameRate.fps30.clamped(toDisplayMaxFPS: 120), .fps30)

        // 50 Hz: 30 and the smallest option above 50 (.fps60) are offered; runtime caps to 50 Hz.
        XCTAssertTrue(SweepFrameRate.fps30.isSupported(displayMaxFPS: 50))
        XCTAssertTrue(SweepFrameRate.fps60.isSupported(displayMaxFPS: 50))
        XCTAssertFalse(SweepFrameRate.fps120.isSupported(displayMaxFPS: 50))
        XCTAssertEqual(SweepFrameRate.fps60.clamped(toDisplayMaxFPS: 50), .fps60)
        XCTAssertEqual(SweepFrameRate.fps120.clamped(toDisplayMaxFPS: 50), .fps60)
        XCTAssertEqual(SweepFrameRate.fps60.effectiveFPS(displayMaxFPS: 50), 50)
        XCTAssertEqual(SweepFrameRate.fps60.title(displayMaxFPS: 50), "50 fps")
        XCTAssertEqual(SweepFrameRate.fps30.effectiveFPS(displayMaxFPS: 50), 30)
        let onFiftyHertz = KaraokeSweepView.preferredFrameRateRange(lowCPUMode: false, frameRate: .fps60, displayMaxFPS: 50)
        XCTAssertEqual(onFiftyHertz.preferred, 50)
        XCTAssertEqual(onFiftyHertz.maximum, 50)

        // 48 Hz: 30 and .fps60 are offered; runtime caps to 48 Hz.
        XCTAssertTrue(SweepFrameRate.fps60.isSupported(displayMaxFPS: 48))
        XCTAssertFalse(SweepFrameRate.fps120.isSupported(displayMaxFPS: 48))
        XCTAssertEqual(SweepFrameRate.fps60.effectiveFPS(displayMaxFPS: 48), 48)
        XCTAssertEqual(SweepFrameRate.fps60.title(displayMaxFPS: 48), "48 fps")
        let onFortyEightHertz = KaraokeSweepView.preferredFrameRateRange(lowCPUMode: false, frameRate: .fps60, displayMaxFPS: 48)
        XCTAssertEqual(onFortyEightHertz.preferred, 48)
        XCTAssertEqual(onFortyEightHertz.maximum, 48)

        // Displays slower than 30 Hz keep the 30 fps option offered (capped to the display's rate).
        XCTAssertTrue(SweepFrameRate.fps30.isSupported(displayMaxFPS: 24))
        XCTAssertFalse(SweepFrameRate.fps60.isSupported(displayMaxFPS: 24))
        XCTAssertEqual(SweepFrameRate.fps60.clamped(toDisplayMaxFPS: 24), .fps30)
        XCTAssertEqual(SweepFrameRate.fps30.effectiveFPS(displayMaxFPS: 24), 24)
        XCTAssertEqual(SweepFrameRate.fps60.effectiveFPS(displayMaxFPS: 24), 24)
        XCTAssertEqual(SweepFrameRate.fps30.title(displayMaxFPS: 24), "24 fps")
        let onTwentyFourHertz = KaraokeSweepView.preferredFrameRateRange(lowCPUMode: false, frameRate: .fps60, displayMaxFPS: 24)
        XCTAssertEqual(onTwentyFourHertz.minimum, 24)
        XCTAssertEqual(onTwentyFourHertz.preferred, 24)
        XCTAssertEqual(onTwentyFourHertz.maximum, 24)

        // Unknown/zero display limits fall back to 60 fps.
        for unknownLimit in [0, -1] {
            XCTAssertTrue(SweepFrameRate.fps30.isSupported(displayMaxFPS: unknownLimit))
            XCTAssertTrue(SweepFrameRate.fps60.isSupported(displayMaxFPS: unknownLimit))
            XCTAssertFalse(SweepFrameRate.fps120.isSupported(displayMaxFPS: unknownLimit))
            XCTAssertEqual(SweepFrameRate.fps120.clamped(toDisplayMaxFPS: unknownLimit), .fps60)
            XCTAssertEqual(SweepFrameRate.fps30.effectiveFPS(displayMaxFPS: unknownLimit), 30)
            XCTAssertEqual(SweepFrameRate.fps60.effectiveFPS(displayMaxFPS: unknownLimit), 60)
            XCTAssertEqual(SweepFrameRate.fps120.effectiveFPS(displayMaxFPS: unknownLimit), 60)
        }
    }

    func testKaraokeLineViewAndNSViewHonorNonDefaultSweepFrameRate() throws {
        let suiteName = "com.arya.bartune.tests.fps30view.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        let state = LyricsState(userDefaults: ud)
        let track = TrackInfo(id: "fps30:1", title: "T", artist: "A", album: "", duration: 100, artworkURL: nil)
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
        let lineView = KaraokeLineView(
            text: line.text,
            state: state,
            font: .system(size: 13, weight: .semibold),
            measureFont: font,
            unsungColor: .gray,
            sungColor: .white,
            karaokeEnabled: true,
            isPlaying: true,
            lowCPUMode: false,
            sweepFrameRate: .fps30
        )
        let props = lineView.sweepView(for: CGSize(width: 220, height: 24))
        XCTAssertEqual(props.sweepFrameRate, .fps30)

        let nsView = KaraokeSweepNSView(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        nsView.displayMaxFPSOverride = 120
        nsView.apply(props)

        let scrollLayer = try XCTUnwrap(nsView.layer?.sublayers?.first)
        let sweepAnims = scrollLayer.sublayers?
            .flatMap { $0.sublayers ?? [] }
            .flatMap { $0.sublayers ?? [] }
            .compactMap(\.mask)
            .compactMap { $0.animation(forKey: "sweepMask") as? CAKeyframeAnimation } ?? []
        XCTAssertEqual(sweepAnims.count, 1)
        XCTAssertEqual(sweepAnims.first?.preferredFrameRateRange.preferred, 30)
        XCTAssertEqual(sweepAnims.first?.preferredFrameRateRange.maximum, 30)
    }

    func testKaraokeSweepNSViewReschedulesOnScreenChange() throws {
        let suiteName = "com.arya.bartune.tests.screenchange.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        let state = LyricsState(userDefaults: ud)
        let track = TrackInfo(id: "screen:1", title: "T", artist: "A", album: "", duration: 100, artworkURL: nil)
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
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 24),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        view.displayMaxFPSOverride = 120

        let props = KaraokeSweepView(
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
            sweepFrameRate: .fps120,
            glowEnabled: false,
            wordPopEnabled: false,
            typingCaretEnabled: false,
            availableWidth: 220,
            containerHeight: 24
        )
        view.apply(props)

        func currentSweepRange() throws -> CAFrameRateRange {
            let scrollLayer = try XCTUnwrap(view.layer?.sublayers?.first)
            let anim = try XCTUnwrap(
                scrollLayer.sublayers?
                    .flatMap { $0.sublayers ?? [] }
                    .flatMap { $0.sublayers ?? [] }
                    .compactMap(\.mask)
                    .compactMap { $0.animation(forKey: "sweepMask") as? CAKeyframeAnimation }
                    .first
            )
            return anim.preferredFrameRateRange
        }

        let range120 = try currentSweepRange()
        XCTAssertEqual(range120.preferred, 120)
        XCTAssertEqual(range120.maximum, 120)

        view.displayMaxFPSOverride = 60
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let range60 = try currentSweepRange()
        XCTAssertEqual(range60.preferred, 60)
        XCTAssertEqual(range60.maximum, 60)

        view.displayMaxFPSOverride = 50
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: window)
        let range50 = try currentSweepRange()
        XCTAssertEqual(range50.preferred, 50)
        XCTAssertEqual(range50.maximum, 50)
    }

    func testDisplayLeadSecondsMatchesEffectiveRate() throws {
        XCTAssertEqual(
            KaraokeSweepView.displayLeadSeconds(lowCPUMode: true, frameRate: .fps120, displayMaxFPS: 120),
            1.0 / 15.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            KaraokeSweepView.displayLeadSeconds(lowCPUMode: false, frameRate: .fps30, displayMaxFPS: 120),
            1.0 / 30.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            KaraokeSweepView.displayLeadSeconds(lowCPUMode: false, frameRate: .fps60, displayMaxFPS: 50),
            1.0 / 50.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            KaraokeSweepView.displayLeadSeconds(lowCPUMode: false, frameRate: .fps120, displayMaxFPS: 60),
            1.0 / 60.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            KaraokeSweepView.displayLeadSeconds(lowCPUMode: false, frameRate: .fps120, displayMaxFPS: 120),
            1.0 / 120.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            KaraokeSweepView.displayLeadSeconds(lowCPUMode: false, frameRate: .fps30, displayMaxFPS: 24),
            1.0 / 24.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            KaraokeSweepView.displayLeadSeconds(lowCPUMode: false, frameRate: .fps60, displayMaxFPS: 24),
            1.0 / 24.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            KaraokeSweepView.displayLeadSeconds(lowCPUMode: false, frameRate: .fps120, displayMaxFPS: 0),
            1.0 / 60.0,
            accuracy: 1e-9
        )
        XCTAssertEqual(
            KaraokeSweepView.displayLeadSeconds(lowCPUMode: false, frameRate: .fps30, displayMaxFPS: 0),
            1.0 / 30.0,
            accuracy: 1e-9
        )

        let suiteName = "com.arya.bartune.tests.lead.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        let state = LyricsState(userDefaults: ud)
        let track = TrackInfo(id: "lead:1", title: "T", artist: "A", album: "", duration: 100, artworkURL: nil)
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
        view.displayMaxFPSOverride = 120

        func sweepBeginTime(lowCPUMode: Bool, frameRate: SweepFrameRate) throws -> CFTimeInterval {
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
                lowCPUMode: lowCPUMode,
                sweepFrameRate: frameRate,
                glowEnabled: false,
                wordPopEnabled: false,
                typingCaretEnabled: false,
                availableWidth: 220,
                containerHeight: 24
            ))
            let scrollLayer = try XCTUnwrap(view.layer?.sublayers?.first)
            let anim = try XCTUnwrap(
                scrollLayer.sublayers?
                    .flatMap { $0.sublayers ?? [] }
                    .flatMap { $0.sublayers ?? [] }
                    .compactMap(\.mask)
                    .compactMap { $0.animation(forKey: "sweepMask") as? CAKeyframeAnimation }
                    .first
            )
            return anim.beginTime
        }

        let beforeLowCPU = CACurrentMediaTime()
        let lowCPUBegin = try sweepBeginTime(lowCPUMode: true, frameRate: .fps120)
        let afterLowCPU = CACurrentMediaTime()
        let lowCPULead = 1.0 / 15.0
        XCTAssertGreaterThanOrEqual(lowCPUBegin, beforeLowCPU - lowCPULead - 1e-4)
        XCTAssertLessThanOrEqual(lowCPUBegin, afterLowCPU - lowCPULead + 1e-4)

        let before120 = CACurrentMediaTime()
        let fastBegin = try sweepBeginTime(lowCPUMode: false, frameRate: .fps120)
        let after120 = CACurrentMediaTime()
        let fastLead = 1.0 / 120.0
        XCTAssertGreaterThanOrEqual(fastBegin, before120 - fastLead - 1e-4)
        XCTAssertLessThanOrEqual(fastBegin, after120 - fastLead + 1e-4)
    }

    func testRefreshingClockKeepsNonDefaultSweepFrameRate() throws {
        let suiteName = "com.arya.bartune.tests.refreshclock.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }
        let state = LyricsState(userDefaults: ud)

        let props = KaraokeSweepView(
            text: "line",
            state: state,
            line: nil,
            nextTimestamp: 0,
            anchorPosition: 0,
            anchorDate: Date(),
            playbackRate: 1,
            offsetSeconds: 0,
            outputLatencyCompensation: 0,
            clockRevision: 0,
            measureFont: nil,
            unsungColor: .gray,
            sungColor: .white,
            karaokeEnabled: true,
            isPlaying: true,
            lowCPUMode: false,
            sweepFrameRate: .fps30,
            glowEnabled: false,
            wordPopEnabled: false,
            typingCaretEnabled: false,
            availableWidth: 200,
            containerHeight: 24
        )

        XCTAssertEqual(props.refreshingClock(from: state).sweepFrameRate, .fps30)
    }

    func testSweepFrameRatePersistsAcrossLaunches() throws {
        let suiteName = "com.arya.bartune.tests.framerate.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(LyricsState(userDefaults: ud).sweepFrameRate, .fps60)
        LyricsState(userDefaults: ud).sweepFrameRate = .fps30
        XCTAssertEqual(LyricsState(userDefaults: ud).sweepFrameRate, .fps30)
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
        view.displayMaxFPSOverride = 60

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

        var observedAtNotifications: [(isPlaying: Bool, activeLine: LyricLine?)] = []
        let cancellable = state.playbackClockDidChange.sink { _ in
            observedAtNotifications.append((state.isPlaying, state.activeLine))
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
        XCTAssertEqual(observedAtNotifications.count, 1)
        XCTAssertFalse(try XCTUnwrap(observedAtNotifications.first?.isPlaying))
        XCTAssertNil(observedAtNotifications.first?.activeLine)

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

    func testElapsedTimeFormatterFormatsSecondsAndClampsNegative() {
        XCTAssertEqual(ElapsedTimeFormatter.format(0), "0:00")
        XCTAssertEqual(ElapsedTimeFormatter.format(0.9), "0:00")
        XCTAssertEqual(ElapsedTimeFormatter.format(59), "0:59")
        XCTAssertEqual(ElapsedTimeFormatter.format(60), "1:00")
        XCTAssertEqual(ElapsedTimeFormatter.format(83), "1:23")
        XCTAssertEqual(ElapsedTimeFormatter.format(3599), "59:59")
        XCTAssertEqual(ElapsedTimeFormatter.format(3600), "1:00:00")
        XCTAssertEqual(ElapsedTimeFormatter.format(3661), "1:01:01")
        XCTAssertEqual(ElapsedTimeFormatter.format(7325), "2:02:05")
        XCTAssertEqual(ElapsedTimeFormatter.format(-1), "0:00")
        XCTAssertEqual(ElapsedTimeFormatter.format(-120), "0:00")
        XCTAssertEqual(ElapsedTimeFormatter.format(.nan), "0:00")
        XCTAssertEqual(ElapsedTimeFormatter.format(.infinity), "0:00")
        XCTAssertEqual(ElapsedTimeFormatter.format(-.infinity), "0:00")
    }
}
