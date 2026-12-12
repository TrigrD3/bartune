@testable import BarTune
import os
import XCTest

final class AudioSyncParallelAndBackingTests: XCTestCase {
    private final class MockVocalSeparator: VocalIsolating, @unchecked Sendable {
        func vocals(left: [Float], right: [Float]) -> (left: [Float], right: [Float]) {
            (left, right)
        }
    }

    private final class MockChunkTranscriber: AudioChunkTranscribing, @unchecked Sendable {
        func transcribe(_ request: AudioSyncManager.AudioChunkRequest) -> [RecognizedAudioWord] {
            []
        }

        func finishRun(continuesAfterGap: Bool) -> [RecognizedAudioWord] {
            []
        }

        func shutdown() {}
    }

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

    @MainActor
    func testZeroLockCachedRecordRetriesWithVocalIsolationAndSettlesOnceIsolated() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneParallelTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let defaults = InMemoryUserDefaults()

        let state = LyricsState(userDefaults: defaults)
        state.audioSyncEngine = .lyricsAlignment
        state.vocalIsolationMode = .automatic
        state.isPlaying = true

        let lines = (0..<12).map { idx in
            LyricLine(id: idx, timestamp: Double(idx * 4 + 2), duration: 3.0, text: "Line \(idx) lyrics")
        }
        let track = TrackInfo(id: "spotify:track:zero-lock", title: "Dense", artist: "Artist", album: "Album", duration: 60, artworkURL: nil)
        let cache = AudioSyncedLyricsCache(directory: tempDir, maxEntries: 10)

        let unisolatedRecord = AudioSyncedLyricsRecord(
            trackId: track.id,
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: nil,
            alignedLineCount: 0,
            alignedLineIDs: [],
            sourceLineCount: lines.count,
            lines: lines,
            heardWords: [],
            lockedLineIDs: [],
            attemptedLineIDs: Array(0..<12),
            lockedAtPlayStart: 0,
            newlyLockedLineIDs: [],
            usedVocalIsolation: false
        )
        cache.save(unisolatedRecord)

        let capture = MockCapture()
        let syncLaunchExpectation = expectation(description: "launch vocal separator on 0-lock retry")
        let deps = AudioSyncManager.Dependencies(
            capture: capture,
            cacheQueue: DispatchQueue(label: "test.cache.queue"),
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 12.0,
            usesProcessTap: false,
            launchLyricsAligner: { _, _ in MockChunkTranscriber() },
            isVocalSeparatorInstalled: { true },
            launchVocalSeparator: {
                syncLaunchExpectation.fulfill()
                return MockVocalSeparator()
            }
        )

        let manager = AudioSyncManager(state: state, cache: cache, dependencies: deps)
        let loadDone = expectation(description: "first load")
        manager.handleTrackLoaded(track: track, rawLines: lines) {
            loadDone.fulfill()
        }
        await fulfillment(of: [loadDone, syncLaunchExpectation], timeout: 5.0)
        manager.stop()

        // Once usedVocalIsolation == true is cached with 0 locks, it settles without re-starting live capture.
        let isolatedRecord = AudioSyncedLyricsRecord(
            trackId: track.id,
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: nil,
            alignedLineCount: 0,
            alignedLineIDs: [],
            sourceLineCount: lines.count,
            lines: lines,
            heardWords: [],
            lockedLineIDs: [],
            attemptedLineIDs: Array(0..<12),
            lockedAtPlayStart: 0,
            newlyLockedLineIDs: [],
            usedVocalIsolation: true
        )
        cache.save(isolatedRecord)

        let capture2 = MockCapture()
        let deps2 = AudioSyncManager.Dependencies(
            capture: capture2,
            cacheQueue: DispatchQueue(label: "test.cache2.queue"),
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 12.0,
            usesProcessTap: false,
            launchLyricsAligner: { _, _ in MockChunkTranscriber() },
            isVocalSeparatorInstalled: { true },
            launchVocalSeparator: {
                XCTFail("Should not launch vocal separator again after isolated pass already settled")
                return MockVocalSeparator()
            }
        )
        let manager2 = AudioSyncManager(state: state, cache: cache, dependencies: deps2)
        let loadDone2 = expectation(description: "second load")
        manager2.handleTrackLoaded(track: track, rawLines: lines) {
            loadDone2.fulfill()
        }
        await fulfillment(of: [loadDone2], timeout: 5.0)
        XCTAssertFalse(capture2.started)
        manager2.stop()
    }

    func testOverlappingLeadAndBackingLinesPreserveRoleAndAvoidTruncation() {
        let lead = LyricLine(
            id: 0,
            timestamp: 10.0,
            duration: 5.0,
            text: "Hold on to me",
            words: [
                WordTimestamp(timestamp: 10.0, duration: 0.9, text: "Hold "),
                WordTimestamp(timestamp: 10.9, duration: 1.1, text: "on "),
                WordTimestamp(timestamp: 12.0, duration: 1.2, text: "to "),
                WordTimestamp(timestamp: 13.2, duration: 1.8, text: "me"),
            ],
            vocalRole: .lead
        )
        let backing = LyricLine(
            id: 1,
            timestamp: 12.0,
            duration: 1.8,
            text: "(hold on)",
            words: [
                WordTimestamp(timestamp: 12.0, duration: 0.8, text: "(hold "),
                WordTimestamp(timestamp: 12.8, duration: 1.0, text: "on)"),
            ],
            vocalRole: .backing
        )
        let nextLead = LyricLine(
            id: 2,
            timestamp: 16.0,
            duration: 2.0,
            text: "Forever now",
            words: [
                WordTimestamp(timestamp: 16.0, duration: 1.0, text: "Forever "),
                WordTimestamp(timestamp: 17.0, duration: 1.0, text: "now"),
            ],
            vocalRole: .lead
        )

        // Lead line runs 10..15 while backing overlaps at 12..13.8 — must NOT be flagged corrupted.
        XCTAssertFalse(LyricsAudioAligner.hasCorruptedWordTiming(lead, nextLineTimestamp: nextLead.timestamp))

        let preserved = LyricsAudioAligner.preservingTrustworthyProviderTimings(
            in: [lead, backing, nextLead],
            sourceLines: [lead, backing, nextLead],
            matchedLineIDs: [0, 1, 2],
            lockedLineIDs: [0, 2]
        )
        XCTAssertEqual(preserved.count, 3)
        XCTAssertEqual(preserved[0].duration ?? 0, 5.0, accuracy: 0.001)
        XCTAssertEqual(preserved[0].effectiveVocalRole, .lead)
        XCTAssertEqual(preserved[1].effectiveVocalRole, .backing)
        XCTAssertEqual(preserved[1].timestamp, 12.0, accuracy: 0.001)
    }

    func testRecognitionAudioPreservesSeparatedSideChannel() throws {
        // Center + wide-panned stereo signal at 44.1 kHz
        let count = 4410
        let mid = [Float](repeating: 0.4, count: count)
        let side = [Float](repeating: 0.25, count: count)
        let separator = MockVocalSeparator()

        let result = try XCTUnwrap(
            AudioSyncManager.recognitionAudio(mid: mid, side: side, sampleRate: 44100, separator: separator)
        )
        XCTAssertEqual(result.sampleRate, 16000)
        XCTAssertNotNil(result.vocalSeparationSeconds)
        XCTAssertFalse(result.samples.isEmpty)
        XCTAssertEqual(result.side.count, result.samples.count)
    }

    func testReconcilePrecedingBoundaryPreservesOppositeRoleLines() {
        let leadWord = WordTimestamp(timestamp: 10.0, duration: 3.5, text: "hello", vocalRole: .lead)
        let backingWord = WordTimestamp(timestamp: 11.0, duration: 2.0, text: "ooh", vocalRole: .backing)
        var lines: [LyricLine] = [
            LyricLine(id: 0, timestamp: 10.0, duration: 4.0, text: "hello", words: [leadWord], vocalRole: .lead),
            LyricLine(id: 1, timestamp: 11.0, duration: 2.0, text: "(ooh)", words: [backingWord], vocalRole: .backing, parentLineId: 0),
            LyricLine(id: 2, timestamp: 13.8, text: ""),
            LyricLine(id: 3, timestamp: 12.5, duration: 2.0, text: "world", vocalRole: .lead),
        ]

        LyricsAudioAligner.reconcilePrecedingBoundary(
            in: &lines,
            before: 3,
            targetStart: 12.5,
            ignoringStructuralTags: true,
            matchingRole: .lead
        )

        // Opposite-role backing line must not be modified or stripped of word sync.
        XCTAssertEqual(lines[1].timestamp, 11.0, accuracy: 0.001)
        XCTAssertEqual(lines[1].duration ?? 0, 2.0, accuracy: 0.001)
        XCTAssertEqual(lines[1].words, [backingWord])
        // Intervening blank marker is pulled back before targetStart, and lead line 0 is trimmed.
        XCTAssertLessThan(lines[2].timestamp, 12.5)
        XCTAssertLessThanOrEqual(lines[0].timestamp + (lines[0].duration ?? 0), lines[2].timestamp + 1e-6)
    }

    func testAudioSyncedLyricsRecordIsReliableAcceptsOverlappingBackingVocals() {
        let overlappingLines = [
            LyricLine(id: 0, timestamp: 10.0, duration: 3.0, text: "Lead one", vocalRole: .lead),
            LyricLine(id: 1, timestamp: 10.05, duration: 1.5, text: "(Backing)", vocalRole: .backing, parentLineId: 0),
            LyricLine(id: 2, timestamp: 14.0, duration: 2.0, text: "Lead two", vocalRole: .lead),
        ]
        let overlappingRecord = AudioSyncedLyricsRecord(
            trackId: "overlap",
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: 0.0,
            alignedLineCount: 3,
            lines: overlappingLines
        )
        XCTAssertTrue(overlappingRecord.isReliable(expectedSourceLineCount: 3))

        let sameRoleTooClose = [
            LyricLine(id: 0, timestamp: 10.0, duration: 1.0, text: "Lead one", vocalRole: .lead),
            LyricLine(id: 1, timestamp: 10.05, duration: 1.0, text: "Lead two", vocalRole: .lead),
        ]
        let invalidRecord = AudioSyncedLyricsRecord(
            trackId: "too-close",
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: 0.0,
            alignedLineCount: 2,
            lines: sameRoleTooClose
        )
        XCTAssertFalse(invalidRecord.isReliable(expectedSourceLineCount: 2))
    }

    func testRestoreUnmatchedProviderTimingAllowsCrossingLeadAndBackingTimelines() {
        let sourceLines = [
            LyricLine(id: 0, timestamp: 10.0, duration: 2.0, text: "Lead", words: [
                WordTimestamp(timestamp: 10.0, duration: 1.0, text: "Lead"),
                WordTimestamp(timestamp: 11.0, duration: 1.0, text: "line"),
            ], vocalRole: .lead),
            LyricLine(id: 1, timestamp: 11.0, duration: 1.0, text: "(Ooh)", words: [
                WordTimestamp(timestamp: 11.0, duration: 0.5, text: "Ooh"),
                WordTimestamp(timestamp: 11.5, duration: 0.5, text: "yeah"),
            ], vocalRole: .backing, parentLineId: 0),
        ]
        // Lead recovers provider timestamp (10.0), while locked backing stays at 9.5 -> [10.0, 9.5].
        let aligned = [
            LyricLine(id: 0, timestamp: 9.0, duration: 2.0, text: "Lead", vocalRole: .lead),
            LyricLine(id: 1, timestamp: 9.5, duration: 1.0, text: "(Ooh)", vocalRole: .backing, parentLineId: 0),
        ]
        let restored = LyricsAudioAligner.preservingTrustworthyProviderTimings(
            in: aligned,
            sourceLines: sourceLines,
            matchedLineIDs: [1],
            lockedLineIDs: [1],
            medianOffset: 0.0
        )
        XCTAssertEqual(restored[0].timestamp, 10.0, accuracy: 0.01)
        XCTAssertEqual(restored[1].timestamp, 9.5, accuracy: 0.01)

        let record = AudioSyncedLyricsRecord(
            trackId: "crossing",
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: 0.0,
            alignedLineCount: 2,
            lines: restored
        )
        XCTAssertTrue(record.isReliable(expectedSourceLineCount: 2))
    }

    @MainActor
    func testNonMatchingCacheDoesNotCarryUsedVocalIsolationAndRetryKeepsLocks() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneParallelTests2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let defaults = InMemoryUserDefaults()

        let state = LyricsState(userDefaults: defaults)
        state.audioSyncEngine = .lyricsAlignment
        state.vocalIsolationMode = .automatic
        state.isPlaying = true

        let lines = (0..<20).map { idx in
            LyricLine(id: idx, timestamp: Double(idx * 4 + 2), duration: 3.0, text: "Line \(idx) lyrics")
        }
        let track = TrackInfo(id: "spotify:track:partial-retry", title: "Song", artist: "Artist", album: "Album", duration: 100, artworkURL: nil)
        let cache = AudioSyncedLyricsCache(directory: tempDir, maxEntries: 10)

        // 5 locked lines + 15 settled misses -> qualifies for Automatic retry while preserving the 5 locks.
        let partialRecord = AudioSyncedLyricsRecord(
            trackId: track.id,
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: 0.5,
            alignedLineCount: 5,
            alignedLineIDs: Array(0..<5),
            sourceLineCount: lines.count,
            lines: lines.enumerated().map { idx, line in
                idx < 5
                    ? LyricLine(id: line.id, timestamp: line.timestamp + 0.5, duration: line.duration, text: line.text)
                    : line
            },
            heardWords: [],
            lockedLineIDs: Array(0..<5),
            attemptedLineIDs: Array(5..<20),
            lockedAtPlayStart: 0,
            newlyLockedLineIDs: Array(0..<5),
            usedVocalIsolation: false
        )
        cache.save(partialRecord)

        let capture = MockCapture()
        let syncLaunchExpectation = expectation(description: "launch vocal separator on partial-lock retry")
        let deps = AudioSyncManager.Dependencies(
            capture: capture,
            cacheQueue: DispatchQueue(label: "test.cache.queue2"),
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 12.0,
            usesProcessTap: false,
            launchLyricsAligner: { _, _ in MockChunkTranscriber() },
            isVocalSeparatorInstalled: { true },
            launchVocalSeparator: {
                syncLaunchExpectation.fulfill()
                return MockVocalSeparator()
            }
        )

        let manager = AudioSyncManager(state: state, cache: cache, dependencies: deps)
        let loadDone = expectation(description: "load partial retry")
        manager.handleTrackLoaded(track: track, rawLines: lines) {
            loadDone.fulfill()
        }
        await fulfillment(of: [loadDone, syncLaunchExpectation], timeout: 5.0)
        // Cached 5 locks must still be displayed immediately on retry.
        XCTAssertEqual(state.rawLyricLines.first?.timestamp ?? -1, 2.5, accuracy: 0.01)
        manager.stop()
    }

    @MainActor
    func testTrackSwitchDuringInFlightIsolatedChunkPreservesUsedVocalIsolationInTail() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneParallelTests3-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let defaults = InMemoryUserDefaults()

        final class BlockingTranscriber: AudioChunkTranscribing, LineAttemptReporting, @unchecked Sendable {
            let onStarted: @Sendable () -> Void
            let gate = DispatchSemaphore(value: 0)
            var attemptedLineIDs: Set<Int> { [0, 1] }
            var confidentLineIDs: Set<Int> { [0, 1] }
            var nearlyConfidentLineIDs: Set<Int> { [] }
            func discardStaleOffset(lockedLineIDs _: Set<Int>) -> Bool {
                false
            }

            init(onStarted: @escaping @Sendable () -> Void) {
                self.onStarted = onStarted
            }

            func transcribe(_ request: AudioSyncManager.AudioChunkRequest) -> [RecognizedAudioWord] {
                onStarted()
                _ = gate.wait(timeout: .now() + 2.0)
                return [
                    RecognizedAudioWord(text: "line", startTime: 2.0, duration: 0.4, confidence: 1.0, sourceLineId: 0),
                    RecognizedAudioWord(text: "one", startTime: 2.5, duration: 0.4, confidence: 1.0, sourceLineId: 0),
                    RecognizedAudioWord(text: "line", startTime: 5.0, duration: 0.4, confidence: 1.0, sourceLineId: 1),
                    RecognizedAudioWord(text: "two", startTime: 5.5, duration: 0.4, confidence: 1.0, sourceLineId: 1),
                ]
            }

            func finishRun(continuesAfterGap: Bool) -> [RecognizedAudioWord] {
                []
            }
            func shutdown() {}
        }

        let state = LyricsState(userDefaults: defaults)
        state.audioSyncEngine = .lyricsAlignment
        state.vocalIsolationMode = .on
        state.isPlaying = true

        let track1 = TrackInfo(id: "spotify:track:inflight-1", title: "One", artist: "Artist", album: "Album", duration: 60, artworkURL: nil)
        let track2 = TrackInfo(id: "spotify:track:inflight-2", title: "Two", artist: "Artist", album: "Album", duration: 60, artworkURL: nil)
        let lines = [
            LyricLine(id: 0, timestamp: 2.0, duration: 2.0, text: "Line one"),
            LyricLine(id: 1, timestamp: 5.0, duration: 2.0, text: "Line two"),
        ]
        let cache = AudioSyncedLyricsCache(directory: tempDir, maxEntries: 10)
        let cacheQueue = DispatchQueue(label: "test.cache.queue3")
        let capture = MockCapture()
        let captureStarted = expectation(description: "capture started")
        capture.onStart = { captureStarted.fulfill() }
        let chunkStarted = expectation(description: "first isolated chunk started")
        let didFulfillChunk = OSAllocatedUnfairLock(initialState: false)
        let transcriber = BlockingTranscriber {
            let shouldFulfill = didFulfillChunk.withLock { fulfilled -> Bool in
                guard !fulfilled else { return false }
                fulfilled = true
                return true
            }
            if shouldFulfill {
                chunkStarted.fulfill()
            }
        }

        let deps = AudioSyncManager.Dependencies(
            capture: capture,
            cacheQueue: cacheQueue,
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 1.0,
            usesProcessTap: false,
            launchLyricsAligner: { _, _ in transcriber },
            isVocalSeparatorInstalled: { true },
            launchVocalSeparator: { MockVocalSeparator() }
        )

        let manager = AudioSyncManager(state: state, cache: cache, dependencies: deps)
        let loadDone = expectation(description: "track 1 loaded")
        manager.handleTrackLoaded(track: track1, rawLines: lines) {
            loadDone.fulfill()
        }
        await fulfillment(of: [loadDone, captureStarted], timeout: 5.0)
        capture.onStart = nil

        state.updatePlayback(isPlaying: true, position: 0.0)
        let samples = [Float](repeating: 0.25, count: 48000)
        let onAudioSamples = try XCTUnwrap(capture.onAudioSamples)
        onAudioSamples(CapturedAudio(
            samples: samples,
            side: samples,
            sampleRate: 48000,
            capturedAt: 0.0
        ))
        await fulfillment(of: [chunkStarted], timeout: 3.0)

        // Switch tracks while the first isolated chunk is still in flight, then unblock it.
        manager.handleTrackLoaded(track: track2, rawLines: lines)
        transcriber.gate.signal()

        // Wait briefly for tail finalizer to persist track1's record.
        for _ in 0..<40 {
            if let saved = cacheQueue.sync(execute: { cache.load(trackId: track1.id) }) {
                XCTAssertTrue(saved.usedVocalIsolation)
                manager.stop()
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Expected tail finalizer to save record for track1 with usedVocalIsolation == true")
        manager.stop()
    }

    func testAlignPlacesTrailingInlineBackingInsideHeldLeadTailInsteadOfCrushingAtNextLine() {
        let lines = [
            LyricLine(id: 39, timestamp: 99.79, text: "I'm better off alone (I'm better off alone)"),
            LyricLine(id: 40, timestamp: 102.14, text: "Like a rolling stone"),
        ]
        // Line-owned CTC output: only lead words are aligned, and "alone" stretches across the backing vocal.
        let heardWords = [
            RecognizedAudioWord(text: "I'm", startTime: 99.77, duration: 0.08, confidence: 0.6, sourceLineId: 39),
            RecognizedAudioWord(text: "better", startTime: 99.89, duration: 0.34, confidence: 0.6, sourceLineId: 39),
            RecognizedAudioWord(text: "off", startTime: 100.25, duration: 0.22, confidence: 0.6, sourceLineId: 39),
            RecognizedAudioWord(text: "alone", startTime: 100.55, duration: 1.28, confidence: 0.6, sourceLineId: 39),
            RecognizedAudioWord(text: "Like", startTime: 101.85, duration: 0.42, confidence: 0.6, sourceLineId: 40),
            RecognizedAudioWord(text: "a", startTime: 102.29, duration: 0.13, confidence: 0.6, sourceLineId: 40),
            RecognizedAudioWord(text: "rolling", startTime: 102.47, duration: 0.48, confidence: 0.6, sourceLineId: 40),
            RecognizedAudioWord(text: "stone", startTime: 103.01, duration: 0.58, confidence: 0.6, sourceLineId: 40),
        ]

        let result = LyricsAudioAligner.align(
            lines: lines,
            recognizedWords: heardWords,
            regroupsCJKWords: false,
            splitsSyllables: false
        )

        let line39 = result.lines[0]
        let backingWords = line39.words.dropFirst(4)
        XCTAssertEqual(backingWords.count, 4)
        // Backing words must start well before the next line (101.85s) and keep positive durations.
        XCTAssertLessThan(backingWords.first?.timestamp ?? 999, 101.3)
        XCTAssertTrue(backingWords.allSatisfy { ($0.duration ?? 0) > 0.05 })
    }

    func testAudioAlignerPreservesBothLeadAndAlignedRepeatedEchoTimestamps() {
        let lines = [
            LyricLine(id: 39, timestamp: 99.79, text: "I'm better off alone (I'm better off alone)"),
            LyricLine(id: 40, timestamp: 102.14, text: "Like a rolling stone"),
        ]
        // CTC output containing both lead words (~99.8s) and repeated echo words (~100.9s).
        let recognized = [
            RecognizedAudioWord(text: "I'm", startTime: 99.79, duration: 0.15, confidence: 0.3, sourceLineId: 39),
            RecognizedAudioWord(text: "better", startTime: 99.96, duration: 0.30, confidence: 0.3, sourceLineId: 39),
            RecognizedAudioWord(text: "off", startTime: 100.30, duration: 0.20, confidence: 0.3, sourceLineId: 39),
            RecognizedAudioWord(text: "alone", startTime: 100.52, duration: 0.35, confidence: 0.3, sourceLineId: 39),
            RecognizedAudioWord(text: "(I'm", startTime: 100.95, duration: 0.15, confidence: 0.2, sourceLineId: 39),
            RecognizedAudioWord(text: "better", startTime: 101.12, duration: 0.30, confidence: 0.2, sourceLineId: 39),
            RecognizedAudioWord(text: "off", startTime: 101.44, duration: 0.20, confidence: 0.2, sourceLineId: 39),
            RecognizedAudioWord(text: "alone)", startTime: 101.66, duration: 0.35, confidence: 0.2, sourceLineId: 39),
            RecognizedAudioWord(text: "Like", startTime: 102.14, duration: 0.25, confidence: 0.3, sourceLineId: 40),
            RecognizedAudioWord(text: "a", startTime: 102.40, duration: 0.15, confidence: 0.3, sourceLineId: 40),
            RecognizedAudioWord(text: "rolling", startTime: 102.56, duration: 0.30, confidence: 0.3, sourceLineId: 40),
            RecognizedAudioWord(text: "stone", startTime: 102.88, duration: 0.35, confidence: 0.3, sourceLineId: 40),
        ]

        let result = LyricsAudioAligner.align(
            lines: lines,
            recognizedWords: recognized,
            regroupsCJKWords: false,
            splitsSyllables: false
        )

        let line39 = result.lines[0]
        XCTAssertEqual(line39.timestamp, 99.79, accuracy: 0.01)
        XCTAssertEqual(line39.words.count, 8)
        // Lead words keep 99.79s..100.87s, echo words keep 100.95s..102.01s, and sungSpan stays lead-only.
        XCTAssertEqual(line39.words[4].timestamp, 100.95, accuracy: 0.01)
        let span = try? XCTUnwrap(AudioSyncManager.sungSpan(of: line39))
        XCTAssertEqual(span?.lowerBound ?? 0, 99.79, accuracy: 0.001)
        XCTAssertEqual(span?.upperBound ?? 0, 100.87, accuracy: 0.001)
    }

    func testKeepingLockedAndAcceptedDoesNotPushOverlappingUnmatchedBackingPastLead() {
        let baseLines = [
            LyricLine(id: 0, timestamp: 10.0, duration: 4.0, text: "Main lead line", vocalRole: .lead),
            LyricLine(id: 1, timestamp: 11.0, duration: 1.5, text: "(echo)", vocalRole: .backing),
            LyricLine(id: 2, timestamp: 14.5, duration: 2.0, text: "Next lead line", vocalRole: .lead),
        ]
        let lockedNext = LyricLine(id: 2, timestamp: 14.5, duration: 2.0, text: "Next lead line", vocalRole: .lead)
        let fresh = AudioAlignmentResult(
            lines: baseLines,
            matchedLineCount: 1,
            matchedWordCount: 3,
            medianOffset: 0.0,
            matchedLineIDs: [2]
        )

        let merged = AudioSyncManager.keepingLockedAndAccepted(
            fresh,
            baseLines: baseLines,
            anchoredLines: [2: lockedNext],
            lockedThisPlay: [:],
            acceptedSessionLines: [:]
        )

        XCTAssertEqual(merged.lines[1].timestamp, 11.0, accuracy: 0.01)
    }

    func testRejectedReattemptKeepsEarlierTimingOnlyWhereLockedNeighborsAgree() throws {
        let baseLines = (0..<5).map { LyricLine(id: $0, timestamp: Double($0 * 4 + 10), duration: 3.0, text: "Line \($0) words") }
        func shifted(_ line: LyricLine, by offset: Double) -> LyricLine {
            LyricLine(
                id: line.id, timestamp: line.timestamp + offset, duration: line.duration, text: line.text,
                words: [WordTimestamp(timestamp: line.timestamp + offset, duration: 0.4, text: "Line ")]
            )
        }
        let anchors = Dictionary(uniqueKeysWithValues: [0, 1, 3, 4].map { ($0, shifted(baseLines[$0], by: 0.3)) })
        let fresh = AudioAlignmentResult(lines: baseLines, matchedLineCount: 0, matchedWordCount: 0, medianOffset: 0.3, matchedLineIDs: [])
        func merge(earlierOffset: Double, anchoredLines: [Int: LyricLine] = anchors) -> AudioAlignmentResult {
            AudioSyncManager.keepingLockedAndAccepted(
                fresh,
                baseLines: baseLines,
                anchoredLines: anchoredLines,
                lockedThisPlay: [:],
                acceptedSessionLines: [2: shifted(baseLines[2], by: earlierOffset)],
                replacingAttempts: [2]
            )
        }

        let kept = merge(earlierOffset: 0.4)
        XCTAssertEqual(kept.lines[2].timestamp, 18.4, accuracy: 0.01)
        XCTAssertEqual(kept.lines[2].words.count, 1)
        XCTAssertTrue(kept.matchedLineIDs.contains(2))

        // The rejection stands where the earlier timing strays from its neighbors or none vouch for it.
        XCTAssertTrue(merge(earlierOffset: 1.5).lines[2].words.isEmpty)
        XCTAssertFalse(merge(earlierOffset: 1.5).matchedLineIDs.contains(2))
        XCTAssertTrue(try merge(earlierOffset: 0.4, anchoredLines: [0: XCTUnwrap(anchors[0])]).lines[2].words.isEmpty)
    }

    func testPreservedSessionLineIsChallengedByLockedNeighborsOnlyWhenLocksAreEnough() {
        // Issue #176: a line accepted long before its words dropped survived in
        // acceptedSessionLines at a stale placement even though a fresh pass placed it elsewhere.
        let baseLines = [
            LyricLine(id: 10, timestamp: 34.0, duration: 3.0, text: "Before tearless"),
            LyricLine(id: 11, timestamp: 37.4, duration: 3.0, text: "Before burning"),
            LyricLine(id: 12, timestamp: 40.86, duration: 3.0, text: "I'm tearless, I'm fearless"),
            LyricLine(id: 13, timestamp: 44.28, duration: 3.0, text: "I'm burning, I'm burning"),
            LyricLine(id: 14, timestamp: 47.6, duration: 3.0, text: "After burning"),
        ]
        // The fresh pass hears no words for line 12 (fallback would place it at LRC + 0.28) and
        // matches line 13 0.28 s late; line 12's earlier placement came from a past tick.
        let shiftedByLockedOffset = Dictionary(
            uniqueKeysWithValues: baseLines.map {
                ($0.id, LyricLine(id: $0.id, timestamp: $0.timestamp + 0.28, duration: $0.duration, text: $0.text))
            }
        )
        let fresh = AudioAlignmentResult(
            lines: baseLines.compactMap { shiftedByLockedOffset[$0.id] },
            matchedLineCount: 1,
            matchedWordCount: 1,
            medianOffset: 0.28,
            matchedLineIDs: [13]
        )
        let staleKept = LyricLine(
            id: 12, timestamp: 44.28, duration: 3.0, text: "I'm tearless, I'm fearless",
            words: [WordTimestamp(timestamp: 44.28, duration: 0.4, text: "I'm")]
        )
        func anchors(for ids: [Int]) -> [Int: LyricLine] {
            Dictionary(uniqueKeysWithValues: ids.compactMap { id in shiftedByLockedOffset[id].map { (id, $0) } })
        }
        func merge(anchoredLines: [Int: LyricLine], kept: [Int: LyricLine]) -> AudioAlignmentResult {
            AudioSyncManager.keepingLockedAndAccepted(
                fresh,
                baseLines: baseLines,
                anchoredLines: anchoredLines,
                lockedThisPlay: [:],
                acceptedSessionLines: kept
            )
        }

        // With four locked lines the local offset is trustworthy, so a preserved placement 3.14 s
        // off it is dropped and the fresh fallback timing stands without the stale words.
        let gated = merge(anchoredLines: anchors(for: [10, 11, 13, 14]), kept: [12: staleKept])
        XCTAssertEqual(gated.lines[2].timestamp, 41.14, accuracy: 0.01)
        XCTAssertTrue(gated.lines[2].words.isEmpty)
        XCTAssertFalse(gated.matchedLineIDs.contains(12))
        // A valid preserved placement within the locked offset is untouched.
        let agreeing = merge(
            anchoredLines: anchors(for: [10, 11, 13, 14]),
            kept: [12: LyricLine(
                id: 12, timestamp: 41.14, duration: 3.0, text: "I'm tearless, I'm fearless",
                words: [WordTimestamp(timestamp: 41.14, duration: 0.4, text: "I'm")]
            )]
        )
        XCTAssertEqual(agreeing.lines[2].timestamp, 41.14, accuracy: 0.01)
        XCTAssertEqual(agreeing.lines[2].words.count, 1)
        XCTAssertTrue(agreeing.matchedLineIDs.contains(12))

        // While locks are sparse (fewer than the track-offset minimum) preservation stays unconditional,
        // matching the behavior before the gate existed.
        let sparse = merge(anchoredLines: anchors(for: [10, 11, 14]), kept: [12: staleKept])
        XCTAssertEqual(sparse.lines[2].timestamp, 44.28, accuracy: 0.01)
        XCTAssertEqual(sparse.lines[2].words.count, 1)
        XCTAssertTrue(sparse.matchedLineIDs.contains(12))

        // Dense locks that disagree with each other give no coherent local offset, so a preserved
        // placement stands instead of being rejected without a measured disagreement.
        let incoherent = AudioSyncManager.keepingLockedAndAccepted(
            fresh,
            baseLines: baseLines,
            anchoredLines: [
                10: LyricLine(id: 10, timestamp: 32.0, duration: 3.0, text: "Before tearless"),
                11: LyricLine(id: 11, timestamp: 36.4, duration: 3.0, text: "Before burning"),
                13: LyricLine(id: 13, timestamp: 45.28, duration: 3.0, text: "I'm burning, I'm burning"),
                14: LyricLine(id: 14, timestamp: 49.6, duration: 3.0, text: "After burning"),
            ],
            lockedThisPlay: [:],
            acceptedSessionLines: [12: LyricLine(
                id: 12, timestamp: 41.14, duration: 3.0, text: "I'm tearless, I'm fearless",
                words: [WordTimestamp(timestamp: 41.14, duration: 0.4, text: "I'm")]
            )]
        )
        XCTAssertEqual(incoherent.lines[2].timestamp, 41.14, accuracy: 0.01)
        XCTAssertEqual(incoherent.lines[2].words.count, 1)
        XCTAssertTrue(incoherent.matchedLineIDs.contains(12))
    }

    func testZeroLockRecordWithTenOrMoreAttemptsIsNotReliable() {
        let lines = (0..<12).map { idx in
            LyricLine(
                id: idx,
                timestamp: Double(idx * 3 + 2),
                duration: 2.0,
                text: "Line \(idx) lyrics",
                words: [
                    WordTimestamp(timestamp: Double(idx * 3 + 2), duration: 1.0, text: "Line "),
                    WordTimestamp(timestamp: Double(idx * 3 + 3), duration: 1.0, text: "lyrics"),
                ]
            )
        }
        let record = AudioSyncedLyricsRecord(
            trackId: "zero-lock-unlocked",
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: nil,
            alignedLineCount: 12,
            alignedLineIDs: Array(0..<12),
            sourceLineCount: 12,
            lines: lines,
            heardWords: [],
            lockedLineIDs: [],
            attemptedLineIDs: Array(0..<12),
            lockedAtPlayStart: 0,
            newlyLockedLineIDs: [],
            usedVocalIsolation: true
        )
        XCTAssertFalse(record.isReliable(expectedSourceLineCount: 12))
        XCTAssertFalse(record.canResumePartial(expectedSourceLineCount: 12))
    }

    func testSpanGainMaintainsConsistentScaleAcrossChunksAndCapsExtremeBursts() {
        var gain: Float?
        let nearSilence: [Float] = [0.00005, -0.00003]
        XCTAssertEqual(AudioLevel.applySpanGain(nearSilence, currentGain: &gain), nearSilence)
        XCTAssertNil(gain)

        let chunk1: [Float] = [0.25, -0.125]
        let scaled1 = AudioLevel.applySpanGain(chunk1, currentGain: &gain)
        XCTAssertEqual(scaled1[0], 0.95, accuracy: 0.001)
        XCTAssertNotNil(gain)

        // Second chunk in the same span keeps the same gain so adjacent chunks do not step-jump.
        let chunk2: [Float] = [0.50, -0.25]
        let scaled2 = AudioLevel.applySpanGain(chunk2, currentGain: &gain)
        XCTAssertEqual(scaled2[0], 1.90, accuracy: 0.001)

        // Extreme burst after a very quiet opening chunk caps gain safely.
        var quietGain: Float?
        _ = AudioLevel.applySpanGain([0.002], currentGain: &quietGain)
        let burst = AudioLevel.applySpanGain([0.8], currentGain: &quietGain)
        XCTAssertEqual(burst[0], 10.0, accuracy: 0.001)
    }

    @MainActor
    func testVocalIsolationFallsBackToRawMixForMissedInteriorLines() async throws {
        let lines = try await runRawMixFallback(fallbackLineOneStart: 6.1)
        XCTAssertEqual(lines[1].words.first?.timestamp ?? 0, 6.1, accuracy: 0.001)
    }

    @MainActor
    func testRawMixFallbackDropsRecoveredLineFarOffItsNeighbours() async throws {
        // Lines 0 and 2 sit on their provider starts; a raw-mix line 1.6 s early stretched over earlier audio.
        let lines = try await runRawMixFallback(fallbackLineOneStart: 4.4)
        XCTAssertGreaterThanOrEqual(lines[1].words.first?.timestamp ?? 6.0, 5.5)
    }

    @MainActor
    func testRawMixFallbackSkipsAModelSwitchedToMidTrack() async throws {
        let lines = try await runRawMixFallback(fallbackLineOneStart: 6.1, switchesModelAfterLaunch: true)
        XCTAssertTrue(lines[1].words.isEmpty, "the other model's line is not mixed into this model's sync")
    }

    @MainActor
    private func runRawMixFallback(fallbackLineOneStart: Double, switchesModelAfterLaunch: Bool = false) async throws -> [LyricLine] {
        final class AttenuatingSeparator: VocalIsolating, @unchecked Sendable {
            func vocals(left: [Float], right: [Float]) -> (left: [Float], right: [Float]) {
                // Crush vocal energy to simulate wide-stereo cancellation on separated stems.
                (left.map { $0 * 0.01 }, right.map { $0 * 0.01 })
            }
        }

        final class FallbackAwareTranscriber: AudioChunkTranscribing, LineAttemptReporting, @unchecked Sendable {
            private let lock = NSLock()
            private var attempted: Set<Int> = []
            private var confident: Set<Int> = []
            let isFallback: Bool
            let fallbackStart: Double
            var seenPeaks: [Float] = []

            init(isFallback: Bool, fallbackStart: Double) {
                self.isFallback = isFallback
                self.fallbackStart = fallbackStart
            }

            var attemptedLineIDs: Set<Int> { lock.withLock { attempted } }
            var confidentLineIDs: Set<Int> { lock.withLock { confident } }
            var nearlyConfidentLineIDs: Set<Int> { [] }
            func discardStaleOffset(lockedLineIDs: Set<Int>) -> Bool {
                false
            }

            func transcribe(_ request: AudioSyncManager.AudioChunkRequest) -> [RecognizedAudioWord] {
                let peak = request.samples.map { abs($0) }.max() ?? 0
                lock.withLock { seenPeaks.append(peak) }
                let end = request.chunkStartTime + Double(request.samples.count) / Double(request.sampleRate)
                if !isFallback {
                    var out: [RecognizedAudioWord] = []
                    if request.chunkStartTime <= 4.0, end >= 4.0 {
                        lock.withLock {
                            attempted.insert(0)
                            confident.insert(0)
                        }
                        out.append(RecognizedAudioWord(text: "First", startTime: 2.0, duration: 0.8, confidence: 0.4, sourceLineId: 0))
                        out.append(RecognizedAudioWord(text: "line", startTime: 2.9, duration: 0.8, confidence: 0.4, sourceLineId: 0))
                    }
                    if end >= 12.0 {
                        // Line 1 was attempted on separated vocals and dropped; line 2 matched.
                        lock.withLock {
                            attempted.formUnion([1, 2])
                            confident.insert(2)
                        }
                        out.append(RecognizedAudioWord(text: "Third", startTime: 10.0, duration: 0.8, confidence: 0.4, sourceLineId: 2))
                        out.append(RecognizedAudioWord(text: "line", startTime: 10.9, duration: 0.8, confidence: 0.4, sourceLineId: 2))
                    }
                    return out
                }
                // Fallback transcriber receives the unseparated raw mix and recovers missed line 1.
                lock.withLock {
                    attempted.insert(1)
                    confident.insert(1)
                }
                return [
                    RecognizedAudioWord(text: "Second", startTime: fallbackStart, duration: 0.7, confidence: 0.35, sourceLineId: 1),
                    RecognizedAudioWord(text: "line", startTime: fallbackStart + 0.8, duration: 0.7, confidence: 0.35, sourceLineId: 1),
                ]
            }

            func finishRun(continuesAfterGap: Bool) -> [RecognizedAudioWord] {
                []
            }
            func shutdown() {}
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneRawFallback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.audioSyncEngine = .lyricsAlignment
        state.vocalIsolationMode = .on
        state.isPlaying = true

        let lines = [
            LyricLine(id: 0, timestamp: 2.0, duration: 2.0, text: "First line"),
            LyricLine(id: 1, timestamp: 6.0, duration: 2.0, text: "Second line"),
            LyricLine(id: 2, timestamp: 10.0, duration: 2.0, text: "Third line"),
        ]
        let track = TrackInfo(id: "spotify:track:raw-fallback", title: "Chorus", artist: "Band", album: "Album", duration: 30, artworkURL: nil)
        let cache = AudioSyncedLyricsCache(directory: tempDir, maxEntries: 10)
        let capture = MockCapture()
        let captureStarted = expectation(description: "capture started")
        capture.onStart = { captureStarted.fulfill() }

        let launchCount = OSAllocatedUnfairLock(initialState: 0)

        let deps = AudioSyncManager.Dependencies(
            capture: capture,
            cacheQueue: DispatchQueue(label: "test.rawfallback.queue"),
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 6.0,
            usesProcessTap: false,
            launchLyricsAligner: { _, _ in
                let idx = launchCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                return FallbackAwareTranscriber(isFallback: idx > 1, fallbackStart: fallbackLineOneStart)
            },
            activeAlignmentModel: {
                guard switchesModelAfterLaunch else { return nil }
                // The preferred model changes once the session's aligner has launched.
                let launched = launchCount.withLock { $0 > 0 }
                return launched ? AlignerModelVariant.gpu.rawValue : AlignerModelVariant.neuralEngine.rawValue
            },
            isVocalSeparatorInstalled: { true },
            launchVocalSeparator: { AttenuatingSeparator() }
        )

        let manager = AudioSyncManager(state: state, cache: cache, dependencies: deps)
        state.setTrack(track, lyrics: lines)
        let loadDone = expectation(description: "loaded")
        manager.handleTrackLoaded(track: track, rawLines: lines) { loadDone.fulfill() }
        await fulfillment(of: [loadDone, captureStarted], timeout: 5.0)
        capture.onStart = nil

        let onAudioSamples = try XCTUnwrap(capture.onAudioSamples)
        let toneCount = 44100 * 7
        let chunkA = (0..<toneCount).map { Float(0.4 * sin(2 * Double.pi * 440 * Double($0) / 44100)) }
        let sideA = (0..<toneCount).map { Float(0.1 * sin(2 * Double.pi * 440 * Double($0) / 44100)) }
        state.updatePlayback(isPlaying: true, position: 7.0)
        onAudioSamples(CapturedAudio(
            samples: chunkA, side: sideA, sampleRate: 44100, capturedAt: ProcessInfo.processInfo.systemUptime - 7.0
        ))
        // Wait for chunk 1 to finish before sending chunk 2 so chunk 1 establishes the span cleanly.
        for _ in 0..<40 {
            if state.rawLyricLines.count == 3, !state.rawLyricLines[0].words.isEmpty { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        state.updatePlayback(isPlaying: true, position: 14.0)
        onAudioSamples(CapturedAudio(
            samples: chunkA, side: sideA, sampleRate: 44100, capturedAt: ProcessInfo.processInfo.systemUptime - 7.0
        ))

        // The chunk's update lands after its raw-mix fallback, so line #2 appearing means the fallback ran.
        var appliedChunk2 = false
        for _ in 0..<60 {
            if state.rawLyricLines.count == 3, !state.rawLyricLines[2].words.isEmpty {
                appliedChunk2 = true
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(
            launchCount.withLock { $0 },
            switchesModelAfterLaunch ? 1 : 2,
            "Expected primary aligner plus one raw-mix fallback pass unless the model changed"
        )
        manager.stop()
        let aligned = try XCTUnwrap(appliedChunk2 ? state.rawLyricLines : nil, "Expected chunk 2 to be aligned")
        XCTAssertFalse(aligned[0].words.isEmpty, "Primary isolated line #0 must remain aligned")
        XCTAssertFalse(aligned[2].words.isEmpty, "Primary isolated line #2 must remain aligned")
        return aligned
    }

    @MainActor
    func testRawMixFallbackDoesNotTriggerWithoutVocalIsolation() async throws {
        final class MissingLineTranscriber: AudioChunkTranscribing, LineAttemptReporting, @unchecked Sendable {
            private let lock = NSLock()
            private var attempted: Set<Int> = []
            var attemptedLineIDs: Set<Int> { lock.withLock { attempted } }
            var confidentLineIDs: Set<Int> { [0, 2] }
            var nearlyConfidentLineIDs: Set<Int> { [] }
            func discardStaleOffset(lockedLineIDs: Set<Int>) -> Bool {
                false
            }

            func transcribe(_ request: AudioSyncManager.AudioChunkRequest) -> [RecognizedAudioWord] {
                lock.withLock { attempted.formUnion([0, 1, 2]) }
                return [
                    RecognizedAudioWord(text: "First", startTime: 2.0, duration: 0.8, confidence: 0.4, sourceLineId: 0),
                    RecognizedAudioWord(text: "line", startTime: 2.9, duration: 0.8, confidence: 0.4, sourceLineId: 0),
                    RecognizedAudioWord(text: "Third", startTime: 10.0, duration: 0.8, confidence: 0.4, sourceLineId: 2),
                    RecognizedAudioWord(text: "line", startTime: 10.9, duration: 0.8, confidence: 0.4, sourceLineId: 2),
                ]
            }

            func finishRun(continuesAfterGap: Bool) -> [RecognizedAudioWord] {
                []
            }
            func shutdown() {}
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneNoFallback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.audioSyncEngine = .lyricsAlignment
        state.vocalIsolationMode = .off
        state.isPlaying = true

        let lines = [
            LyricLine(id: 0, timestamp: 2.0, duration: 2.0, text: "First line"),
            LyricLine(id: 1, timestamp: 6.0, duration: 2.0, text: "Second line"),
            LyricLine(id: 2, timestamp: 10.0, duration: 2.0, text: "Third line"),
        ]
        let track = TrackInfo(id: "spotify:track:no-fallback", title: "Dry", artist: "Band", album: "Album", duration: 30, artworkURL: nil)
        let cache = AudioSyncedLyricsCache(directory: tempDir, maxEntries: 10)
        let capture = MockCapture()
        let captureStarted = expectation(description: "capture started")
        capture.onStart = { captureStarted.fulfill() }

        let launchCount = OSAllocatedUnfairLock(initialState: 0)

        let deps = AudioSyncManager.Dependencies(
            capture: capture,
            cacheQueue: DispatchQueue(label: "test.nofallback.queue"),
            hasScreenCaptureAccess: { true },
            requestScreenCaptureAccess: {},
            chunkDurationSeconds: 6.0,
            usesProcessTap: false,
            launchLyricsAligner: { _, _ in
                launchCount.withLock { $0 += 1 }
                return MissingLineTranscriber()
            },
            isVocalSeparatorInstalled: { false }
        )

        let manager = AudioSyncManager(state: state, cache: cache, dependencies: deps)
        let loadDone = expectation(description: "loaded")
        manager.handleTrackLoaded(track: track, rawLines: lines) { loadDone.fulfill() }
        await fulfillment(of: [loadDone, captureStarted], timeout: 5.0)
        capture.onStart = nil

        let onAudioSamples = try XCTUnwrap(capture.onAudioSamples)
        let chunk = [Float](repeating: 0.4, count: 16000 * 14)
        state.updatePlayback(isPlaying: true, position: 0.0)
        onAudioSamples(CapturedAudio(samples: chunk, side: [], sampleRate: 16000, capturedAt: 0.0))

        for _ in 0..<25 {
            if state.rawLyricLines.count == 3, !state.rawLyricLines[2].words.isEmpty { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(launchCount.withLock { $0 }, 1, "Raw-mix fallback must not run when vocal isolation is off")
        manager.stop()
    }
}
