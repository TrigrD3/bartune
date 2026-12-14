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

    func testPlayerScriptThatFailsToCompileDoesNotHideOtherPlayers() {
        let poll = SpotifyMonitor.nativePlayerPoller(playerBlocks: [
            (bundleId: "com.spotify.client", block: "set pState to player state"),
            (bundleId: "com.apple.Music", block: #"return "MUSIC" & sep & "playing""#),
        ])
        XCTAssertEqual(poll(["com.spotify.client", "com.apple.Music"]), "MUSIC\u{1F}playing")
    }

    func testPollerRunsOnlyRunningPlayersInPriorityOrder() {
        let poll = SpotifyMonitor.nativePlayerPoller(playerBlocks: [
            (bundleId: "com.spotify.client", block: #"return "SPOTIFY""#),
            (bundleId: "com.apple.Music", block: #"return "MUSIC""#),
        ])
        XCTAssertEqual(poll(["com.spotify.client", "com.apple.Music"]), "SPOTIFY")
        XCTAssertEqual(poll(["com.apple.Music"]), "MUSIC")
        XCTAssertEqual(poll([]), "IDLE")
    }

    func testPollerFallsThroughARunningPlayerThatIsIdleOrDenied() {
        let music = (bundleId: "com.apple.Music", block: #"return "MUSIC" & sep & "playing""#)
        let running: Set<String> = ["com.spotify.client", "com.apple.Music"]
        let idle = SpotifyMonitor.nativePlayerPoller(playerBlocks: [(bundleId: "com.spotify.client", block: "set unused to 0"), music])
        XCTAssertEqual(idle(running), "MUSIC\u{1F}playing")
        let denied = SpotifyMonitor.nativePlayerPoller(playerBlocks: [
            (bundleId: "com.spotify.client", block: #"error "Not authorized to send Apple events to Spotify." number -1743"#),
            music,
        ])
        XCTAssertEqual(denied(running), "MUSIC\u{1F}playing")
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

        state.browserMusicEnabled = false
        monitor.setBrowserMusicEnabled(false)

        var publishedAfterOptOut: [PlaybackSnapshot] = []
        monitor.onUpdate = { snap in
            publishedAfterOptOut.append(snap)
            delegate.handlePlaybackUpdate(snap)
        }

        pollGate.signal()
        await fulfillment(of: [pollFinished], timeout: 2.0)

        let pollSettled = await waitUntil { !monitor.isPolling }
        XCTAssertTrue(pollSettled)
        await delegate.waitForPendingFetch()

        XCTAssertTrue(
            publishedAfterOptOut.allSatisfy { $0.track == nil && !$0.isPlaying },
            "Stale pending browser poll must never publish a browser track after Browser Music is turned off"
        )
        XCTAssertEqual(fetchCountBox.withLock { $0 }, 0, "Stale browser poll must not trigger lyrics lookups")
        XCTAssertFalse(state.isPlaying)
        XCTAssertEqual(state.trackSummary, "Not Playing")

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

        monitor.poll()
        await fulfillment(of: [secondPollEntered], timeout: 2.0)

        emittedSnapshots.removeAll()
        monitor.setBrowserMusicEnabled(false)

        XCTAssertEqual(emittedSnapshots.count, 1, "Disabling Browser Music must immediately clear the active browser snapshot")
        XCTAssertEqual(emittedSnapshots.first?.isRunning, false)
        XCTAssertNil(emittedSnapshots.first?.track)

        secondPollGate.signal()
        let pollSettled = await waitUntil { !monitor.isPolling }
        XCTAssertTrue(pollSettled)
        XCTAssertTrue(emittedSnapshots.allSatisfy { $0.track == nil && !$0.isPlaying })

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

        nativeResponseBox.withLock { $0 = "IDLE" }
        monitor.poll()
        await fulfillment(of: [pausePollDone], timeout: 2.0)

        countPostCommandPolls = true
        monitor.sendCommand(.playPause)
        await fulfillment(of: [firstTransport], timeout: 2.0)
        XCTAssertEqual(executedScriptsBox.withLock { $0 }, ["tell application \"Music\" to playpause"])
        let firstCommandPolled = await waitUntil { postCommandPolls >= 1 && !monitor.isPolling }
        XCTAssertTrue(firstCommandPolled)

        runningBox.withLock { $0 = ["com.spotify.client"] }
        monitor.sendCommand(.playPause)
        await fulfillment(of: [fallbackTransport], timeout: 2.0)
        XCTAssertEqual(
            executedScriptsBox.withLock { $0 },
            ["tell application \"Music\" to playpause", "tell application \"Spotify\" to playpause"]
        )
        let secondCommandPolled = await waitUntil { postCommandPolls >= 2 && !monitor.isPolling }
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
        let chromeCaptureStarted = await waitUntil { fakeCapture.startCount == 1 }
        XCTAssertTrue(chromeCaptureStarted)
        XCTAssertEqual(fakeCapture.lastTargetBundleIds, ["com.google.Chrome"])

        delegate.handlePlaybackUpdate(PlaybackSnapshot(isRunning: true, isPlaying: true, track: safariTrack, position: 11.0))
        XCTAssertEqual(state.rawLyricLines.map(\.text), ["Hello world"], "Same recording handoff must keep its loaded lyrics")
        let safariCaptureStarted = await waitUntil { fakeCapture.startCount == 2 }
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

        delegate.handlePlaybackUpdate(PlaybackSnapshot(isRunning: true, isPlaying: true, track: safariTrack, position: 11.0))
        await fetchGate.open()
        await delegate.waitForPendingFetch()

        let started = await waitUntil { fakeCapture.startCount == 1 }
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

        monitor.setBrowserMusicEnabled(false)
        monitor.setBrowserMusicEnabled(true)
        pollGate.signal()

        let freshPublished = await waitUntil { publishedTrackIds.contains(freshTrack.id) }
        XCTAssertTrue(freshPublished)
        XCTAssertFalse(
            publishedTrackIds.contains(staleTrack.id),
            "A poll started before Browser Music was turned off must not publish after it is turned back on"
        )
    }

    @MainActor
    func testPollSnapshotCarriesWhenThePlayerReportedItsPosition() async throws {
        let playing = ["SPOTIFY", "playing", "spotify:track:1", "Song", "Artist", "Album", "200000", "15", ""].joined(separator: "\u{1F}")
        let start = PlaybackClock.now()
        let clock = MonitorLockedBox(start)
        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: {
                clock.withLock { $0 = $0.addingTimeInterval(0.1) }
                return playing
            },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            now: { clock.withLock { $0 } }
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        let published = expectation(description: "Poll snapshot published")
        var snapshot: PlaybackSnapshot?
        monitor.onUpdate = { snap in
            snapshot = snap
            published.fulfill()
        }

        monitor.poll()
        await fulfillment(of: [published], timeout: 2.0)

        let snap = try XCTUnwrap(snapshot)
        XCTAssertEqual(try XCTUnwrap(snap.roundTrip), 0.1, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(snap.sampledAt).timeIntervalSince(start), 0.05, accuracy: 0.001)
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
        let start = PlaybackClock.now()
        let clock = MonitorLockedBox(start)
        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.google.Chrome"] },
            executeNativeScript: { "IDLE" },
            pollBrowser: { _, _ in
                clock.withLock { $0 = $0.addingTimeInterval(0.08) }
                return browserSnap
            },
            executeTransportScript: { _ in },
            now: { clock.withLock { $0 } }
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        let published = expectation(description: "Browser snapshot published")
        var received: PlaybackSnapshot?
        monitor.onUpdate = { snap in
            received = snap
            published.fulfill()
        }

        monitor.poll()
        await fulfillment(of: [published], timeout: 2.0)

        let snap = try XCTUnwrap(received)
        XCTAssertEqual(try XCTUnwrap(snap.roundTrip), 0.08, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(snap.sampledAt).timeIntervalSince(start), 0.04, accuracy: 0.001)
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
        browserDone.assertForOverFulfill = false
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
        let sent = await waitUntil { routedCommands.withLock { !$0.isEmpty } }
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

        let initialPaused = await waitUntil { monitor.interpolationTimer == nil && !monitor.isPolling }
        XCTAssertTrue(initialPaused)

        currentPayload.withLock { $0 = payload(isPlaying: true, position: 10.5) }
        monitor.poll()
        let resumed = await waitUntil { state.isPlaying && !monitor.isPolling }
        XCTAssertTrue(resumed)
        let resumeDelay = monitor.interpolationTimer?.fireDate.timeIntervalSinceNow ?? -1
        XCTAssertGreaterThan(resumeDelay, 0.2, "Resuming playback must immediately arm the next boundary timer instead of reading pre-poll isPlaying=false")

        state.updatePlayback(isPlaying: true, position: 10.95)
        XCTAssertEqual(state.currentLineId, 0)
        currentPayload.withLock { $0 = payload(isPlaying: true, position: 11.10) }
        monitor.poll()
        let advanced = await waitUntil { state.currentLineId == 1 && !monitor.isPolling }
        XCTAssertTrue(advanced)
        let nextDelay = try XCTUnwrap(monitor.interpolationTimer?.fireDate.timeIntervalSinceNow)
        XCTAssertGreaterThan(nextDelay, 1.5, "Boundary timer must be scheduled for line 2 (~2.4s), not left on stale line 1")
    }

    func testRunningBundleIdsCacheEvictsTerminatingAppEvenWhenStillListed() {
        let remainingBox = MonitorLockedBox<[RunningAppSnapshot]>([
            RunningAppSnapshot(processIdentifier: 123, isTerminated: false),
        ])
        let cache = RunningBundleIdsCache(
            initialBundleIds: ["com.spotify.client", "com.apple.Music"],
            observeWorkspace: false,
            remainingInstancesForBundleId: { _ in remainingBox.withLock { $0 } }
        )

        cache.handleDidTerminate(bundleId: "com.spotify.client", processIdentifier: 123)
        XCTAssertFalse(
            cache.current().contains("com.spotify.client"),
            "Terminated app must be evicted even when macOS still lists its own PID"
        )
        XCTAssertTrue(cache.current().contains("com.apple.Music"))

        cache.handleDidLaunch(bundleId: "com.spotify.client")
        remainingBox.withLock {
            $0 = [
                RunningAppSnapshot(processIdentifier: 123, isTerminated: true),
                RunningAppSnapshot(processIdentifier: 456, isTerminated: false),
            ]
        }
        cache.handleDidTerminate(bundleId: "com.spotify.client", processIdentifier: 123)
        XCTAssertTrue(cache.current().contains("com.spotify.client"))

        remainingBox.withLock {
            $0 = [RunningAppSnapshot(processIdentifier: 456, isTerminated: true)]
        }
        cache.handleDidTerminate(bundleId: "com.spotify.client", processIdentifier: 123)
        XCTAssertFalse(cache.current().contains("com.spotify.client"))
    }

    @MainActor
    func testApplicationTerminationImmediatelyStopsNativePlaybackAndDropsInFlightPoll() async {
        let sep = "\u{1F}"
        let playing = ["SPOTIFY", "playing", "spotify:track:quit-race", "Song", "Artist", "Album", "200000", "25.0", ""].joined(separator: sep)
        let runningBox = MonitorLockedBox<Set<String>>(["com.spotify.client"])
        let callCountBox = MonitorLockedBox(0)
        let pollGate = DispatchSemaphore(value: 0)
        let secondPollEntered = expectation(description: "Second Spotify poll blocked in scriptQueue")

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { runningBox.withLock { $0 } },
            executeNativeScript: {
                let call = callCountBox.withLock { value -> Int in
                    value += 1
                    return value
                }
                if call == 2 {
                    secondPollEntered.fulfill()
                    pollGate.wait()
                }
                return playing
            },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.start(browserMusicEnabled: false)
        defer { monitor.stop() }

        let firstPlaying = await waitUntil { updates.last?.isPlaying == true && !monitor.isPolling }
        XCTAssertTrue(firstPlaying)
        XCTAssertNotNil(monitor.interpolationTimer)

        monitor.poll()
        await fulfillment(of: [secondPollEntered], timeout: 2.0)

        updates.removeAll()
        _ = runningBox.withLock { $0.remove("com.spotify.client") }
        monitor.handleApplicationDidTerminate(bundleId: "com.spotify.client")

        XCTAssertEqual(updates.count, 1, "Quitting the active player must immediately publish idle before in-flight poll completes")
        XCTAssertEqual(updates.first?.isPlaying, false)
        XCTAssertNil(updates.first?.track)
        XCTAssertNil(monitor.interpolationTimer)

        pollGate.signal()
        let settled = await waitUntil { !monitor.isPolling }
        XCTAssertTrue(settled)
        XCTAssertTrue(
            updates.allSatisfy { !$0.isPlaying && $0.track == nil },
            "Stale pre-quit poll must not overwrite idle back to playing"
        )

        runningBox.withLock { $0 = ["com.spotify.client", "com.apple.Music"] }
        let musicPlaying = ["MUSIC", "playing", "music:fallback", "Fallback", "Artist", "Album", "210", "15.0", ""].joined(separator: sep)
        let postPollMode = MonitorLockedBox(0)
        let postPollGate = DispatchSemaphore(value: 0)
        let postPollEntered = expectation(description: "Post-poll check entered while idle")
        let clobberGate = DispatchSemaphore(value: 0)
        let clobberEntered = expectation(description: "Post-poll check entered while Apple Music active")
        let raceGate = DispatchSemaphore(value: 0)
        let raceEntered = expectation(description: "Post-poll check entered while Spotify active")

        let postPollDeps = SpotifyMonitor.Dependencies(
            runningBundleIds: { runningBox.withLock { $0 } },
            executeNativeScript: {
                switch postPollMode.withLock({ $0 }) {
                case 0:
                    postPollEntered.fulfill()
                    postPollGate.wait()
                    return playing
                case 1:
                    clobberEntered.fulfill()
                    clobberGate.wait()
                    return playing
                case 2:
                    return musicPlaying
                case 3:
                    return playing
                case 4:
                    raceEntered.fulfill()
                    raceGate.wait()
                    return playing
                default:
                    return musicPlaying
                }
            },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            observeSystemNotifications: false
        )
        let postPollMonitor = SpotifyMonitor(dependencies: postPollDeps)
        var postPollUpdates: [PlaybackSnapshot] = []
        postPollMonitor.onUpdate = { postPollUpdates.append($0) }

        postPollMonitor.poll()
        await fulfillment(of: [postPollEntered], timeout: 2.0)
        _ = runningBox.withLock { $0.remove("com.spotify.client") }
        postPollGate.signal()

        let postPollSettled = await waitUntil { !postPollMonitor.isPolling }
        XCTAssertTrue(postPollSettled)
        XCTAssertTrue(postPollUpdates.isEmpty, "Evicted app poll while idle must be discarded without publishing playing or spurious idle")

        postPollMode.withLock { $0 = 2 }
        postPollMonitor.poll()
        let musicActive = await waitUntil { postPollUpdates.last?.track?.id == "music:fallback" && !postPollMonitor.isPolling }
        XCTAssertTrue(musicActive)

        postPollUpdates.removeAll()
        runningBox.withLock { $0 = ["com.spotify.client", "com.apple.Music"] }
        postPollMode.withLock { $0 = 1 }
        postPollMonitor.poll()
        await fulfillment(of: [clobberEntered], timeout: 2.0)
        _ = runningBox.withLock { $0.remove("com.spotify.client") }
        clobberGate.signal()

        let clobberSettled = await waitUntil { !postPollMonitor.isPolling }
        XCTAssertTrue(clobberSettled)
        XCTAssertTrue(postPollUpdates.isEmpty, "Evicted Spotify poll must not clobber active Apple Music playback")

        runningBox.withLock { $0 = ["com.spotify.client", "com.apple.Music"] }
        postPollMode.withLock { $0 = 3 }
        postPollMonitor.start(browserMusicEnabled: false)
        defer { postPollMonitor.stop() }
        let spotifyActive = await waitUntil { postPollUpdates.last?.track?.id == "spotify:track:quit-race" && !postPollMonitor.isPolling }
        XCTAssertTrue(spotifyActive)

        postPollUpdates.removeAll()
        postPollMode.withLock { $0 = 4 }
        postPollMonitor.poll()
        await fulfillment(of: [raceEntered], timeout: 2.0)
        _ = runningBox.withLock { $0.remove("com.spotify.client") }
        postPollMode.withLock { $0 = 5 }
        raceGate.signal()

        let recoveredMusic = await waitUntil { postPollUpdates.last?.track?.id == "music:fallback" && !postPollMonitor.isPolling }
        XCTAssertTrue(recoveredMusic, "Evicted active player must idle and schedule a follow-up poll")
        XCTAssertEqual(postPollUpdates.first?.isPlaying, false)
        XCTAssertNil(postPollUpdates.first?.track)
    }

    @MainActor
    func testNativeIdlePublishesImmediatelyBeforeSlowBrowserFallbackPoll() async {
        let sep = "\u{1F}"
        let playing = ["SPOTIFY", "playing", "spotify:track:before-browser", "Song", "Artist", "Album", "200000", "12.0", ""].joined(separator: sep)
        let nativeResponseBox = MonitorLockedBox<String?>(playing)
        let browserGate = DispatchSemaphore(value: 0)
        let browserEntered = expectation(description: "Browser fallback poll started and blocked")

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client", "com.google.Chrome"] },
            executeNativeScript: { nativeResponseBox.withLock { $0 } },
            pollBrowser: { _, _ in
                browserEntered.fulfill()
                browserGate.wait()
                return nil
            },
            executeTransportScript: { _ in }
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.poll()
        let becamePlaying = await waitUntil { updates.last?.isPlaying == true && !monitor.isPolling }
        XCTAssertTrue(becamePlaying)

        updates.removeAll()
        nativeResponseBox.withLock { $0 = "IDLE" }
        monitor.poll()
        await fulfillment(of: [browserEntered], timeout: 2.0)

        let publishedIdleEarly = await waitUntil { updates.last?.isPlaying == false && updates.last?.track == nil }
        XCTAssertTrue(publishedIdleEarly, "Native idle must be published before waiting on synchronous pollBrowser()")
        XCTAssertTrue(monitor.isPolling, "Browser fallback poll should still be in flight when native idle arrives")

        browserGate.signal()
        let settled = await waitUntil { !monitor.isPolling }
        XCTAssertTrue(settled)
        XCTAssertEqual(updates.count, 1, "Completing an idle browser fallback after early native idle must not emit a duplicate idle snapshot")
    }

    @MainActor
    func testPlayerStateNotificationPausedAndStoppedImmediatelyIdleAndDropInFlightPoll() async {
        let sep = "\u{1F}"
        let spotifyPlaying = ["SPOTIFY", "playing", "spotify:track:zoom-pause", "Song", "Artist", "Album", "200000", "30.0", ""].joined(separator: sep)
        let nativePayloadBox = MonitorLockedBox<String?>(spotifyPlaying)
        let callCountBox = MonitorLockedBox(0)
        let stalePollGate = DispatchSemaphore(value: 0)
        let stalePollEntered = expectation(description: "Pre-pause Spotify poll in flight")

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client", "com.apple.Music"] },
            executeNativeScript: {
                let call = callCountBox.withLock { value -> Int in
                    value += 1
                    return value
                }
                if call == 2 {
                    stalePollEntered.fulfill()
                    stalePollGate.wait()
                    return spotifyPlaying
                }
                return nativePayloadBox.withLock { $0 }
            },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.start(browserMusicEnabled: false)
        defer { monitor.stop() }

        let playingReady = await waitUntil { updates.last?.isPlaying == true && !monitor.isPolling }
        XCTAssertTrue(playingReady)

        monitor.poll()
        await fulfillment(of: [stalePollEntered], timeout: 2.0)

        updates.removeAll()
        nativePayloadBox.withLock { $0 = "IDLE" }
        monitor.handlePlayerStateNotification(bundleId: "com.spotify.client", playerState: "Paused")

        XCTAssertEqual(updates.count, 1, "Paused notification must immediately publish idle without waiting on scriptQueue")
        XCTAssertEqual(updates.first?.isPlaying, false)
        XCTAssertNil(updates.first?.track)
        XCTAssertNil(monitor.interpolationTimer)

        stalePollGate.signal()
        let settledAfterPause = await waitUntil { callCountBox.withLock { $0 >= 3 } && !monitor.isPolling }
        XCTAssertTrue(settledAfterPause)
        XCTAssertTrue(
            updates.allSatisfy { !$0.isPlaying && $0.track == nil },
            "Stale pre-pause poll must never overwrite idle back to playing"
        )

        nativePayloadBox.withLock { $0 = spotifyPlaying }
        monitor.handlePlayerStateNotification(bundleId: "com.spotify.client", playerState: "Playing")
        let resumed = await waitUntil { updates.last?.isPlaying == true && !monitor.isPolling }
        XCTAssertTrue(resumed)

        let musicPlaying = ["MUSIC", "playing", "music:ABC", "Track", "Artist", "Album", "210", "15.0", ""].joined(separator: sep)
        nativePayloadBox.withLock { $0 = musicPlaying }
        monitor.poll()
        let musicReady = await waitUntil { updates.last?.track?.id == "music:ABC" && !monitor.isPolling }
        XCTAssertTrue(musicReady)

        updates.removeAll()
        monitor.handlePlayerStateNotification(bundleId: "com.spotify.client", playerState: "Paused")
        let afterSpotifyPause = await waitUntil { !updates.isEmpty && !monitor.isPolling }
        XCTAssertTrue(afterSpotifyPause)
        XCTAssertTrue(
            updates.allSatisfy { $0.track?.id == "music:ABC" && $0.isPlaying },
            "Spotify pausing must not clear active Apple Music playback"
        )

        updates.removeAll()
        nativePayloadBox.withLock { $0 = "IDLE" }
        monitor.handlePlayerStateNotification(bundleId: "com.apple.Music", playerState: "Stopped")
        XCTAssertEqual(updates.first?.isPlaying, false)
        XCTAssertNil(updates.first?.track)
    }

    @MainActor
    func testInterpolationCapsAtTrackDurationAndStopsWhenStale() async {
        let track = TrackInfo(id: "spotify:track:cap", title: "Song", artist: "Artist", album: "Album", duration: 180, artworkURL: nil)
        let finiteSnap = PlaybackSnapshot(isRunning: true, isPlaying: true, track: track, position: 178.0)
        XCTAssertEqual(finiteSnap.position(after: 5.0), 180.0, accuracy: 0.001, "Position must not advance past track duration")

        let unknownDurationTrack = TrackInfo(id: "spotify:track:live", title: "Stream", artist: "Artist", album: "", duration: 0, artworkURL: nil)
        let unknownSnap = PlaybackSnapshot(isRunning: true, isPlaying: true, track: unknownDurationTrack, position: 10.0)
        XCTAssertEqual(
            unknownSnap.position(after: 60.0),
            10.0 + SpotifyMonitor.maxInterpolationStaleness,
            accuracy: 0.001,
            "Position must cap elapsed interpolation at maxInterpolationStaleness"
        )

        let baseTime = PlaybackClock.now()
        let clockBox = MonitorLockedBox(baseTime)
        let sep = "\u{1F}"
        let playing = ["SPOTIFY", "playing", "spotify:track:cap", "Song", "Artist", "Album", "180000", "178.0", ""].joined(separator: sep)
        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: { playing },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            now: { clockBox.withLock { $0 } },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.start(browserMusicEnabled: false)
        defer { monitor.stop() }
        let polled = await waitUntil { updates.last?.isPlaying == true && !monitor.isPolling }
        XCTAssertTrue(polled)
        XCTAssertNotNil(monitor.interpolationTimer, "Playing monitor must schedule an interpolation timer before staleness check")

        clockBox.withLock { $0 = baseTime.addingTimeInterval(4.0) }
        monitor.emitInterpolated()
        XCTAssertEqual(updates.last?.isPlaying, true)
        XCTAssertEqual(updates.last?.position ?? -1, 180.0, accuracy: 0.001)

        clockBox.withLock { $0 = baseTime.addingTimeInterval(SpotifyMonitor.maxInterpolationStaleness) }
        monitor.emitInterpolated()
        XCTAssertEqual(updates.last?.isPlaying, false)
        XCTAssertNil(updates.last?.track)
        XCTAssertNil(monitor.interpolationTimer)
    }

    @MainActor
    func testUpdateInterpolationTimerClampsBoundaryAndNilToRemainingStaleness() async throws {
        let baseTime = PlaybackClock.now()
        let clockBox = MonitorLockedBox(baseTime)
        let sep = "\u{1F}"
        let playing = ["SPOTIFY", "playing", "spotify:track:clamp", "Song", "Artist", "Album", "240000", "30.0", ""].joined(separator: sep)
        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: { playing },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            now: { clockBox.withLock { $0 } },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        var nextBoundaryDelta: TimeInterval? = 60.0
        monitor.nextLineBoundaryInterval = { nextBoundaryDelta }

        monitor.start(browserMusicEnabled: false)
        defer { monitor.stop() }
        let polled = await waitUntil { updates.last?.isPlaying == true && !monitor.isPolling }
        XCTAssertTrue(polled)

        let clampedTimer = try XCTUnwrap(monitor.interpolationTimer)
        XCTAssertEqual(
            clampedTimer.fireDate.timeIntervalSinceNow,
            SpotifyMonitor.maxInterpolationStaleness,
            accuracy: 0.5,
            "One-shot interpolation timer must clamp distant line boundaries to maxInterpolationStaleness"
        )

        clockBox.withLock { $0 = baseTime.addingTimeInterval(6.0) }
        monitor.refreshInterpolationTimer()
        let narrowedTimer = try XCTUnwrap(monitor.interpolationTimer)
        XCTAssertEqual(
            narrowedTimer.fireDate.timeIntervalSinceNow,
            SpotifyMonitor.maxInterpolationStaleness - 6.0,
            accuracy: 0.5,
            "One-shot interpolation timer must clamp to remaining staleness since lastPollInstant"
        )

        nextBoundaryDelta = nil
        clockBox.withLock { $0 = baseTime.addingTimeInterval(7.5) }
        monitor.refreshInterpolationTimer()
        let nilBoundaryTimer = try XCTUnwrap(monitor.interpolationTimer)
        XCTAssertEqual(
            nilBoundaryTimer.fireDate.timeIntervalSinceNow,
            SpotifyMonitor.maxInterpolationStaleness - 7.5,
            accuracy: 0.5,
            "Nil next-line boundary must still schedule a staleness check timer"
        )

        nextBoundaryDelta = 1.0
        monitor.refreshInterpolationTimer()
        let shortBoundaryTimer = try XCTUnwrap(monitor.interpolationTimer)
        XCTAssertEqual(
            shortBoundaryTimer.fireDate.timeIntervalSinceNow,
            1.0,
            accuracy: 0.5,
            "Line boundaries sooner than remaining staleness must not be delayed"
        )
    }

    @MainActor
    func testStalledNativePositionTransitionsToIdleWithoutFalsePositives() async {
        let sep = "\u{1F}"
        func payload(trackId: String = "spotify:track:stall", position: Double) -> String {
            ["SPOTIFY", "playing", trackId, "Song", "Artist", "Album", "240000", String(format: "%.2f", position), ""].joined(separator: sep)
        }

        let baseTime = PlaybackClock.now()
        let clockBox = MonitorLockedBox(baseTime)
        let rawBox = MonitorLockedBox<String?>(payload(position: 42.0))
        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: { rawBox.withLock { $0 } },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            now: { clockBox.withLock { $0 } }
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        func pollAt(_ t: TimeInterval, trackId: String = "spotify:track:stall", position: Double) async -> PlaybackSnapshot? {
            let countBefore = updates.count
            clockBox.withLock { $0 = baseTime.addingTimeInterval(t) }
            rawBox.withLock { $0 = payload(trackId: trackId, position: position) }
            monitor.poll()
            let done = await waitUntil { updates.count > countBefore && !monitor.isPolling }
            XCTAssertTrue(done)
            return updates.last
        }

        for t in [0.0, 0.2, 0.4, 3.0] {
            let snap = await pollAt(t, position: 42.0)
            XCTAssertEqual(snap?.isPlaying, true)
        }

        let stalled = await pollAt(6.0, position: 42.0)
        XCTAssertEqual(stalled?.isPlaying, false)
        XCTAssertNil(stalled?.track)

        let stillStalled = await pollAt(11.0, position: 42.0)
        XCTAssertEqual(stillStalled?.isPlaying, false)
        XCTAssertNil(stillStalled?.track)

        monitor.handlePlayerStateNotification(bundleId: "com.spotify.client", playerState: "Paused")
        let resumedAtSamePos = await pollAt(12.0, position: 42.0)
        XCTAssertEqual(resumedAtSamePos?.isPlaying, true)
        XCTAssertEqual(resumedAtSamePos?.position ?? -1, 42.0, accuracy: 0.001)

        let resumed = await pollAt(14.0, position: 44.5)
        XCTAssertEqual(resumed?.isPlaying, true)
        XCTAssertEqual(resumed?.position ?? -1, 44.5, accuracy: 0.001)

        let changedTrack = await pollAt(20.0, trackId: "spotify:track:next", position: 44.5)
        XCTAssertEqual(changedTrack?.isPlaying, true)
        XCTAssertEqual(changedTrack?.track?.id, "spotify:track:next")

        let soughtBack = await pollAt(26.0, trackId: "spotify:track:next", position: 10.0)
        XCTAssertEqual(soughtBack?.isPlaying, true)
        XCTAssertEqual(soughtBack?.position ?? -1, 10.0, accuracy: 0.001)
    }

    @MainActor
    func testStalledNativePlaybackFallsBackToBrowserAndResumesWhenNativeAdvances() async {
        let sep = "\u{1F}"
        func nativePayload(position: Double) -> String {
            ["SPOTIFY", "playing", "spotify:track:stalled-bg", "Song", "Artist", "Album", "240000", String(format: "%.2f", position), ""].joined(separator: sep)
        }
        let browserTrack = TrackInfo(
            id: "browser:music.youtube.com:Fallback|Artist|v:fb1",
            title: "Fallback",
            artist: "Artist",
            album: "",
            duration: 200,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )

        let baseTime = PlaybackClock.now()
        let clockBox = MonitorLockedBox(baseTime)
        let nativeRawBox = MonitorLockedBox<String?>(nativePayload(position: 30.0))
        let browserPlayingBox = MonitorLockedBox(true)
        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client", "com.google.Chrome"] },
            executeNativeScript: { nativeRawBox.withLock { $0 } },
            pollBrowser: { _, _ in
                guard browserPlayingBox.withLock({ $0 }) else { return nil }
                return PlaybackSnapshot(
                    isRunning: true,
                    isPlaying: true,
                    track: browserTrack,
                    position: 15.0,
                    sampledAt: clockBox.withLock { $0 }
                )
            },
            executeTransportScript: { _ in },
            now: { clockBox.withLock { $0 } },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.start(browserMusicEnabled: true)
        defer { monitor.stop() }
        let initialPlaying = await waitUntil { updates.last?.track?.id == "spotify:track:stalled-bg" && !monitor.isPolling }
        XCTAssertTrue(initialPlaying)

        clockBox.withLock { $0 = baseTime.addingTimeInterval(2.0) }
        let beforeSecond = updates.count
        monitor.poll()
        let secondDone = await waitUntil { updates.count > beforeSecond && !monitor.isPolling }
        XCTAssertTrue(secondDone)
        XCTAssertEqual(updates.last?.track?.id, "spotify:track:stalled-bg")

        updates.removeAll()
        clockBox.withLock { $0 = baseTime.addingTimeInterval(6.0) }
        monitor.poll()
        let fellBackToBrowser = await waitUntil { updates.last?.track?.id == browserTrack.id && !monitor.isPolling }
        XCTAssertTrue(fellBackToBrowser, "Stalled native player must allow browser fallback")
        XCTAssertEqual(updates.first?.isPlaying, false, "Stall detection must publish native idle immediately before browser fallback")

        clockBox.withLock { $0 = baseTime.addingTimeInterval(9.0) }
        nativeRawBox.withLock { $0 = nativePayload(position: 33.5) }
        monitor.poll()
        let nativeResumed = await waitUntil { updates.last?.track?.id == "spotify:track:stalled-bg" && !monitor.isPolling }
        XCTAssertTrue(nativeResumed, "Advancing native position must immediately reclaim priority from browser fallback")
        XCTAssertEqual(updates.last?.position ?? -1, 33.5, accuracy: 0.001)
    }

    @MainActor
    func testExpiredSamplesAndPreExpiryPollsCannotRestorePlaybackAfterStalenessTimeout() async {
        let sep = "\u{1F}"
        let playing = ["SPOTIFY", "playing", "spotify:track:late", "Song", "Artist", "Album", "240000", "40.0", ""].joined(separator: sep)
        let baseTime = PlaybackClock.now()
        let clockBox = MonitorLockedBox(baseTime)
        let callCountBox = MonitorLockedBox(0)
        let latePollGate = DispatchSemaphore(value: 0)
        let latePollEntered = expectation(description: "Pre-expiry poll blocked in scriptQueue")

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: {
                let call = callCountBox.withLock { value -> Int in
                    value += 1
                    return value
                }
                if call == 2 {
                    latePollEntered.fulfill()
                    latePollGate.wait()
                    return playing
                }
                if call >= 3 {
                    return "IDLE"
                }
                return playing
            },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            now: { clockBox.withLock { $0 } },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.start(browserMusicEnabled: false)
        defer { monitor.stop() }
        let playingReady = await waitUntil { updates.last?.isPlaying == true && !monitor.isPolling }
        XCTAssertTrue(playingReady)

        clockBox.withLock { $0 = baseTime.addingTimeInterval(1.0) }
        monitor.poll()
        await fulfillment(of: [latePollEntered], timeout: 2.0)

        updates.removeAll()
        clockBox.withLock { $0 = baseTime.addingTimeInterval(SpotifyMonitor.maxInterpolationStaleness) }
        monitor.emitInterpolated()
        XCTAssertEqual(updates.first?.isPlaying, false)
        XCTAssertNil(updates.first?.track)

        latePollGate.signal()
        let settled = await waitUntil { callCountBox.withLock { $0 >= 3 } && !monitor.isPolling }
        XCTAssertTrue(settled)
        XCTAssertTrue(
            updates.allSatisfy { !$0.isPlaying && $0.track == nil },
            "Pre-expiry native poll must never restart lyrics after staleness expiry"
        )

        let browserTrack = TrackInfo(
            id: "browser:music.youtube.com:Old|Artist|v:old",
            title: "Old",
            artist: "Artist",
            album: "",
            duration: 200,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )
        let browserBaseTime = PlaybackClock.now()
        let expiredBrowserClock = MonitorLockedBox(browserBaseTime)
        let browserDeps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.google.Chrome"] },
            executeNativeScript: { "IDLE" },
            pollBrowser: { _, _ in
                PlaybackSnapshot(
                    isRunning: true,
                    isPlaying: true,
                    track: browserTrack,
                    position: 10.0,
                    sampledAt: browserBaseTime.addingTimeInterval(-SpotifyMonitor.maxInterpolationStaleness - 1.0)
                )
            },
            executeTransportScript: { _ in },
            now: { expiredBrowserClock.withLock { $0 } },
            observeSystemNotifications: false
        )
        let browserMonitor = SpotifyMonitor(dependencies: browserDeps)
        var browserUpdates: [PlaybackSnapshot] = []
        browserMonitor.onUpdate = { browserUpdates.append($0) }
        browserMonitor.poll()
        let browserSettled = await waitUntil { !browserMonitor.isPolling }
        XCTAssertTrue(browserSettled)
        XCTAssertTrue(
            browserUpdates.allSatisfy { !$0.isPlaying && $0.track == nil },
            "Expired browser snapshot must not publish playing"
        )
    }

    @MainActor
    func testMalformedNativeScriptOutputClearsPlayingState() async {
        let sep = "\u{1F}"
        let playing = ["SPOTIFY", "playing", "spotify:track:ok", "Song", "Artist", "Album", "200000", "20.0", ""].joined(separator: sep)
        let rawBox = MonitorLockedBox<String?>(playing)
        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: { rawBox.withLock { $0 } },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in }
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.poll()
        let becamePlaying = await waitUntil { updates.last?.isPlaying == true && !monitor.isPolling }
        XCTAssertTrue(becamePlaying)

        rawBox.withLock { $0 = "SPOTIFY\(sep)playing" }
        let beforeMalformed = updates.count
        monitor.poll()
        let cleared = await waitUntil { updates.count > beforeMalformed && !monitor.isPolling }
        XCTAssertTrue(cleared)
        XCTAssertEqual(updates.last?.isRunning, false)
        XCTAssertEqual(updates.last?.isPlaying, false)
        XCTAssertNil(updates.last?.track)

        for (rawPos, expected) in [("12,5", 12.5), ("0", 0.0)] {
            rawBox.withLock {
                $0 = ["SPOTIFY", "playing", "spotify:track:ok", "Song", "Artist", "Album", "200000", rawPos, ""].joined(separator: sep)
            }
            let before = updates.count
            monitor.poll()
            let done = await waitUntil { updates.count > before && !monitor.isPolling }
            XCTAssertTrue(done)
            XCTAssertEqual(updates.last?.isPlaying, true)
            XCTAssertEqual(updates.last?.position ?? -1, expected, accuracy: 0.001)
        }

        for badPos in ["not-a-position", "-5.0", "nan", "inf"] {
            rawBox.withLock { $0 = playing }
            let beforeReset = updates.count
            monitor.poll()
            let resetDone = await waitUntil { updates.count > beforeReset && !monitor.isPolling }
            XCTAssertTrue(resetDone)
            XCTAssertEqual(updates.last?.isPlaying, true)

            rawBox.withLock {
                $0 = ["SPOTIFY", "playing", "spotify:track:ok", "Song", "Artist", "Album", "200000", badPos, ""].joined(separator: sep)
            }
            let beforeBad = updates.count
            monitor.poll()
            let badCleared = await waitUntil { updates.count > beforeBad && !monitor.isPolling }
            XCTAssertTrue(badCleared)
            XCTAssertEqual(updates.last?.isPlaying, false, "Invalid playing position '\(badPos)' must clear playback")
            XCTAssertNil(updates.last?.track)
        }
    }

    func testNativeAndBrowserAppleScriptsIncludeShortTimeout() throws {
        let nativeScript = SpotifyMonitor.nativePlayerScriptSource(playerBlocks: [#"return "SPOTIFY""#])
        XCTAssertTrue(nativeScript.contains("with timeout of 2 seconds"))

        let tab = BrowserTabDescriptor(windowIndex: 1, tabIndex: 2, url: "https://music.youtube.com/watch?v=abc")
        let targets = BrowserMediaMonitor.browsers.filter {
            $0.bundleId == "com.google.Chrome" || $0.bundleId == "com.apple.Safari"
        }
        XCTAssertEqual(targets.count, 2)

        for browser in targets {
            let listTabsScript = BrowserMediaMonitor.listTabsScriptSource(for: browser)
            XCTAssertTrue(
                listTabsScript.contains("-1712"),
                "listTabsScriptSource for \(browser.appName) must bail out on AppleEvent timeout (-1712) instead of falling back to per-tab queries"
            )
            let scripts: [String] = try [
                listTabsScript,
                BrowserMediaMonitor.probeScriptSource(for: browser, tab: tab, includeYouTubeVideos: true),
                XCTUnwrap(BrowserMediaMonitor.commandScriptSource(for: .playPause, browser: browser, tab: tab)),
                BrowserMediaMonitor.chapterSkipScriptSource(
                    plan: BrowserMediaMonitor.ChapterSkipPlan(target: 180, currentStart: 0, currentEnd: 180),
                    browser: browser,
                    tab: tab,
                    expectedURL: tab.url
                ),
            ]
            for source in scripts {
                XCTAssertTrue(source.contains("with timeout of 2 seconds"), "Missing timeout guard in script for \(browser.appName)")
            }
        }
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
