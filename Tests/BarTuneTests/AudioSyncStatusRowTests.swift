@testable import BarTune
import SwiftUI
import XCTest

final class AudioSyncStatusRowTests: XCTestCase {
    private let rowWidth: CGFloat = 420

    @MainActor
    private func hostedRowHeight(_ status: AudioSyncStatus) -> CGFloat {
        let hosting = NSHostingView(rootView: AudioSyncStatusRow(status: status).frame(width: rowWidth))
        hosting.layoutSubtreeIfNeeded()
        return hosting.fittingSize.height
    }

    @MainActor
    func testNoAudioWarningWrapsToMoreThanOneLine() {
        let singleLineHeight = hostedRowHeight(.idle)
        let warningHeight = hostedRowHeight(.processTapNoAudioWarning)
        XCTAssertGreaterThan(warningHeight, singleLineHeight)
    }

    @MainActor
    func testLongErrorDetailWrapsToMoreThanOneLine() {
        let singleLineHeight = hostedRowHeight(.idle)
        let errorHeight = hostedRowHeight(
            .unavailable(
                "Something went wrong while aligning the lyrics to the song's audio. "
                    + "Try again, or re-download the alignment model in Settings."
            )
        )
        XCTAssertGreaterThan(errorHeight, singleLineHeight)
    }

    @MainActor
    func testAudioSyncPaneShowsTheWrappingStatusRow() async {
        let shortHeight = await hostedAudioSyncPaneHeight(.unavailable("Short."))
        let longHeight = await hostedAudioSyncPaneHeight(
            .unavailable(
                "Something went wrong while aligning the lyrics to the song's audio. "
                    + "Try again, or re-download the alignment model in Settings."
            )
        )
        XCTAssertGreaterThan(longHeight, shortHeight)
    }

    @MainActor
    private func hostedAudioSyncPaneHeight(_ status: AudioSyncStatus) async -> CGFloat {
        let defaults = InMemoryUserDefaults()
        SettingsTab.save(.audioSync, to: defaults)
        let state = LyricsState(userDefaults: defaults)
        state.audioSyncEngine = .lyricsAlignment
        state.audioSyncStatus = status
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let offline: LyricsFetcher.DataLoader = { _ in throw URLError(.notConnectedToInternet) }
        let view = SettingsView(
            state: state,
            cacheRemover: OfflineCacheRemover(
                fetcher: LyricsFetcher(diskCache: diskCache, dataLoader: offline),
                translator: LyricsTranslator(diskCache: diskCache, dataLoader: offline),
                lyricsCache: diskCache,
                syncCache: AudioSyncedLyricsCache(directory: tempDir.appendingPathComponent("sync", isDirectory: true))
            ),
            updater: AppUpdaterModel(
                currentVersion: AppVersionInfo(shortVersion: "0.4.0", buildNumber: "1"),
                service: AppUpdateService(dataLoader: { _ in throw URLError(.notConnectedToInternet) }),
                isAppleSilicon: true,
                defaults: defaults
            ),
            diagnostics: AudioSyncDiagnosticsModel(),
            userDefaults: defaults
        )
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: SettingsWindowLayout.size),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        var height: CGFloat = 0
        await waitUntil {
            hosting.layoutSubtreeIfNeeded()
            height = Self.formDocumentHeight(in: hosting) ?? 0
            return height > 0
        }
        return height
    }

    private static func formDocumentHeight(in view: NSView) -> CGFloat? {
        if let scrollView = view as? NSScrollView, let document = scrollView.documentView,
           document.frame.height > 0, !(document is NSTableView), !(document is NSOutlineView) {
            return document.frame.height
        }
        return view.subviews.lazy.compactMap { formDocumentHeight(in: $0) }.first
    }
}
