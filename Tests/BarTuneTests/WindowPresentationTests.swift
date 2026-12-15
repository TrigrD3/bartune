import AppKit
@testable import BarTune
import XCTest

@MainActor
final class WindowPresentationTests: XCTestCase {
    private var actions: [WindowPresentation.Action] = []
    private var windows: [NSWindow?] = []

    private func spy(staysInBackground: Bool) -> WindowPresentation {
        var presentation = WindowPresentation(staysInBackground: staysInBackground)
        presentation.perform = { [weak self] action, window in
            self?.actions.append(action)
            self?.windows.append(window)
        }
        return presentation
    }

    func testEnvironmentSwitchKeepsWindowsInTheBackgroundOnlyWhenSetToOne() {
        XCTAssertTrue(WindowPresentation(environment: ["BARTUNE_BACKGROUND_WINDOWS": "1"]).staysInBackground)
        XCTAssertFalse(WindowPresentation(environment: ["BARTUNE_BACKGROUND_WINDOWS": "0"]).staysInBackground)
        XCTAssertFalse(WindowPresentation(environment: [:]).staysInBackground)
    }

    func testForegroundPresentationActivatesAndBackgroundOrdersBehind() throws {
        let window = NSWindow()
        spy(staysInBackground: false).present(window)
        XCTAssertEqual(actions, [.makeKeyAndOrderFront, .activateApp])
        XCTAssertIdentical(try XCTUnwrap(windows.first), window)

        actions = []
        spy(staysInBackground: true).present(window)
        spy(staysInBackground: true).activateForAlert()
        XCTAssertEqual(actions, [.orderBack], "Background presentation must never activate or take key focus")

        actions = []
        spy(staysInBackground: false).activateForAlert()
        XCTAssertEqual(actions, [.activateApp])

        actions = []
        spy(staysInBackground: true).refocus(window)
        XCTAssertEqual(actions, [], "Background refocus must not take key focus")
        spy(staysInBackground: false).refocus(window)
        XCTAssertEqual(actions, [.makeKeyAndOrderFront])
    }

    func testTimingEditorRefocusesThroughItsPresentationWhenQuitIsRefused() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.setTrack(
            TrackInfo(id: "t-quit", title: "Song", artist: "Artist", album: "", duration: 100, artworkURL: nil),
            lyrics: [LyricLine(id: 0, timestamp: 1, text: "Line")]
        )
        let controller = LyricTimingEditorWindowController(
            state: state,
            customLyricsStore: CustomLyricsStore(directory: directory),
            onSeek: { _, _ in },
            onTogglePlayPause: { _ in },
            onSelectSource: { _, _, lines in lines ?? [] },
            onSaveCustom: { _, _, _ in throw NSError(domain: "WindowPresentationTests", code: 1) },
            onDeleteCustom: { _ in [] }
        )
        controller.presentation = spy(staysInBackground: false)
        defer {
            for win in NSApp.windows where win.delegate === controller {
                win.close()
            }
        }
        controller.show()
        await controller.model?.customRecordLoad?.value
        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === controller })
        try XCTUnwrap(controller.model).session.nudgeLine(at: 0, by: 0.5)

        controller.runCloseAlert = { _ in .alertFirstButtonReturn }
        actions = []
        windows = []
        XCTAssertFalse(controller.confirmDiscardUnsavedChangesIfNeeded())
        XCTAssertEqual(actions, [.makeKeyAndOrderFront])
        XCTAssertTrue(windows.allSatisfy { $0 === window })

        var alertsRun = 0
        controller.runCloseAlert = { _ in
            alertsRun += 1
            return .alertSecondButtonReturn
        }
        let sheet = NSWindow()
        window.keepBehindOtherAppsWindows()
        window.beginSheet(sheet, completionHandler: nil)
        defer { window.endSheet(sheet) }
        try XCTSkipIf(window.attachedSheet == nil, "AppKit did not attach a sheet to an off-screen window")
        actions = []
        XCTAssertFalse(controller.confirmDiscardUnsavedChangesIfNeeded())
        XCTAssertEqual(actions, [.makeKeyAndOrderFront])
        XCTAssertEqual(alertsRun, 0)
    }

    private func makeSettingsController(directory: URL) -> SettingsWindowController {
        let diskCache = LyricsDiskCache(directory: directory, maxEntries: 10)
        let offline: LyricsFetcher.DataLoader = { _ in throw URLError(.notConnectedToInternet) }
        let defaults = InMemoryUserDefaults()
        return SettingsWindowController(
            state: LyricsState(userDefaults: defaults),
            cacheRemover: OfflineCacheRemover(
                fetcher: LyricsFetcher(diskCache: diskCache, dataLoader: offline),
                translator: LyricsTranslator(diskCache: diskCache, dataLoader: offline),
                lyricsCache: diskCache,
                syncCache: AudioSyncedLyricsCache(directory: directory.appendingPathComponent("sync"), maxEntries: 10)
            ),
            appUpdater: AppUpdaterModel(service: AppUpdateService(dataLoader: offline), defaults: defaults),
            diagnostics: AudioSyncDiagnosticsModel(),
            userDefaults: defaults
        )
    }

    func testTestRunnerKeepsWindowsBehindTheOwnersApp() {
        XCTAssertTrue(WindowPresentation(environment: [:], isTestRun: true).staysInBackground)
        XCTAssertTrue(WindowPresentation.current.staysInBackground, "swift test must never bring a window in front of the owner's app")
    }

    func testOpeningSettingsUnderTestNeverActivatesTheTestRunner() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = makeSettingsController(directory: directory)
        defer {
            for win in NSApp.windows where win.delegate === controller {
                win.close()
            }
        }

        controller.show()

        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === controller })
        await assertStaysTrue(for: .milliseconds(300), "the test runner took focus from the owner's app") {
            !window.isKeyWindow && !NSApp.isActive && !Self.isAboveAnotherAppsWindow(window)
        }
    }

    private static func isAboveAnotherAppsWindow(_ window: NSWindow) -> Bool {
        let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let normalWindows = onScreen.filter { $0[kCGWindowLayer as String] as? Int == 0 }
        guard let ownIndex = normalWindows.firstIndex(where: { $0[kCGWindowNumber as String] as? Int == window.windowNumber }) else {
            return false
        }
        let ownPID = Int(ProcessInfo.processInfo.processIdentifier)
        return normalWindows[ownIndex...].contains { $0[kCGWindowOwnerPID as String] as? Int != ownPID }
    }

    func testSettingsWindowOpensAndReopensThroughItsPresentation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = makeSettingsController(directory: directory)
        controller.presentation = spy(staysInBackground: true)
        defer {
            for win in NSApp.windows where win.delegate === controller {
                win.close()
            }
        }

        controller.show()
        controller.show()

        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === controller })
        XCTAssertEqual(actions, [.orderBack, .orderBack], "Both opening and reopening Settings go through its presentation")
        XCTAssertTrue(windows.allSatisfy { $0 === window })
    }

    func testTimingEditorOpensAndReopensThroughItsPresentation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = LyricTimingEditorWindowController(
            state: LyricsState(userDefaults: InMemoryUserDefaults()),
            customLyricsStore: CustomLyricsStore(directory: directory),
            onSeek: { _, _ in },
            onTogglePlayPause: { _ in },
            onSelectSource: { _, _, lines in lines ?? [] },
            onSaveCustom: { _, _, _ in },
            onDeleteCustom: { _ in [] }
        )
        controller.presentation = spy(staysInBackground: true)
        defer {
            for win in NSApp.windows where win.delegate === controller {
                win.close()
            }
        }

        controller.show()
        await controller.model?.customRecordLoad?.value
        controller.show()

        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === controller })
        XCTAssertEqual(actions, [.orderBack, .orderBack], "Both opening and reopening the editor go through its presentation")
        XCTAssertTrue(windows.allSatisfy { $0 === window })
    }

    func testResyncConfirmationDoesNotActivateInTheBackground() {
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        let appDelegate = AppDelegate(state: state)
        appDelegate.presentation = spy(staysInBackground: true)
        state.setTrack(
            TrackInfo(id: "t", title: "Song", artist: "Artist", album: "", duration: 100, artworkURL: nil),
            lyrics: [LyricLine(id: 0, timestamp: 1, text: "Line")]
        )
        var asked = 0
        appDelegate.confirmResyncAudio = { _ in
            asked += 1
            return false
        }

        appDelegate.perform(NSSelectorFromString("resyncAudio"))

        XCTAssertEqual(asked, 1)
        XCTAssertEqual(actions, [])
    }
}
