import CryptoKit
import Foundation

struct CachedLyricsEntry: Codable, Equatable, Sendable {
    static let currentCacheVersion = 1

    let trackId: String?
    let title: String?
    let artist: String?
    let cachedAt: Date?
    let cacheVersion: Int?
    let lines: [LyricLine]

    init(
        trackId: String?,
        title: String?,
        artist: String?,
        cachedAt: Date?,
        cacheVersion: Int? = nil,
        lines: [LyricLine]
    ) {
        self.trackId = trackId
        self.title = title
        self.artist = artist
        self.cachedAt = cachedAt
        self.cacheVersion = cacheVersion
        self.lines = lines
    }
}

struct CachedSongSummary: Identifiable, Equatable, Sendable {
    let cacheKey: String
    let trackId: String?
    let title: String
    let artist: String
    let lineCount: Int
    let sizeBytes: Int64
    let modifiedAt: Date
    let syncEngine: AudioSyncEngine?

    var id: String { cacheKey }
    var isAudioSynced: Bool { syncEngine != nil }
}

struct LyricsDiskCache: Sendable {
    static let limitDefaultsKey = "bartune.lyricsCacheLimit"
    static let defaultMaxEntries = 1000
    private static let translationSuffix = ".tr.json"
    private static let migrationMarker = ".tr-migrated"

    struct Snapshot: Equatable, Sendable {
        let count: Int
        let bytes: Int64
        let entries: [CachedSongSummary]
    }

    let directory: URL
    /// Maximum cached songs (`0` means unlimited).
    let maxEntries: Int
    let audioSyncCache: AudioSyncedLyricsCache?
    private static let ioLock = NSLock()

    private struct TrackIdHeader: Decodable {
        let trackId: String?
    }

    private struct ScannedDiskEntry {
        let url: URL
        let cacheKey: String
        let entry: CachedLyricsEntry
        let sizeBytes: Int64
        let fileModifiedAt: Date
        let sourceTrackId: String?
    }

    static func configuredMaxEntries(from ud: UserDefaults = .standard) -> Int {
        guard ud.object(forKey: limitDefaultsKey) != nil else {
            return defaultMaxEntries
        }
        return max(0, ud.integer(forKey: limitDefaultsKey))
    }

    static var `default`: LyricsDiskCache {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("com.arya.BarTune/lyrics", isDirectory: true)
        return LyricsDiskCache(
            directory: dir,
            maxEntries: configuredMaxEntries(),
            audioSyncCache: .default
        )
    }

    init(
        directory: URL,
        maxEntries: Int = defaultMaxEntries,
        audioSyncCache: AudioSyncedLyricsCache? = nil
    ) {
        self.directory = directory
        self.maxEntries = max(0, maxEntries)
        self.audioSyncCache = audioSyncCache
    }

    static func cacheKey(for trackId: String) -> String {
        let digest = SHA256.hash(data: Data(trackId.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func fileURL(for trackId: String) -> URL {
        let key = Self.cacheKey(for: trackId)
        if LyricsTranslator.sourceTrackId(fromCacheKey: trackId) != nil {
            return directory.appendingPathComponent("\(key)\(Self.translationSuffix)")
        }
        return directory.appendingPathComponent("\(key).json")
    }

    func fileURL(forCacheKey cacheKey: String) -> URL {
        directory.appendingPathComponent("\(cacheKey).json")
    }

    private static func readTrackId(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let header = try? JSONDecoder().decode(TrackIdHeader.self, from: data)
        else { return nil }
        return header.trackId
    }

    private static func decodeEntry(from data: Data) -> CachedLyricsEntry? {
        if let entry = try? JSONDecoder().decode(CachedLyricsEntry.self, from: data), !entry.lines.isEmpty {
            return entry
        }
        if let legacyLines = try? JSONDecoder().decode([LyricLine].self, from: data), !legacyLines.isEmpty {
            return CachedLyricsEntry(trackId: nil, title: nil, artist: nil, cachedAt: nil, lines: legacyLines)
        }
        return nil
    }

    func loadEntry(trackId: String) -> CachedLyricsEntry? {
        Self.ioLock.withLock {
            let primaryURL = fileURL(for: trackId)
            let url: URL
            if FileManager.default.fileExists(atPath: primaryURL.path) {
                url = primaryURL
            } else if LyricsTranslator.sourceTrackId(fromCacheKey: trackId) != nil {
                // Fall back to legacy `.json` translation filenames written by older versions.
                url = fileURL(forCacheKey: Self.cacheKey(for: trackId))
            } else {
                return nil
            }
            guard let data = try? Data(contentsOf: url),
                  let entry = Self.decodeEntry(from: data)
            else { return nil }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return entry
        }
    }

    func load(trackId: String) -> [LyricLine]? {
        loadEntry(trackId: trackId)?.lines
    }

    func save(
        trackId: String,
        lines: [LyricLine],
        title: String? = nil,
        artist: String? = nil,
        cacheVersion: Int? = CachedLyricsEntry.currentCacheVersion,
        maxEntriesOverride: Int? = nil
    ) {
        guard !lines.isEmpty else { return }
        Self.ioLock.withLock {
            let fm = FileManager.default
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let entry = CachedLyricsEntry(
                trackId: trackId,
                title: title,
                artist: artist,
                cachedAt: Date(),
                cacheVersion: cacheVersion,
                lines: lines
            )
            guard let data = try? JSONEncoder().encode(entry) else { return }
            let url = fileURL(for: trackId)
            try? data.write(to: url, options: .atomic)
            prune(to: maxEntriesOverride ?? maxEntries)
        }
    }

    func loadByCacheKey(_ cacheKey: String) -> CachedLyricsEntry? {
        let url = fileURL(forCacheKey: cacheKey)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return Self.decodeEntry(from: data)
    }

    func saveByCacheKey(_ cacheKey: String, entry: CachedLyricsEntry) {
        guard !entry.lines.isEmpty else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: fileURL(forCacheKey: cacheKey), options: .atomic)
    }

    func removeByCacheKey(_ cacheKey: String) {
        try? FileManager.default.removeItem(at: fileURL(forCacheKey: cacheKey))
    }

    private func scanEntries() -> [ScannedDiskEntry] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var scanned: [ScannedDiskEntry] = []
        for file in files where file.pathExtension == "json" {
            let fileName = file.lastPathComponent
            let key = fileName.hasSuffix(Self.translationSuffix)
                ? String(fileName.dropLast(Self.translationSuffix.count))
                : file.deletingPathExtension().lastPathComponent
            guard let data = try? Data(contentsOf: file),
                  let entry = Self.decodeEntry(from: data)
            else { continue }

            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sizeBytes = Int64(values?.fileSize ?? data.count)
            let fileModifiedAt = values?.contentModificationDate ?? entry.cachedAt ?? .distantPast
            let sourceTrackId = entry.trackId.flatMap(LyricsTranslator.sourceTrackId(fromCacheKey:))

            scanned.append(
                ScannedDiskEntry(
                    url: file,
                    cacheKey: key,
                    entry: entry,
                    sizeBytes: sizeBytes,
                    fileModifiedAt: fileModifiedAt,
                    sourceTrackId: sourceTrackId
                )
            )
        }
        return scanned
    }

    private static func summaries(
        from scanned: [ScannedDiskEntry],
        audioSyncCache: AudioSyncedLyricsCache
    ) -> [CachedSongSummary] {
        scanned
            .filter { $0.sourceTrackId == nil }
            .map { item in
                let entry = item.entry
                let modifiedAt = entry.cachedAt ?? item.fileModifiedAt
                let fallbackTitle = entry.lines.first(where: {
                    !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                })?.text ?? "Cached Song"
                let title = (entry.title?.isEmpty == false) ? (entry.title ?? fallbackTitle) : fallbackTitle
                let artist = entry.artist ?? ""
                let syncEngine = audioSyncCache.syncEngine(forCacheKey: item.cacheKey)

                return CachedSongSummary(
                    cacheKey: item.cacheKey,
                    trackId: entry.trackId,
                    title: title,
                    artist: artist,
                    lineCount: entry.lines.count,
                    sizeBytes: item.sizeBytes,
                    modifiedAt: modifiedAt,
                    syncEngine: syncEngine
                )
            }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    private static func stats(from scanned: [ScannedDiskEntry]) -> (count: Int, bytes: Int64) {
        var primaryCount = 0
        var totalBytes: Int64 = 0
        for item in scanned {
            if item.sourceTrackId == nil {
                primaryCount += 1
            }
            totalBytes += item.sizeBytes
        }
        return (primaryCount, totalBytes)
    }

    func snapshot(audioSyncCache: AudioSyncedLyricsCache = .default) -> Snapshot {
        let scanned = scanEntries()
        let stats = Self.stats(from: scanned)
        return Snapshot(
            count: stats.count,
            bytes: stats.bytes,
            entries: Self.summaries(from: scanned, audioSyncCache: audioSyncCache)
        )
    }

    func listEntries(audioSyncCache: AudioSyncedLyricsCache = .default) -> [CachedSongSummary] {
        Self.summaries(from: scanEntries(), audioSyncCache: audioSyncCache)
    }

    func clear() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "json" {
            try? fm.removeItem(at: file)
        }
    }

    func removeTranslations(forTrackId trackId: String) {
        let fm = FileManager.default
        let migrated = fm.fileExists(atPath: directory.appendingPathComponent(Self.migrationMarker).path)
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for file in files where file.lastPathComponent.hasSuffix(Self.translationSuffix) || (!migrated && file.pathExtension == "json") {
            if let key = Self.readTrackId(at: file),
               LyricsTranslator.sourceTrackId(fromCacheKey: key) == trackId {
                try? fm.removeItem(at: file)
            }
        }
    }

    func stats() -> (count: Int, bytes: Int64) {
        Self.stats(from: scanEntries())
    }

    /// Renames legacy `.json` translations to `.tr.json` and drops undecodable payloads, once per directory,
    /// so `prune` can classify files by name alone.
    private func migrateLegacyFilesIfNeeded() {
        let fm = FileManager.default
        let marker = directory.appendingPathComponent(Self.migrationMarker)
        guard !fm.fileExists(atPath: marker.path),
              let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return }
        for file in files where file.pathExtension == "json" && !file.lastPathComponent.hasSuffix(Self.translationSuffix) {
            guard let data = try? Data(contentsOf: file), let entry = Self.decodeEntry(from: data) else {
                try? fm.removeItem(at: file)
                continue
            }
            guard let trackId = entry.trackId, LyricsTranslator.sourceTrackId(fromCacheKey: trackId) != nil else { continue }
            let target = fileURL(for: trackId)
            if fm.fileExists(atPath: target.path) {
                try? fm.removeItem(at: file)
            } else {
                try? fm.moveItem(at: file, to: target)
            }
        }
        fm.createFile(atPath: marker.path, contents: nil)
    }

    func prune(to limit: Int) {
        guard limit > 0 else { return }
        migrateLegacyFilesIfNeeded()
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var primary: [(url: URL, cacheKey: String, modifiedAt: Date)] = []
        var translationURLs: [URL] = []

        for file in files where file.pathExtension == "json" {
            if file.lastPathComponent.hasSuffix(Self.translationSuffix) {
                translationURLs.append(file)
            } else {
                let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                let modifiedAt = values?.contentModificationDate ?? .distantPast
                let cacheKey = file.deletingPathExtension().lastPathComponent
                primary.append((url: file, cacheKey: cacheKey, modifiedAt: modifiedAt))
            }
        }

        guard primary.count > limit else { return }
        let sorted = primary.sorted { $0.modifiedAt < $1.modifiedAt }
        let excess = sorted.count - limit
        var evictedTrackIds: Set<String> = []
        for item in sorted.prefix(excess) {
            if !translationURLs.isEmpty, let trackId = Self.readTrackId(at: item.url) {
                evictedTrackIds.insert(trackId)
            }
            try? fm.removeItem(at: item.url)
            audioSyncCache?.removeByCacheKey(item.cacheKey)
        }

        if !evictedTrackIds.isEmpty {
            for translationURL in translationURLs {
                if let key = Self.readTrackId(at: translationURL),
                   let sourceTrackId = LyricsTranslator.sourceTrackId(fromCacheKey: key),
                   evictedTrackIds.contains(sourceTrackId) {
                    try? fm.removeItem(at: translationURL)
                }
            }
        }
        audioSyncCache?.prune(to: limit)
    }
}

/// Small least-recently-used dictionary that keeps at most `capacity` values in memory.
struct LRUMemoryCache<Value> {
    static var defaultCapacity: Int { 32 }

    let capacity: Int
    private var values: [String: Value] = [:]
    private var order: [String] = []

    init(capacity: Int = defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    subscript(key: String) -> Value? {
        mutating get {
            guard let value = values[key] else { return nil }
            touch(key)
            return value
        }
        set {
            guard let newValue else {
                removeValue(forKey: key)
                return
            }
            values[key] = newValue
            touch(key)
            while order.count > capacity {
                values.removeValue(forKey: order.removeFirst())
            }
        }
    }

    mutating func removeValue(forKey key: String) {
        removeAll { $0 == key }
    }

    mutating func removeAll(where shouldRemove: (String) -> Bool = { _ in true }) {
        order.removeAll(where: shouldRemove)
        values = values.filter { !shouldRemove($0.key) }
    }

    private mutating func touch(_ key: String) {
        order.removeAll { $0 == key }
        order.append(key)
    }
}

/// Removes cached songs from disk and from the live fetcher and translator memory caches.
struct OfflineCacheRemover: Sendable {
    let fetcher: LyricsFetcher
    let translator: LyricsTranslator
    var lyricsCache: LyricsDiskCache = .default
    var syncCache: AudioSyncedLyricsCache = .default
    /// Runs before audio-sync records are deleted (all when nil) so a pending save cannot restore them.
    var beforeAudioSyncRemoval: @Sendable (_ cacheKey: String?) async -> Void = { _ in }

    func remove(_ song: CachedSongSummary) async {
        lyricsCache.removeByCacheKey(song.cacheKey)
        await beforeAudioSyncRemoval(song.cacheKey)
        syncCache.removeByCacheKey(song.cacheKey)
        if let trackId = song.trackId {
            lyricsCache.removeTranslations(forTrackId: trackId)
        }
        await fetcher.invalidateMemoryCache(trackId: song.trackId)
        await translator.invalidateMemoryCache(trackId: song.trackId)
    }

    func removeAll() async {
        lyricsCache.clear()
        await beforeAudioSyncRemoval(nil)
        syncCache.clear()
        await fetcher.invalidateMemoryCache(trackId: nil)
        await translator.clearCache()
    }

    /// Deletes only audio-sync timings; fetched lyrics and translations stay for offline plays.
    func removeAllAudioSync() async {
        await beforeAudioSyncRemoval(nil)
        syncCache.clear()
    }
}
