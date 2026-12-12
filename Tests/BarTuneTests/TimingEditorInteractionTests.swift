@testable import BarTune
import XCTest

final class TimingEditorInteractionTests: XCTestCase {
    func testBlankLineWithOnlyAnEndTimeRequiresDeletionConfirmation() {
        XCTAssertTrue(EditableLine(text: " ", endTimestamp: 4.5).requiresDeletionConfirmation)
        XCTAssertFalse(EditableLine(text: " ").requiresDeletionConfirmation)
    }

    @MainActor
    func testTimelineDragBlocksStampsUntilRelease() async {
        let (_, model, _) = await makeEditor()
        model.session.beginLinePass()
        model.beginTimelineDrag()
        XCTAssertFalse(model.canStampNow)
        model.stampNow()
        XCTAssertEqual(model.session.nextLineIndex, 0)
        XCTAssertEqual(model.session.lines.first?.timestamp, 3)

        model.endTimelineDrag()
        XCTAssertTrue(model.canStampNow)
        model.stampNow()
        XCTAssertEqual(model.session.nextLineIndex, 1)
    }

    @MainActor
    func testCleanDragAppliesPendingAlignmentAfterRelease() async {
        let (state, model, _) = await makeEditor()
        let originalID = model.session.lines.first?.id
        model.beginTimelineDrag()
        state.audioSyncEngine = .lyricsAlignment
        state.applyAudioSyncedLines([LyricLine(id: 0, timestamp: 4, text: "Aligned")])
        await deliverEditorUpdates()
        XCTAssertEqual(model.selectedSource, .defaultSource)
        XCTAssertEqual(model.session.lines.first?.id, originalID)

        model.endTimelineDrag()
        XCTAssertEqual(model.selectedSource, .automatic)
        XCTAssertEqual(model.session.lines.first?.text, "Aligned")
        XCTAssertFalse(model.hasUnsavedEdits)
    }

    @MainActor
    func testDragRefreshWaitsForFieldEditingAndStampingToFinish() async {
        let (state, model, _) = await makeEditor(engine: .lyricsAlignment)
        model.beginTimelineDrag()
        state.applyAudioSyncedLines([LyricLine(id: 0, timestamp: 9, text: "Aligned")])
        await deliverEditorUpdates()
        model.beginFieldEdit()
        model.session.beginLinePass()

        model.endTimelineDrag()
        XCTAssertEqual(model.session.lines.first?.text, "Original")
        model.endFieldEdit()
        XCTAssertEqual(model.session.lines.first?.text, "Original")
        model.session.stopStamping()
        XCTAssertEqual(model.session.lines.first?.text, "Aligned")
    }

    @MainActor
    func testEditedDragPreservesItsTimingAfterPendingRefresh() async {
        let (state, model, _) = await makeEditor(engine: .lyricsAlignment)
        let originalID = model.session.lines.first?.id
        model.beginTimelineDrag()
        state.applyAudioSyncedLines([LyricLine(id: 0, timestamp: 8, text: "Replacement")])
        await deliverEditorUpdates()
        model.session.setLineTimestamp(at: 0, to: 5.5)
        model.endTimelineDrag()
        XCTAssertEqual(model.session.lines.first?.id, originalID)
        XCTAssertEqual(model.session.lines.first?.text, "Original")
        XCTAssertEqual(model.session.lines.first?.timestamp, 5.5)
        XCTAssertTrue(model.hasUnsavedEdits)
    }

    @MainActor
    func testDefaultLyricsRefreshAfterIdleRetainsRowsUntilNewLyricsArrive() async throws {
        let (state, model, track) = await makeEditor()
        let originalID = try XCTUnwrap(model.session.lines.first?.id)
        state.setTrack(nil, lyrics: [])
        await deliverEditorUpdates()
        state.setTrack(track, lyrics: [])
        await deliverEditorUpdates()
        XCTAssertEqual(model.session.lines.first?.id, originalID)

        state.setTrack(track, lyrics: [LyricLine(id: 0, timestamp: 7, text: "Fetched again")])
        await deliverEditorUpdates()
        XCTAssertEqual(model.selectedSource, .defaultSource)
        XCTAssertEqual(model.session.lines.first?.text, "Fetched again")
        XCTAssertEqual(model.session.lines.first?.timestamp, 7)
        XCTAssertFalse(model.hasUnsavedEdits)
    }

    @MainActor
    func testRulerScrubPreviewBlocksLiveStampingUntilEnded() async {
        let (_, model, _) = await makeEditor()
        model.session.beginLinePass(from: 0)
        XCTAssertTrue(model.canStampNow)

        model.previewScrub(to: 80.0)
        XCTAssertFalse(model.canStampNow)
        model.stampNow()
        XCTAssertEqual(model.session.nextLineIndex, 0)
        XCTAssertEqual(model.session.lines.first?.timestamp, 3)

        model.endScrub(commit: false)
        XCTAssertTrue(model.canStampNow)
        model.stampNow()
        XCTAssertEqual(model.session.nextLineIndex, 1)
    }

    @MainActor
    func testTapsStampTheHeardAudioWhileSeeksStartFromThePlayer() async {
        var seeks: [Double] = []
        let (state, model, _) = await makeEditor(onSeek: { _, seconds in seeks.append(seconds) })
        state.outputLatencySeconds = 0.18
        // A sample time in the future holds the player clock at 30 s.
        state.updatePlayback(isPlaying: true, position: 30, playbackRate: 1, sampledAt: PlaybackClock.now().addingTimeInterval(60))
        await deliverEditorUpdates()

        XCTAssertEqual(model.currentEditorPlaybackPosition(), 29.82, accuracy: 1e-9)
        model.session.beginLinePass()
        model.stampNow()
        XCTAssertEqual(model.session.lines.first?.timestamp ?? -1, 29.82, accuracy: 1e-9)

        model.nudgePlayback(by: 5)
        XCTAssertEqual(seeks, [35])
    }

    @MainActor
    func testLineLoopDoesNotSeekAgainWhileItsStartIsStillInTheOutputPath() async {
        var seeks: [Double] = []
        let (state, model, _) = await makeEditor(onSeek: { _, seconds in seeks.append(seconds) })
        // Longer than the loop's 0.5 s grace before the line start, as on AirPlay.
        state.outputLatencySeconds = 0.8
        state.updatePlayback(isPlaying: true, position: 3, sampledAt: PlaybackClock.now().addingTimeInterval(60))
        await deliverEditorUpdates()
        XCTAssertEqual(model.currentEditorPlaybackPosition(), 2.2, accuracy: 1e-9)

        model.loopMode = .line
        XCTAssertEqual(seeks, [], "The player already sits at the line start")
        model.checkLoop(at: model.currentEditorPlaybackPosition(), now: PlaybackClock.now().addingTimeInterval(1))
        XCTAssertEqual(seeks, [], "The line start has not reached the speakers yet")
        model.loopMode = .off
    }

    @MainActor
    func testSongLoopSeeksBackBeforeThePlayerReachesTheTrackEndOnHighLatencyOutput() async {
        var seeks: [Double] = []
        let (state, model, _) = await makeEditor(onSeek: { _, seconds in seeks.append(seconds) })
        state.outputLatencySeconds = 0.8
        // Past the 0.6 s track-end margin in player time, while the heard audio is still before it.
        state.updatePlayback(isPlaying: true, position: 119.5, sampledAt: PlaybackClock.now().addingTimeInterval(60))
        await deliverEditorUpdates()

        model.loopMode = .song
        model.checkLoop(at: model.currentEditorPlaybackPosition(), now: PlaybackClock.now().addingTimeInterval(1))
        XCTAssertEqual(seeks, [0])
        model.loopMode = .off
    }

    @MainActor
    func testLineLoopSeeksToAnEarlyLineWhileThePlayerIsStillBeforeIt() async {
        var seeks: [Double] = []
        let (state, model, _) = await makeEditor(onSeek: { _, seconds in seeks.append(seconds) })
        state.outputLatencySeconds = 0.8
        model.session.setLineTimestamp(at: 0, to: 0.6)
        // The heard position clamps to 0 here, so adding the lag back would place the player at 0.8.
        state.updatePlayback(isPlaying: true, position: 0, sampledAt: PlaybackClock.now().addingTimeInterval(60))
        await deliverEditorUpdates()

        model.loopMode = .line
        XCTAssertEqual(seeks, [0.6])
        model.loopMode = .off
    }

    func testTranslateAndNudgeLineBoundDeltaByEarliestTimedWord() {
        let initialWords = [
            EditableWord(text: "early ", timestamp: 0.25),
            EditableWord(text: "late", timestamp: 0.75),
        ]
        var dragged = LyricTimingSession(editableLines: [
            EditableLine(text: "early late", timestamp: 2.0, words: initialWords),
        ])
        dragged.translateLine(
            at: 0,
            originStart: 2.0,
            originEnd: nil,
            originWordTimestamps: [0.25, 0.75],
            delta: -2.0
        )
        XCTAssertEqual(dragged.lines[0].timestamp ?? -1, 1.75, accuracy: 0.001)
        XCTAssertEqual(dragged.lines[0].words[0].timestamp ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(dragged.lines[0].words[1].timestamp ?? -1, 0.50, accuracy: 0.001)

        var nudged = LyricTimingSession(editableLines: [
            EditableLine(text: "early late", timestamp: 2.0, words: initialWords),
        ])
        nudged.nudgeLine(at: 0, by: -2.0)
        XCTAssertEqual(nudged.lines[0].timestamp ?? -1, 1.75, accuracy: 0.001)
        XCTAssertEqual(nudged.lines[0].words[0].timestamp ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(nudged.lines[0].words[1].timestamp ?? -1, 0.50, accuracy: 0.001)
    }

    func testDerivedLineEndBoundsManualWordByNextWordStart() {
        let line = EditableLine(
            text: "one two",
            timestamp: 10.0,
            words: [
                EditableWord(text: "one ", timestamp: 16.0, preservedDuration: nil),
                EditableWord(text: "two", timestamp: 16.1, preservedDuration: 0.0),
            ]
        )
        let end = LyricTimingSession.derivedLineEnd(
            for: line,
            nextLaterStart: nil,
            fallbackDuration: TimelineLayoutMath.finalLineFallbackDuration
        )
        XCTAssertEqual(end ?? -1, 16.1, accuracy: 0.001)
    }

    @MainActor
    private func makeEditor(
        engine: AudioSyncEngine = .off,
        onSeek: @escaping (String, Double) -> Void = { _, _ in }
    ) async -> (LyricsState, LyricTimingEditorModel, TrackInfo) {
        let defaults = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: defaults)
        state.audioSyncEngine = engine
        let track = TrackInfo(id: "timeline", title: "Track", artist: "Artist", album: "", duration: 120, artworkURL: nil)
        state.setTrack(track, lyrics: [LyricLine(id: 0, timestamp: 3, text: "Original")])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = LyricTimingEditorModel(
            state: state,
            customLyricsStore: CustomLyricsStore(directory: directory),
            onSeek: onSeek,
            onTogglePlayPause: { _ in },
            onSelectSource: { _, _, _ in [] },
            onSaveCustom: { _, _, _ in },
            onDeleteCustom: { _ in [] }
        )
        await model.customRecordLoad?.value
        return (state, model, track)
    }

    /// The model receives state publications on RunLoop.main. Enqueue behind those deliveries.
    private func deliverEditorUpdates() async {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform { continuation.resume() }
        }
    }
}
