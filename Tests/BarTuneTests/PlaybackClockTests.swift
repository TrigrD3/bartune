@testable import BarTune
import Foundation
import XCTest

final class PlaybackClockTests: XCTestCase {
    private final class LockedInstant: @unchecked Sendable {
        private let lock = NSLock()
        private var value: PlaybackClock.Instant

        init(_ initial: PlaybackClock.Instant) {
            self.value = initial
        }

        func get() -> PlaybackClock.Instant {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func advance(by seconds: TimeInterval) {
            lock.lock()
            value = value.addingTimeInterval(seconds)
            lock.unlock()
        }

        func set(_ instant: PlaybackClock.Instant) {
            lock.lock()
            value = instant
            lock.unlock()
        }
    }

    func testInstantMidpointAndIntervalHelpers() {
        let t0 = PlaybackClock.now()
        let t1 = t0.addingTimeInterval(0.12)
        let mid = PlaybackClock.Instant.midpoint(t0, t1)

        XCTAssertEqual(t1.timeIntervalSince(t0), 0.12, accuracy: 1e-6)
        XCTAssertEqual(t0.timeIntervalSince(t1), -0.12, accuracy: 1e-6)
        XCTAssertEqual(mid.timeIntervalSince(t0), 0.06, accuracy: 1e-6)
        XCTAssertEqual(t1.timeIntervalSince(mid), 0.06, accuracy: 1e-6)
    }

    @MainActor
    func testPlaybackPositionFollowsInjectedMonotonicClock() throws {
        let ud = InMemoryUserDefaults()

        let baseMonotonic = PlaybackClock.now()
        let monotonicClock = LockedInstant(baseMonotonic)

        let state = LyricsState(userDefaults: ud, now: { monotonicClock.get() })
        state.lineTransitionStartsEarly = false
        state.setTrack(nil, lyrics: [
            LyricLine(id: 0, timestamp: 30.0, text: "First"),
            LyricLine(id: 1, timestamp: 36.0, text: "Second"),
            LyricLine(id: 2, timestamp: 90.0, text: "Far away"),
        ])
        state.updatePlayback(isPlaying: true, position: 30.0, playbackRate: 1.5)
        XCTAssertEqual(state.playbackAnchorInstant, baseMonotonic)
        XCTAssertEqual(state.activeLine?.id, 0)

        // Monotonic time advances +2.0s.
        monotonicClock.advance(by: 2.0)

        XCTAssertEqual(state.extrapolatedPlaybackPosition(), 33.0, accuracy: 1e-6)
        XCTAssertEqual(state.currentPlaybackPosition(), 33.0, accuracy: 1e-6)
        XCTAssertEqual(state.currentPlaybackClock().position(at: monotonicClock.get()), 33.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(state.nextLineTransitionInterval()), 2.0, accuracy: 1e-6)
        state.refreshActiveLineForCurrentPosition()
        XCTAssertEqual(state.activeLine?.id, 0, "A forward monotonic step must not advance to a later lyric line")

        // Monotonic time advances another +1.0s (total +3.0s).
        monotonicClock.advance(by: 1.0)

        XCTAssertEqual(state.extrapolatedPlaybackPosition(), 34.5, accuracy: 1e-6)
        XCTAssertEqual(state.currentPlaybackPosition(), 34.5, accuracy: 1e-6)
        XCTAssertEqual(state.currentPlaybackClock().position(at: monotonicClock.get()), 34.5, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(state.nextLineTransitionInterval()), 1.0, accuracy: 1e-6)

        // Advancing monotonic time past the 36.0s boundary transitions to line 1 normally.
        monotonicClock.advance(by: 1.5)
        state.refreshActiveLineForCurrentPosition()
        XCTAssertEqual(state.extrapolatedPlaybackPosition(), 36.75, accuracy: 1e-6)
        XCTAssertEqual(state.activeLine?.id, 1)
    }

    @MainActor
    func testSpotifyMonitorPollMidpointAndStalenessUseMonotonicTime() async throws {
        let baseMonotonic = PlaybackClock.now()
        let monotonicClock = LockedInstant(baseMonotonic)
        let sep = "\u{1F}"
        let playing = ["SPOTIFY", "playing", "spotify:track:mono", "Song", "Artist", "Album", "240000", "50.0", ""].joined(separator: sep)

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: {
                // Simulate a 120 ms AppleScript round-trip on the monotonic clock.
                monotonicClock.advance(by: 0.12)
                return playing
            },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            now: { monotonicClock.get() },
            observeSystemNotifications: false
        )

        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.start(browserMusicEnabled: false)
        defer { monitor.stop() }
        let deadline = ContinuousClock.now.addingTimeInterval(2.0)
        while !(updates.last?.isPlaying == true && !monitor.isPolling), ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let initial = try XCTUnwrap(updates.last)
        XCTAssertTrue(initial.isPlaying)
        XCTAssertEqual(try XCTUnwrap(initial.roundTrip), 0.12, accuracy: 1e-6)
        let sampledAt = try XCTUnwrap(initial.sampledAt)
        XCTAssertEqual(sampledAt.timeIntervalSince(baseMonotonic), 0.06, accuracy: 1e-6)

        // Advance monotonic time by +4.0s from midpoint: stays playing and interpolates +4.0s.
        monotonicClock.set(sampledAt.addingTimeInterval(4.0))
        monitor.emitInterpolated()
        XCTAssertEqual(updates.last?.isPlaying, true)
        XCTAssertEqual(try XCTUnwrap(updates.last?.position), 54.0, accuracy: 1e-6)

        // Advance monotonic time by +6.0s from midpoint: still below staleness threshold (10s).
        monotonicClock.set(sampledAt.addingTimeInterval(6.0))
        monitor.emitInterpolated()
        XCTAssertEqual(updates.last?.isPlaying, true)
        XCTAssertEqual(try XCTUnwrap(updates.last?.position), 56.0, accuracy: 1e-6)

        // Reaching monotonic staleness threshold (10s) expires interpolation to idle.
        monotonicClock.set(sampledAt.addingTimeInterval(SpotifyMonitor.maxInterpolationStaleness))
        monitor.emitInterpolated()
        XCTAssertEqual(updates.last?.isPlaying, false)
        XCTAssertNil(updates.last?.track)
    }
}
