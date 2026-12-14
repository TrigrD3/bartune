import AppKit
@testable import BarTune
import XCTest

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
