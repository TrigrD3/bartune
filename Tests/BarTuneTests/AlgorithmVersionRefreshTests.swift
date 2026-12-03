@testable import BarTune
import XCTest

final class AlgorithmVersionRefreshTests: XCTestCase {
    private final class MockCapture: AudioCaptureProviding {
        var onAudioSamples: (@Sendable (CapturedAudio) -> Void)?
        var onCaptureFailure: (@Sendable (Error) -> Void)?
        var onStart: (() -> Void)?
        var started = false

        @MainActor
        func start(targetBundleIds: Set<String>, sampleRate: Int) {
            started = true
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

        let suite = "BarTuneTests.AlgoRefresh.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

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
    func testOutdatedZeroLockRecordDoesNotTriggerVocalIsolationRetryFromOldAlgorithm() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneAlgoRefresh2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suite = "BarTuneTests.AlgoRefresh2.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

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

        let suite = "BarTuneTests.AlgoRefresh3.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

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
}
