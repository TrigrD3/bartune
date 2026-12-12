import AppKit
@testable import BarTune
import XCTest

/// #331: AppKit delivers ⌘Z/⇧⌘Z/⌘X/⌘C/⌘V/⌘A to a focused text field only
/// through matching main-menu items, so without them the shortcuts do nothing.
@MainActor
final class EditMenuShortcutTests: XCTestCase {
    /// Stands in for a focused text field at the end of the nil-target responder chain;
    /// records the actions it receives and never touches the pasteboard.
    private final class EditActionRecorder: NSObject, NSApplicationDelegate {
        private(set) var received: [String] = []
        @objc func undo(_ sender: Any?) {
            received.append("undo:")
        }
        @objc func redo(_ sender: Any?) {
            received.append("redo:")
        }
        @objc func cut(_ sender: Any?) {
            received.append("cut:")
        }
        @objc func copy(_ sender: Any?) {
            received.append("copy:")
        }
        @objc func paste(_ sender: Any?) {
            received.append("paste:")
        }
        @objc func selectAll(_ sender: Any?) {
            received.append("selectAll:")
        }
    }

    func testEditingShortcutsReachTheResponderChainThroughTheMainMenu() throws {
        let app = NSApplication.shared
        let previousMenu = app.mainMenu
        let previousDelegate = app.delegate
        let recorder = EditActionRecorder()
        app.mainMenu = nil
        app.delegate = recorder
        defer {
            app.mainMenu = previousMenu
            app.delegate = previousDelegate
        }

        app.mainMenu = AppDelegate.makeMainMenu()
        let mainMenu = try XCTUnwrap(app.mainMenu, "no main menu, so AppKit has nowhere to route editing shortcuts")

        let shortcuts: [(key: String, keyCode: UInt16, flags: NSEvent.ModifierFlags, action: String)] = [
            ("z", 6, .command, "undo:"),
            ("Z", 6, [.command, .shift], "redo:"),
            ("x", 7, .command, "cut:"),
            ("c", 8, .command, "copy:"),
            ("v", 9, .command, "paste:"),
            ("a", 0, .command, "selectAll:"),
        ]
        for shortcut in shortcuts {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: shortcut.flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: shortcut.key,
                charactersIgnoringModifiers: shortcut.key,
                isARepeat: false,
                keyCode: shortcut.keyCode
            ))
            XCTAssertTrue(
                mainMenu.performKeyEquivalent(with: event),
                "the main menu ignored the shortcut for \(shortcut.action)"
            )
        }
        XCTAssertEqual(recorder.received, shortcuts.map(\.action))
    }
}
