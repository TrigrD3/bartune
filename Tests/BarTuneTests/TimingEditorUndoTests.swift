import AppKit
@testable import BarTune
import XCTest

@MainActor
final class TimingEditorUndoTests: XCTestCase {
    func testUndoAndRedoLineNudgeUpdatesRevisionAndReturnsToBaseline() async {
        let (_, model, _) = await makeEditor(lines: [
            LyricLine(id: 0, timestamp: 3.0, text: "First line"),
            LyricLine(id: 1, timestamp: 8.0, text: "Second line"),
        ])
        let baselineRevision = model.draftRevision
        XCTAssertFalse(model.hasPendingChanges)
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(model.canRedo)

        model.nudgeLine(at: 0, by: 0.25)
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.25, accuracy: 0.001)
        XCTAssertTrue(model.hasPendingChanges)
        XCTAssertTrue(model.canUndo)
        XCTAssertGreaterThan(model.draftRevision, baselineRevision)
        let editedRevision = model.draftRevision

        model.undo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.0, accuracy: 0.001)
        XCTAssertFalse(model.hasPendingChanges)
        XCTAssertFalse(model.canUndo)
        XCTAssertTrue(model.canRedo)
        XCTAssertGreaterThan(model.draftRevision, editedRevision)
        let undoneRevision = model.draftRevision

        model.redo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.25, accuracy: 0.001)
        XCTAssertTrue(model.hasPendingChanges)
        XCTAssertTrue(model.canUndo)
        XCTAssertFalse(model.canRedo)
        XCTAssertGreaterThan(model.draftRevision, undoneRevision)
    }

    func testUndoAndRedoInsertAndDeleteLine() async throws {
        let (_, model, _) = await makeEditor(lines: [
            LyricLine(id: 0, timestamp: 2.0, text: "Alpha"),
            LyricLine(id: 1, timestamp: 5.0, text: "Beta"),
        ])
        let alphaId = try XCTUnwrap(model.session.lines.first?.id)
        model.selectedLineId = alphaId

        let insertedIndex = model.addLine(after: 0)
        XCTAssertEqual(insertedIndex, 1)
        XCTAssertEqual(model.session.lines.count, 3)
        XCTAssertTrue(model.hasPendingChanges)

        model.undo()
        XCTAssertEqual(model.session.lines.map(\.text), ["Alpha", "Beta"])
        XCTAssertEqual(model.selectedLineId, alphaId)
        XCTAssertFalse(model.hasPendingChanges)

        model.redo()
        XCTAssertEqual(model.session.lines.count, 3)
        XCTAssertEqual(model.session.lines[1].text, "")

        model.deleteLine(at: 0)
        XCTAssertEqual(model.session.lines.count, 2)
        XCTAssertEqual(model.session.lines[0].text, "")

        model.undo()
        XCTAssertEqual(model.session.lines.count, 3)
        XCTAssertEqual(model.session.lines[0].text, "Alpha")

        model.redo()
        XCTAssertEqual(model.session.lines.count, 2)
        XCTAssertEqual(model.session.lines[0].text, "")
    }

    func testTimelineDragCoalescesIntoSingleUndoStep() async {
        let (_, model, _) = await makeEditor(lines: [
            LyricLine(
                id: 0,
                timestamp: 4.0,
                text: "Hello world",
                words: [
                    WordTimestamp(timestamp: 4.0, duration: 0.5, text: "Hello "),
                    WordTimestamp(timestamp: 4.5, duration: 0.5, text: "world"),
                ]
            ),
        ])

        model.beginTimelineDrag()
        model.session.translateLine(at: 0, originStart: 4.0, originEnd: nil, originWordTimestamps: [4.0, 4.5], delta: 0.2)
        model.session.translateLine(at: 0, originStart: 4.0, originEnd: nil, originWordTimestamps: [4.0, 4.5], delta: 0.6)
        model.session.translateLine(at: 0, originStart: 4.0, originEnd: nil, originWordTimestamps: [4.0, 4.5], delta: 1.5)
        model.endTimelineDrag()

        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 5.5, accuracy: 0.001)
        XCTAssertEqual(model.session.lines[0].words[0].timestamp ?? -1, 5.5, accuracy: 0.001)
        XCTAssertEqual(model.session.lines[0].words[1].timestamp ?? -1, 6.0, accuracy: 0.001)
        XCTAssertTrue(model.hasPendingChanges)

        // One undo reverts the entire drag back to baseline.
        model.undo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 4.0, accuracy: 0.001)
        XCTAssertEqual(model.session.lines[0].words[0].timestamp ?? -1, 4.0, accuracy: 0.001)
        XCTAssertEqual(model.session.lines[0].words[1].timestamp ?? -1, 4.5, accuracy: 0.001)
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(model.hasPendingChanges)

        // One redo reapplies the final dragged position.
        model.redo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 5.5, accuracy: 0.001)
        XCTAssertEqual(model.session.lines[0].words[1].timestamp ?? -1, 6.0, accuracy: 0.001)
    }

    func testNoOpTimelineDragDoesNotRegisterUndo() async {
        let (_, model, _) = await makeEditor(lines: [
            LyricLine(id: 0, timestamp: 4.0, text: "Still"),
        ])

        model.beginTimelineDrag()
        model.endTimelineDrag()
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(model.hasPendingChanges)
    }

    func testUndoAndRedoTimestampAndWordEdits() async {
        let (_, model, _) = await makeEditor(lines: [
            LyricLine(
                id: 0,
                timestamp: 2.0,
                text: "One two",
                words: [
                    WordTimestamp(timestamp: 2.0, duration: 0.4, text: "One "),
                    WordTimestamp(timestamp: 2.5, duration: 0.5, text: "two"),
                ]
            ),
        ])

        model.setLineTimestamp(at: 0, to: 3.0)
        model.setLineEndTimestamp(at: 0, to: 6.5)
        model.nudgeWord(lineIndex: 0, wordIndex: 1, by: 0.3)
        model.setWordTimestamp(lineIndex: 0, wordIndex: 0, to: 2.2)

        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.0, accuracy: 0.001)
        XCTAssertEqual(model.session.lines[0].endTimestamp ?? -1, 6.5, accuracy: 0.001)
        XCTAssertEqual(model.session.lines[0].words[0].timestamp ?? -1, 2.2, accuracy: 0.001)
        XCTAssertEqual(model.session.lines[0].words[1].timestamp ?? -1, 2.8, accuracy: 0.001)

        model.undo()
        XCTAssertEqual(model.session.lines[0].words[0].timestamp ?? -1, 2.0, accuracy: 0.001)
        model.undo()
        XCTAssertEqual(model.session.lines[0].words[1].timestamp ?? -1, 2.5, accuracy: 0.001)
        model.undo()
        XCTAssertNil(model.session.lines[0].endTimestamp)
        model.undo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 2.0, accuracy: 0.001)
        XCTAssertFalse(model.hasPendingChanges)

        model.redo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.0, accuracy: 0.001)
        XCTAssertTrue(model.hasPendingChanges)
    }

    func testUndoAndRedoWordSplitClearWordsAndCoalescedTextEdit() async {
        let (_, model, _) = await makeEditor(lines: [
            LyricLine(id: 0, timestamp: 1.0, text: "Hello world"),
        ])

        model.beginWordPass(forLine: 0)
        XCTAssertEqual(model.session.lines[0].words.map(\.text), ["Hello ", "world"])

        // Undo stops the active word stamping pass and reverts the word split.
        model.undo()
        XCTAssertEqual(model.session.stampingMode, .off)
        XCTAssertTrue(model.session.lines[0].words.isEmpty)
        XCTAssertFalse(model.hasPendingChanges)

        model.redo()
        XCTAssertEqual(model.session.lines[0].words.map(\.text), ["Hello ", "world"])

        // Coalesced field text edit clears words on text change; one undo restores text and words.
        model.beginFieldEdit()
        model.updateLineText(at: 0, to: "Hello")
        model.updateLineText(at: 0, to: "Hello there")
        model.endFieldEdit()
        XCTAssertEqual(model.session.lines[0].text, "Hello there")
        XCTAssertTrue(model.session.lines[0].words.isEmpty)

        model.undo()
        XCTAssertEqual(model.session.lines[0].text, "Hello world")
        XCTAssertEqual(model.session.lines[0].words.map(\.text), ["Hello ", "world"])

        model.clearWords(forLine: 0)
        XCTAssertTrue(model.session.lines[0].words.isEmpty)
        model.undo()
        XCTAssertEqual(model.session.lines[0].words.map(\.text), ["Hello ", "world"])
    }

    func testUndoStampStopsActiveStampingPassCleanly() async {
        let (state, model, _) = await makeEditor(lines: [
            LyricLine(id: 0, timestamp: 1.0, text: "Line one"),
            LyricLine(id: 1, timestamp: 5.0, text: "Line two"),
        ])
        state.updatePlayback(isPlaying: true, position: 12.0, sampledAt: PlaybackClock.now())
        await deliverEditorUpdates()

        model.session.beginLinePass(from: 0)
        model.stampNow()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 12.0, accuracy: 0.001)
        XCTAssertEqual(model.session.stampingMode, .lines)
        XCTAssertTrue(model.session.canUndoStamp)

        model.undo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 1.0, accuracy: 0.001)
        XCTAssertEqual(model.session.stampingMode, .off)
        XCTAssertFalse(model.session.canUndoStamp)
        XCTAssertFalse(model.hasPendingChanges)

        model.redo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 12.0, accuracy: 0.001)
        XCTAssertEqual(model.session.stampingMode, .off)
        XCTAssertTrue(model.hasPendingChanges)
    }

    func testUndoToBaselineWithPendingAudioSyncRefreshReloadsLinesAfterUndo() async throws {
        let (state, model, _) = await makeEditor(
            lines: [LyricLine(id: 0, timestamp: 10.0, text: "Original")],
            audioSyncEngine: .lyricsAlignment
        )

        model.nudgeLine(at: 0, by: 0.5)
        state.applyAudioSyncedLines([LyricLine(id: 0, timestamp: 10.75, text: "Original")])
        // The refresh stays pending while the nudge is an unsaved edit.
        try await Task.sleep(nanoseconds: 50_000_000)

        // Before the fix, undoing to the baseline reloaded lines inside `undoManager.undo()`, and
        // the `removeAllActions()` in `installLines` reset `isUndoing` mid-undo so the manager
        // kept re-invoking the freshly registered action and the app hung at 100% CPU.
        model.undo()

        XCTAssertEqual(model.session.lines.first?.timestamp ?? -1, 10.75, accuracy: 0.001)
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(model.canRedo)
    }

    func testUndoAndRedoDuringTimelineDragAreNoOps() async {
        let (_, model, _) = await makeEditor(lines: [
            LyricLine(id: 0, timestamp: 10.0, text: "First"),
            LyricLine(id: 1, timestamp: 20.0, text: "Second"),
        ])
        model.nudgeLine(at: 1, by: 0.5)

        model.beginTimelineDrag()
        model.session.translateLine(at: 0, originStart: 10.0, originEnd: nil, originWordTimestamps: [], delta: 1.0)

        // Undo and redo pause while a drag is in flight so the drag stays one undo step.
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(model.canRedo)
        model.undo()
        model.redo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 11.0, accuracy: 0.001)
        XCTAssertEqual(model.session.lines[1].timestamp ?? -1, 20.5, accuracy: 0.001)

        model.session.translateLine(at: 0, originStart: 10.0, originEnd: nil, originWordTimestamps: [], delta: 2.0)
        model.endTimelineDrag()

        XCTAssertTrue(model.canUndo)
        XCTAssertFalse(model.canRedo)

        // One undo reverts the drag but keeps the earlier nudge step undoable.
        model.undo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 10.0, accuracy: 0.001)
        XCTAssertEqual(model.session.lines[1].timestamp ?? -1, 20.5, accuracy: 0.001)
        XCTAssertTrue(model.canUndo)

        model.undo()
        XCTAssertEqual(model.session.lines[1].timestamp ?? -1, 20.0, accuracy: 0.001)
        XCTAssertFalse(model.canUndo)

        model.redo()
        model.redo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 12.0, accuracy: 0.001)
        XCTAssertEqual(model.session.lines[1].timestamp ?? -1, 20.5, accuracy: 0.001)
    }

    func testTearDownClearsUndoHistory() async {
        let (_, model, _) = await makeEditor(lines: [
            LyricLine(id: 0, timestamp: 3.0, text: "Original"),
        ])
        model.nudgeLine(at: 0, by: 0.5)
        XCTAssertTrue(model.canUndo)

        model.tearDown()
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(model.canRedo)

        model.undo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.5, accuracy: 0.001)
    }

    func testReloadCurrentTrackClearsUndoHistory() async {
        let (_, model, _) = await makeEditor(lines: [
            LyricLine(id: 0, timestamp: 3.0, text: "Original"),
        ])
        model.nudgeLine(at: 0, by: 0.5)
        XCTAssertTrue(model.canUndo)

        model.loadCurrentTrack()
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(model.canRedo)

        // Undo after a reload leaves the freshly loaded lines intact.
        model.undo()
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.0, accuracy: 0.001)
        XCTAssertFalse(model.hasPendingChanges)
    }

    func testSourceSwitchClearsUndoHistory() async {
        let (_, model, _) = await makeEditor(lines: [
            LyricLine(id: 0, timestamp: 3.0, text: "Original"),
        ])
        model.nudgeLine(at: 0, by: 0.5)
        XCTAssertTrue(model.canUndo)

        model.selectSource(.custom)
        await model.customRecordLoad?.value
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(model.canRedo)

        model.undo()
        XCTAssertTrue(model.session.lines.isEmpty)
    }

    func testDeleteCustomLyricsClearsUndoHistory() async {
        let (_, model, track) = await makeEditor(lines: [
            LyricLine(id: 0, timestamp: 3.0, text: "Original"),
        ], onDeleteCustom: { _ in [LyricLine(id: 0, timestamp: 9.0, text: "Fallback")] })
        model.nudgeLine(at: 0, by: 0.5)
        XCTAssertTrue(model.canUndo)

        model.deleteCustomLyrics(for: track)
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(model.canRedo)

        // Undo after Delete Custom leaves the fallback lines intact.
        model.undo()
        XCTAssertEqual(model.session.lines.map(\.text), ["Fallback"])
        XCTAssertEqual(model.session.lines.first?.timestamp ?? -1, 9.0, accuracy: 0.001)
    }

    func testActionWhileTextFieldFocusedFlushesFieldEditInOrder() async {
        let (_, model, _) = await makeEditor(lines: [
            LyricLine(id: 0, timestamp: 3.0, text: "Original"),
        ])

        // Simulate typing in a focused TextField, then clicking a nudge button before the field resigns focus.
        model.beginFieldEdit()
        model.updateLineText(at: 0, to: "Edited")
        model.nudgeLine(at: 0, by: 0.5)
        model.endFieldEdit()

        XCTAssertEqual(model.session.lines[0].text, "Edited")
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.5, accuracy: 0.001)

        // First undo reverts the nudge, keeping the edited text.
        model.undo()
        XCTAssertEqual(model.session.lines[0].text, "Edited")
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.0, accuracy: 0.001)

        // Second undo reverts the text edit back to baseline.
        model.undo()
        XCTAssertEqual(model.session.lines[0].text, "Original")
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.0, accuracy: 0.001)
        XCTAssertFalse(model.hasPendingChanges)
    }

    func testWindowRoutesUndoAndRedoWithoutReplacingFieldEditorUndoManager() async throws {
        let defaults = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: defaults)
        let track = TrackInfo(id: "win-undo", title: "Track", artist: "Artist", album: "", duration: 120, artworkURL: nil)
        state.setTrack(track, lyrics: [LyricLine(id: 0, timestamp: 3.0, text: "Original")])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let controller = LyricTimingEditorWindowController(
            state: state,
            customLyricsStore: CustomLyricsStore(directory: directory),
            onSeek: { _, _ in },
            onTogglePlayPause: { _ in },
            onSelectSource: { _, _, _ in [] },
            onSaveCustom: { _, _, _ in },
            onDeleteCustom: { _ in [] }
        )
        controller.show()
        defer {
            for win in NSApp.windows where win.delegate === controller {
                win.close()
            }
        }
        let model = try XCTUnwrap(controller.model)
        await model.customRecordLoad?.value

        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === controller } as? LyricTimingEditorWindow)
        XCTAssertNotIdentical(window.undoManager, model.undoManager, "AppKit field editor must keep its own groupsByEvent=true UndoManager")

        model.nudgeLine(at: 0, by: 0.5)
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.5, accuracy: 0.001)

        // Send the actions from a responder inside the window so they travel up the responder
        // chain, the way the Undo menu items do, instead of calling the window override directly.
        let contentView = try XCTUnwrap(window.contentView)
        window.makeFirstResponder(contentView)
        XCTAssertTrue((window.firstResponder ?? window).tryToPerform(Selector(("undo:")), with: nil))
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.0, accuracy: 0.001)
        XCTAssertFalse(model.hasPendingChanges)

        XCTAssertTrue((window.firstResponder ?? window).tryToPerform(Selector(("redo:")), with: nil))
        XCTAssertEqual(model.session.lines[0].timestamp ?? -1, 3.5, accuracy: 0.001)
        XCTAssertTrue(model.hasPendingChanges)
    }

    func testWindowRoutesUndoToFieldEditorWhenTextFieldIsFirstResponder() async throws {
        let defaults = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: defaults)
        let track = TrackInfo(id: "win-field-undo", title: "Track", artist: "Artist", album: "", duration: 120, artworkURL: nil)
        state.setTrack(track, lyrics: [LyricLine(id: 0, timestamp: 3.0, text: "Original")])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let controller = LyricTimingEditorWindowController(
            state: state,
            customLyricsStore: CustomLyricsStore(directory: directory),
            onSeek: { _, _ in },
            onTogglePlayPause: { _ in },
            onSelectSource: { _, _, _ in [] },
            onSaveCustom: { _, _, _ in },
            onDeleteCustom: { _ in [] }
        )
        controller.show()
        defer {
            for win in NSApp.windows where win.delegate === controller {
                win.close()
            }
        }
        let model = try XCTUnwrap(controller.model)
        await model.customRecordLoad?.value

        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === controller } as? LyricTimingEditorWindow)
        model.nudgeLine(at: 0, by: 0.5)
        let linesBefore = model.session.lines
        let modelCanUndo = model.canUndo

        // A bare NSTextView resolves its undo manager from the window, so this test view carries one.
        let textView = UndoManagerOwningTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 32))
        let manager = textView.testUndoManager
        let hostingView = try XCTUnwrap(window.contentView)
        hostingView.addSubview(textView)
        XCTAssertTrue(window.makeFirstResponder(textView))
        XCTAssertIdentical(textView.undoManager, manager)
        XCTAssertNotIdentical(manager, model.undoManager)

        // Simulate typed text whose undo lives on the field editor's own manager. The handler
        // re-registers while undoing so a redo step exists, like NSUndoManager text undo does.
        textView.string = "Hello"
        manager.beginUndoGrouping()
        manager.registerUndo(withTarget: textView) { target in
            let previous = target.string
            target.string = ""
            manager.registerUndo(withTarget: target) { undoTarget in
                undoTarget.string = previous
            }
        }
        manager.endUndoGrouping()
        XCTAssertTrue(manager.canUndo)

        XCTAssertTrue(textView.tryToPerform(Selector(("undo:")), with: nil))
        XCTAssertEqual(textView.string, "")
        XCTAssertFalse(manager.canUndo)
        XCTAssertTrue(manager.canRedo)

        // The model's pending nudge must survive: only the typing undo ran.
        XCTAssertEqual(model.session.lines, linesBefore)
        XCTAssertTrue(model.canUndo)
        XCTAssertEqual(model.canUndo, modelCanUndo)

        XCTAssertTrue(textView.tryToPerform(Selector(("redo:")), with: nil))
        XCTAssertEqual(textView.string, "Hello")
    }

    private func makeEditor(
        lines: [LyricLine],
        audioSyncEngine: AudioSyncEngine = .off,
        onDeleteCustom: @escaping (TrackInfo) throws -> [LyricLine] = { _ in [] }
    ) async -> (LyricsState, LyricTimingEditorModel, TrackInfo) {
        let defaults = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: defaults)
        let track = TrackInfo(id: "undo-track", title: "Track", artist: "Artist", album: "", duration: 120, artworkURL: nil)
        state.setTrack(track, lyrics: lines)
        state.audioSyncEngine = audioSyncEngine
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = LyricTimingEditorModel(
            state: state,
            customLyricsStore: CustomLyricsStore(directory: directory),
            onSeek: { _, _ in },
            onTogglePlayPause: { _ in },
            onSelectSource: { _, _, _ in [] },
            onSaveCustom: { _, _, _ in },
            onDeleteCustom: onDeleteCustom
        )
        await model.customRecordLoad?.value
        return (state, model, track)
    }

    private func deliverEditorUpdates() async {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform { continuation.resume() }
        }
    }
}

/// An `NSTextView` whose typing undo always lives on its own manager, standing in for the
/// field editor that AppKit supplies for a focused SwiftUI `TextField`.
private final class UndoManagerOwningTextView: NSTextView {
    let testUndoManager = UndoManager()

    override var undoManager: UndoManager? { testUndoManager }
}
