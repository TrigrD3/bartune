import AppKit
@testable import BarTune
import XCTest

/// BarTune never shows its menu bar, so its windows get ⌘, ⌘Q ⌘W ⌘M only through hidden main-menu items.
@MainActor
final class MainMenuShortcutTests: XCTestCase {
    /// Stands in for the key window and app delegate at the end of the nil-target responder chain.
    private final class WindowActionRecorder: NSObject, NSApplicationDelegate {
        private(set) var received: [String] = []
        @objc func openSettings() {
            received.append("openSettings")
        }
        @objc func performClose(_ sender: Any?) {
            received.append("performClose:")
        }
        @objc func performMiniaturize(_ sender: Any?) {
            received.append("performMiniaturize:")
        }
    }

    func testMainMenuHoldsStandardAppFileEditAndWindowItems() throws {
        let mainMenu = AppDelegate.makeMainMenu()
        XCTAssertEqual(mainMenu.items.map(\.title), ["BarTune", "File", "Edit", "Window"])

        let items = mainMenu.items.flatMap { $0.submenu?.items ?? [] }
        let expected: [(title: String, key: String, action: String)] = [
            ("Settings…", ",", "openSettings"),
            ("Quit BarTune", "q", "terminate:"),
            ("Close Window", "w", "performClose:"),
            ("Minimize", "m", "performMiniaturize:"),
            ("Zoom", "", "performZoom:"),
        ]
        for entry in expected {
            let item = try XCTUnwrap(items.first { $0.title == entry.title }, "no \(entry.title) item")
            XCTAssertEqual(item.keyEquivalent, entry.key, entry.title)
            XCTAssertEqual(item.keyEquivalentModifierMask, .command, entry.title)
            XCTAssertEqual(item.action.map(NSStringFromSelector), entry.action, entry.title)
            XCTAssertNil(item.target, "\(entry.title) must follow the responder chain to the key window or app delegate")
        }

        let settingsAction = try XCTUnwrap(items.first { $0.title == "Settings…" }?.action)
        XCTAssertTrue(AppDelegate.instancesRespond(to: settingsAction), "⌘, would find no Settings opener on the app delegate")
    }

    func testWindowShortcutsReachTheResponderChainThroughTheMainMenu() throws {
        let app = NSApplication.shared
        let previousMenu = app.mainMenu
        let previousDelegate = app.delegate
        let recorder = WindowActionRecorder()
        app.delegate = recorder
        defer {
            app.mainMenu = previousMenu
            app.delegate = previousDelegate
        }
        app.mainMenu = AppDelegate.makeMainMenu()
        let mainMenu = try XCTUnwrap(app.mainMenu)

        // ⌘Q is left out: NSApplication itself answers terminate: and would end the test run.
        let shortcuts: [(key: String, keyCode: UInt16, action: String)] = [
            (",", 43, "openSettings"),
            ("w", 13, "performClose:"),
            ("m", 46, "performMiniaturize:"),
        ]
        for shortcut in shortcuts {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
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
