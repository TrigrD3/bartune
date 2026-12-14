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
    private func lyricTextField(matching text: String, in view: NSView) -> NSTextField? {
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
            lyricTextField(matching: "First line", in: contentView),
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
        let field = try XCTUnwrap(lyricTextField(matching: "Second line", in: contentView))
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
}
