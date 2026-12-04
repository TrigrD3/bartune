@testable import BarTune
import XCTest

final class SpotifyMonitorTests: XCTestCase {
    private func run(_ source: String) throws -> String? {
        let script = try XCTUnwrap(NSAppleScript(source: source))
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        XCTAssertNil(error)
        return result.stringValue
    }

    func testDeniedPlayerDoesNotAbortLaterPlayers() throws {
        let source = SpotifyMonitor.nativePlayerScriptSource(playerBlocks: [
            #"error "Not authorized to send Apple events to Spotify." number -1743"#,
            #"return "MUSIC" & sep & "playing""#,
        ])
        XCTAssertEqual(try run(source), "MUSIC\u{1F}playing")
    }

    func testFirstPlayingPlayerKeepsPriority() throws {
        let source = SpotifyMonitor.nativePlayerScriptSource(playerBlocks: [
            #"return "SPOTIFY""#,
            #"return "MUSIC""#,
        ])
        XCTAssertEqual(try run(source), "SPOTIFY")
        XCTAssertEqual(try run(SpotifyMonitor.nativePlayerScriptSource(playerBlocks: [])), "IDLE")
    }

    func testBrowserSnapshotNeverTargetsNativeTransport() {
        let runningSets: [Set<String>] = [
            ["com.apple.Music"],
            ["com.spotify.client"],
            ["com.spotify.client", "com.apple.Music"],
        ]
        for command in [PlaybackCommand.playPause, .nextTrack, .previousTrack] {
            for running in runningSets {
                XCTAssertNil(SpotifyMonitor.transportScriptSource(
                    for: command,
                    activeTrackId: "browser:www.youtube.com:Example|A",
                    runningBundleIds: running
                ))
            }
        }
    }

    func testNativeTracksRouteToTheirOwnPlayer() {
        let both: Set<String> = ["com.spotify.client", "com.apple.Music"]
        XCTAssertEqual(
            SpotifyMonitor.transportScriptSource(for: .nextTrack, activeTrackId: "music:ABC", runningBundleIds: both),
            "tell application \"Music\" to next track"
        )
        XCTAssertEqual(
            SpotifyMonitor.transportScriptSource(for: .playPause, activeTrackId: "spotify:track:1", runningBundleIds: both),
            "tell application \"Spotify\" to playpause"
        )
    }

    func testActiveTrackOfAQuitPlayerRoutesToTheRunningPlayer() {
        XCTAssertEqual(
            SpotifyMonitor.transportScriptSource(
                for: .playPause,
                activeTrackId: "spotify:track:1",
                runningBundleIds: ["com.apple.Music"]
            ),
            "tell application \"Music\" to playpause"
        )
        XCTAssertEqual(
            SpotifyMonitor.transportScriptSource(
                for: .nextTrack,
                activeTrackId: "music:ABC",
                runningBundleIds: ["com.spotify.client"]
            ),
            "tell application \"Spotify\" to next track"
        )
    }

    func testAcceptedBrowserSnapshotFiltersStandardYouTubeIndependentlyOfYouTubeMusic() {
        let ytTrack = TrackInfo(
            id: "browser:www.youtube.com:Video Title|Channel|v:abc",
            title: "Video Title",
            artist: "Channel",
            album: "",
            duration: 300,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )
        let ytSnap = PlaybackSnapshot(isRunning: true, isPlaying: true, track: ytTrack, position: 12)

        let ytMusicTrack = TrackInfo(
            id: "browser:music.youtube.com:Night Dancer|imase|v:xyz",
            title: "Night Dancer",
            artist: "imase",
            album: "Bonsai",
            duration: 210,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )
        let ytMusicSnap = PlaybackSnapshot(isRunning: true, isPlaying: true, track: ytMusicTrack, position: 15)

        XCTAssertNil(
            SpotifyMonitor.acceptedBrowserSnapshot(ytSnap, browserMusicEnabled: true, includeYouTubeVideos: false)
        )
        XCTAssertNotNil(
            SpotifyMonitor.acceptedBrowserSnapshot(ytSnap, browserMusicEnabled: true, includeYouTubeVideos: true)
        )
        XCTAssertEqual(
            SpotifyMonitor.acceptedBrowserSnapshot(ytMusicSnap, browserMusicEnabled: true, includeYouTubeVideos: false)?.track?.id,
            ytMusicTrack.id
        )
        XCTAssertNil(
            SpotifyMonitor.acceptedBrowserSnapshot(ytMusicSnap, browserMusicEnabled: false, includeYouTubeVideos: true)
        )
    }

    // MARK: - #116: Browser Music opt-out invalidates pending browser polls and blocks lookups

    @MainActor
    func testDisablingBrowserMusicInvalidatesPendingPollClearsSnapshotAndSkipsLookup() async {
        let ud = InMemoryUserDefaults()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneMonitor116-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = LyricsState(userDefaults: ud)
        state.browserMusicEnabled = true

        let pollGate = DispatchSemaphore(value: 0)
        let pollEntered = expectation(description: "Browser poll started and suspended")
        let pollFinished = expectation(description: "Browser poll closure returned")
        let pollCountBox = MonitorLockedBox(0)
        let fetchCountBox = MonitorLockedBox(0)

        let browserTrack = TrackInfo(
            id: "browser:music.youtube.com:Night Dancer|imase|v:abc123",
            title: "Night Dancer",
            artist: "imase",
            album: "Bonsai",
            duration: 210,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )
        let browserSnap = PlaybackSnapshot(
            isRunning: true,
            isPlaying: true,
            track: browserTrack,
            position: 12.0
        )

        let monitorDeps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.google.Chrome"] },
            executeNativeScript: { "IDLE" },
            pollBrowser: { _, _ in
                let call = pollCountBox.withLock { value -> Int in
                    value += 1
                    return value
                }
                if call == 1 {
                    pollEntered.fulfill()
                    pollGate.wait()
                    pollFinished.fulfill()
                }
                return browserSnap
            },
            executeTransportScript: { _ in }
        )
        let monitor = SpotifyMonitor(dependencies: monitorDeps)

        let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            fetchCountBox.withLock { $0 += 1 }
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }

        let delegate = AppDelegate(
            state: state,
            spotifyMonitor: monitor,
            lyricsFetcher: fetcher,
            audioSyncManager: AudioSyncManager(state: state, cache: AudioSyncedLyricsCache(directory: tempDir))
        )
        delegate.startPlaybackMonitoring()
        defer { delegate.stopPlaybackMonitoring() }

        await fulfillment(of: [pollEntered], timeout: 2.0)

        // Seed an active browser track via handlePlaybackUpdate to verify opt-out clears active playback too,
        // and disable Browser Music while the background poll is still suspended.
        state.browserMusicEnabled = false
        monitor.setBrowserMusicEnabled(false)

        var publishedAfterOptOut: [PlaybackSnapshot] = []
        monitor.onUpdate = { snap in
            publishedAfterOptOut.append(snap)
            delegate.handlePlaybackUpdate(snap)
        }

        pollGate.signal()
        await fulfillment(of: [pollFinished], timeout: 2.0)

        let pollSettled = await monitorWaitUntil { !monitor.isPolling }
        XCTAssertTrue(pollSettled)
        await delegate.waitForPendingFetch()

        XCTAssertTrue(
            publishedAfterOptOut.allSatisfy { $0.track == nil && !$0.isPlaying },
            "Stale pending browser poll must never publish a browser track after Browser Music is turned off"
        )
        XCTAssertEqual(fetchCountBox.withLock { $0 }, 0, "Stale browser poll must not trigger lyrics lookups")
        XCTAssertFalse(state.isPlaying)
        XCTAssertEqual(state.trackSummary, "Not Playing")

        // Also verify AppDelegate drops any browser snapshot that arrives after Browser Music is already false.
        delegate.handlePlaybackUpdate(browserSnap)
        await delegate.waitForPendingFetch()
        XCTAssertEqual(fetchCountBox.withLock { $0 }, 0)
        XCTAssertFalse(state.isPlaying)
    }

    @MainActor
    func testDisablingBrowserMusicClearsActiveBrowserSnapshotAndBlocksInFlightLookupPublish() async {
        let ud = InMemoryUserDefaults()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneMonitor116Active-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = LyricsState(userDefaults: ud)
        state.browserMusicEnabled = true

        let browserTrack = TrackInfo(
            id: "browser:music.youtube.com:Night Dancer|imase|v:abc123",
            title: "Night Dancer",
            artist: "imase",
            album: "Bonsai",
            duration: 210,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )
        let activeSnap = PlaybackSnapshot(isRunning: true, isPlaying: true, track: browserTrack, position: 10.0)

        let pollCountBox = MonitorLockedBox(0)
        let secondPollGate = DispatchSemaphore(value: 0)
        let firstPollDone = expectation(description: "First poll emitted active browser track")
        let secondPollEntered = expectation(description: "Second poll suspended")

        let monitorDeps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.google.Chrome"] },
            executeNativeScript: { "IDLE" },
            pollBrowser: { _, _ in
                let call = pollCountBox.withLock { value -> Int in
                    value += 1
                    return value
                }
                if call == 2 {
                    secondPollEntered.fulfill()
                    secondPollGate.wait()
                }
                return activeSnap
            },
            executeTransportScript: { _ in }
        )
        let monitor = SpotifyMonitor(dependencies: monitorDeps)

        var emittedSnapshots: [PlaybackSnapshot] = []
        var fulfilledFirstPoll = false
        monitor.onUpdate = { snap in
            emittedSnapshots.append(snap)
            if !fulfilledFirstPoll, snap.track?.id == browserTrack.id {
                fulfilledFirstPoll = true
                firstPollDone.fulfill()
            }
        }

        monitor.poll()
        await fulfillment(of: [firstPollDone], timeout: 2.0)

        // Start a second poll and suspend it, then disable Browser Music.
        monitor.poll()
        await fulfillment(of: [secondPollEntered], timeout: 2.0)

        emittedSnapshots.removeAll()
        monitor.setBrowserMusicEnabled(false)

        XCTAssertEqual(emittedSnapshots.count, 1, "Disabling Browser Music must immediately clear the active browser snapshot")
        XCTAssertEqual(emittedSnapshots.first?.isRunning, false)
        XCTAssertNil(emittedSnapshots.first?.track)

        secondPollGate.signal()
        let pollSettled = await monitorWaitUntil { !monitor.isPolling }
        XCTAssertTrue(pollSettled)
        XCTAssertTrue(emittedSnapshots.allSatisfy { $0.track == nil && !$0.isPlaying })

        // Separately verify AppDelegate does not publish in-flight fetched lyrics if Browser Music was disabled mid-fetch.
        let fetchStarted = expectation(description: "Lyrics fetch started")
        let lrclibCompleted = expectation(description: "LRCLIB response returned")
        let fetchGate = MonitorAsyncGate()
        state.browserMusicEnabled = true
        let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            let url = try XCTUnwrap(request.url)
            if url.host == "music.163.com" {
                fetchStarted.fulfill()
                await fetchGate.wait()
            }
            if url.host == "lrclib.net", url.path == "/api/get" {
                let json = #"{"syncedLyrics":"[00:01.00]Browser line","trackName":"Night Dancer","artistName":"imase","duration":210}"#
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                lrclibCompleted.fulfill()
                return (Data(json.utf8), response)
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }
        let delegate = AppDelegate(
            state: state,
            spotifyMonitor: monitor,
            lyricsFetcher: fetcher,
            audioSyncManager: AudioSyncManager(state: state, cache: AudioSyncedLyricsCache(directory: tempDir))
        )
        defer { delegate.stopPlaybackMonitoring() }
        delegate.handlePlaybackUpdate(activeSnap)
        await fulfillment(of: [fetchStarted], timeout: 2.0)

        state.browserMusicEnabled = false
        await fetchGate.open()
        await fulfillment(of: [lrclibCompleted], timeout: 2.0)
        await delegate.waitForPendingFetch()

        XCTAssertTrue(state.rawLyricLines.isEmpty, "In-flight lyrics fetch must not publish after Browser Music is turned off")
        XCTAssertFalse(state.hasLyrics)
    }

    // MARK: - #118: Retain native transport target across pauses & browser handoff without idle gap

    @MainActor
    func testPausedAppleMusicResumesAppleMusicInsteadOfSpotifyWhileBothRun() async {
        let runningBox = MonitorLockedBox<Set<String>>(["com.spotify.client", "com.apple.Music"])
        let musicPlaying = ["MUSIC", "playing", "music:ABC", "Song", "Artist", "Album", "200", "15", ""].joined(separator: "\u{1F}")

        let nativeResponseBox = MonitorLockedBox<String?>(musicPlaying)
        let executedScriptsBox = MonitorLockedBox<[String]>([])
        let firstTransport = expectation(description: "First transport command executed")
        let fallbackTransport = expectation(description: "Fallback transport command executed after Music quit")

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { runningBox.withLock { $0 } },
            executeNativeScript: { nativeResponseBox.withLock { $0 } },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { source in
                let count = executedScriptsBox.withLock { list -> Int in
                    list.append(source)
                    return list.count
                }
                if count == 1 {
                    firstTransport.fulfill()
                } else if count == 2 {
                    fallbackTransport.fulfill()
                }
            }
        )
        let monitor = SpotifyMonitor(dependencies: deps)

        let firstPollDone = expectation(description: "Apple Music snapshot published")
        let pausePollDone = expectation(description: "Paused IDLE snapshot published")
        var fulfilledFirst = false
        var fulfilledPause = false
        var postCommandPolls = 0
        var countPostCommandPolls = false
        monitor.onUpdate = { snap in
            if !fulfilledFirst, snap.track?.id == "music:ABC" {
                fulfilledFirst = true
                firstPollDone.fulfill()
            } else if !fulfilledPause, !snap.isRunning {
                fulfilledPause = true
                pausePollDone.fulfill()
            } else if countPostCommandPolls {
                postCommandPolls += 1
            }
        }

        monitor.poll()
        await fulfillment(of: [firstPollDone], timeout: 2.0)

        // Apple Music pauses while Spotify stays open in the background.
        nativeResponseBox.withLock { $0 = "IDLE" }
        monitor.poll()
        await fulfillment(of: [pausePollDone], timeout: 2.0)

        countPostCommandPolls = true
        monitor.sendCommand(.playPause)
        await fulfillment(of: [firstTransport], timeout: 2.0)
        XCTAssertEqual(executedScriptsBox.withLock { $0 }, ["tell application \"Music\" to playpause"])
        let firstCommandPolled = await monitorWaitUntil { postCommandPolls >= 1 && !monitor.isPolling }
        XCTAssertTrue(firstCommandPolled)

        // Once Apple Music is quit and only Spotify remains running, transport should fall back to Spotify.
        runningBox.withLock { $0 = ["com.spotify.client"] }
        monitor.sendCommand(.playPause)
        await fulfillment(of: [fallbackTransport], timeout: 2.0)
        XCTAssertEqual(
            executedScriptsBox.withLock { $0 },
            ["tell application \"Music\" to playpause", "tell application \"Spotify\" to playpause"]
        )
        let secondCommandPolled = await monitorWaitUntil { postCommandPolls >= 2 && !monitor.isPolling }
        XCTAssertTrue(secondCommandPolled)
    }

    @MainActor
    func testAppDelegateBrowserHandoffUpdatesAudioCaptureTargetWithoutIdleGap() async {
        let ud = InMemoryUserDefaults()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneHandoff118-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = LyricsState(userDefaults: ud)
        state.audioSyncEngine = .lyricsAlignment

        let fakeCapture = MonitorFakeAudioCapture()
        let syncDeps = AudioSyncManager.Dependencies(
            capture: fakeCapture,
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 12.0,
            launchLyricsAligner: { _, _ in MonitorFakeAlignerEngine() }
        )
        let syncManager = AudioSyncManager(
            state: state,
            cache: AudioSyncedLyricsCache(directory: tempDir),
            dependencies: syncDeps
        )

        let fetchCountBox = MonitorLockedBox(0)
        let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            let url = try XCTUnwrap(request.url)
            if url.host == "lrclib.net", url.path == "/api/get" {
                fetchCountBox.withLock { $0 += 1 }
                let json = #"{"syncedLyrics":"[00:10.00]Hello world","trackName":"Night Dancer","artistName":"imase","duration":210}"#
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(json.utf8), response)
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }

        let delegate = AppDelegate(
            state: state,
            spotifyMonitor: SpotifyMonitor(),
            lyricsFetcher: fetcher,
            audioSyncManager: syncManager
        )
        defer { delegate.stopPlaybackMonitoring() }

        let chromeTrack = TrackInfo(
            id: "browser:www.youtube.com:Night Dancer|imase|v:sameVideo",
            title: "Night Dancer",
            artist: "imase",
            album: "",
            duration: 210,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )
        let safariTrack = TrackInfo(
            id: "browser:www.youtube.com:Night Dancer|imase|v:sameVideo",
            title: "Night Dancer",
            artist: "imase",
            album: "",
            duration: 210,
            artworkURL: nil,
            sourceBundleId: "com.apple.Safari"
        )

        delegate.handlePlaybackUpdate(PlaybackSnapshot(isRunning: true, isPlaying: true, track: chromeTrack, position: 10.0))
        let chromeCaptureStarted = await monitorWaitUntil { fakeCapture.startCount == 1 }
        XCTAssertTrue(chromeCaptureStarted)
        XCTAssertEqual(fakeCapture.lastTargetBundleIds, ["com.google.Chrome"])

        // Move the exact same recording to Safari without an intervening idle poll.
        delegate.handlePlaybackUpdate(PlaybackSnapshot(isRunning: true, isPlaying: true, track: safariTrack, position: 11.0))
        // A new lookup would clear the loaded lyrics synchronously before fetching.
        XCTAssertEqual(state.rawLyricLines.map(\.text), ["Hello world"], "Same recording handoff must keep its loaded lyrics")
        let safariCaptureStarted = await monitorWaitUntil { fakeCapture.startCount == 2 }
        XCTAssertTrue(safariCaptureStarted, "Browser handoff of the same recording ID must retarget audio capture to the new browser")
        XCTAssertEqual(fakeCapture.lastTargetBundleIds, ["com.apple.Safari"])
        XCTAssertEqual(fetchCountBox.withLock { $0 }, 1, "Same recording handoff must not issue a duplicate LRCLIB request")
        XCTAssertTrue(state.isPlaying)
    }

    @MainActor
    func testAppDelegateBrowserHandoffDuringInFlightLyricsFetchUsesLatestBundle() async {
        let ud = InMemoryUserDefaults()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneInFlight118-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = LyricsState(userDefaults: ud)
        state.audioSyncEngine = .lyricsAlignment

        let fakeCapture = MonitorFakeAudioCapture()
        let syncDeps = AudioSyncManager.Dependencies(
            capture: fakeCapture,
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 12.0,
            launchLyricsAligner: { _, _ in MonitorFakeAlignerEngine() }
        )
        let syncManager = AudioSyncManager(
            state: state,
            cache: AudioSyncedLyricsCache(directory: tempDir),
            dependencies: syncDeps
        )

        let fetchStarted = expectation(description: "Lyrics fetch in flight")
        let fetchGate = MonitorAsyncGate()
        let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            let url = try XCTUnwrap(request.url)
            if url.host == "music.163.com" {
                fetchStarted.fulfill()
                await fetchGate.wait()
            }
            if url.host == "lrclib.net", url.path == "/api/get" {
                let json = #"{"syncedLyrics":"[00:10.00]Hello world","trackName":"Night Dancer","artistName":"imase","duration":210}"#
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(json.utf8), response)
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }

        let delegate = AppDelegate(
            state: state,
            spotifyMonitor: SpotifyMonitor(),
            lyricsFetcher: fetcher,
            audioSyncManager: syncManager
        )
        defer { delegate.stopPlaybackMonitoring() }

        let chromeTrack = TrackInfo(
            id: "browser:www.youtube.com:Night Dancer|imase|v:sameVideo",
            title: "Night Dancer",
            artist: "imase",
            album: "",
            duration: 210,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )
        let safariTrack = TrackInfo(
            id: "browser:www.youtube.com:Night Dancer|imase|v:sameVideo",
            title: "Night Dancer",
            artist: "imase",
            album: "",
            duration: 210,
            artworkURL: nil,
            sourceBundleId: "com.apple.Safari"
        )

        delegate.handlePlaybackUpdate(PlaybackSnapshot(isRunning: true, isPlaying: true, track: chromeTrack, position: 10.0))
        await fulfillment(of: [fetchStarted], timeout: 2.0)

        // Switch browser while lyrics lookup is still pending.
        delegate.handlePlaybackUpdate(PlaybackSnapshot(isRunning: true, isPlaying: true, track: safariTrack, position: 11.0))
        await fetchGate.open()
        await delegate.waitForPendingFetch()

        let started = await monitorWaitUntil { fakeCapture.startCount == 1 }
        XCTAssertTrue(started)
        XCTAssertEqual(fakeCapture.lastTargetBundleIds, ["com.apple.Safari"])
    }

    @MainActor
    func testStalePollReleasedAfterBrowserMusicIsReEnabledPublishesOnlyFreshTrack() async {
        let staleTrack = TrackInfo(
            id: "browser:music.youtube.com:Old Song|Old Artist|v:stale",
            title: "Old Song",
            artist: "Old Artist",
            album: "",
            duration: 200,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )
        let freshTrack = TrackInfo(
            id: "browser:music.youtube.com:Night Dancer|imase|v:fresh",
            title: "Night Dancer",
            artist: "imase",
            album: "Bonsai",
            duration: 210,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )

        let pollCountBox = MonitorLockedBox(0)
        let pollGate = DispatchSemaphore(value: 0)
        let stalePollEntered = expectation(description: "Stale browser poll suspended")
        let monitorDeps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.google.Chrome"] },
            executeNativeScript: { "IDLE" },
            pollBrowser: { _, _ in
                let call = pollCountBox.withLock { value -> Int in
                    value += 1
                    return value
                }
                if call == 1 {
                    stalePollEntered.fulfill()
                    pollGate.wait()
                    return PlaybackSnapshot(isRunning: true, isPlaying: true, track: staleTrack, position: 5.0)
                }
                return PlaybackSnapshot(isRunning: true, isPlaying: true, track: freshTrack, position: 1.0)
            },
            executeTransportScript: { _ in }
        )
        let monitor = SpotifyMonitor(dependencies: monitorDeps)
        var publishedTrackIds: [String] = []
        monitor.onUpdate = { snap in
            if let trackId = snap.track?.id {
                publishedTrackIds.append(trackId)
            }
        }

        monitor.start(browserMusicEnabled: true)
        defer { monitor.stop() }
        await fulfillment(of: [stalePollEntered], timeout: 2.0)

        // Toggle Browser Music off and back on while the old poll is still suspended.
        monitor.setBrowserMusicEnabled(false)
        monitor.setBrowserMusicEnabled(true)
        pollGate.signal()

        let freshPublished = await monitorWaitUntil { publishedTrackIds.contains(freshTrack.id) }
        XCTAssertTrue(freshPublished)
        XCTAssertFalse(
            publishedTrackIds.contains(staleTrack.id),
            "A poll started before Browser Music was turned off must not publish after it is turned back on"
        )
    }

    @MainActor
    func testPollSnapshotCarriesWhenThePlayerReportedItsPosition() async throws {
        let playing = ["SPOTIFY", "playing", "spotify:track:1", "Song", "Artist", "Album", "200000", "15", ""].joined(separator: "\u{1F}")
        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: {
                Thread.sleep(forTimeInterval: 0.1)
                return playing
            },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in }
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        let published = expectation(description: "Poll snapshot published")
        var snapshot: PlaybackSnapshot?
        monitor.onUpdate = { snap in
            snapshot = snap
            published.fulfill()
        }

        let before = Date()
        monitor.poll()
        await fulfillment(of: [published], timeout: 2.0)
        let after = Date()

        let snap = try XCTUnwrap(snapshot)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(snap.roundTrip), 0.1)
        // The midpoint of the 0.1 s script run, not its start.
        let sampledAt = try XCTUnwrap(snap.sampledAt)
        XCTAssertGreaterThan(sampledAt, before.addingTimeInterval(0.04))
        XCTAssertLessThan(sampledAt, after)
    }

    @MainActor
    func testBrowserPollSnapshotCarriesSampledAtAndRoundTrip() async throws {
        let browserTrack = TrackInfo(
            id: "browser:music.youtube.com:Song|Artist",
            title: "Song",
            artist: "Artist",
            album: "",
            duration: 200,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )
        let browserSnap = PlaybackSnapshot(isRunning: true, isPlaying: true, track: browserTrack, position: 12)
        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.google.Chrome"] },
            executeNativeScript: { "IDLE" },
            pollBrowser: { _, _ in
                Thread.sleep(forTimeInterval: 0.08)
                return browserSnap
            },
            executeTransportScript: { _ in }
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        let published = expectation(description: "Browser snapshot published")
        var received: PlaybackSnapshot?
        monitor.onUpdate = { snap in
            received = snap
            published.fulfill()
        }

        let before = Date()
        monitor.poll()
        await fulfillment(of: [published], timeout: 2.0)
        let after = Date()

        let snap = try XCTUnwrap(received)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(snap.roundTrip), 0.08)
        let sampledAt = try XCTUnwrap(snap.sampledAt)
        XCTAssertGreaterThan(sampledAt, before.addingTimeInterval(0.03))
        XCTAssertLessThan(sampledAt, after)
    }

    @MainActor
    func testStopClearsLastTrackWasBrowserRouting() async {
        let routedCommands = MonitorLockedBox<[String]>([])
        let browserTrack = TrackInfo(
            id: "browser:music.youtube.com:Song|Artist",
            title: "Song",
            artist: "Artist",
            album: "",
            duration: 200,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )
        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.google.Chrome", "com.spotify.client"] },
            executeNativeScript: { "IDLE" },
            pollBrowser: { _, _ in
                PlaybackSnapshot(isRunning: true, isPlaying: true, track: browserTrack, position: 5)
            },
            executeTransportScript: { source in
                routedCommands.withLock { $0.append(source) }
            }
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        let browserDone = expectation(description: "Browser poll")
        var publishedTrackId: String?
        monitor.onUpdate = { snap in
            publishedTrackId = snap.track?.id
            browserDone.fulfill()
        }

        monitor.poll()
        await fulfillment(of: [browserDone], timeout: 2.0)
        XCTAssertEqual(publishedTrackId, browserTrack.id)

        monitor.stop()
        monitor.sendCommand(.playPause)
        let sent = await monitorWaitUntil { routedCommands.withLock { !$0.isEmpty } }
        XCTAssertTrue(sent)
        XCTAssertEqual(routedCommands.withLock { $0.first?.contains("Spotify") }, true)
    }

    @MainActor
    func testPollPublishesUpdateBeforeSchedulingBoundaryTimer() async throws {
        let sep = "\u{1F}"
        func payload(isPlaying: Bool, position: Double) -> String {
            [
                "SPOTIFY",
                isPlaying ? "playing" : "paused",
                "spotify:track:poll-order",
                "Song",
                "Artist",
                "Album",
                "180000",
                String(format: "%.2f", position),
                "",
            ].joined(separator: sep)
        }

        let currentPayload = MonitorLockedBox(payload(isPlaying: false, position: 10.0))
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.lineTransitionStartsEarly = false
        let lines = [
            LyricLine(id: 0, timestamp: 10.0, text: "First"),
            LyricLine(id: 1, timestamp: 11.0, text: "Second"),
            LyricLine(id: 2, timestamp: 13.5, text: "Third"),
        ]
        let track = TrackInfo(id: "spotify:track:poll-order", title: "Song", artist: "Artist", album: "Album", duration: 180, artworkURL: nil)
        state.setTrack(track, lyrics: lines)

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: { currentPayload.withLock { $0 } },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in }
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        monitor.nextLineBoundaryInterval = { state.nextLineTransitionInterval() }
        monitor.onUpdate = { snap in
            state.updatePlayback(
                isPlaying: snap.isPlaying,
                position: snap.position,
                playbackRate: snap.playbackRate,
                sampledAt: snap.sampledAt
            )
        }
        monitor.start()
        defer { monitor.stop() }

        let initialPaused = await monitorWaitUntil { monitor.interpolationTimer == nil && !monitor.isPolling }
        XCTAssertTrue(initialPaused)

        // 1. Paused -> playing poll must schedule interpolationTimer from the newly playing state (not nil from pre-poll paused state).
        currentPayload.withLock { $0 = payload(isPlaying: true, position: 10.5) }
        monitor.poll()
        let resumed = await monitorWaitUntil { state.isPlaying && !monitor.isPolling }
        XCTAssertTrue(resumed)
        let resumeDelay = monitor.interpolationTimer?.fireDate.timeIntervalSinceNow ?? -1
        XCTAssertGreaterThan(resumeDelay, 0.2, "Resuming playback must immediately arm the next boundary timer instead of reading pre-poll isPlaying=false")

        // 2. Poll advancing activeLine across a boundary must schedule against the post-poll line (line 1 -> line 2 ≈ 2.4s, not stale line 0 -> line 1).
        state.updatePlayback(isPlaying: true, position: 10.95)
        XCTAssertEqual(state.currentLineId, 0)
        currentPayload.withLock { $0 = payload(isPlaying: true, position: 11.10) }
        monitor.poll()
        let advanced = await monitorWaitUntil { state.currentLineId == 1 && !monitor.isPolling }
        XCTAssertTrue(advanced)
        let nextDelay = try XCTUnwrap(monitor.interpolationTimer?.fireDate.timeIntervalSinceNow)
        XCTAssertGreaterThan(nextDelay, 1.5, "Boundary timer must be scheduled for line 2 (~2.4s), not left on stale line 1")
    }

    @MainActor
    private func monitorWaitUntil(timeout: TimeInterval = 2.0, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                return false
            }
            await Task.yield()
        }
        return true
    }
}

private actor MonitorAsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class MonitorLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private final class MonitorFakeAudioCapture: AudioCaptureProviding {
    var onAudioSamples: (@Sendable (CapturedAudio) -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var lastTargetBundleIds: Set<String> = []

    @MainActor
    func start(targetBundleIds: Set<String>, sampleRate: Int) {
        startCount += 1
        lastTargetBundleIds = targetBundleIds
    }

    @MainActor
    func stop() {
        stopCount += 1
    }
}

private final class MonitorFakeAlignerEngine: AudioChunkTranscribing {
    // swiftlint:disable:next async_without_await
    func transcribe(_ request: AudioSyncManager.AudioChunkRequest) async -> [RecognizedAudioWord] {
        []
    }
    func shutdown() {}
}
