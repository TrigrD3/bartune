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
    /// nil when the song has no audio-sync record.
    let syncState: AudioSyncCacheState?

    var id: String { cacheKey }
    /// Lyrics Alignment is the only engine that saves records; `load` drops older engines' ones.
    var syncEngine: AudioSyncEngine? { syncState == nil ? nil : .lyricsAlignment }
    var isAudioSynced: Bool { syncEngine != nil }
}

struct LyricsDiskCache: Sendable {
    static let limitDefaultsKey = "bartune.lyricsCacheLimit"
    static let defaultMaxEntries = 1000
    private static let translationSuffix = ".tr.json"
    private static let migrationMarker = ".tr-migrated-v2"
    private static let mtimeTouchThreshold: TimeInterval = 3600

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

    private struct CachedLyricsSummaryPayload: Decodable {
        struct LineTextOnly: Decodable {
            let text: String
        }

        let trackId: String?
        let title: String?
        let artist: String?
        let cachedAt: Date?
        let lines: [LineTextOnly]
    }

    private struct ScannedDiskSummary {
        let cacheKey: String
        let trackId: String?
        let title: String
        let artist: String
        let lineCount: Int
        let sizeBytes: Int64
        let modifiedAt: Date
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
        if let sourceTrackId = LyricsTranslator.sourceTrackId(fromCacheKey: trackId) {
            let sourceHash = Self.cacheKey(for: sourceTrackId)
            return directory.appendingPathComponent("\(sourceHash).\(key)\(Self.translationSuffix)")
        }
        return directory.appendingPathComponent("\(key).json")
    }

    private static func sourceHashFromTranslationFilename(_ fileName: String) -> String? {
        guard fileName.hasSuffix(translationSuffix) else { return nil }
        let stem = fileName.dropLast(translationSuffix.count)
        guard let dotIndex = stem.firstIndex(of: ".") else { return nil }
        return String(stem[..<dotIndex])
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
            let fm = FileManager.default
            let primaryURL = fileURL(for: trackId)
            var url: URL
            if fm.fileExists(atPath: primaryURL.path) {
                url = primaryURL
            } else if LyricsTranslator.sourceTrackId(fromCacheKey: trackId) != nil {
                let key = Self.cacheKey(for: trackId)
                let singleHashTrURL = directory.appendingPathComponent("\(key)\(Self.translationSuffix)")
                if fm.fileExists(atPath: singleHashTrURL.path) {
                    url = singleHashTrURL
                } else {
                    // Fall back to legacy `.json` translation filenames written by older versions.
                    url = fileURL(forCacheKey: key)
                }
            } else {
                return nil
            }
            guard let data = try? Data(contentsOf: url),
                  let entry = Self.decodeEntry(from: data)
            else { return nil }
            let now = Date()
            url.removeCachedResourceValue(forKey: .contentModificationDateKey)
            let modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modifiedAt) >= Self.mtimeTouchThreshold {
                var values = URLResourceValues()
                values.contentModificationDate = now
                try? url.setResourceValues(values)
            }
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
            let existed = fm.fileExists(atPath: url.path)
            try? data.write(to: url, options: .atomic)
            if !existed {
                prune(to: maxEntriesOverride ?? maxEntries)
            }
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

    private static func decodeSummaryPayload(from data: Data, using decoder: JSONDecoder) -> CachedLyricsSummaryPayload? {
        if let payload = try? decoder.decode(CachedLyricsSummaryPayload.self, from: data), !payload.lines.isEmpty {
            return payload
        }
        if let legacyLines = try? decoder.decode([CachedLyricsSummaryPayload.LineTextOnly].self, from: data), !legacyLines.isEmpty {
            return CachedLyricsSummaryPayload(trackId: nil, title: nil, artist: nil, cachedAt: nil, lines: legacyLines)
        }
        return nil
    }

    private func scanSummaries() -> (summaries: [ScannedDiskSummary], totalBytes: Int64) {
        migrateLegacyFilesIfNeeded()
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return ([], 0) }

        let decoder = JSONDecoder()
        var summaries: [ScannedDiskSummary] = []
        var totalBytes: Int64 = 0

        for file in files where file.pathExtension == "json" {
            // A newer Settings refresh cancels this scan; its result is discarded anyway.
            guard !Task.isCancelled else { break }
            let fileName = file.lastPathComponent
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            if fileName.hasSuffix(Self.translationSuffix) {
                totalBytes += Int64(values?.fileSize ?? 0)
                continue
            }
            guard let data = try? Data(contentsOf: file),
                  let payload = Self.decodeSummaryPayload(from: data, using: decoder)
            else { continue }

            let sizeBytes = Int64(values?.fileSize ?? data.count)
            totalBytes += sizeBytes

            if let trackId = payload.trackId, LyricsTranslator.sourceTrackId(fromCacheKey: trackId) != nil {
                continue
            }

            let key = file.deletingPathExtension().lastPathComponent
            let modifiedAt = payload.cachedAt ?? values?.contentModificationDate ?? .distantPast
            let fallbackTitle = payload.lines.first(where: {
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })?.text ?? "Cached Song"
            let title = (payload.title?.isEmpty == false) ? (payload.title ?? fallbackTitle) : fallbackTitle
            let artist = payload.artist ?? ""

            summaries.append(
                ScannedDiskSummary(
                    cacheKey: key,
                    trackId: payload.trackId,
                    title: title,
                    artist: artist,
                    lineCount: payload.lines.count,
                    sizeBytes: sizeBytes,
                    modifiedAt: modifiedAt
                )
            )
        }
        return (summaries, totalBytes)
    }

    private static func summaries(
        from scanned: [ScannedDiskSummary],
        audioSyncCache: AudioSyncedLyricsCache,
        activeAlignmentModel: String?
    ) -> [CachedSongSummary] {
        let syncStates = audioSyncCache.syncStates(activeModel: activeAlignmentModel)
        return scanned
            .map { item in
                CachedSongSummary(
                    cacheKey: item.cacheKey,
                    trackId: item.trackId,
                    title: item.title,
                    artist: item.artist,
                    lineCount: item.lineCount,
                    sizeBytes: item.sizeBytes,
                    modifiedAt: item.modifiedAt,
                    syncState: syncStates[item.cacheKey]
                )
            }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// `activeAlignmentModel` is the model a sync would load now, which decides whether each record is outdated.
    func snapshot(
        audioSyncCache: AudioSyncedLyricsCache = .default,
        activeAlignmentModel: String? = LyricsAlignerModel.activeModelID()
    ) -> Snapshot {
        let (scanned, totalBytes) = scanSummaries()
        return Snapshot(
            count: scanned.count,
            bytes: totalBytes,
            entries: Self.summaries(from: scanned, audioSyncCache: audioSyncCache, activeAlignmentModel: activeAlignmentModel)
        )
    }

    func listEntries(
        audioSyncCache: AudioSyncedLyricsCache = .default,
        activeAlignmentModel: String? = LyricsAlignerModel.activeModelID()
    ) -> [CachedSongSummary] {
        let (scanned, _) = scanSummaries()
        return Self.summaries(from: scanned, audioSyncCache: audioSyncCache, activeAlignmentModel: activeAlignmentModel)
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
        let targetSourceHash = Self.cacheKey(for: trackId)
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for file in files {
            let fileName = file.lastPathComponent
            if fileName.hasSuffix(Self.translationSuffix) {
                if let sourceHash = Self.sourceHashFromTranslationFilename(fileName) {
                    if sourceHash == targetSourceHash {
                        try? fm.removeItem(at: file)
                    }
                    continue
                }
            } else if migrated || file.pathExtension != "json" {
                continue
            }
            if let key = Self.readTrackId(at: file),
               LyricsTranslator.sourceTrackId(fromCacheKey: key) == trackId {
                try? fm.removeItem(at: file)
            }
        }
    }

    func stats() -> (count: Int, bytes: Int64) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }
        var primaryCount = 0
        var totalBytes: Int64 = 0
        for file in files where file.pathExtension == "json" {
            if !file.lastPathComponent.hasSuffix(Self.translationSuffix) {
                primaryCount += 1
            }
            let values = try? file.resourceValues(forKeys: [.fileSizeKey])
            totalBytes += Int64(values?.fileSize ?? 0)
        }
        return (primaryCount, totalBytes)
    }

    /// Renames legacy `.json` and single-hash `.tr.json` translations to `<sourceHash>.<trKeyHash>.tr.json`
    /// and drops undecodable payloads, once per directory, so `prune` and `stats` can classify files by name alone.
    private func migrateLegacyFilesIfNeeded() {
        let fm = FileManager.default
        let marker = directory.appendingPathComponent(Self.migrationMarker)
        guard !fm.fileExists(atPath: marker.path),
              let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return }
        for file in files where file.pathExtension == "json" {
            let fileName = file.lastPathComponent
            if fileName.hasSuffix(Self.translationSuffix) {
                guard Self.sourceHashFromTranslationFilename(fileName) == nil else { continue }
                guard let trackId = Self.readTrackId(at: file),
                      LyricsTranslator.sourceTrackId(fromCacheKey: trackId) != nil
                else {
                    try? fm.removeItem(at: file)
                    continue
                }
                let target = fileURL(for: trackId)
                if target != file {
                    if fm.fileExists(atPath: target.path) {
                        try? fm.removeItem(at: file)
                    } else {
                        try? fm.moveItem(at: file, to: target)
                    }
                }
                continue
            }
            // Only delete files that fail to decode; leave unreadable files in place
            // so the migration can retry once the I/O issue resolves.
            guard let data = try? Data(contentsOf: file) else {
                // I/O read error: preserve the file for a future retry.
                continue
            }
            guard let entry = Self.decodeEntry(from: data) else {
                // Decode error: the file is corrupt, remove it.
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
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }

        var primaryURLs: [URL] = []
        var translationFiles: [(url: URL, sourceHash: String?)] = []

        for file in files where file.pathExtension == "json" {
            let fileName = file.lastPathComponent
            if fileName.hasSuffix(Self.translationSuffix) {
                translationFiles.append((url: file, sourceHash: Self.sourceHashFromTranslationFilename(fileName)))
            } else {
                primaryURLs.append(file)
            }
        }

        guard primaryURLs.count > limit else { return }
        let primary: [(url: URL, cacheKey: String, modifiedAt: Date)] = primaryURLs.map { file in
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
            let modifiedAt = values?.contentModificationDate ?? .distantPast
            let cacheKey = file.deletingPathExtension().lastPathComponent
            return (url: file, cacheKey: cacheKey, modifiedAt: modifiedAt)
        }
        let sorted = primary.sorted { $0.modifiedAt < $1.modifiedAt }
        let excess = sorted.count - limit
        var evictedCacheKeys: Set<String> = []
        var evictedTrackIds: Set<String> = []
        var needsFallbackTrackIdMatch = false
        for item in sorted.prefix(excess) {
            evictedCacheKeys.insert(item.cacheKey)
            try? fm.removeItem(at: item.url)
            audioSyncCache?.removeByCacheKey(item.cacheKey)
        }

        if !translationFiles.isEmpty {
            for translation in translationFiles {
                if let sourceHash = translation.sourceHash {
                    if evictedCacheKeys.contains(sourceHash) {
                        try? fm.removeItem(at: translation.url)
                    }
                    continue
                }
                if !needsFallbackTrackIdMatch {
                    needsFallbackTrackIdMatch = true
                    // Only needed if an unmigrated single-hash `.tr.json` exists.
                    for key in evictedCacheKeys {
                        let legacyURL = fileURL(forCacheKey: key)
                        if let trackId = Self.readTrackId(at: legacyURL) {
                            evictedTrackIds.insert(trackId)
                        }
                    }
                }
                if let key = Self.readTrackId(at: translation.url),
                   let sourceTrackId = LyricsTranslator.sourceTrackId(fromCacheKey: key),
                   evictedTrackIds.contains(sourceTrackId) {
                    try? fm.removeItem(at: translation.url)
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
