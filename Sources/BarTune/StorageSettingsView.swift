import AppKit
import SwiftUI

/// Settings → Storage. It observes only the cache stats, so playback updates to `LyricsState` don't redraw it (#401).
struct StorageSettingsView: View {
    /// About 8 rows, so the list leaves room for the rest of the Storage form in the 520 pt Settings window.
    private static let songListHeight: CGFloat = 260

    @ObservedObject var cacheStats: OfflineCacheStatsModel
    let cacheRemover: OfflineCacheRemover
    /// Held unobserved: only `CacheLimitPicker` re-renders when `LyricsState` publishes.
    let state: LyricsState
    let cacheLimit: LyricsCacheLimit

    @State private var cacheSearchQuery: String = ""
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

    static func filteredSongs(_ songs: [CachedSongSummary], query: String) -> [CachedSongSummary] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return songs }
        return songs.filter {
            $0.title.lowercased().contains(query) || $0.artist.lowercased().contains(query)
        }
    }

    private var cachedSongCount: Int { cacheStats.snapshot.cachedSongCount }
    private var syncedSongCount: Int { cacheStats.snapshot.syncedSongCount }
    private var cachedSongs: [CachedSongSummary] { cacheStats.snapshot.songs }

    var body: some View {
        let songs = Self.filteredSongs(cachedSongs, query: cacheSearchQuery)
        Form {
            Section {
                HStack {
                    Text("Cached Songs")
                    Spacer()
                    Text(Self.cachedCountLabel(count: cachedSongCount, limit: cacheLimit))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("Storage Used")
                    Spacer()
                    Text(Self.formattedSize(cacheStats.snapshot.cachedBytes))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("Audio-Synced Tracks")
                    Spacer()
                    Text("\(syncedSongCount) (\(Self.formattedSize(cacheStats.snapshot.syncedBytes)))")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                CacheLimitPicker(state: state, onCacheChanged: refreshCacheStats)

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
            } header: {
                Text("Cache Summary")
            } footer: {
                Text(Self.cacheFooterText(limit: cacheLimit))
            }

            Section {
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
            } header: {
                Text("Clear Cached Data")
            } footer: {
                Text("Deletes cached files from disk; keeps custom lyrics and models.")
            }

            Section("Cached Songs (\(songs.count))") {
                if cachedSongs.isEmpty {
                    Text("No cached songs yet. Songs appear here automatically as you play them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    TextField("Filter cached songs…", text: $cacheSearchQuery)
                        .textFieldStyle(.roundedBorder)

                    if songs.isEmpty {
                        Text("No cached songs match the filter.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        // A grouped Form builds every ForEach row up front; a List builds only the rows in view.
                        List(songs) { song in
                            cachedSongRow(song)
                        }
                        .listStyle(.bordered(alternatesRowBackgrounds: true))
                        .frame(height: Self.songListHeight)
                    }
                }
            }
        }
        .formStyle(.grouped)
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

            if let engine = song.syncEngine {
                Label(engine.title, systemImage: "checkmark.circle.fill")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.green.opacity(0.14)))
            }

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

/// The only part of Storage that observes `LyricsState`, so its publishes re-render just this picker.
private struct CacheLimitPicker: View {
    @ObservedObject var state: LyricsState
    let onCacheChanged: @MainActor () -> Void

    var body: some View {
        Picker("Cache Limit", selection: Binding(
            get: { state.lyricsCacheLimit },
            set: { limit in Task { await state.requestCacheLimit(limit) } }
        )) {
            ForEach(LyricsCacheLimit.allCases) { option in
                Text(option.title).tag(option)
            }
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
