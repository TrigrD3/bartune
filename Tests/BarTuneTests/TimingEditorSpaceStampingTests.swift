@testable import BarTune
import Combine
import XCTest

final class TimingEditorSpaceStampingTests: XCTestCase {
    @MainActor
    private struct EditorFixture {
        let controller: LyricTimingEditorWindowController
        let model: LyricTimingEditorModel
        let window: LyricTimingEditorWindow
        let firstLineID: UUID
    }

    @MainActor
    private func makeShownEditor() async throws -> EditorFixture {
        let defaults = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: defaults)
        let track = TrackInfo(id: "space-stamp", title: "Track", artist: "Artist", album: "", duration: 120, artworkURL: nil)
        state.setTrack(track, lyrics: [
            LyricLine(id: 0, timestamp: 3, text: "First line", words: [
                WordTimestamp(timestamp: 3, text: "First"),
                WordTimestamp(timestamp: 3.5, text: "line"),
            ]),
            LyricLine(id: 1, timestamp: 6, text: "Second line"),
        ])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let controller = LyricTimingEditorWindowController(
            state: state,
            customLyricsStore: CustomLyricsStore(directory: directory),
            onSeek: { _, _ in },
            onTogglePlayPause: { _ in },
            onSelectSource: { _, _, lines in lines ?? [] },
            onSaveCustom: { _, _, _ in },
            onDeleteCustom: { _ in [] }
        )
        controller.show()
        let model = try XCTUnwrap(controller.model)
        await model.customRecordLoad?.value
        let window = try XCTUnwrap(
            NSApp.windows.first { $0.delegate === controller } as? LyricTimingEditorWindow
        )
        let firstLineID = try XCTUnwrap(model.session.lines.first?.id)
        return EditorFixture(controller: controller, model: model, window: window, firstLineID: firstLineID)
    }

    @MainActor
    private func editableTextField(matching text: String, in view: NSView) -> NSTextField? {
        func search(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, field.stringValue == text {
                return field
            }
            for subview in view.subviews {
                if let found = search(subview) {
                    return found
                }
            }
            return nil
        }
        return search(view)
    }

    @MainActor
    private func focusFirstLineField(_ fixture: EditorFixture) async throws {
        let contentView = try XCTUnwrap(fixture.window.contentView)
        let field = try XCTUnwrap(
            editableTextField(matching: "First line", in: contentView),
            "The lines list must host the lyric text fields"
        )
        XCTAssertTrue(fixture.window.makeFirstResponder(field))
        let focused = await waitUntil { fixture.model.focusedLineEditId == fixture.firstLineID }
        XCTAssertTrue(focused, "Focusing the field must report it to the model")
        let editing = await waitUntil { fixture.model.isEditingField }
        XCTAssertTrue(editing, "The focused field must count as field editing")
    }

    @MainActor
    private func waitUntilPassEndsTextEditing(_ fixture: EditorFixture) async {
        let editingEnded = await waitUntil { !fixture.model.isEditingField }
        XCTAssertTrue(editingEnded, "Starting the pass must end the line's text editing (#407)")
        XCTAssertNil(fixture.model.focusedLineEditId, "The pass must release the focused line's field")
        let fieldReleased = await waitUntil { !(fixture.window.firstResponder is NSText) }
        XCTAssertTrue(fieldReleased, "The text field must release first-responder focus (#407)")
    }

    @MainActor
    func testLinePassFromAFocusedLineFieldEndsEditingSoSpaceStamps() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        try await focusFirstLineField(fixture)

        fixture.model.session.beginLinePass(from: 0)
        await waitUntilPassEndsTextEditing(fixture)

        XCTAssertTrue(fixture.model.canStampNow)
        fixture.model.stampNow()
        XCTAssertEqual(fixture.model.session.nextLineIndex, 1, "Space must stamp the line")
        XCTAssertEqual(fixture.model.session.lines.first?.text, "First line", "Space must not type into the line")
        XCTAssertEqual(fixture.model.session.lines.first?.words.count, 2, "The word timings must survive")
        XCTAssertNotEqual(fixture.model.session.lines.first?.timestamp, 3, "The stamp must set the line's time")
    }

    @MainActor
    func testWordPassFromAFocusedLineFieldAlsoEndsTextEditing() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        try await focusFirstLineField(fixture)

        fixture.model.beginWordPass(forLine: 0)
        await waitUntilPassEndsTextEditing(fixture)
        XCTAssertEqual(fixture.model.session.stampingMode, .words(lineIndex: 0))
    }

    @MainActor
    func testClickingALineFieldDuringALinePassPicksTheLineButSpaceStillStamps() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        fixture.model.session.beginLinePass(from: 0)
        var reportedFocus: [UUID] = []
        let focusRecorder = fixture.model.$focusedLineEditId.compactMap { $0 }.sink { reportedFocus.append($0) }
        defer { focusRecorder.cancel() }

        let contentView = try XCTUnwrap(fixture.window.contentView)
        let field = try XCTUnwrap(editableTextField(matching: "Second line", in: contentView))
        XCTAssertTrue(fixture.window.makeFirstResponder(field))

        let fieldReleased = await waitUntil { !(fixture.window.firstResponder is NSText) }
        XCTAssertTrue(fieldReleased, "A field focused mid-pass must give focus back (#407)")
        XCTAssertFalse(fixture.model.isEditingField)
        XCTAssertEqual(reportedFocus, [], "A refused field must never report focus, even briefly")
        XCTAssertEqual(fixture.model.session.nextLineIndex, 1, "The click must still pick the line")

        XCTAssertTrue(fixture.model.canStampNow)
        fixture.model.stampNow()
        XCTAssertEqual(fixture.model.session.nextLineIndex, 2, "Space must stamp the picked line")
        XCTAssertEqual(fixture.model.session.lines[1].text, "Second line", "Space must not type into the line")
    }

    @MainActor
    func testDeletingTheFocusedLineClearsItsFocusedId() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        try await focusFirstLineField(fixture)

        fixture.model.deleteLine(at: 0)
        let cleared = await waitUntil { fixture.model.focusedLineEditId == nil }
        XCTAssertTrue(cleared, "A focused row that leaves the list must not leave its id behind")
    }

    @MainActor
    func testLinePassFromAFocusedTimestampFieldEndsEditingSoSpaceStamps() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        let contentView = try XCTUnwrap(fixture.window.contentView)
        let field = try XCTUnwrap(
            editableTextField(matching: "0:03.00", in: contentView),
            "The lines list must host the timestamp fields"
        )
        XCTAssertTrue(fixture.window.makeFirstResponder(field))
        let editing = await waitUntil { fixture.model.isEditingField }
        XCTAssertTrue(editing, "The focused timestamp field must count as field editing")

        fixture.model.session.beginLinePass(from: 0)
        let editingEnded = await waitUntil { !fixture.model.isEditingField }
        XCTAssertTrue(editingEnded, "Starting the pass must end the timestamp field's editing (#450)")
        let fieldReleased = await waitUntil { !(fixture.window.firstResponder is NSText) }
        XCTAssertTrue(fieldReleased, "The timestamp field must release first-responder focus (#450)")

        XCTAssertTrue(fixture.model.canStampNow)
        fixture.model.stampNow()
        XCTAssertEqual(fixture.model.session.nextLineIndex, 1, "Space must stamp the line")
        XCTAssertNotEqual(fixture.model.session.lines.first?.timestamp, 3, "The stamp must set the line's time")
    }

    @MainActor
    func testClickingATimestampFieldDuringALinePassIsRefusedSoSpaceStillStamps() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        fixture.model.session.beginLinePass(from: 0)

        let contentView = try XCTUnwrap(fixture.window.contentView)
        let field = try XCTUnwrap(editableTextField(matching: "0:06.00", in: contentView))
        XCTAssertTrue(fixture.window.makeFirstResponder(field))

        let fieldReleased = await waitUntil { !(fixture.window.firstResponder is NSText) }
        XCTAssertTrue(fieldReleased, "A timestamp field focused mid-pass must give focus back (#450)")
        XCTAssertFalse(fixture.model.isEditingField)
        XCTAssertEqual(fixture.model.session.nextLineIndex, 1, "The click must still pick the line")

        XCTAssertTrue(fixture.model.canStampNow)
        fixture.model.stampNow()
        XCTAssertEqual(fixture.model.session.nextLineIndex, 2, "Space must stamp the picked line")
    }

    @MainActor
    func testLinePassFromAFocusedEndTimestampFieldEndsEditingSoSpaceStamps() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        fixture.model.selectedLineId = fixture.firstLineID
        fixture.model.session.lines[0].endTimestamp = 5
        let contentView = try XCTUnwrap(fixture.window.contentView)
        let focused = await waitUntil {
            guard let field = editableTextField(matching: "0:05.00", in: contentView) else { return false }
            fixture.window.makeFirstResponder(field)
            return fixture.model.isEditingField
        }
        XCTAssertTrue(focused, "The focused End time field must count as field editing")

        fixture.model.session.beginLinePass(from: 0)
        let editingEnded = await waitUntil { !fixture.model.isEditingField }
        XCTAssertTrue(editingEnded, "Starting the pass must end the End time field's editing (#450)")
        let fieldReleased = await waitUntil { !(fixture.window.firstResponder is NSText) }
        XCTAssertTrue(fieldReleased, "The End time field must release first-responder focus (#450)")

        XCTAssertTrue(fixture.model.canStampNow)
        fixture.model.stampNow()
        XCTAssertEqual(fixture.model.session.nextLineIndex, 1, "Space must stamp the line")
        XCTAssertEqual(
            fixture.model.session.lines[0].endTimestamp, 2,
            "The stamp carries the End time along with the start, like nudge and timeline drag (#461)"
        )
    }

    @MainActor
    func testFocusingAWordTimestampFieldOutsideAPassCountsAsFieldEditing() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        fixture.model.selectedLineId = fixture.firstLineID
        let contentView = try XCTUnwrap(fixture.window.contentView)
        let editing = await waitUntil {
            guard let field = editableTextField(matching: "0:03.50", in: contentView) else { return false }
            fixture.window.makeFirstResponder(field)
            return fixture.model.isEditingField
        }
        XCTAssertTrue(editing, "The focused word timestamp field must count as field editing")
    }

    @MainActor
    func testRefusedClickOnAnUneditedTimestampFieldCommitsNothing() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        fixture.model.session.lines[1].timestamp = 6.004
        fixture.model.session.beginLinePass(from: 0)

        let contentView = try XCTUnwrap(fixture.window.contentView)
        let field = try XCTUnwrap(editableTextField(matching: "0:06.00", in: contentView))
        XCTAssertTrue(fixture.window.makeFirstResponder(field))

        let fieldReleased = await waitUntil { !(fixture.window.firstResponder is NSText) }
        XCTAssertTrue(fieldReleased, "A timestamp field focused mid-pass must give focus back (#450)")
        XCTAssertFalse(fixture.model.isEditingField)
        XCTAssertEqual(fixture.model.session.lines[1].timestamp, 6.004, "A refused click must not commit the displayed text")
        XCTAssertFalse(fixture.model.canUndo, "A refused click must not add an undo step")
    }

    @MainActor
    func testBlurringAWhitespacePaddedTimestampFieldNormalizesItsText() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        let contentView = try XCTUnwrap(fixture.window.contentView)
        let field = try XCTUnwrap(editableTextField(matching: "0:03.00", in: contentView))
        XCTAssertTrue(fixture.window.makeFirstResponder(field))
        let editing = await waitUntil { fixture.model.isEditingField }
        XCTAssertTrue(editing, "The focused timestamp field must count as field editing")
        let editor = try XCTUnwrap(fixture.window.firstResponder as? NSText)
        editor.selectAll(nil)
        editor.insertText("0:03.00 ")
        fixture.window.makeFirstResponder(contentView)
        let normalized = await waitUntil { field.stringValue == "0:03.00" }
        XCTAssertTrue(normalized, "Blur must rewrite whitespace-padded text to the displayed value")
        XCTAssertEqual(fixture.model.session.lines.first?.timestamp, 3, "The normalization must not change the data")
        XCTAssertFalse(fixture.model.canUndo, "The normalization must not add an undo step")
    }

    @MainActor
    func testClickingAWordFieldDuringAWordPassIsRefusedButPicksThatWord() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        fixture.model.selectedLineId = fixture.firstLineID
        fixture.model.beginWordPass(forLine: 0)
        fixture.model.session.lines[0].words[1].timestamp = 3.5
        let contentView = try XCTUnwrap(fixture.window.contentView)
        let picked = await waitUntil {
            guard let field = editableTextField(matching: "0:03.50", in: contentView) else { return false }
            fixture.window.makeFirstResponder(field)
            return fixture.model.session.nextWordIndex == 1
        }
        XCTAssertTrue(picked, "A refused word field click must pick that word")
        let fieldReleased = await waitUntil { !(fixture.window.firstResponder is NSText) }
        XCTAssertTrue(fieldReleased, "A word field focused mid-pass must give focus back (#450)")
        XCTAssertFalse(fixture.model.isEditingField)

        XCTAssertTrue(fixture.model.canStampNow)
        fixture.model.stampNow()
        XCTAssertEqual(fixture.model.session.nextWordIndex, 2, "Space must stamp the picked word")
    }

    @MainActor
    func testLinePassFromAFocusedWordTimestampFieldEndsEditingSoSpaceStamps() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        fixture.model.selectedLineId = fixture.firstLineID
        let contentView = try XCTUnwrap(fixture.window.contentView)
        let editing = await waitUntil {
            guard let field = editableTextField(matching: "0:03.50", in: contentView) else { return false }
            fixture.window.makeFirstResponder(field)
            return fixture.model.isEditingField
        }
        XCTAssertTrue(editing, "The focused word timestamp field must count as field editing")

        fixture.model.session.beginLinePass(from: 1)
        let editingEnded = await waitUntil { !fixture.model.isEditingField }
        XCTAssertTrue(editingEnded, "Starting the pass must end the word field's editing (#450)")
        let fieldReleased = await waitUntil { !(fixture.window.firstResponder is NSText) }
        XCTAssertTrue(fieldReleased, "The word field must release first-responder focus (#450)")

        XCTAssertTrue(fixture.model.canStampNow)
        fixture.model.stampNow()
        XCTAssertEqual(fixture.model.session.nextLineIndex, 2, "Space must stamp the line")
    }
}
