@testable import BarTune
import XCTest

@MainActor
final class OverlayVisibilityTests: XCTestCase {
    private func settle(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testLyricsReturnWhenTheyComeBackWhileFadingOut() throws {
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.isEnabled = true
        state.isPlaying = true
        state.currentText = "first song's last line"
        let controller = OverlayWindowController(state: state)
        settle(0.3)
        let panel = try XCTUnwrap(controller.panel)
        // The controller follows the real screen and mouse: a click near the menu bar or a hidden menu bar hides it.
        try XCTSkipUnless(panel.alphaValue > 0.99, "the overlay was hidden by this Mac's screen or mouse before the test began")

        // A song change: no line for a moment, then the next song's first line.
        state.currentText = ""
        settle(0.005)
        state.currentText = "next song's first line"
        settle(0.3)

        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01, "lyrics stayed transparent after the fade-out")
        XCTAssertTrue(panel.isVisible)
    }
}
