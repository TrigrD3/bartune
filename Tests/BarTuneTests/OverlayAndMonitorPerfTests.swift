@testable import BarTune
import XCTest

final class OverlayAndMonitorPerfTests: XCTestCase {
    func testLinearKaraokeScheduleProducesTwoKeyframes() {
        let line = LyricLine(
            id: 1,
            timestamp: 10.0,
            duration: 6.0,
            text: "Plain untimed line"
        )
        let schedule = KaraokeSweepSchedule(
            line: line,
            nextTimestamp: 18.0,
            boundaries: nil,
            currentPosition: 11.5,
            playbackRate: 1.0,
            isPlaying: true
        )

        XCTAssertFalse(schedule.isStatic)
        XCTAssertEqual(schedule.keyframes.count, 2)
        XCTAssertEqual(schedule.keyframes[0].time, 0.0, accuracy: 1e-9)
        XCTAssertEqual(schedule.keyframes[0].progress, 0.25, accuracy: 1e-9)
        XCTAssertEqual(schedule.keyframes[1].time, 4.5, accuracy: 1e-9)
        XCTAssertEqual(schedule.keyframes[1].progress, 1.0, accuracy: 1e-9)

        for step in 0...20 {
            let t = 4.5 * Double(step) / 20.0
            let expected = LyricsState.computeLineProgress(
                line: line,
                nextTimestamp: 18.0,
                position: 11.5 + t
            )
            XCTAssertEqual(schedule.progress(at: t), expected, accuracy: 1e-9)
        }
    }

    func testBrowserMediaMonitorTimestampsWinningTabNotWholeScan() {
        let idleTab = BrowserTabDescriptor(windowIndex: 1, tabIndex: 1, url: "https://music.youtube.com/watch?v=first")
        let playingTab = BrowserTabDescriptor(windowIndex: 1, tabIndex: 2, url: "https://music.youtube.com/watch?v=second")
        let sep = "\u{1F}"
        let payload = [
            "BROWSER",
            "playing",
            "browser:music.youtube.com:Song|Artist",
            "Song",
            "Artist",
            "Album",
            "200",
            "12.5",
            "",
            "",
            "1.0",
            "second",
            playingTab.url,
        ].joined(separator: sep)

        // Deterministic clock: idle probe takes 200ms (100.000 -> 100.200), winning probe takes 10ms (100.200 -> 100.210).
        var currentTime: TimeInterval = 100.000
        let monitor = BrowserMediaMonitor(
            listTabs: { browser in
                browser.bundleId == "com.google.Chrome" ? [idleTab, playingTab] : []
            },
            probeTab: { _, tab in
                if tab.tabIndex == 1 {
                    currentTime += 0.200
                    return "IDLE"
                }
                currentTime += 0.010
                return payload
            },
            now: {
                Date(timeIntervalSince1970: currentTime)
            }
        )

        let snap = monitor.poll(runningBundleIds: ["com.google.Chrome"])
        XCTAssertNotNil(snap)
        XCTAssertEqual(snap?.roundTrip ?? -1, 0.010, accuracy: 0.0001)
        XCTAssertEqual(snap?.sampledAt?.timeIntervalSince1970 ?? -1, 100.205, accuracy: 0.0001)
    }

    @MainActor
    func testNextLineTransitionIntervalIsUnclampedAboveTwoSeconds() throws {
        let suite = "BarTuneTests.PerfTransition.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { ud.removePersistentDomain(forName: suite) }

        let state = LyricsState(userDefaults: ud)
        state.lineTransitionStartsEarly = false
        XCTAssertNil(state.nextLineTransitionInterval())

        state.isEnabled = true
        state.applyAudioSyncedLines([
            LyricLine(id: 0, timestamp: 1.0, text: "First"),
            LyricLine(id: 1, timestamp: 8.0, text: "Second"),
        ])

        // Boundary 5+ seconds away should not be capped at 2.0s.
        state.updatePlayback(isPlaying: true, position: 2.0)
        let longInterval = state.nextLineTransitionInterval()
        XCTAssertNotNil(longInterval)
        XCTAssertGreaterThan(longInterval ?? 0, 4.0)

        // Overdue boundary clamps to the 0.02s minimum delay.
        state.updatePlayback(isPlaying: true, position: 7.99)
        XCTAssertEqual(state.nextLineTransitionInterval() ?? -1, 0.02, accuracy: 0.001)
    }

    func testYouTubeChapterProbeCachesByVideoIdAndElementCount() {
        let withYT = BrowserMediaMonitor.jsProbeSource(includeYouTubeVideos: true)
        XCTAssertTrue(withYT.contains("window.__barTuneChapters"))
        XCTAssertTrue(withYT.contains("cc.vid===vid&&cc.n===els.length&&cc.k>=2&&(Date.now()-cc.t)<15000"))
        XCTAssertTrue(withYT.contains("items.length>=2&&items.length===els.length"))

        let withoutYT = BrowserMediaMonitor.jsProbeSource(includeYouTubeVideos: false)
        XCTAssertFalse(withoutYT.contains("window.__barTuneChapters"))
    }

    @MainActor
    func testSpotifyMonitorBoundaryTimerIsUnclampedAboveTwoSeconds() {
        let sep = "\u{1F}"
        let raw = [
            "SPOTIFY",
            "playing",
            "spotify:track:unclamped",
            "Track",
            "Artist",
            "Album",
            "180000",
            "10.0",
            "",
        ].joined(separator: sep)

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: { raw },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in }
        )

        let monitor = SpotifyMonitor(dependencies: deps)
        monitor.nextLineBoundaryInterval = { 5.0 }

        let exp = expectation(description: "poll updates monitor")
        monitor.onUpdate = { _ in
            exp.fulfill()
        }
        monitor.start()
        wait(for: [exp], timeout: 2.0)

        let fireIn = monitor.interpolationTimer?.fireDate.timeIntervalSinceNow ?? 0
        XCTAssertGreaterThan(fireIn, 4.0)
        monitor.stop()
    }

    func testLyricsDiskCacheSkipsPruneWhenOverwritingExistingEntry() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneCacheOverwriteTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let lines = [LyricLine(id: 0, timestamp: 1.0, duration: 2.0, text: "Line")]

        cache.save(trackId: "track-1", lines: lines, title: "One", artist: "A")
        cache.save(trackId: "track-2", lines: lines, title: "Two", artist: "B")
        XCTAssertEqual(cache.snapshot().count, 2)

        // Overwriting an existing key skips pruning even when maxEntriesOverride is below current count.
        let updatedLines = [LyricLine(id: 0, timestamp: 1.0, duration: 2.0, text: "Updated")]
        cache.save(trackId: "track-1", lines: updatedLines, title: "One", artist: "A", maxEntriesOverride: 1)
        XCTAssertEqual(cache.snapshot().count, 2)
        XCTAssertEqual(cache.load(trackId: "track-1")?.first?.text, "Updated")

        // Saving a brand-new key triggers pruning down to maxEntriesOverride.
        cache.save(trackId: "track-3", lines: lines, title: "Three", artist: "C", maxEntriesOverride: 1)
        XCTAssertEqual(cache.snapshot().count, 1)
    }
}
