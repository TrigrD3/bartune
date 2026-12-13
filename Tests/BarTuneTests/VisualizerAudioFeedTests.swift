import AppKit
@testable import BarTune
import CoreAudio
import SwiftUI
import XCTest

@MainActor
final class VisualizerAudioFeedTests: XCTestCase {
    private let spotify: Set<String> = ["com.spotify.client"]
    private let music: Set<String> = ["com.apple.Music"]
    private let permissionDenied = ProcessTapCaptureError.tapCreationFailed(kAudioDevicePermissionsError)

    private func makeState(motion: VisualizerMotion = .reactsToMusic, trackId: String = "spotify:track:a") -> LyricsState {
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.visualizerMotion = motion
        play(trackId, in: state)
        return state
    }

    private func play(_ trackId: String, in state: LyricsState) {
        state.setTrack(TrackInfo(id: trackId, title: "T", artist: "A", album: "", duration: 200, artworkURL: nil), lyrics: [])
        state.updatePlayback(isPlaying: true, position: 1)
    }

    private func makeFeed(
        _ state: LyricsState,
        _ capture: FakeVisualizerCapture,
        center: NotificationCenter = NotificationCenter(),
        reduceMotion: @escaping () -> Bool = { false },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(60)) }
    ) -> VisualizerAudioFeed {
        VisualizerAudioFeed(
            state: state,
            capture: capture,
            reduceMotion: reduceMotion,
            workspaceNotificationCenter: center,
            noAudioTimeout: .seconds(4),
            sleep: sleep
        )
    }

    private func loudFrame(at uptime: Double = ProcessInfo.processInfo.systemUptime) -> VisualizerFrame {
        VisualizerFrame(
            uptime: uptime,
            levels: VisualizerLevels(bands: Array(repeating: 1, count: VisualizerLevels.bandCount), loudness: 1, pulse: 0),
            isAudible: true
        )
    }

    // MARK: - When to listen

    func testListensOnlyWhenReactsToMusicIsShownAnimatedAndPlaying() {
        let base = VisualizerCaptureConditions(
            motion: .reactsToMusic,
            showsVisualizer: true,
            animates: true,
            lyricsShown: true,
            isPlaying: true,
            reduceMotion: false,
            playerTargets: spotify
        )
        XCTAssertEqual(base.captureTargets, spotify)
        let blocked: [(String, (inout VisualizerCaptureConditions) -> Void)] = [
            ("Animated", { $0.motion = .animated }),
            ("visualizer hidden", { $0.showsVisualizer = false }),
            ("not animated", { $0.animates = false }),
            ("lyrics hidden", { $0.lyricsShown = false }),
            ("paused", { $0.isPlaying = false }),
            ("Reduce Motion", { $0.reduceMotion = true }),
            ("no player", { $0.playerTargets = [] }),
        ]
        for (name, change) in blocked {
            var conditions = base
            change(&conditions)
            XCTAssertEqual(conditions.captureTargets, [], name)
        }
    }

    /// Applies the latest state at once instead of waiting for the change to arrive through Combine.
    private func apply(_ feed: VisualizerAudioFeed) async {
        feed.evaluate()
        await feed.settled()
    }

    func testFeedListensToThePlayersAudioAndGoesLiveOnTheFirstSound() async throws {
        let state = makeState()
        let capture = FakeVisualizerCapture()
        let feed = makeFeed(state, capture)
        // A second evaluation while the first start runs never starts a second capture.
        feed.start()
        await apply(feed)

        XCTAssertEqual(capture.starts, [spotify])
        XCTAssertEqual(state.visualizerAudioStatus, .waiting)
        XCTAssertFalse(state.visualizerDrawsLiveLevels)
        let handlers = try XCTUnwrap(capture.handlers)
        handlers.onFrames([loudFrame()])
        handlers.onFirstAudible()
        await waitUntil { state.visualizerAudioStatus == .live }
        XCTAssertEqual(state.systemAudioCapturePermission, .granted)
        XCTAssertTrue(state.visualizerDrawsLiveLevels)
        XCTAssertEqual(state.visualizerLevels.levels(at: ProcessInfo.processInfo.systemUptime)?.loudness, 1)
    }

    func testPausingStopsListeningClearsLevelsAndStatus() async throws {
        let state = makeState()
        let capture = FakeVisualizerCapture()
        let feed = makeFeed(state, capture)
        feed.start()
        await feed.settled()
        try XCTUnwrap(capture.handlers).onFrames([loudFrame()])
        try XCTUnwrap(capture.handlers).onFirstAudible()
        await waitUntil { state.visualizerAudioStatus == .live }

        state.updatePlayback(isPlaying: false, position: 2)
        await apply(feed)
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertEqual(capture.starts.count, 1)
        XCTAssertEqual(state.visualizerAudioStatus, .off)
        XCTAssertNil(state.visualizerLevels.levels(at: ProcessInfo.processInfo.systemUptime))

        state.updatePlayback(isPlaying: true, position: 2)
        await apply(feed)
        XCTAssertEqual(capture.starts.count, 2)
    }

    func testNextTrackOnTheSamePlayerKeepsListeningButAnotherPlayerMovesTheTap() async {
        let state = makeState()
        let capture = FakeVisualizerCapture()
        let feed = makeFeed(state, capture)
        feed.start()
        await feed.settled()

        play("spotify:track:b", in: state)
        await apply(feed)
        XCTAssertEqual(capture.starts, [spotify])
        XCTAssertEqual(capture.stopCount, 0)

        play("music:track:c", in: state)
        await apply(feed)
        XCTAssertEqual(capture.starts, [spotify, music])
        XCTAssertEqual(capture.stopCount, 1)
    }

    func testReduceMotionNotificationAndAnimatedStopListening() async {
        let state = makeState()
        let capture = FakeVisualizerCapture()
        let center = NotificationCenter()
        var reduceMotion = false
        let feed = makeFeed(state, capture, center: center, reduceMotion: { reduceMotion })
        feed.start()
        await feed.settled()

        // The system notification reaches the feed on its own.
        reduceMotion = true
        center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        await waitUntil { capture.stopCount == 1 }

        reduceMotion = false
        await apply(feed)
        XCTAssertEqual(capture.starts.count, 2)

        state.visualizerMotion = .animated
        await apply(feed)
        XCTAssertEqual(capture.stopCount, 2)
        XCTAssertEqual(state.visualizerAudioStatus, .off)
    }

    func testStoppingTheFeedReleasesTheCaptureAndIgnoresLaterChanges() async {
        let state = makeState()
        let capture = FakeVisualizerCapture()
        let feed = makeFeed(state, capture)
        feed.start()
        await feed.settled()

        feed.stop()
        await feed.settled()
        XCTAssertEqual(capture.stopCount, 1)
        state.updatePlayback(isPlaying: false, position: 2)
        state.updatePlayback(isPlaying: true, position: 2)
        await assertStaysTrue(for: .milliseconds(100)) { capture.starts.count == 1 }
    }

    func testUnchangedStatusIsNotRewrittenSoTheOverlayIsNotRedrawn() async {
        let state = makeState(motion: .animated)
        let capture = FakeVisualizerCapture()
        let feed = makeFeed(state, capture)
        feed.start()
        var redraws = 0
        let subscription = state.objectWillChange.sink { redraws += 1 }
        defer { subscription.cancel() }
        for _ in 0..<3 {
            feed.evaluate()
        }
        await assertStaysTrue(for: .milliseconds(50)) { redraws == 0 }
        XCTAssertEqual(state.visualizerAudioStatus, .off)
    }

    func testAppDelegateRunsTheVisualizerFeedWithPlaybackMonitoring() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneVisualizerWiring-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.visualizerMotion = .reactsToMusic
        let fixture = DebugPlaybackFixture(title: "T", artist: "A", album: nil, duration: 200, position: 5, lrc: "")
        let fetcher = LyricsFetcher(diskCache: LyricsDiskCache(directory: tempDir, maxEntries: 10)) { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
            return (Data(), response)
        }
        let capture = FakeVisualizerCapture()
        let delegate = AppDelegate(
            state: state,
            spotifyMonitor: SpotifyMonitor(dependencies: fixture.monitorDependencies()),
            lyricsFetcher: fetcher,
            audioSyncManager: AudioSyncManager(state: state, cache: AudioSyncedLyricsCache(directory: tempDir)),
            makeVisualizerFeed: { VisualizerAudioFeed(state: $0, capture: capture, reduceMotion: { false }) }
        )

        // The fixture monitor's first poll runs on its own schedule.
        delegate.startPlaybackMonitoring()
        await waitUntil(timeout: .seconds(3)) { !capture.starts.isEmpty }
        XCTAssertEqual(capture.starts.first, spotify)
        delegate.stopPlaybackMonitoring()
        await waitUntil { capture.stopCount > 0 }
        await delegate.waitForPendingFetch()
    }

    // MARK: - Failures and fallback

    func testRefusedPermissionShowsDeniedAndWaitsForAnotherPlayerBeforeRetrying() async {
        let state = makeState()
        let capture = FakeVisualizerCapture()
        capture.startError = permissionDenied
        let feed = makeFeed(state, capture)
        feed.start()
        await feed.settled()

        XCTAssertEqual(state.visualizerAudioStatus, .denied)
        XCTAssertEqual(state.systemAudioCapturePermission, .denied)
        XCTAssertFalse(state.visualizerDrawsLiveLevels)
        await apply(feed)
        XCTAssertEqual(capture.starts.count, 1)

        // The problem stays on screen while paused, until the user changes something.
        state.updatePlayback(isPlaying: false, position: 2)
        await apply(feed)
        XCTAssertEqual(state.visualizerAudioStatus, .denied)

        capture.startError = nil
        play("music:track:c", in: state)
        await apply(feed)
        XCTAssertEqual(capture.starts, [spotify, music])
        XCTAssertEqual(state.visualizerAudioStatus, .waiting)

        state.visualizerMotion = .animated
        await apply(feed)
        XCTAssertEqual(state.visualizerAudioStatus, .off)
    }

    func testCaptureLostLaterShowsUnavailableAndIsNotRestarted() async throws {
        let state = makeState()
        let capture = FakeVisualizerCapture()
        let feed = makeFeed(state, capture)
        feed.start()
        await feed.settled()

        let failure = ProcessTapCaptureError.aggregateDeviceCreationFailed(-1)
        try XCTUnwrap(capture.handlers).onFailure(failure)
        await waitUntil { state.visualizerAudioStatus == .unavailable(failure.localizedDescription) }
        XCTAssertNotEqual(state.systemAudioCapturePermission, .denied)
        await apply(feed)
        XCTAssertEqual(capture.starts.count, 1)
        XCTAssertEqual(capture.stopCount, 0)
    }

    func testSilenceFallsBackToTheLoopAndSoundBringsTheMusicBack() async throws {
        let state = makeState()
        let capture = FakeVisualizerCapture()
        let feed = makeFeed(state, capture, sleep: { _ in })
        feed.start()
        await feed.settled()

        await waitUntil { state.visualizerAudioStatus == .noAudio }
        XCTAssertFalse(state.visualizerDrawsLiveLevels)
        try XCTUnwrap(capture.handlers).onFirstAudible()
        await waitUntil { state.visualizerAudioStatus == .live }
    }

    func testCallbacksFromAStoppedCaptureChangeNothing() async throws {
        let state = makeState()
        let capture = FakeVisualizerCapture()
        let feed = makeFeed(state, capture)
        feed.start()
        await feed.settled()
        let stale = try XCTUnwrap(capture.handlers)

        state.updatePlayback(isPlaying: false, position: 2)
        await apply(feed)
        XCTAssertEqual(capture.stopCount, 1)
        stale.onFirstAudible()
        await assertStaysTrue(for: .milliseconds(100)) { state.visualizerAudioStatus == .off }

        state.updatePlayback(isPlaying: true, position: 2)
        await apply(feed)
        XCTAssertEqual(capture.starts.count, 2)
        XCTAssertEqual(state.visualizerAudioStatus, .waiting)
        stale.onFailure(permissionDenied)
        stale.onFirstAudible()
        await assertStaysTrue(for: .milliseconds(100)) { state.visualizerAudioStatus == .waiting }
    }

    // MARK: - Meter sink and shared tap

    private func makeHandlers(_ record: SinkRecord) -> VisualizerCaptureHandlers {
        VisualizerCaptureHandlers(
            onFrames: { record.add(frames: $0) },
            onFirstAudible: { record.heard() },
            onFailure: { _ in record.failed() }
        )
    }

    private func toneBuffer(samples: Int, amplitude: Float = 0.4) -> ProcessTapAudioBuffer {
        let step: Double = 2 * Double.pi * 220 / 48000
        let tone = (0..<samples).map { index -> Float in amplitude * Float(sin(step * Double(index))) }
        return ProcessTapAudioBuffer(channels: [tone, tone], hostTimeNanos: nil)
    }

    func testMeterSinkReportsFramesAndTheFirstSoundOnceUntilRetired() throws {
        let record = SinkRecord()
        let sink = try XCTUnwrap(VisualizerMeterSink(sampleRate: 48000, handlers: makeHandlers(record)))
        sink.receive(toneBuffer(samples: 500))
        XCTAssertEqual(record.frameCount, 0)
        XCTAssertEqual(record.onFramesCalls, 0)

        sink.receive(toneBuffer(samples: 2048))
        sink.receive(toneBuffer(samples: 2048))
        XCTAssertEqual(record.frameCount, 4)
        XCTAssertEqual(record.heardCount, 1)

        sink.retire()
        sink.receive(toneBuffer(samples: 2048))
        XCTAssertEqual(record.frameCount, 4)
        XCTAssertNil(VisualizerMeterSink(sampleRate: 4000, handlers: makeHandlers(record)))
    }

    func testMeterSinkHearingOnlySilenceNeverReportsSound() throws {
        let record = SinkRecord()
        let sink = try XCTUnwrap(VisualizerMeterSink(sampleRate: 48000, handlers: makeHandlers(record)))
        sink.receive(ProcessTapAudioBuffer(channels: [], hostTimeNanos: nil))
        sink.receive(toneBuffer(samples: 4096, amplitude: 0))
        XCTAssertEqual(record.frameCount, 4)
        XCTAssertEqual(record.heardCount, 0)
    }

    func testProcessTapCaptureAnalyzesTheSharedTapAndStopsIt() async throws {
        let backend = MockProcessTapBackend(
            processes: [AudioProcessSnapshot(objectID: 42, pid: 1000, bundleIdentifier: "com.spotify.client")],
            runningBundles: ["com.spotify.client"]
        )
        let capture = ProcessTapVisualizerCapture(hub: ProcessTapHub(backend: backend, rebuildDebounceSeconds: 0, excludedPID: 99999))
        let record = SinkRecord()
        try await capture.start(targetBundleIds: spotify, handlers: makeHandlers(record))
        XCTAssertEqual(backend.snapshot.createdTapProcessIDs, [[42]])

        backend.emitBuffer(toneBuffer(samples: 2048))
        await waitUntil { record.frameCount == 2 && record.heardCount == 1 }

        let teardown = expectation(description: "Stopping the visualizer releases the tap")
        backend.fulfill(teardown, on: .tapDestroyed)
        capture.stop()
        await fulfillment(of: [teardown], timeout: 2)
    }

    // MARK: - Setting

    func testMotionDefaultsToAnimatedAndPersistsTheChoice() {
        let defaults = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: defaults)
        XCTAssertEqual(state.visualizerMotion, .animated)
        state.visualizerMotion = .reactsToMusic
        XCTAssertEqual(LyricsState(userDefaults: defaults).visualizerMotion, .reactsToMusic)
    }

    func testHeardPlayerSwitchesAnUnchosenMotionToReactsToMusic() {
        let defaults = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: defaults)
        state.systemAudioCapturePermission = .denied
        XCTAssertEqual(state.visualizerMotion, .animated)
        state.systemAudioCapturePermission = .granted
        XCTAssertEqual(state.visualizerMotion, .reactsToMusic)
        XCTAssertEqual(LyricsState(userDefaults: defaults).visualizerMotion, .reactsToMusic)
    }

    func testHeardPlayerKeepsAnExplicitAnimatedChoice() {
        let defaults = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: defaults)
        state.visualizerMotion = .animated
        state.systemAudioCapturePermission = .granted
        XCTAssertEqual(state.visualizerMotion, .animated)
    }

    func testLiveDrawingNeedsReactsToMusicAndSoundOrAKnownGrant() {
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.visualizerMotion = .animated
        state.visualizerAudioStatus = .live
        XCTAssertFalse(state.visualizerDrawsLiveLevels)

        state.visualizerMotion = .reactsToMusic
        XCTAssertTrue(state.visualizerDrawsLiveLevels)
        state.visualizerAudioStatus = .waiting
        XCTAssertFalse(state.visualizerDrawsLiveLevels)
        state.systemAudioCapturePermission = .granted
        XCTAssertTrue(state.visualizerDrawsLiveLevels)
        for status in [VisualizerAudioStatus.off, .noAudio, .denied, .unavailable("x")] {
            state.visualizerAudioStatus = status
            XCTAssertFalse(state.visualizerDrawsLiveLevels, "\(status)")
        }
    }

    func testStatusCopyPointsToPrivacySettingsOnlyForSilenceOrRefusal() {
        XCTAssertEqual(VisualizerAudioStatus.live.label, "Following the music")
        XCTAssertEqual(VisualizerAudioStatus.unavailable("No tap").label, "Can't listen: No tap")
        XCTAssertEqual(
            [VisualizerAudioStatus.off, .waiting, .live, .noAudio, .denied, .unavailable("x")].map(\.suggestsPrivacySettings),
            [false, false, false, true, true, false]
        )
        XCTAssertEqual(
            [VisualizerAudioStatus.off, .waiting, .live, .noAudio, .denied, .unavailable("x")].map(\.needsAttention),
            [false, false, false, true, true, true]
        )
        XCTAssertNotEqual(VisualizerMotion.animated.footer, VisualizerMotion.reactsToMusic.footer)
        XCTAssertTrue(
            AudioCapturePermissionInfo.resolve(processTapPermission: .unknown, audioSyncStatus: .idle).settingsURL
            .hasSuffix("Privacy_AudioCapture")
        )
    }

    func testStatusRowShowsOnlyForReactsToMusicWithThePrivacyButtonWhenItHelps() {
        func width(_ view: some View) -> CGFloat {
            NSHostingView(rootView: view.fixedSize()).fittingSize.width
        }
        XCTAssertEqual(NSHostingView(rootView: VisualizerStatusRow(status: nil)).fittingSize, .zero)
        XCTAssertGreaterThan(NSHostingView(rootView: VisualizerStatusRow(status: .live)).fittingSize.height, 0)

        // The row minus its label is wider by the button's width when the status points to Privacy & Security.
        let rowWithButton = width(VisualizerStatusRow(status: .noAudio)) - width(Text(VisualizerAudioStatus.noAudio.label))
        let plainRow = width(VisualizerStatusRow(status: .live)) - width(Text(VisualizerAudioStatus.live.label))
        XCTAssertGreaterThan(rowWithButton - plainRow, 60)
    }

    func testFixtureLevelsRepeatForTheSameMomentAndMoveOverTime() {
        let first = DebugPlaybackFixture.visualizerLevels(at: 3.25)
        XCTAssertEqual(first, DebugPlaybackFixture.visualizerLevels(at: 3.25))
        XCTAssertNotEqual(first, DebugPlaybackFixture.visualizerLevels(at: 3.6))
        for seconds in stride(from: 0.0, to: 10, by: 0.37) {
            let levels = DebugPlaybackFixture.visualizerLevels(at: seconds)
            XCTAssertEqual(levels.bands.count, VisualizerLevels.bandCount)
            XCTAssertTrue((levels.bands + [levels.loudness, levels.pulse, levels.beatPulse]).allSatisfy { (0...1).contains($0) })
        }
        XCTAssertEqual(DebugPlaybackFixture.visualizerLevels(at: 0.2).beatCount, 0)
        XCTAssertEqual(DebugPlaybackFixture.visualizerLevels(at: 0.6).beatCount, 1)
        XCTAssertEqual(DebugPlaybackFixture.visualizerLevels(at: 1.1).beatCount, 2)
    }

    func testFixtureCaptureFeedsLevelsWithoutATap() async {
        let capture = FixtureVisualizerCapture()
        let record = SinkRecord()
        try? await capture.start(targetBundleIds: spotify, handlers: makeHandlers(record))
        XCTAssertEqual(record.heardCount, 1)
        await waitUntil { record.frameCount >= 2 }
        capture.stop()
        let stopped = record.frameCount
        await assertStaysTrue(for: .milliseconds(150)) { record.frameCount == stopped }
    }
}

// MARK: - Renderer

@MainActor
final class EqualizerLayerHostViewTests: XCTestCase {
    private func makeView(style: VisualizerStyle, width: CGFloat = 20) -> EqualizerLayerHostView {
        EqualizerLayerHostView(frame: NSRect(x: 0, y: 0, width: width, height: 12))
    }

    private func props(
        _ style: VisualizerStyle,
        isPlaying: Bool = true,
        live: VisualizerLevelStore? = nil,
        width: CGFloat = 20
    ) -> CALayerEqualizerView {
        CALayerEqualizerView(
            isPlaying: isPlaying,
            tint: .systemOrange,
            style: style,
            width: width,
            reduceMotion: false,
            lowCPUMode: true,
            liveLevels: live,
            outputLatency: 0
        )
    }

    private func scaleY(_ layer: CALayer) -> CGFloat {
        layer.transform.m22
    }

    func testBarsLoopWhenAnimatedAndFollowTheLevelsWhenLive() throws {
        let view = makeView(style: .bars)
        view.update(props(.bars))
        XCTAssertFalse(view.isDrawingLiveLevels)
        XCTAssertTrue(view.itemLayers.allSatisfy { $0.animation(forKey: "barBounce") != nil })

        let store = VisualizerLevelStore()
        store.append([VisualizerFrame(
            uptime: ProcessInfo.processInfo.systemUptime - 0.05,
            levels: VisualizerLevels(bands: [1, 1, 1, 1, 0, 0, 0, 0], loudness: 1, pulse: 0),
            isAudible: true
        )])
        view.update(props(.bars, live: store))
        XCTAssertTrue(view.isDrawingLiveLevels)
        XCTAssertTrue(view.itemLayers.allSatisfy { $0.animation(forKey: "barBounce") == nil })
        // The first frame draws at once: bass on the left full, treble on the right resting.
        let first = try XCTUnwrap(view.itemLayers.first)
        let last = try XCTUnwrap(view.itemLayers.last)
        XCTAssertEqual(scaleY(first), 1, accuracy: 1e-6)
        XCTAssertEqual(scaleY(last), VisualizerPose.barFloor, accuracy: 1e-6)
        XCTAssertNotNil(first.animation(forKey: "transform"))

        view.update(props(.bars, isPlaying: false, live: store))
        XCTAssertFalse(view.isDrawingLiveLevels)
        XCTAssertEqual(scaleY(first), 0.25, accuracy: 1e-6)
    }

    func testLiveTimerKeepsDrawingNewLevelsUntilTornDown() async {
        let view = makeView(style: .dots)
        let store = VisualizerLevelStore()
        view.update(props(.dots, live: store))
        let dot = view.itemLayers[0]
        XCTAssertEqual(dot.transform.m11, VisualizerPose.dotFloor, accuracy: 1e-6)

        store.append([VisualizerFrame(
            uptime: ProcessInfo.processInfo.systemUptime,
            levels: VisualizerLevels(bands: Array(repeating: 1, count: 8), loudness: 1, pulse: 0),
            isAudible: true
        )])
        await waitUntil { abs(dot.transform.m11 - 1) < 1e-6 }

        view.tearDown()
        XCTAssertFalse(view.isDrawingLiveLevels)
    }

    func testWaveScrollsWhenAnimatedAndReshapesWhenLive() throws {
        let view = makeView(style: .wave)
        view.update(props(.wave))
        let shape = try XCTUnwrap(view.itemLayers.first?.sublayers?.first as? CAShapeLayer)
        XCTAssertNotNil(shape.animation(forKey: "waveScroll"))
        let loopPath = try XCTUnwrap(shape.path)

        view.update(props(.wave, isPlaying: false))
        XCTAssertNil(shape.animation(forKey: "waveScroll"))
        let pausedHeight = try XCTUnwrap(shape.path).boundingBox.height
        XCTAssertLessThanOrEqual(pausedHeight, 2 * VisualizerPose.restingWaveAmplitude + 0.01)
        XCTAssertGreaterThan(loopPath.boundingBox.height, pausedHeight)

        view.update(props(.wave, live: VisualizerLevelStore()))
        XCTAssertNil(shape.animation(forKey: "waveScroll"))
        view.applyLiveFrame(VisualizerLevels(bands: Array(repeating: 1, count: 8), loudness: 1, pulse: 0), elapsed: 0.1)
        XCTAssertNotNil(shape.animation(forKey: "path"))
        XCTAssertGreaterThan(try XCTUnwrap(shape.path).boundingBox.height, 6)
    }

    func testVinylTurnsWithLoudnessAndNotePulsesOnBassHits() throws {
        let vinyl = makeView(style: .vinyl)
        vinyl.update(props(.vinyl, live: VisualizerLevelStore()))
        let record = try XCTUnwrap(vinyl.itemLayers.first)
        let loud = VisualizerLevels(bands: Array(repeating: 1, count: 8), loudness: 1, pulse: 1)
        vinyl.applyLiveFrame(loud, elapsed: 0.5)
        let angle = atan2(record.transform.m12, record.transform.m11)
        XCTAssertEqual(Double(angle), -VisualizerMotionState.spinRadiansPerSecond * 1.2 * 0.5, accuracy: 1e-6)

        let note = makeView(style: .note)
        note.update(props(.note, live: VisualizerLevelStore()))
        note.applyLiveFrame(loud, elapsed: 0.1)
        XCTAssertEqual(try XCTUnwrap(note.itemLayers.first).transform.m11, VisualizerPose.noteScale(loud), accuracy: 1e-6)
    }
}

@MainActor
private final class FakeVisualizerCapture: VisualizerCapturing {
    private(set) var starts: [Set<String>] = []
    private(set) var stopCount = 0
    private(set) var handlers: VisualizerCaptureHandlers?
    var startError: Error?

    func start(targetBundleIds: Set<String>, handlers: VisualizerCaptureHandlers) async throws {
        starts.append(targetBundleIds)
        self.handlers = handlers
        await Task.yield()
        if let startError {
            throw startError
        }
    }

    func stop() {
        stopCount += 1
    }
}

private final class SinkRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var calls = 0
    private var heardTimes = 0

    var frameCount: Int { lock.withLock { frames } }
    var onFramesCalls: Int { lock.withLock { calls } }
    var heardCount: Int { lock.withLock { heardTimes } }

    func add(frames newFrames: [VisualizerFrame]) {
        lock.withLock {
            frames += newFrames.count
            calls += 1
        }
    }

    func heard() {
        lock.withLock { heardTimes += 1 }
    }

    func failed() {}
}
