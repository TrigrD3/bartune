@testable import BarTune
import XCTest

/// #300: an open `NSMenu` moves the main run loop into
/// `RunLoop.Mode.eventTracking`, so `.default`-only timers and
/// `receive(on: RunLoop.main)` deliveries pause until the menu closes.
@MainActor
final class MenuOpenSchedulingTests: XCTestCase {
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
            executeTransportScript: { _ in },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: dependencies)
        var updateCount = 0
        monitor.onUpdate = { _ in updateCount += 1 }
        monitor.start(lowCPUMode: false)

        let timerInstalled = expectation(description: "interpolation timer installed")
        var didInstallTimer = false
        let pollTimer = MainModeScheduling.scheduledTimer(timeInterval: 0.01, repeats: true) { timer in
            Task { @MainActor in
                guard !didInstallTimer, monitor.interpolationTimer != nil else { return }
                didInstallTimer = true
                timer.invalidate()
                timerInstalled.fulfill()
            }
        }
        defer { pollTimer.invalidate() }
        wait(for: [timerInstalled], timeout: 2.0)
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
        let controller = OverlayWindowController(
            state: state,
            workspaceNotificationCenter: NotificationCenter(),
            menuNotificationCenter: NotificationCenter()
        )
        let panel = try XCTUnwrap(controller.panel)
        let settled = expectation(description: "overlay settled")
        var didSettle = false
        let pollTimer = MainModeScheduling.scheduledTimer(timeInterval: 0.01, repeats: true) { timer in
            Task { @MainActor in
                guard !didSettle, panel.alphaValue > 0.99 || state.visibilityState.isOverlayHidden else { return }
                didSettle = true
                timer.invalidate()
                settled.fulfill()
            }
        }
        defer { pollTimer.invalidate() }
        wait(for: [settled], timeout: 2.0)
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
