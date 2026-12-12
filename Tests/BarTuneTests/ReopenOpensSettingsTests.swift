import AppKit
@testable import BarTune
import XCTest

/// Without a Dock icon, opening BarTune again (Finder, Spotlight, `open -a`) is the only way back in
/// besides the menu bar icon, so it must show Settings.
@MainActor
final class ReopenOpensSettingsTests: XCTestCase {
    func testReopeningBarTuneShowsSettingsWhetherOrNotWindowsAreVisible() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let delegate = AppDelegate(
            state: LyricsState(userDefaults: InMemoryUserDefaults()),
            audioSyncCache: AudioSyncedLyricsCache(directory: directory, maxEntries: 10),
            customLyricsStore: CustomLyricsStore(directory: directory)
        )
        var settingsShown = 0
        delegate.showSettings = { settingsShown += 1 }

        XCTAssertFalse(delegate.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        XCTAssertFalse(delegate.applicationShouldHandleReopen(.shared, hasVisibleWindows: true))

        XCTAssertEqual(settingsShown, 2, "reopening BarTune did not show Settings")
    }
}
