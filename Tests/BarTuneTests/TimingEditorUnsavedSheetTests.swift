import AppKit
@testable import BarTune
import XCTest

final class TimingEditorUnsavedSheetTests: XCTestCase {
    @MainActor
    func testUnsavedChangesAlertUsesMacOSButtonOrderAndShortcuts() {
        let alert = EditorUnsavedChangesAlert.makeAlert()

        XCTAssertEqual(alert.alertStyle, .warning)
        XCTAssertEqual(alert.messageText, "Save changes before closing?")
        XCTAssertEqual(
            alert.informativeText,
            "Your unsaved lyric text and timing edits will be lost if you don't save."
        )
        XCTAssertEqual(alert.buttons.map(\.title), ["Save", "Cancel", "Don't Save"])

        let dontSaveButton = alert.buttons[2]
        XCTAssertEqual(dontSaveButton.keyEquivalent, "d")
        XCTAssertEqual(dontSaveButton.keyEquivalentModifierMask, [.command])

        let replaceAlert = EditorUnsavedChangesAlert.makeAlert(replacesExistingCustom: true)
        XCTAssertEqual(replaceAlert.informativeText, EditorUnsavedChangesAlert.replaceCustomInformativeText)
        XCTAssertTrue(replaceAlert.informativeText.contains("replaces your saved Custom timing"))
    }

    func testModalResponseMapsToExpectedCloseChoice() {
        XCTAssertEqual(EditorCloseChoice(modalResponse: .alertFirstButtonReturn), .save)
        XCTAssertEqual(EditorCloseChoice(modalResponse: .alertSecondButtonReturn), .cancel)
        XCTAssertEqual(EditorCloseChoice(modalResponse: .alertThirdButtonReturn), .dontSave)
        XCTAssertEqual(EditorCloseChoice(modalResponse: .cancel), .cancel)
    }

    func testShouldCloseFollowsChoiceAndSaveResult() {
        var saveCalls = 0
        XCTAssertTrue(EditorUnsavedChangesAlert.shouldClose(for: .save) {
            saveCalls += 1
            return true
        })
        XCTAssertEqual(saveCalls, 1)

        XCTAssertFalse(EditorUnsavedChangesAlert.shouldClose(for: .save) {
            saveCalls += 1
            return false
        })
        XCTAssertEqual(saveCalls, 2)

        XCTAssertTrue(EditorUnsavedChangesAlert.shouldClose(for: .dontSave) {
            saveCalls += 1
            return false
        })
        XCTAssertEqual(saveCalls, 2, "Don't Save must not invoke save")

        XCTAssertFalse(EditorUnsavedChangesAlert.shouldClose(for: .cancel) {
            saveCalls += 1
            return true
        })
        XCTAssertEqual(saveCalls, 2, "Cancel must not invoke save")
    }

    @MainActor
    func testWindowShouldClosePresentsSheetAndHandlesCancelSaveFailureSaveAndDontSave() async throws {
        let defaults = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: defaults)
        let track = TrackInfo(id: "t-sheet", title: "Track", artist: "Artist", album: "", duration: 120, artworkURL: nil)
        state.setTrack(track, lyrics: [LyricLine(id: 0, timestamp: 1.0, text: "First line")])

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CustomLyricsStore(directory: tempDir)

        var savedCount = 0
        var shouldThrowOnSave = false
        let controller = LyricTimingEditorWindowController(
            state: state,
            customLyricsStore: store,
            onSeek: { _, _ in },
            onTogglePlayPause: { _ in },
            onSelectSource: { _, _, lines in lines ?? [] },
            onSaveCustom: { _, _, _ in
                if shouldThrowOnSave {
                    throw NSError(domain: "TimingEditorUnsavedSheetTests", code: 1)
                }
                savedCount += 1
            },
            onDeleteCustom: { _ in [] }
        )
        var completions: [(NSAlert, (NSApplication.ModalResponse) -> Void)] = []
        controller.presentCloseSheet = { alert, _, completion in
            completions.append((alert, completion))
        }
        defer {
            for win in NSApp.windows where win.delegate === controller {
                win.close()
            }
        }

        // 1. Clean editor closes immediately without presenting a sheet.
        controller.show()
        await controller.model?.customRecordLoad?.value

        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === controller })
        XCTAssertTrue(controller.windowShouldClose(window))
        XCTAssertTrue(completions.isEmpty)

        // 2. Dirty editor presents the sheet; Cancel keeps the window open.
        let model = try XCTUnwrap(controller.model)
        model.session.nudgeLine(at: 0, by: 0.5)
        XCTAssertTrue(model.hasPendingChanges)

        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertEqual(completions.count, 1)
        XCTAssertEqual(completions[0].0.buttons.map(\.title), ["Save", "Cancel", "Don't Save"])

        completions[0].1(.alertSecondButtonReturn)
        XCTAssertEqual(savedCount, 0)
        XCTAssertNotNil(controller.model)

        // 3. Save failure keeps the window open so the user sees the error status.
        shouldThrowOnSave = true
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertEqual(completions.count, 2)
        completions[1].1(.alertFirstButtonReturn)
        XCTAssertEqual(savedCount, 0)
        XCTAssertNotNil(controller.model, "Window must stay open when Save fails")
        shouldThrowOnSave = false

        // 4. Save succeeds, commits custom timing, and closes the window.
        XCTAssertFalse(controller.windowShouldClose(window))
        XCTAssertEqual(completions.count, 3)
        completions[2].1(.alertFirstButtonReturn)
        XCTAssertEqual(savedCount, 1)
        XCTAssertNil(controller.model, "windowWillClose tears down model after Save closes the window")

        // 5. Don't Save closes without saving.
        controller.show()
        await controller.model?.customRecordLoad?.value
        let secondWindow = try XCTUnwrap(NSApp.windows.first { $0.delegate === controller })
        try XCTUnwrap(controller.model).session.nudgeLine(at: 0, by: 0.5)
        XCTAssertFalse(controller.windowShouldClose(secondWindow))
        XCTAssertEqual(completions.count, 4)
        completions[3].1(.alertThirdButtonReturn)
        XCTAssertEqual(savedCount, 1, "Don't Save must not save")
        XCTAssertNil(controller.model, "windowWillClose tears down model after Don't Save closes the window")
    }
}
