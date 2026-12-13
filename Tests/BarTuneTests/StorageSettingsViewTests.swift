import AppKit
@testable import BarTune
import SwiftUI
import XCTest

final class StorageSettingsViewTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneStorageSettingsTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    @MainActor
    func testCachedSongsListBuildsOnlyTheRowsInView() async {
        let songs = (0 ..< 500).map { index in
            CachedSongSummary(
                cacheKey: "key-\(index)",
                trackId: "spotify:track:\(index)",
                title: "Song \(index)",
                artist: "Artist \(index % 20)",
                lineCount: 40,
                sizeBytes: 18000,
                modifiedAt: Date(timeIntervalSince1970: TimeInterval(index)),
                syncEngine: index.isMultiple(of: 2) ? .lyricsAlignment : nil
            )
        }
        let snapshot = OfflineCacheSnapshot(cachedSongCount: songs.count, cachedBytes: 9_000_000, songs: songs)
        let stats = OfflineCacheStatsModel { snapshot }
        await stats.refresh().value

        let diskCache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        let offline: LyricsFetcher.DataLoader = { _ in throw URLError(.notConnectedToInternet) }
        let remover = OfflineCacheRemover(
            fetcher: LyricsFetcher(diskCache: diskCache, dataLoader: offline),
            translator: LyricsTranslator(diskCache: diskCache, dataLoader: offline),
            lyricsCache: diskCache,
            syncCache: AudioSyncedLyricsCache(directory: tempDir.appendingPathComponent("sync", isDirectory: true))
        )
        let view = StorageSettingsView(
            cacheStats: stats,
            cacheRemover: remover,
            state: LyricsState(userDefaults: InMemoryUserDefaults()),
            cacheLimit: .songs1000
        )
        let hosting = NSHostingView(rootView: view)
        // Tall enough that the whole list is on screen; the window is never shown.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 508, height: 1200),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        // Each song row has 3 buttons; a ForEach in the grouped Form built all 1,500 at once.
        await waitUntil { Self.buttonCount(in: hosting) >= 3 }
        XCTAssertLessThan(Self.buttonCount(in: hosting), 200)
        window.contentView = nil
    }

    func testCachedCountLabelShowsTheLimitUnlessUnlimited() {
        XCTAssertEqual(StorageSettingsView.cachedCountLabel(count: 42, limit: .songs250), "42 / 250")
        XCTAssertEqual(StorageSettingsView.cachedCountLabel(count: 42, limit: .unlimited), "42")
    }

    func testCacheFooterNamesTheLimitUnlessUnlimited() {
        XCTAssertEqual(StorageSettingsView.cacheFooterText(limit: .songs2500), "Caches locally; prunes oldest past 2,500 songs.")
        XCTAssertEqual(
            StorageSettingsView.cacheFooterText(limit: .unlimited),
            "Lyrics cache locally with no limit for offline play."
        )
    }

    func testFormattedSizeShowsZeroAsZeroKilobytes() {
        XCTAssertEqual(StorageSettingsView.formattedSize(0), "0 KB")
        XCTAssertEqual(
            StorageSettingsView.formattedSize(2_500_000),
            ByteCountFormatter.string(fromByteCount: 2_500_000, countStyle: .file)
        )
    }

    func testFilteredSongsMatchTitleOrArtistIgnoringCaseAndKeepAllForBlankQuery() {
        let songs = [
            Self.song(title: "Blue Monday", artist: "New Order"),
            Self.song(title: "Yellow", artist: "Coldplay"),
            Self.song(title: "Untitled", artist: ""),
        ]

        XCTAssertEqual(StorageSettingsView.filteredSongs(songs, query: "  "), songs)
        XCTAssertEqual(StorageSettingsView.filteredSongs(songs, query: "").map(\.title), ["Blue Monday", "Yellow", "Untitled"])
        XCTAssertEqual(StorageSettingsView.filteredSongs(songs, query: "MONDAY").map(\.title), ["Blue Monday"])
        XCTAssertEqual(StorageSettingsView.filteredSongs(songs, query: " coldplay ").map(\.title), ["Yellow"])
        XCTAssertEqual(StorageSettingsView.filteredSongs(songs, query: "zzz"), [])
    }

    private static func song(title: String, artist: String) -> CachedSongSummary {
        CachedSongSummary(
            cacheKey: title,
            trackId: nil,
            title: title,
            artist: artist,
            lineCount: 1,
            sizeBytes: 1,
            modifiedAt: .distantPast,
            syncEngine: nil
        )
    }

    private static func buttonCount(in view: NSView) -> Int {
        (view is NSButton ? 1 : 0) + view.subviews.reduce(0) { $0 + buttonCount(in: $1) }
    }
}
