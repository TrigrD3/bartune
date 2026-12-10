@testable import BarTune
import XCTest

final class AlgorithmVersionRefreshTests: XCTestCase {
    private final class MockCapture: AudioCaptureProviding {
        var onAudioSamples: (@Sendable (CapturedAudio) -> Void)?
        var onCaptureFailure: (@Sendable (Error) -> Void)?
        var onStart: (() -> Void)?
        var started = false
        var sampleRate: Int?

        @MainActor
        func start(targetBundleIds: Set<String>, sampleRate: Int) {
            started = true
            self.sampleRate = sampleRate
            onStart?()
        }

        @MainActor
        func stop() {
            started = false
        }
    }

    private final class RefreshTranscriber: AudioChunkTranscribing, LineAttemptReporting, @unchecked Sendable {
        let words: [RecognizedAudioWord]
        let attempted: Set<Int>
        let confident: Set<Int>

        var attemptedLineIDs: Set<Int> { attempted }
        var confidentLineIDs: Set<Int> { confident }
        var nearlyConfidentLineIDs: Set<Int> { [] }

        init(words: [RecognizedAudioWord], attempted: Set<Int>, confident: Set<Int>) {
            self.words = words
            self.attempted = attempted
            self.confident = confident
        }

        func discardStaleOffset(lockedLineIDs _: Set<Int>) -> Bool {
            false
        }

        func transcribe(_ request: AudioSyncManager.AudioChunkRequest) -> [RecognizedAudioWord] {
            words
        }

        func finishRun(continuesAfterGap: Bool) -> [RecognizedAudioWord] {
            []
        }

        func shutdown() {}
    }

    private final class MockVocalSeparator: VocalIsolating, @unchecked Sendable {
        func vocals(left: [Float], right: [Float]) -> (left: [Float], right: [Float]) {
            (left, right)
        }
    }

    func testLegacyJSONDecodesAlgorithmVersionOneAndRemapPreservesVersion() throws {
        let json = """
        {
          "trackId": "spotify:track:legacy-v1",
          "engine": "lyricsAlignment",
          "syncedAt": 0,
          "medianOffset": 0.4,
          "alignedLineCount": 1,
          "sourceLineCount": 1,
          "lines": [
            { "id": 0, "timestamp": 10.4, "duration": 2.0, "text": "Hello world", "words": [] }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(AudioSyncedLyricsRecord.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.algorithmVersion, 1)
        XCTAssertNil(decoded.alignmentModel)
        XCTAssertLessThan(decoded.algorithmVersion, AudioSyncedLyricsRecord.currentAlgorithmVersion)

        // Remapping onto new source IDs must keep algorithmVersion == 1 so it still refreshes.
        let remapped = decoded.remapped(to: [
            LyricLine(id: 5, timestamp: 10.0, duration: 2.0, text: "Hello world"),
        ])
        XCTAssertEqual(remapped.algorithmVersion, 1)
        XCTAssertEqual(remapped.lines.first?.id, 5)

        // Newly constructed records default to currentAlgorithmVersion.
        let fresh = AudioSyncedLyricsRecord(
            trackId: "spotify:track:fresh",
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: 0,
            alignedLineCount: 1,
            lines: [LyricLine(id: 0, timestamp: 10.0, duration: 2.0, text: "Hello world")]
        )
        XCTAssertEqual(fresh.algorithmVersion, AudioSyncedLyricsRecord.currentAlgorithmVersion)
    }

    @MainActor
    func testOutdatedAlgorithmRecordDisplaysImmediatelyRefreshesAndPersistsCurrentVersion() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneAlgoRefresh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let defaults = InMemoryUserDefaults()

        let state = LyricsState(userDefaults: defaults)
        state.audioSyncEngine = .lyricsAlignment
        state.vocalIsolationMode = .off
        state.isPlaying = true

        let track = TrackInfo(
            id: "spotify:track:algo-refresh-1",
            title: "Refresh Song",
            artist: "Artist",
            album: "Album",
            duration: 60,
            artworkURL: nil
        )
        let rawLines = [
            LyricLine(id: 0, timestamp: 2.0, duration: 2.0, text: "Hello world"),
            LyricLine(id: 1, timestamp: 5.0, duration: 2.0, text: "Second line"),
        ]
        let oldCachedLines = [
            LyricLine(id: 0, timestamp: 2.5, duration: 2.0, text: "Hello world"),
            LyricLine(id: 1, timestamp: 5.5, duration: 2.0, text: "Second line"),
        ]
        let cache = AudioSyncedLyricsCache(directory: tempDir, maxEntries: 10)
        let cacheQueue = DispatchQueue(label: "test.algorefresh.cache")

        // Save a complete, fully-locked v1 cached record.
        let oldRecord = AudioSyncedLyricsRecord(
            trackId: track.id,
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: 0.5,
            alignedLineCount: 2,
            alignedLineIDs: [0, 1],
            sourceLineCount: 2,
            lines: oldCachedLines,
            lockedLineIDs: [0, 1],
            attemptedLineIDs: [],
            lockedAtPlayStart: 0,
            newlyLockedLineIDs: [0, 1],
            algorithmVersion: 1
        )
        cache.save(oldRecord)

        let capture = MockCapture()
        let captureStarted = expectation(description: "capture started for v1 refresh")
        capture.onStart = { captureStarted.fulfill() }

        let transcriber = RefreshTranscriber(
            words: [
                RecognizedAudioWord(text: "hello", startTime: 2.8, duration: 0.4, confidence: 1.0, sourceLineId: 0),
                RecognizedAudioWord(text: "world", startTime: 3.3, duration: 0.4, confidence: 1.0, sourceLineId: 0),
                RecognizedAudioWord(text: "second", startTime: 5.8, duration: 0.4, confidence: 1.0, sourceLineId: 1),
                RecognizedAudioWord(text: "line", startTime: 6.3, duration: 0.4, confidence: 1.0, sourceLineId: 1),
            ],
            attempted: [0, 1],
            confident: [0, 1]
        )

        let deps = AudioSyncManager.Dependencies(
            capture: capture,
            cacheQueue: cacheQueue,
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 1.0,
            usesProcessTap: false,
            launchLyricsAligner: { _, _ in transcriber }
        )

        let manager = AudioSyncManager(state: state, cache: cache, dependencies: deps)
        let loadDone = expectation(description: "load v1 record")
        manager.handleTrackLoaded(track: track, rawLines: rawLines) {
            loadDone.fulfill()
        }
        await fulfillment(of: [loadDone, captureStarted], timeout: 5.0)
        capture.onStart = nil

        // 1. Old cached alignment is displayed immediately (no regression to unsynced rawLines).
        XCTAssertEqual(state.rawLyricLines.first?.timestamp ?? -1, 2.5, accuracy: 0.01)
        // 2. Live capture started in the background despite v1 being fully locked.
        XCTAssertTrue(capture.started)

        // 3. Feed a chunk so the new algorithm re-aligns and persists currentAlgorithmVersion.
        state.updatePlayback(isPlaying: true, position: 0.0)
        let onAudioSamples = try XCTUnwrap(capture.onAudioSamples)
        let samples = [Float](repeating: 0.25, count: 48000)
        onAudioSamples(CapturedAudio(samples: samples, side: samples, sampleRate: 48000, capturedAt: 0.0))

        var upgradedRecord: AudioSyncedLyricsRecord?
        for _ in 0..<60 {
            if let saved = cacheQueue.sync(execute: { cache.load(trackId: track.id) }),
               saved.algorithmVersion == AudioSyncedLyricsRecord.currentAlgorithmVersion {
                upgradedRecord = saved
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let saved = try XCTUnwrap(upgradedRecord, "Expected refreshed record to be saved with currentAlgorithmVersion")
        XCTAssertEqual(saved.algorithmVersion, AudioSyncedLyricsRecord.currentAlgorithmVersion)
        XCTAssertEqual(saved.lines.first?.timestamp ?? -1, 2.8, accuracy: 0.05)
        manager.stop()

        // 4. Subsequent load with currentAlgorithmVersion uses the cache without restarting capture.
        let capture2 = MockCapture()
        let deps2 = AudioSyncManager.Dependencies(
            capture: capture2,
            cacheQueue: DispatchQueue(label: "test.algorefresh.cache2"),
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 1.0,
            usesProcessTap: false,
            launchLyricsAligner: { _, _ in transcriber }
        )
        let manager2 = AudioSyncManager(state: state, cache: cache, dependencies: deps2)
        let loadDone2 = expectation(description: "second load after upgrade")
        manager2.handleTrackLoaded(track: track, rawLines: rawLines) {
            loadDone2.fulfill()
        }
        await fulfillment(of: [loadDone2], timeout: 5.0)
        XCTAssertFalse(capture2.started)
        XCTAssertEqual(state.rawLyricLines.first?.timestamp ?? -1, 2.8, accuracy: 0.05)
        manager2.stop()
    }

    @MainActor
    func testOutdatedZeroLockRecordDoesNotTriggerVocalIsolationRetryFromOldAlgorithm() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneAlgoRefresh2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let defaults = InMemoryUserDefaults()

        let state = LyricsState(userDefaults: defaults)
        state.audioSyncEngine = .lyricsAlignment
        state.vocalIsolationMode = .automatic
        state.isPlaying = true

        let track = TrackInfo(
            id: "spotify:track:algo-refresh-zero",
            title: "Dense Song",
            artist: "Artist",
            album: "Album",
            duration: 60,
            artworkURL: nil
        )
        let rawLines = (0..<12).map { idx in
            LyricLine(id: idx, timestamp: Double(idx * 4 + 2), duration: 3.0, text: "Line \(idx) lyrics")
        }
        let cache = AudioSyncedLyricsCache(directory: tempDir, maxEntries: 10)
        let oldZeroLock = AudioSyncedLyricsRecord(
            trackId: track.id,
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: nil,
            alignedLineCount: 0,
            alignedLineIDs: [],
            sourceLineCount: rawLines.count,
            lines: rawLines,
            lockedLineIDs: [],
            attemptedLineIDs: Array(0..<12),
            lockedAtPlayStart: 0,
            newlyLockedLineIDs: [],
            usedVocalIsolation: false,
            algorithmVersion: 1
        )
        cache.save(oldZeroLock)

        let capture = MockCapture()
        let captureStarted = expectation(description: "capture started")
        capture.onStart = { captureStarted.fulfill() }

        let deps = AudioSyncManager.Dependencies(
            capture: capture,
            cacheQueue: DispatchQueue(label: "test.algorefresh.cache3"),
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 12.0,
            usesProcessTap: false,
            launchLyricsAligner: { _, _ in RefreshTranscriber(words: [], attempted: [], confident: []) },
            isVocalSeparatorInstalled: { true },
            launchVocalSeparator: {
                XCTFail("Outdated v1 zero-lock record should let v2 run normally before triggering vocal isolation")
                return MockVocalSeparator()
            }
        )

        let manager = AudioSyncManager(state: state, cache: cache, dependencies: deps)
        let loadDone = expectation(description: "load v1 zero-lock")
        manager.handleTrackLoaded(track: track, rawLines: rawLines) {
            loadDone.fulfill()
        }
        await fulfillment(of: [loadDone, captureStarted], timeout: 5.0)
        XCTAssertTrue(capture.started)
        manager.stop()
    }

    @MainActor
    func testInterruptedAlgorithmRefreshDoesNotPersistUnprocessedOldLinesAsCurrentVersionPriors() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneAlgoRefresh3-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let defaults = InMemoryUserDefaults()

        let state = LyricsState(userDefaults: defaults)
        state.audioSyncEngine = .lyricsAlignment
        state.vocalIsolationMode = .off
        state.isPlaying = true

        let track = TrackInfo(
            id: "spotify:track:algo-refresh-interrupted",
            title: "Partial Refresh",
            artist: "Artist",
            album: "Album",
            duration: 60,
            artworkURL: nil
        )
        let rawLines = [
            LyricLine(id: 0, timestamp: 2.0, duration: 2.0, text: "Hello world"),
            LyricLine(id: 1, timestamp: 5.0, duration: 2.0, text: "Second line"),
        ]
        let oldCachedLines = [
            LyricLine(id: 0, timestamp: 2.5, duration: 2.0, text: "Hello world"),
            LyricLine(id: 1, timestamp: 5.5, duration: 2.0, text: "Second line"),
        ]
        let cache = AudioSyncedLyricsCache(directory: tempDir, maxEntries: 10)
        let cacheQueue = DispatchQueue(label: "test.algorefresh.interrupted.cache")

        let oldRecord = AudioSyncedLyricsRecord(
            trackId: track.id,
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: 0.5,
            alignedLineCount: 2,
            alignedLineIDs: [0, 1],
            sourceLineCount: 2,
            lines: oldCachedLines,
            lockedLineIDs: [0, 1],
            attemptedLineIDs: [],
            lockedAtPlayStart: 0,
            newlyLockedLineIDs: [0, 1],
            algorithmVersion: 1
        )
        cache.save(oldRecord)

        let capture = MockCapture()
        let captureStarted = expectation(description: "capture started for interrupted refresh")
        capture.onStart = { captureStarted.fulfill() }

        // Only line 0 is aligned by v2 before playback stops; line 1 is untouched.
        let partialTranscriber = RefreshTranscriber(
            words: [
                RecognizedAudioWord(text: "hello", startTime: 2.8, duration: 0.4, confidence: 1.0, sourceLineId: 0),
                RecognizedAudioWord(text: "world", startTime: 3.3, duration: 0.4, confidence: 1.0, sourceLineId: 0),
            ],
            attempted: [0],
            confident: [0]
        )
        let deps = AudioSyncManager.Dependencies(
            capture: capture,
            cacheQueue: cacheQueue,
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 1.0,
            usesProcessTap: false,
            launchLyricsAligner: { _, _ in partialTranscriber }
        )

        let manager = AudioSyncManager(state: state, cache: cache, dependencies: deps)
        let loadDone = expectation(description: "load v1 for interrupted refresh")
        manager.handleTrackLoaded(track: track, rawLines: rawLines) {
            loadDone.fulfill()
        }
        await fulfillment(of: [loadDone, captureStarted], timeout: 5.0)
        capture.onStart = nil

        state.updatePlayback(isPlaying: true, position: 0.0)
        let onAudioSamples = try XCTUnwrap(capture.onAudioSamples)
        let samples = [Float](repeating: 0.25, count: 48000)
        onAudioSamples(CapturedAudio(samples: samples, side: samples, sampleRate: 48000, capturedAt: 0.0))

        var savedRecord: AudioSyncedLyricsRecord?
        for _ in 0..<60 {
            if let saved = cacheQueue.sync(execute: { cache.load(trackId: track.id) }),
               saved.algorithmVersion == AudioSyncedLyricsRecord.currentAlgorithmVersion {
                savedRecord = saved
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let saved = try XCTUnwrap(savedRecord, "Expected interrupted refresh to persist line 0 under currentAlgorithmVersion")
        // Live display keeps line 1's v1 timing as display-only fallback while showing v2's line 0.
        XCTAssertEqual(state.rawLyricLines[0].timestamp, 2.8, accuracy: 0.05)
        XCTAssertEqual(state.rawLyricLines[1].timestamp, 5.5, accuracy: 0.05)

        // Persisted v2 record must NOT contain unprocessed v1 line 1 as an aligned/prior line.
        XCTAssertEqual(saved.alignedLineIDs, [0])
        XCTAssertEqual(saved.lockedLineIDs, [0])
        XCTAssertEqual(saved.lines[1].timestamp, 5.0, accuracy: 0.01)
        manager.stop()

        // Reloading after interruption resumes v2 sync for line 1 without v1 priors.
        let capture2 = MockCapture()
        let capture2Started = expectation(description: "capture2 started to finish line 1")
        capture2.onStart = { capture2Started.fulfill() }
        let deps2 = AudioSyncManager.Dependencies(
            capture: capture2,
            cacheQueue: DispatchQueue(label: "test.algorefresh.interrupted.cache2"),
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 1.0,
            usesProcessTap: false,
            launchLyricsAligner: { _, _ in partialTranscriber }
        )
        let manager2 = AudioSyncManager(state: state, cache: cache, dependencies: deps2)
        let loadDone2 = expectation(description: "reload after interrupted refresh")
        manager2.handleTrackLoaded(track: track, rawLines: rawLines) {
            loadDone2.fulfill()
        }
        await fulfillment(of: [loadDone2, capture2Started], timeout: 5.0)
        XCTAssertTrue(capture2.started)
        XCTAssertEqual(state.rawLyricLines[0].timestamp, 2.8, accuracy: 0.05)
        XCTAssertEqual(state.rawLyricLines[1].timestamp, 5.0, accuracy: 0.01)
        manager2.stop()
    }

    // MARK: - Alignment model changes

    private static let modelRawLines = [
        LyricLine(id: 0, timestamp: 2.0, duration: 2.0, text: "Hello world"),
        LyricLine(id: 1, timestamp: 5.0, duration: 2.0, text: "Second line"),
    ]

    private static let modelWords = [
        RecognizedAudioWord(text: "hello", startTime: 2.8, duration: 0.4, confidence: 1.0, sourceLineId: 0),
        RecognizedAudioWord(text: "world", startTime: 3.3, duration: 0.4, confidence: 1.0, sourceLineId: 0),
        RecognizedAudioWord(text: "second", startTime: 5.8, duration: 0.4, confidence: 1.0, sourceLineId: 1),
        RecognizedAudioWord(text: "line", startTime: 6.3, duration: 0.4, confidence: 1.0, sourceLineId: 1),
    ]

    private struct ModelFixture {
        let track: TrackInfo
        let state: LyricsState
        let cache: AudioSyncedLyricsCache
        let cacheQueue: DispatchQueue
        let directory: URL
    }

    /// Saves a complete, fully locked record at the current algorithm version, timed 0.5 s after the provider.
    @MainActor
    private func modelFixture(savedBy alignmentModel: String?) -> ModelFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneModelRefresh-\(UUID().uuidString)", isDirectory: true)
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.audioSyncEngine = .lyricsAlignment
        state.vocalIsolationMode = .off
        state.isPlaying = true
        let track = TrackInfo(
            id: "spotify:track:model-refresh-\(UUID().uuidString)",
            title: "Model Song",
            artist: "Artist",
            album: "Album",
            duration: 60,
            artworkURL: nil
        )
        let cache = AudioSyncedLyricsCache(directory: directory, maxEntries: 10)
        cache.save(AudioSyncedLyricsRecord(
            trackId: track.id,
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: 0.5,
            alignedLineCount: 2,
            alignedLineIDs: [0, 1],
            sourceLineCount: 2,
            lines: Self.modelRawLines.map {
                LyricLine(id: $0.id, timestamp: $0.timestamp + 0.5, duration: 2.0, text: $0.text)
            },
            lockedLineIDs: [0, 1],
            attemptedLineIDs: [],
            lockedAtPlayStart: 0,
            newlyLockedLineIDs: [0, 1],
            alignmentModel: alignmentModel
        ))
        return ModelFixture(
            track: track,
            state: state,
            cache: cache,
            cacheQueue: DispatchQueue(label: "test.modelrefresh.cache"),
            directory: directory
        )
    }

    @MainActor
    private func load(
        _ fixture: ModelFixture,
        activeModel: String?,
        transcriber: RefreshTranscriber,
        expectsCapture: Bool
    ) async -> (AudioSyncManager, MockCapture) {
        let capture = MockCapture()
        let loadDone = expectation(description: "cache loaded")
        var waits = [loadDone]
        if expectsCapture {
            let started = expectation(description: "capture started")
            capture.onStart = { started.fulfill() }
            waits.append(started)
        }
        let manager = AudioSyncManager(
            state: fixture.state,
            cache: fixture.cache,
            dependencies: AudioSyncManager.Dependencies(
                capture: capture,
                cacheQueue: fixture.cacheQueue,
                hasScreenCaptureAccess: { true },
                requestScreenCaptureAccess: {},
                chunkDurationSeconds: 1.0,
                usesProcessTap: false,
                launchLyricsAligner: { _, _ in transcriber },
                activeAlignmentModel: { activeModel }
            )
        )
        manager.handleTrackLoaded(track: fixture.track, rawLines: Self.modelRawLines) { loadDone.fulfill() }
        await fulfillment(of: waits, timeout: 5.0)
        capture.onStart = nil
        return (manager, capture)
    }

    /// Plays one chunk and waits for a record saved under `model`.
    @MainActor
    private func playChunk(
        _ fixture: ModelFixture,
        capture: MockCapture,
        capturedAt: TimeInterval = 0.0,
        untilSavedBy model: String
    ) async throws -> AudioSyncedLyricsRecord {
        fixture.state.updatePlayback(isPlaying: true, position: 0.0)
        let onAudioSamples = try XCTUnwrap(capture.onAudioSamples)
        let samples = [Float](repeating: 0.25, count: 48000)
        onAudioSamples(CapturedAudio(samples: samples, side: samples, sampleRate: 48000, capturedAt: capturedAt))
        var savedRecord: AudioSyncedLyricsRecord?
        for _ in 0..<60 {
            if let saved = fixture.cacheQueue.sync(execute: { fixture.cache.load(trackId: fixture.track.id) }),
               saved.alignmentModel == model {
                savedRecord = saved
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return try XCTUnwrap(savedRecord, "Expected a record saved by \(model)")
    }

    @MainActor
    func testRecordFromAnotherModelShowsItsTimingAndResyncsWithoutKeepingItsLines() async throws {
        let fixture = modelFixture(savedBy: AlignerModelVariant.neuralEngine.rawValue)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        // The new model aligns only line 0 on this play.
        let transcriber = RefreshTranscriber(words: Array(Self.modelWords.prefix(2)), attempted: [0], confident: [0])

        let (manager, capture) = await load(
            fixture, activeModel: AlignerModelVariant.gpu.rawValue, transcriber: transcriber, expectsCapture: true
        )
        XCTAssertEqual(fixture.state.rawLyricLines[0].timestamp, 2.5, accuracy: 0.01, "saved timing shows at once")
        XCTAssertTrue(capture.started, "a fully locked record from another model still re-syncs")

        let saved = try await playChunk(fixture, capture: capture, untilSavedBy: AlignerModelVariant.gpu.rawValue)
        XCTAssertEqual(saved.alignedLineIDs, [0])
        XCTAssertEqual(saved.lockedLineIDs, [0])
        XCTAssertEqual(saved.lines[1].timestamp, 5.0, accuracy: 0.01, "the other model's line is not saved as this model's")
        XCTAssertEqual(fixture.state.rawLyricLines[0].timestamp, 2.8, accuracy: 0.05)
        XCTAssertEqual(fixture.state.rawLyricLines[1].timestamp, 5.5, accuracy: 0.05, "kept on screen until re-aligned")
        manager.stop()
    }

    @MainActor
    func testRecordWithoutModelResyncsOnceThenLoadsFromCache() async throws {
        let fixture = modelFixture(savedBy: nil)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let transcriber = RefreshTranscriber(words: Self.modelWords, attempted: [0, 1], confident: [0, 1])
        let activeModel = AlignerModelVariant.gpu.rawValue

        let (manager, capture) = await load(fixture, activeModel: activeModel, transcriber: transcriber, expectsCapture: true)
        XCTAssertEqual(fixture.state.rawLyricLines[0].timestamp, 2.5, accuracy: 0.01)
        XCTAssertTrue(capture.started)
        let saved = try await playChunk(fixture, capture: capture, untilSavedBy: activeModel)
        XCTAssertEqual(saved.lines[0].timestamp, 2.8, accuracy: 0.05)
        manager.stop()

        let (reloaded, recapture) = await load(fixture, activeModel: activeModel, transcriber: transcriber, expectsCapture: false)
        XCTAssertFalse(recapture.started, "the re-synced record names its model, so it is not re-synced again")
        XCTAssertEqual(fixture.state.audioSyncStatus, .cached(.lyricsAlignment))
        XCTAssertEqual(fixture.state.rawLyricLines[0].timestamp, 2.8, accuracy: 0.05)
        reloaded.stop()
    }

    @MainActor
    func testRecordFromActiveModelLoadsFromCacheWithoutResync() async {
        let fixture = modelFixture(savedBy: LyricsAlignerModel.legacyModelID)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let transcriber = RefreshTranscriber(words: Self.modelWords, attempted: [0, 1], confident: [0, 1])

        let (manager, capture) = await load(
            fixture, activeModel: LyricsAlignerModel.legacyModelID, transcriber: transcriber, expectsCapture: false
        )
        XCTAssertFalse(capture.started)
        XCTAssertEqual(fixture.state.audioSyncStatus, .cached(.lyricsAlignment))
        XCTAssertEqual(fixture.state.rawLyricLines[0].timestamp, 2.5, accuracy: 0.01)
        manager.stop()
    }

    @MainActor
    func testModelSwitchedWhileReleasedRestartsTheSyncUnderTheNewModel() async throws {
        let fixture = modelFixture(savedBy: nil)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let neuralEngine = AlignerModelVariant.neuralEngine.rawValue
        let gpu = AlignerModelVariant.gpu.rawValue
        let activeModel = LockedBox<String?>(neuralEngine)
        let releaseCount = LockedBox(0)
        // The first model aligns only line 0; the second aligns both lines 0.2 s earlier.
        let first = RefreshTranscriber(words: Array(Self.modelWords.prefix(2)), attempted: [0], confident: [0])
        let second = RefreshTranscriber(
            words: Self.modelWords.map {
                RecognizedAudioWord(
                    text: $0.text, startTime: $0.startTime - 0.2, duration: $0.duration, confidence: 1.0, sourceLineId: $0.sourceLineId
                )
            },
            attempted: [0, 1],
            confident: [0, 1]
        )
        let capture = MockCapture()
        let started = expectation(description: "capture started")
        capture.onStart = { started.fulfill() }
        var dependencies = AudioSyncManager.Dependencies(
            capture: capture,
            cacheQueue: fixture.cacheQueue,
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 1.0,
            usesProcessTap: false,
            launchLyricsAligner: { _, _ in activeModel.withLock { $0 } == neuralEngine ? first : second },
            activeAlignmentModel: { activeModel.withLock { $0 } }
        )
        dependencies.releaseCachedModel = { releaseCount.withLock { $0 += 1 } }
        dependencies.idleModelReleaseSleep = { _ in }
        let manager = AudioSyncManager(state: fixture.state, cache: fixture.cache, dependencies: dependencies)
        defer { manager.stop() }
        manager.handleTrackLoaded(track: fixture.track, rawLines: Self.modelRawLines)
        await fulfillment(of: [started], timeout: 5.0)
        _ = try await playChunk(fixture, capture: capture, untilSavedBy: neuralEngine)

        // A pause long enough to release the model, then the model changes before playback resumes.
        fixture.state.updatePlayback(isPlaying: false, position: 0.0)
        manager.handlePlaybackStateChanged(isPlaying: false, position: 0.0)
        let released = await waitUntil { releaseCount.withLock { $0 } == 1 }
        XCTAssertTrue(released)
        activeModel.withLock { $0 = gpu }
        let restarted = expectation(description: "capture restarted")
        capture.onStart = { restarted.fulfill() }
        fixture.state.updatePlayback(isPlaying: true, position: 0.0)
        manager.handlePlaybackStateChanged(isPlaying: true, position: 0.0)
        await fulfillment(of: [restarted], timeout: 5.0)
        capture.onStart = nil

        // Audio captured before the pause is dropped, so this chunk is stamped after it.
        let saved = try await playChunk(
            fixture, capture: capture, capturedAt: ProcessInfo.processInfo.systemUptime, untilSavedBy: gpu
        )
        XCTAssertEqual(saved.lockedLineIDs, [0, 1])
        XCTAssertEqual(saved.lines[0].timestamp, 2.6, accuracy: 0.05, "the first model's lock is not saved as the second's")
        XCTAssertEqual(saved.lines[1].timestamp, 5.6, accuracy: 0.05)
    }

    @MainActor
    func testForcedResyncIgnoresAnotherModelsLockRateForAutomaticIsolation() async {
        let otherModelRate = await forcedResyncCaptureRate(recordSavedBy: AlignerModelVariant.neuralEngine.rawValue)
        XCTAssertEqual(otherModelRate, 16000, "another model's poor lock rate does not isolate vocals for this one")
        let sameModelRate = await forcedResyncCaptureRate(recordSavedBy: AlignerModelVariant.gpu.rawValue)
        XCTAssertEqual(sameModelRate, 48000)
    }

    /// Force re-syncs a track whose record locked 2 of 12 lines (low enough for Automatic isolation) with the GPU
    /// model active, and returns the rate capture starts at: 48 kHz when vocals are isolated, else 16 kHz.
    @MainActor
    private func forcedResyncCaptureRate(recordSavedBy alignmentModel: String) async -> Int? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneModelIsolation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.audioSyncEngine = .lyricsAlignment
        state.vocalIsolationMode = .automatic
        state.isPlaying = true
        let track = TrackInfo(
            id: "spotify:track:model-isolation-\(UUID().uuidString)",
            title: "Dense Song",
            artist: "Artist",
            album: "Album",
            duration: 60,
            artworkURL: nil
        )
        let rawLines = (0..<12).map { LyricLine(id: $0, timestamp: Double($0 * 4 + 2), duration: 3.0, text: "Line \($0) lyrics") }
        let cache = AudioSyncedLyricsCache(directory: directory, maxEntries: 10)
        cache.save(AudioSyncedLyricsRecord(
            trackId: track.id,
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: nil,
            alignedLineCount: 2,
            alignedLineIDs: [0, 1],
            sourceLineCount: rawLines.count,
            lines: rawLines,
            lockedLineIDs: [0, 1],
            attemptedLineIDs: Array(2..<12),
            lockedAtPlayStart: 0,
            newlyLockedLineIDs: [0, 1],
            alignmentModel: alignmentModel
        ))
        let capture = MockCapture()
        let started = expectation(description: "capture started")
        capture.onStart = { started.fulfill() }
        let manager = AudioSyncManager(
            state: state,
            cache: cache,
            dependencies: AudioSyncManager.Dependencies(
                capture: capture,
                cacheQueue: DispatchQueue(label: "test.modelisolation.cache"),
                hasScreenCaptureAccess: { true },
                requestScreenCaptureAccess: {},
                chunkDurationSeconds: 12.0,
                usesProcessTap: false,
                launchLyricsAligner: { _, _ in RefreshTranscriber(words: [], attempted: [], confident: []) },
                activeAlignmentModel: { AlignerModelVariant.gpu.rawValue },
                isVocalSeparatorInstalled: { true },
                launchVocalSeparator: { MockVocalSeparator() }
            )
        )
        manager.handleTrackLoaded(track: track, rawLines: rawLines, forceResync: true)
        await fulfillment(of: [started], timeout: 5.0)
        manager.stop()
        return capture.sampleRate
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    func testNeedsRefreshIgnoresAnUnknownActiveModel() {
        let record = AudioSyncedLyricsRecord(
            trackId: "spotify:track:model-unknown",
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: 0,
            alignedLineCount: 1,
            lines: [LyricLine(id: 0, timestamp: 10.0, duration: 2.0, text: "Hello world")],
            alignmentModel: AlignerModelVariant.gpu.rawValue
        )
        XCTAssertFalse(record.needsRefresh(activeModel: nil), "with no model installed, a saved sync is kept")
        XCTAssertFalse(record.needsRefresh(activeModel: AlignerModelVariant.gpu.rawValue))
        XCTAssertTrue(record.needsRefresh(activeModel: AlignerModelVariant.neuralEngine.rawValue))
    }

    func testRemapKeepsTheAlignmentModel() {
        let record = AudioSyncedLyricsRecord(
            trackId: "spotify:track:model-remap",
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: 0,
            alignedLineCount: 1,
            lines: [LyricLine(id: 0, timestamp: 10.0, duration: 2.0, text: "Hello world")],
            alignmentModel: AlignerModelVariant.gpu.rawValue
        )
        let remapped = record.remapped(to: [LyricLine(id: 5, timestamp: 10.0, duration: 2.0, text: "Hello world")])
        XCTAssertEqual(remapped.lines.first?.id, 5)
        XCTAssertEqual(remapped.alignmentModel, AlignerModelVariant.gpu.rawValue)
    }

    func testActiveModelIDNamesTheModelLaunchLoads() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bartune-aligner-model-id-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        func install(_ name: String) throws {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: false)
        }

        XCTAssertNil(LyricsAlignerModel.activeModelID(preferring: .gpu, in: directory))
        try install(LyricsAlignerModel.compiledName)
        XCTAssertEqual(LyricsAlignerModel.activeModelID(preferring: .gpu, in: directory), LyricsAlignerModel.legacyModelID)
        try install(AlignerModelVariant.neuralEngine.compiledName)
        XCTAssertEqual(LyricsAlignerModel.activeModelID(preferring: .gpu, in: directory), AlignerModelVariant.neuralEngine.rawValue)
        try install(AlignerModelVariant.gpu.compiledName)
        XCTAssertEqual(LyricsAlignerModel.activeModelID(preferring: .gpu, in: directory), AlignerModelVariant.gpu.rawValue)
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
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
