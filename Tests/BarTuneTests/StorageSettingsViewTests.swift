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

    func testOutdatedFilterShowsOnlyOutdatedSongsAndCombinesWithTheQuery() {
        let songs = [
            Self.song(title: "Blue Monday", artist: "New Order", syncState: .outdated),
            Self.song(title: "Yellow", artist: "Coldplay", syncState: .upToDate),
            Self.song(title: "Fix You", artist: "Coldplay", syncState: .outdated),
            Self.song(title: "Clocks", artist: "Coldplay", syncState: .unreadable),
            Self.song(title: "Untitled", artist: "", syncState: nil),
        ]

        XCTAssertEqual(StorageSettingsView.filteredSongs(songs, query: " ", showing: .outdated).map(\.title), ["Blue Monday", "Fix You"])
        XCTAssertEqual(StorageSettingsView.filteredSongs(songs, query: "coldplay", showing: .outdated).map(\.title), ["Fix You"])
        XCTAssertEqual(StorageSettingsView.filteredSongs(songs, query: "coldplay", showing: .all).map(\.title), ["Yellow", "Fix You", "Clocks"])
        XCTAssertEqual(StorageSettingsView.filteredSongs(songs, query: "", showing: .all), songs)
        XCTAssertEqual(StorageSettingsView.filteredSongs(songs, query: "yellow", showing: .outdated), [])
        XCTAssertEqual(StorageSettingsView.filteredSongs(Array(songs[1...1]), query: "", showing: .outdated), [])
    }

    func testOutdatedFilterShowsWhileAnySongIsOutdatedOrItIsSelected() {
        XCTAssertFalse(StorageSettingsView.showsSyncFilter(outdatedCount: 0, filter: .all))
        XCTAssertTrue(StorageSettingsView.showsSyncFilter(outdatedCount: 3, filter: .all))
        // A refresh that leaves nothing outdated keeps the control, so the list can go back to All.
        XCTAssertTrue(StorageSettingsView.showsSyncFilter(outdatedCount: 0, filter: .outdated))
    }

    func testSyncBadgeNamesEachState() {
        XCTAssertEqual(CachedSongSyncBadge.title(for: .upToDate), "Up to Date")
        XCTAssertEqual(CachedSongSyncBadge.title(for: .outdated), "Outdated")
        XCTAssertEqual(CachedSongSyncBadge.title(for: .unreadable), "Lyrics Alignment")
        XCTAssertEqual(CachedSongSyncBadge.help(for: .upToDate), "Synced with the current model and version.")
        XCTAssertEqual(
            CachedSongSyncBadge.help(for: .outdated),
            "Synced with an older model or version; re-syncs next time it plays with Audio Sync on."
        )
        XCTAssertEqual(CachedSongSyncBadge.help(for: .unreadable), "")
        XCTAssertEqual(CachedSongSyncBadge.accessibilityLabel(for: .upToDate), "Audio sync up to date")
        XCTAssertEqual(CachedSongSyncBadge.accessibilityLabel(for: .outdated), "Audio sync outdated")
        XCTAssertEqual(CachedSongSyncBadge.accessibilityLabel(for: .unreadable), "Lyrics Alignment")
    }

    @MainActor
    func testSyncBadgeDrawsNothingWithoutARecord() {
        XCTAssertEqual(NSHostingView(rootView: CachedSongSyncBadge(state: nil)).fittingSize.width, 0)
        XCTAssertGreaterThan(NSHostingView(rootView: CachedSongSyncBadge(state: .outdated)).fittingSize.width, 20)
        XCTAssertGreaterThan(NSHostingView(rootView: CachedSongSyncBadge(state: .upToDate)).fittingSize.width, 20)
    }

    @MainActor
    func testOutdatedFilterSitsUnderTheHeadingAndFiltersTheList() async throws {
        // 1,000 songs, 250 outdated: a long count must not widen the Settings pane.
        let songs = Self.makeSongs(count: 1000).enumerated().map { index, song in
            index.isMultiple(of: 4) ? Self.song(title: "Old \(index)", artist: "Artist", syncState: .outdated) : song
        }
        let width = 507.0
        let (hosting, window) = await makeHostedStorageView(
            songs: songs,
            size: NSSize(width: width, height: SettingsWindowLayout.size.height)
        )
        defer { window.contentView = nil }

        await waitUntil { Self.tableView(in: hosting, minRows: songs.count) != nil }
        let control = try XCTUnwrap(Self.segmentedControl(in: hosting))
        XCTAssertEqual((0 ..< control.segmentCount).map { control.label(forSegment: $0) }, ["All", "Outdated (250)"])
        let searchField = try XCTUnwrap(Self.textField(in: hosting))
        let controlFrame = control.convert(control.bounds, to: nil)
        let searchFrame = searchField.convert(searchField.bounds, to: nil)
        XCTAssertLessThanOrEqual(controlFrame.maxY, searchFrame.minY, "the filter sits under the heading and search field")
        XCTAssertEqual(window.frame.width, width, "the Settings pane keeps its width")
        let scrollView = try XCTUnwrap(Self.tableView(in: hosting, minRows: songs.count)?.enclosingScrollView)
        XCTAssertGreaterThanOrEqual(scrollView.frame.height, 150, "the list keeps a usable viewport under the filter")

        control.selectedSegment = 1
        _ = control.sendAction(control.action, to: control.target)

        let filtered = await waitUntil {
            hosting.layoutSubtreeIfNeeded()
            return Self.tableView(in: hosting, minRows: 1)?.numberOfRows == 250
        }
        XCTAssertTrue(filtered, "Outdated shows only the 250 outdated songs")
    }

    @MainActor
    func testCachedSongRowsShowTheirSyncBadge() async throws {
        var songs = Self.makeSongs(count: 6)
        songs[1] = Self.song(title: "Old", artist: "Artist", syncState: .outdated)
        let (hosting, window) = await makeHostedStorageView(
            songs: songs,
            size: NSSize(width: 507, height: SettingsWindowLayout.size.height)
        )
        defer { window.contentView = nil }

        await waitUntil { Self.tableView(in: hosting, minRows: songs.count) != nil }
        let table = try XCTUnwrap(Self.tableView(in: hosting, minRows: songs.count))
        func badgeArea(row: Int) throws -> (inked: Double, green: Double) {
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true))
            // The badge sits between the title and the three row buttons. A fixed render scale and
            // shares of the band keep the thresholds the same on a 1x CI runner and a 2x Retina Mac.
            return Self.inkedPixels(in: cell, fromFraction: 0.55, toFraction: 0.9, scale: 2)
        }

        // Measured shares of the band: Up to Date 4–5 %, Outdated about 3 %, no badge under 0.3 %.
        let upToDate = try badgeArea(row: 0)
        let outdated = try badgeArea(row: 1)
        let noRecord = try badgeArea(row: 3)
        XCTAssertGreaterThan(upToDate.inked, 0.02, "an up-to-date row draws its badge")
        XCTAssertGreaterThan(outdated.inked, 0.02, "an outdated row draws its badge")
        XCTAssertLessThan(noRecord.inked, 0.01, "a row without a record draws no badge")
        XCTAssertGreaterThan(upToDate.green, 0.02, "Up to Date is green")
        XCTAssertLessThan(outdated.green, 0.002, "Outdated is grey")
    }

    @MainActor
    func testOutdatedFilterStaysHiddenWhileNoSongIsOutdated() async {
        let songs = Self.makeSongs(count: 30)
        let (hosting, window) = await makeHostedStorageView(
            songs: songs,
            size: NSSize(width: 507, height: SettingsWindowLayout.size.height)
        )
        defer { window.contentView = nil }

        await waitUntil { Self.tableView(in: hosting, minRows: songs.count) != nil }
        XCTAssertNotNil(Self.textField(in: hosting))
        XCTAssertNil(Self.segmentedControl(in: hosting))
    }

    private static func song(title: String, artist: String, syncState: AudioSyncCacheState? = nil) -> CachedSongSummary {
        CachedSongSummary(
            cacheKey: title,
            trackId: nil,
            title: title,
            artist: artist,
            lineCount: 1,
            sizeBytes: 1,
            modifiedAt: .distantPast,
            syncState: syncState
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
                syncState: index.isMultiple(of: 2) ? .upToDate : nil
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

    /// Shares of drawn and of green pixels in a horizontal band of `view`, rendered offscreen at `scale`.
    private static func inkedPixels(
        in view: NSView, fromFraction: Double, toFraction: Double, scale: Double
    ) -> (inked: Double, green: Double) {
        let pixelsWide = Int((view.bounds.width * scale).rounded())
        let pixelsHigh = Int((view.bounds.height * scale).rounded())
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return (0, 0) }
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        var inked = 0
        var green = 0
        let columns = Int(Double(rep.pixelsWide) * fromFraction) ..< Int(Double(rep.pixelsWide) * toFraction)
        for y in 0 ..< rep.pixelsHigh {
            for x in columns {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.3 else { continue }
                inked += 1
                if color.greenComponent > color.redComponent + 0.15, color.greenComponent > color.blueComponent + 0.15 {
                    green += 1
                }
            }
        }
        let area = Double(columns.count * rep.pixelsHigh)
        return (Double(inked) / area, Double(green) / area)
    }

    private static func segmentedControl(in view: NSView) -> NSSegmentedControl? {
        if let control = view as? NSSegmentedControl {
            return control
        }
        return view.subviews.lazy.compactMap { segmentedControl(in: $0) }.first
    }

    private static func textField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable {
            return field
        }
        return view.subviews.lazy.compactMap { textField(in: $0) }.first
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
