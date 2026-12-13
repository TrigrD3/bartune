import AppKit
import SwiftUI

/// Settings → Storage. It observes only the cache stats, so playback updates to `LyricsState` don't redraw it (#401).
struct StorageSettingsView: View {
    @ObservedObject var cacheStats: OfflineCacheStatsModel
    let cacheRemover: OfflineCacheRemover
    /// Held unobserved: only `CacheLimitPicker` re-renders when `LyricsState` publishes.
    let state: LyricsState
    let cacheLimit: LyricsCacheLimit

    @State private var cacheSearchQuery: String = ""
    @State private var syncFilter: CachedSongsFilter = .all
    @State private var inspectingSong: CachedSongSummary?
    @State private var songPendingDeletion: CachedSongSummary?
    @State private var showClearCacheConfirmation: Bool = false
    @State private var showClearAudioSyncConfirmation: Bool = false

    static func cachedCountLabel(count: Int, limit: LyricsCacheLimit) -> String {
        if limit == .unlimited {
            return "\(count)"
        }
        return "\(count) / \(limit.rawValue)"
    }

    static func cacheFooterText(limit: LyricsCacheLimit) -> String {
        if limit == .unlimited {
            return "Lyrics cache locally with no limit for offline play."
        }
        return "Caches locally; prunes oldest past \(limit.title)."
    }

    static func formattedSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 KB" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func filteredSongs(
        _ songs: [CachedSongSummary],
        query: String,
        showing filter: CachedSongsFilter = .all
    ) -> [CachedSongSummary] {
        let shown = filter == .outdated ? songs.filter { $0.syncState == .outdated } : songs
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return shown }
        return shown.filter {
            $0.title.lowercased().contains(query) || $0.artist.lowercased().contains(query)
        }
    }

    /// Shown while any song is outdated, and kept while Outdated is selected so a refresh can't strand an empty list.
    static func showsSyncFilter(outdatedCount: Int, filter: CachedSongsFilter) -> Bool {
        outdatedCount > 0 || filter == .outdated
    }

    private var cachedSongCount: Int { cacheStats.snapshot.cachedSongCount }
    private var syncedSongCount: Int { cacheStats.snapshot.syncedSongCount }
    private var cachedSongs: [CachedSongSummary] { cacheStats.snapshot.songs }

    var body: some View {
        let songs = Self.filteredSongs(cachedSongs, query: cacheSearchQuery, showing: syncFilter)
        let outdatedCount = cachedSongs.filter { $0.syncState == .outdated }.count
        // Lay out the controls in a non-scrolling VStack above a top-level List:
        // nesting a List inside a grouped Form disables vertical scrolling on macOS (#409).
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Cache Summary")
                    .font(.headline)

                groupedCard {
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            summaryMetric(
                                title: "Cached Songs",
                                value: Self.cachedCountLabel(count: cachedSongCount, limit: cacheLimit)
                            )
                            Divider()
                                .frame(height: 28)
                            summaryMetric(
                                title: "Storage Used",
                                value: Self.formattedSize(cacheStats.snapshot.cachedBytes)
                            )
                            Divider()
                                .frame(height: 28)
                            summaryMetric(
                                title: "Audio-Synced Tracks",
                                value: "\(syncedSongCount) (\(Self.formattedSize(cacheStats.snapshot.syncedBytes)))"
                            )
                        }
                        .padding(.vertical, 7)

                        Divider()
                            .padding(.horizontal, 10)

                        CacheLimitPicker(state: state, onCacheChanged: refreshCacheStats)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)

                        Divider()
                            .padding(.horizontal, 10)

                        HStack {
                            Button("Reveal in Finder") {
                                let dir = LyricsDiskCache.default.directory
                                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                                NSWorkspace.shared.open(dir)
                            }
                            .accessibilityLabel("Reveal offline cache folder in Finder")
                            Spacer()
                            Button("Refresh") {
                                refreshCacheStats()
                            }
                            .accessibilityLabel("Refresh storage statistics")
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                    }
                }

                Text(Self.cacheFooterText(limit: cacheLimit))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Clear Cached Data")
                    .font(.headline)

                groupedCard {
                    HStack {
                        Button("Clear Audio Sync Cache", role: .destructive) {
                            refreshCacheStats()
                            if syncedSongCount > 0 {
                                showClearAudioSyncConfirmation = true
                            }
                        }
                        .disabled(syncedSongCount == 0)
                        .accessibilityLabel("Clear Audio Sync Cache")
                        .help(
                            "Deletes cached audio-synced timings from disk. "
                                + "Fetched lyrics, translations, and custom lyrics are kept."
                        )

                        Spacer()

                        Button("Clear Offline Cache", role: .destructive) {
                            refreshCacheStats()
                            if cachedSongCount > 0 || syncedSongCount > 0 {
                                showClearCacheConfirmation = true
                            }
                        }
                        .disabled(cachedSongCount == 0 && syncedSongCount == 0)
                        .accessibilityLabel("Clear Offline Cache")
                        .help(
                            "Deletes all cached lyrics and audio sync data from disk. "
                                + "Custom lyrics and downloaded models are kept."
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                }

                Text("Deletes cached files from disk; keeps custom lyrics and models.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Cached Songs (\(songs.count))")
                        .font(.headline)
                    Spacer()
                    if !cachedSongs.isEmpty {
                        TextField("Filter cached songs…", text: $cacheSearchQuery)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 210)
                    }
                }

                // Own row: a segmented control gives every segment the widest label's width, too wide for the heading row.
                if Self.showsSyncFilter(outdatedCount: outdatedCount, filter: syncFilter) {
                    Picker("Show", selection: $syncFilter) {
                        Text("All").tag(CachedSongsFilter.all)
                        Text("Outdated (\(outdatedCount))").tag(CachedSongsFilter.outdated)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Show cached songs")
                }

                if cachedSongs.isEmpty {
                    emptyListCard("No cached songs yet. Songs appear here automatically as you play them.")
                } else if songs.isEmpty {
                    emptyListCard("No cached songs match the filter.")
                } else {
                    // Top-level List builds only the rows in view and keeps native vertical scrolling active.
                    List(songs) { song in
                        cachedSongRow(song)
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            refreshCacheStats()
        }
        .onChange(of: cacheLimit) {
            refreshCacheStats()
        }
        .sheet(item: $inspectingSong) { song in
            CachedSongFileSheet(song: song)
        }
        // `actions:`/`message:` stay labeled: scripts/mutation-check.py reads `} message: {` as the end of a statement.
        .alert(
            "Clear Offline Cache?",
            isPresented: $showClearCacheConfirmation,
            actions: {
                Button("Clear Offline Cache", role: .destructive) {
                    Task {
                        await cacheRemover.removeAll()
                        refreshCacheStats()
                    }
                }
                Button("Cancel", role: .cancel) {}
            },
            message: {
                Text(SettingsView.clearOfflineCacheMessage(cachedSongCount: cachedSongCount, syncedSongCount: syncedSongCount))
            }
        )
        .alert(
            "Clear Audio Sync Cache?",
            isPresented: $showClearAudioSyncConfirmation,
            actions: {
                Button("Clear Audio Sync Cache", role: .destructive) {
                    let remover = cacheRemover
                    Task {
                        // Deleting files off the main thread keeps Settings responsive on a large cache.
                        await Task.detached { await remover.removeAllAudioSync() }.value
                        refreshCacheStats()
                    }
                }
                Button("Cancel", role: .cancel) {}
            },
            message: {
                Text(SettingsView.clearAudioSyncCacheMessage(syncedSongCount: syncedSongCount))
            }
        )
        .alert(
            "Remove Cached Song?",
            isPresented: Binding(
                get: { songPendingDeletion != nil },
                set: { if !$0 { songPendingDeletion = nil } }
            ),
            presenting: songPendingDeletion,
            actions: { song in
                Button("Remove", role: .destructive) {
                    deleteCachedSong(song)
                    songPendingDeletion = nil
                }
                Button("Cancel", role: .cancel) {
                    songPendingDeletion = nil
                }
            },
            message: { song in
                Text(SettingsView.removeCachedSongMessage(title: song.title, artist: song.artist))
            }
        )
    }

    private func summaryMetric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.callout.weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
    }

    private func groupedCard(@ViewBuilder content: () -> some View) -> some View {
        content()
            .background(.quinary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.5)
            )
    }

    private func emptyListCard(_ message: String) -> some View {
        groupedCard {
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(12)
        }
    }

    private func cachedSongRow(_ song: CachedSongSummary) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 6) {
                    if !song.artist.isEmpty {
                        Text(song.artist)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Text("\(song.lineCount) lines")
                    Text("·")
                    Text(ByteCountFormatter.string(fromByteCount: song.sizeBytes, countStyle: .file))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            CachedSongSyncBadge(state: song.syncState)

            Button {
                inspectingSong = song
            } label: {
                Image(systemName: "doc.text")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Inspect cached file & lyrics")
            .accessibilityLabel(SettingsAccessibility.inspectCachedSongLabel(title: song.title))

            Button {
                SettingsView.revealCachedSongInFinder(song)
            } label: {
                Image(systemName: "folder")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Reveal file in Finder")
            .accessibilityLabel(SettingsAccessibility.revealCachedSongLabel(title: song.title))

            Button(role: .destructive) {
                songPendingDeletion = song
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Remove from cache")
            .accessibilityLabel(SettingsAccessibility.deleteCachedSongLabel(title: song.title))
        }
        .padding(.vertical, 2)
    }

    private func deleteCachedSong(_ song: CachedSongSummary) {
        Task {
            await cacheRemover.remove(song)
            refreshCacheStats()
        }
    }

    private func refreshCacheStats() {
        cacheStats.refresh()
    }
}

enum CachedSongsFilter: Hashable {
    case all
    case outdated
}

/// A cached song's audio-sync badge. An unreadable record keeps the plain engine badge, since its state is unknown.
struct CachedSongSyncBadge: View {
    /// nil when the song has no audio-sync record.
    let state: AudioSyncCacheState?

    static func title(for state: AudioSyncCacheState) -> String {
        switch state {
        case .upToDate: return "Up to Date"
        case .outdated: return "Outdated"
        case .unreadable: return AudioSyncEngine.lyricsAlignment.title
        }
    }

    static func help(for state: AudioSyncCacheState) -> String {
        switch state {
        case .upToDate: return "Synced with the current model and version."
        case .outdated: return "Synced with an older model or version; re-syncs next time it plays with Audio Sync on."
        case .unreadable: return ""
        }
    }

    static func accessibilityLabel(for state: AudioSyncCacheState) -> String {
        switch state {
        case .upToDate: return "Audio sync up to date"
        case .outdated: return "Audio sync outdated"
        case .unreadable: return AudioSyncEngine.lyricsAlignment.title
        }
    }

    var body: some View {
        if let state {
            let isOutdated = state == .outdated
            Label(Self.title(for: state), systemImage: isOutdated ? "clock.arrow.circlepath" : "checkmark.circle.fill")
                .font(.caption2.weight(.medium))
                .foregroundStyle(isOutdated ? AnyShapeStyle(.secondary) : AnyShapeStyle(.green))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(isOutdated ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color.green.opacity(0.14))))
                .help(Self.help(for: state))
                .accessibilityLabel(Self.accessibilityLabel(for: state))
        }
    }
}

/// The only part of Storage that observes `LyricsState`, so its publishes re-render just this picker.
private struct CacheLimitPicker: View {
    @ObservedObject var state: LyricsState
    let onCacheChanged: @MainActor () -> Void

    var body: some View {
        HStack {
            Text("Cache Limit")
            Spacer()
            Picker("Cache Limit", selection: Binding(
                get: { state.lyricsCacheLimit },
                set: { limit in Task { await state.requestCacheLimit(limit) } }
            )) {
                ForEach(LyricsCacheLimit.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
        .help(
            "Fetched lyrics are stored locally so repeat plays load instantly and work offline. "
                + "When a limit is set, oldest entries are pruned automatically once reached."
        )
        .alert(
            "Lower Cache Limit?",
            isPresented: Binding(
                get: { state.pendingCacheLimit != nil },
                set: { if !$0 { state.cancelCacheLimitChange() } }
            ),
            presenting: state.pendingCacheLimit,
            actions: { change in
                Button("Remove \(change.removalCount) \(change.removalCount == 1 ? "Song" : "Songs")", role: .destructive) {
                    Task {
                        await state.confirmCacheLimitChange(change)
                        onCacheChanged()
                    }
                }
                Button("Cancel", role: .cancel) {
                    state.cancelCacheLimitChange()
                }
            },
            message: { change in
                Text(SettingsView.lowerCacheLimitMessage(limitTitle: change.limit.title, removalCount: change.removalCount))
            }
        )
    }
}
