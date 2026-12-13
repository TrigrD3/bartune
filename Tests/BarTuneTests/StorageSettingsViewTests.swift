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
        let songs = Self.makeSongs(count: 500)
        // Tall enough that the whole list is on screen; the window is never shown.
        let (hosting, window) = await makeHostedStorageView(
            songs: songs,
            size: NSSize(width: 508, height: 1200)
        )
        defer { window.contentView = nil }

        // Each song row has 3 buttons; a ForEach in the grouped Form built all 1,500 at once.
        await waitUntil { Self.buttonCount(in: hosting) >= 3 }
        XCTAssertLessThan(Self.buttonCount(in: hosting), 200)
    }

    @MainActor
    func testCachedSongsListScrollsWithoutAnEnclosingScrollView() async throws {
        let songs = Self.makeSongs(count: 500)
        let (hosting, window) = await makeHostedStorageView(
            songs: songs,
            size: NSSize(width: 507, height: SettingsWindowLayout.size.height)
        )
        defer { window.contentView = nil }

        await waitUntil { Self.tableView(in: hosting, minRows: songs.count) != nil }

        let tableView = try XCTUnwrap(Self.tableView(in: hosting, minRows: songs.count))
        let scrollView = try XCTUnwrap(tableView.enclosingScrollView)

        XCTAssertNil(
            Self.enclosingScrollView(above: scrollView),
            "Cached Songs List must not be nested inside an outer scrolling Form"
        )
        XCTAssertTrue(
            scrollView.hasVerticalScroller,
            "Cached Songs List must keep vertical scrolling enabled"
        )
        XCTAssertGreaterThanOrEqual(
            scrollView.frame.height,
            150,
            "Cached Songs List should have a usable viewport in the Settings window"
        )

        let documentView = try XCTUnwrap(scrollView.documentView)
        XCTAssertGreaterThan(documentView.frame.height, scrollView.documentVisibleRect.height)

        let initialOriginY = scrollView.documentVisibleRect.origin.y
        let cgEvent = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: -10,
            wheel2: 0,
            wheel3: 0
        ))
        let scrollEvent = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
        scrollView.scrollWheel(with: scrollEvent)

        let scrolled = await waitUntil {
            hosting.layoutSubtreeIfNeeded()
            return scrollView.documentVisibleRect.origin.y > initialOriginY
        }
        XCTAssertTrue(scrolled, "Scroll wheel events must advance the Cached Songs viewport")
        XCTAssertLessThan(Self.buttonCount(in: hosting), 200)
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

    private static func makeSongs(count: Int) -> [CachedSongSummary] {
        (0 ..< count).map { index in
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
    }

    @MainActor
    private func makeHostedStorageView(
        songs: [CachedSongSummary],
        size: NSSize
    ) async -> (NSHostingView<StorageSettingsView>, NSWindow) {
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
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        return (hosting, window)
    }

    private static func tableView(in view: NSView, minRows: Int) -> NSTableView? {
        if let tableView = view as? NSTableView, tableView.numberOfRows >= minRows {
            return tableView
        }
        for subview in view.subviews {
            if let match = tableView(in: subview, minRows: minRows) {
                return match
            }
        }
        return nil
    }

    private static func enclosingScrollView(above view: NSView) -> NSScrollView? {
        var current = view.superview
        while let parent = current {
            if let scrollView = parent as? NSScrollView {
                return scrollView
            }
            current = parent.superview
        }
        return nil
    }

    private static func buttonCount(in view: NSView) -> Int {
        (view is NSButton ? 1 : 0) + view.subviews.reduce(0) { $0 + buttonCount(in: $1) }
    }
}
