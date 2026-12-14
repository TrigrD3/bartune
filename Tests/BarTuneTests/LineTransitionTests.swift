import AppKit
@testable import BarTune
import SwiftUI
import XCTest

@MainActor
final class LineTransitionTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = InMemoryUserDefaults()
    }

    override func tearDown() {
        defaults = nil
        super.tearDown()
    }

    private let track = TrackInfo(id: "track:t", title: "T", artist: "A", album: "", duration: 200, artworkURL: nil)
    private let lines = [
        LyricLine(id: 0, timestamp: 1.0, text: "First line"),
        LyricLine(id: 1, timestamp: 5.0, text: "Second line"),
    ]

    func testTransitionSettingsPersist() {
        let state = LyricsState(userDefaults: defaults)
        XCTAssertEqual(state.lineTransitionStyle, .subtle, "today's look stays the default")
        state.lineTransitionStyle = .pop
        state.lineTransitionDuration = 0.45
        state.lineTransitionStartsEarly = true
        state.wordPopEnabled = true

        let reloaded = LyricsState(userDefaults: defaults)
        XCTAssertEqual(reloaded.lineTransitionStyle, .pop)
        XCTAssertEqual(reloaded.lineTransitionDuration, 0.45, accuracy: 0.0001)
        XCTAssertTrue(reloaded.lineTransitionStartsEarly)
        XCTAssertTrue(reloaded.wordPopEnabled)
    }

    func testTransitionSpeedIsClampedToTheSliderRange() {
        let state = LyricsState(userDefaults: defaults)
        state.lineTransitionDuration = 2.0
        XCTAssertEqual(state.lineTransitionDuration, 0.6, accuracy: 0.0001)
        state.lineTransitionDuration = 0.01
        XCTAssertEqual(state.lineTransitionDuration, 0.15, accuracy: 0.0001)
    }

    func testSliderStepMakesTheDefaultAndBothEndsReachable() {
        let range = LyricsState.lineTransitionDurationRange
        let step = LyricsState.lineTransitionDurationStep
        let stopCandidates = [
            LyricsState.lineTransitionDurationDefault,
            range.lowerBound,
            range.upperBound,
        ]
        for value in stopCandidates {
            let steps = (value - range.lowerBound) / step
            XCTAssertEqual(
                steps,
                steps.rounded(),
                accuracy: 1e-9,
                "\(value) is not a stop of the slider"
            )
        }
    }

    func testStartEarlyShowsTheNextLineOneTransitionAhead() {
        let state = LyricsState(userDefaults: defaults)
        state.lineTransitionStyle = .slide
        state.lineTransitionDuration = 0.4
        state.setTrack(track, lyrics: lines)

        state.updatePlayback(isPlaying: true, position: 4.7)
        XCTAssertEqual(state.currentLineId, 0, "without Start Early the line changes on its timestamp")

        state.lineTransitionStartsEarly = true
        state.updatePlayback(isPlaying: true, position: 4.71)
        XCTAssertEqual(state.currentLineId, 1)

        state.lineTransitionStyle = .none
        state.updatePlayback(isPlaying: true, position: 4.72)
        XCTAssertEqual(state.currentLineId, 0, "with no transition there is nothing to start early")
    }

    func testWordPopRisesThenFadesOnTheWordBeingSung() throws {
        let words = [
            WordTimestamp(timestamp: 1.0, duration: 0.3, text: "Hi "),
            WordTimestamp(timestamp: 1.4, duration: 0.3, text: "there"),
        ]
        let boundaries = [0.0, 0.4, 1.0]

        XCTAssertNil(LyricsState.wordPop(words: words, boundaries: boundaries, position: 0.9))

        let rising = try XCTUnwrap(LyricsState.wordPop(words: words, boundaries: boundaries, position: 1.44))
        XCTAssertEqual(rising.start, 0.4)
        XCTAssertEqual(rising.end, 1.0)
        XCTAssertEqual(rising.strength, 0.5, accuracy: 0.01)

        let peak = try XCTUnwrap(LyricsState.wordPop(words: words, boundaries: boundaries, position: 1.48))
        XCTAssertEqual(peak.strength, 1.0, accuracy: 0.01)

        let faded = LyricsState.wordPop(words: words, boundaries: boundaries, position: 1.85)
        XCTAssertEqual(faded?.strength ?? 0, 0, accuracy: 0.01)

        XCTAssertNil(LyricsState.wordPop(words: words, boundaries: [0, 1], position: 1.44), "boundaries must match the words")
    }

    func testReduceMotionTurnsEveryLineTransitionIntoAFadeAtTheChosenSpeed() {
        for style in LineTransitionStyle.allCases where style != .none {
            XCTAssertEqual(
                LineTransition.animation(for: style, duration: 0.45, reduceMotion: true),
                .easeInOut(duration: 0.45),
                "\(style) fades under Reduce Motion"
            )
        }
        XCTAssertNil(LineTransition.animation(for: .none, duration: 0.45, reduceMotion: true))
        XCTAssertEqual(
            LineTransition.animation(for: .pop, duration: 0.45, reduceMotion: false),
            .spring(response: 0.45, dampingFraction: 0.55),
            "without Reduce Motion the chosen style keeps its own motion"
        )
    }

    func testReduceMotionKeepsWordPopBrightenButDropsTheLift() async throws {
        let state = LyricsState(userDefaults: defaults)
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
        state.updatePlayback(isPlaying: true, position: 10.0)

        let workspaceCenter = NotificationCenter()
        let view = KaraokeSweepNSView(
            frame: NSRect(x: 0, y: 0, width: 220, height: 24),
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: workspaceCenter
        )
        view.displayMaxFPSOverride = 60
        var reduceMotion = false
        view.reduceMotionProvider = { reduceMotion }
        view.apply(KaraokeSweepView(
            text: line.text,
            state: state,
            line: line,
            nextTimestamp: 14.5,
            anchorPosition: state.playbackAnchorPosition,
            anchorInstant: state.playbackAnchorInstant,
            playbackRate: state.playbackRate,
            offsetSeconds: state.offsetSeconds,
            outputLatencyCompensation: state.activeOutputLatencyCompensation,
            clockRevision: state.playbackClockRevision,
            measureFont: NSFont.systemFont(ofSize: 13, weight: .semibold),
            unsungColor: .gray,
            sungColor: .white,
            karaokeEnabled: true,
            isPlaying: true,
            lowCPUMode: false,
            glowEnabled: false,
            wordPopEnabled: true,
            typingCaretEnabled: false,
            availableWidth: 220,
            containerHeight: 24
        ))

        let scrollLayer = try XCTUnwrap(view.layer?.sublayers?.first)
        let popLayer = try XCTUnwrap(scrollLayer.sublayers?.first { $0.animation(forKey: "popShadowOpacity") != nil })
        XCTAssertNotNil(popLayer.animation(forKey: "popTransform"), "words lift without Reduce Motion")

        reduceMotion = true
        workspaceCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: workspaceCenter
        )
        await waitUntil { popLayer.animation(forKey: "popTransform") == nil }

        XCTAssertNil(popLayer.animation(forKey: "popTransform"), "no lift or scale under Reduce Motion")
        XCTAssertNotNil(popLayer.animation(forKey: "popShadowOpacity"), "the glow stays")
        let brightness = try XCTUnwrap(popLayer.sublayers?.first?.sublayers?.first { $0.animation(forKey: "popBrightness") != nil })
        XCTAssertNotNil(brightness.animation(forKey: "popBrightness"), "the brighten stays")
    }
}
