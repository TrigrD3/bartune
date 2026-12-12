@testable import BarTune
import XCTest

/// #300: an open `NSMenu` moves the main run loop into
/// `RunLoop.Mode.eventTracking`, so `.default`-only timers and
/// `receive(on: RunLoop.main)` deliveries pause until the menu closes.
@MainActor
final class MenuOpenSchedulingTests: XCTestCase {
    private func settle(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// Spins the main run loop in the mode an open `NSMenu` tracks events in.
    /// The first such spin in a fresh process can return without servicing
    /// sources, so keep spinning until `condition` holds or `deadline` passes.
    private func spinInMenuTrackingMode(until condition: () -> Bool, deadline: Date) {
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.05))
        }
    }

    func testInterpolationTimerFiresWhileMenuTracksEvents() throws {
        let script = [
            "SPOTIFY", "playing", "spotify:test-track", "Song", "Artist", "Album", "0", "12.5",
        ].joined(separator: "\u{1F}")
        let dependencies = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: { script },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in }
        )
        let monitor = SpotifyMonitor(dependencies: dependencies)
        var updateCount = 0
        monitor.onUpdate = { _ in updateCount += 1 }
        monitor.start(lowCPUMode: false)

        let deadline = Date().addingTimeInterval(2)
        while monitor.interpolationTimer == nil && Date() < deadline {
            settle(0.02)
        }
        let interpolationTimer = try XCTUnwrap(
            monitor.interpolationTimer,
            "the first poll result never installed an interpolation timer"
        )
        XCTAssertEqual(interpolationTimer.timeInterval, 0.08, accuracy: 0.001)

        // A menu tracks events with the main run loop in .eventTracking.
        let beforeTracking = updateCount
        spinInMenuTrackingMode(
            until: { updateCount > beforeTracking },
            deadline: Date().addingTimeInterval(1.0)
        )
        XCTAssertGreaterThan(
            updateCount,
            beforeTracking,
            "lyric position tracking froze while the menu was open"
        )

        monitor.stop()
    }

    func testOverlayVisibilityUpdatesWhileMenuTracksEvents() throws {
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.isEnabled = true
        state.isPlaying = true
        state.currentText = "first song's line"
        let controller = OverlayWindowController(state: state)
        settle(0.3)
        let panel = try XCTUnwrap(controller.panel)
        try XCTSkipUnless(panel.alphaValue > 0.99, "the overlay was hidden by this Mac's screen or mouse before the test began")
        XCTAssertFalse(state.visibilityState.isOverlayHidden)

        state.currentText = ""
        spinInMenuTrackingMode(
            until: { state.visibilityState.isOverlayHidden },
            deadline: Date().addingTimeInterval(1.0)
        )
        XCTAssertTrue(
            state.visibilityState.isOverlayHidden,
            "overlay visibility froze while the menu was open"
        )
    }

    func testResourceMetricsSamplingContinuesWhileMenuTracksEvents() {
        let model = ResourceMetricsModel(sampleInterval: 0.05)
        model.startSampling()
        let initialCount = model.tracker.sampleCount
        XCTAssertEqual(initialCount, 1)

        spinInMenuTrackingMode(
            until: { model.tracker.sampleCount > initialCount },
            deadline: Date().addingTimeInterval(1.0)
        )
        XCTAssertGreaterThan(
            model.tracker.sampleCount,
            initialCount,
            "resource metrics sampling froze while the menu was open"
        )
        model.stopSampling()
    }
}
