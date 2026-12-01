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

struct NetEaseSongCandidate: Equatable {
    let id: Int
    let name: String
    let artists: [String]
    let durationMs: Double?
}

enum LyricsMatcher {
    private static let unwantedASCIIKeywordRegexes: [(keyword: String, regex: NSRegularExpression)] = [
        "karaoke", "instrumental", "cover", "live", "tour", "dome", "remix", "sped up", "slowed",
    ].map { keyword in
        let escaped = NSRegularExpression.escapedPattern(for: keyword)
        return (keyword, try! NSRegularExpression(pattern: "(?<![A-Za-z0-9])\(escaped)(?![A-Za-z0-9])", options: .caseInsensitive))
    }

    private static let artistSplitRegex = try! NSRegularExpression(
        pattern: #"(?:[,&/、·×]|\b(?:feat\.?|ft\.?|featuring)\b)"#,
        options: .caseInsensitive
    )

    private static func normalizedArtistTokens(_ raw: String) -> [String] {
        let nsRaw = raw as NSString
        let replaced = artistSplitRegex.stringByReplacingMatches(
            in: raw,
            range: NSRange(location: 0, length: nsRaw.length),
            withTemplate: "\u{1F}"
        )
        return replaced
            .components(separatedBy: "\u{1F}")
            .map(normalize)
            .filter { !$0.isEmpty }
    }

    static func normalize(_ text: String) -> String {
        text.lowercased()
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    static func artistMatches(candidateArtists: [String], expectedArtist: String) -> Bool {
        let expected = normalize(expectedArtist)
        guard !expected.isEmpty else { return true }
        guard !candidateArtists.isEmpty else { return false }
        let expectedTokens = Set(normalizedArtistTokens(expectedArtist))

        return candidateArtists.contains { raw in
            let candidate = normalize(raw)
            guard !candidate.isEmpty else { return false }
            if candidate == expected {
                return true
            }
            let candidateTokens = normalizedArtistTokens(raw)
            if candidateTokens.contains(expected) || !expectedTokens.isDisjoint(with: candidateTokens) {
                return true
            }
            guard min(candidate.count, expected.count) >= 3 else {
                return false
            }
            return candidate.contains(expected) || expected.contains(candidate)
        }
    }

    static func isUnwantedVariant(candidateTitle: String, expectedTitle: String) -> Bool {
        let candRange = NSRange(location: 0, length: (candidateTitle as NSString).length)
        let expRange = NSRange(location: 0, length: (expectedTitle as NSString).length)
        for entry in unwantedASCIIKeywordRegexes {
            let inCand = entry.regex.firstMatch(in: candidateTitle, range: candRange) != nil
            let inExp = entry.regex.firstMatch(in: expectedTitle, range: expRange) != nil
            if inCand && !inExp {
                return true
            }
        }
        if candidateTitle.contains("翻自") && !expectedTitle.contains("翻自") {
            return true
        }
        return false
    }

    private static let titleBracketRegex = try! NSRegularExpression(
        pattern: #"[\(\[\{\（\【][^\)\]\}\）\】]*[\)\]\}\）\】]"#
    )
    private static let titleFeatRegex = try! NSRegularExpression(
        pattern: #"\s+(?:feat\.?|ft\.?|featuring)\b.*$"#,
        options: .caseInsensitive
    )

    private static func stripTitleDecorations(_ title: String) -> String {
        var stripped = titleBracketRegex.stringByReplacingMatches(
            in: title,
            range: NSRange(location: 0, length: (title as NSString).length),
            withTemplate: " "
        )
        for separator in [" - ", " – ", " — "] {
            if let range = stripped.range(of: separator) {
                stripped = String(stripped[..<range.lowerBound])
            }
        }
        stripped = titleFeatRegex.stringByReplacingMatches(
            in: stripped,
            range: NSRange(location: 0, length: (stripped as NSString).length),
            withTemplate: ""
        )
        return stripped
    }

    private static func alternateTitleSegments(_ title: String) -> [String] {
        var segments: [String] = []

        if let regex = try? NSRegularExpression(pattern: #"[\(\[\（\【]([^\)\]\）\】]+)[\)\]\）\】]"#) {
            let nsTitle = title as NSString
            let range = NSRange(location: 0, length: nsTitle.length)
            for match in regex.matches(in: title, range: range) where match.numberOfRanges > 1 {
                let inner = normalize(nsTitle.substring(with: match.range(at: 1)))
                if !inner.isEmpty {
                    segments.append(inner)
                }
            }
        }

        let core = stripTitleDecorations(title)
        for separator in [" / ", "／"] where core.contains(separator) {
            for part in core.components(separatedBy: separator) {
                let normalizedPart = normalize(part)
                if !normalizedPart.isEmpty {
                    segments.append(normalizedPart)
                }
            }
        }

        return segments
    }

    static func titleMatches(candidateTitle: String, expectedTitle: String) -> Bool {
        let expFull = normalize(expectedTitle)
        guard !expFull.isEmpty else { return true }
        let candFull = normalize(candidateTitle)
        guard !candFull.isEmpty else { return false }

        if candFull == expFull {
            return true
        }

        let candCore = normalize(stripTitleDecorations(candidateTitle))
        let expCore = normalize(stripTitleDecorations(expectedTitle))
        if !candCore.isEmpty, !expCore.isEmpty, candCore == expCore {
            return true
        }
        if !candCore.isEmpty, candCore == expFull {
            return true
        }
        if !expCore.isEmpty, candFull == expCore {
            return true
        }

        let candAlternates = alternateTitleSegments(candidateTitle)
        if candAlternates.contains(where: { $0 == expFull || (!expCore.isEmpty && $0 == expCore) }) {
            return true
        }
        let expAlternates = alternateTitleSegments(expectedTitle)
        if expAlternates.contains(where: { $0 == candFull || (!candCore.isEmpty && $0 == candCore) }) {
            return true
        }

        return false
    }

    private static func hasValidDuration(_ duration: Double) -> Bool {
        duration.isFinite && duration > 0 && Int(exactly: duration.rounded()) != nil
    }

    static func selectBestNetEaseSong(_ songs: [NetEaseSongCandidate], for track: TrackInfo) -> NetEaseSongCandidate? {
        let nonVariant = songs.filter {
            !isUnwantedVariant(candidateTitle: $0.name, expectedTitle: track.title)
        }

        let hasValidDuration = hasValidDuration(track.duration)

        // 1. Prefer candidates with matching artist and title within 6s duration tolerance.
        let artistMatched = nonVariant.filter { song in
            let durDiff = (hasValidDuration ? song.durationMs.map { abs($0 / 1000.0 - track.duration) } : nil) ?? 0
            return artistMatches(candidateArtists: song.artists, expectedArtist: track.artist)
                && titleMatches(candidateTitle: song.name, expectedTitle: track.title)
                && durDiff <= 6.0
        }
        if let best = artistMatched.min(by: {
            guard hasValidDuration else { return false }
            return abs(($0.durationMs ?? 0) / 1000.0 - track.duration) < abs(($1.durationMs ?? 0) / 1000.0 - track.duration)
        }) {
            return best
        }

        // 2. Cross-script fallback (e.g. Kanji "澤野弘之" vs Romaji "Sawano Hiroyuki"):
        // require a non-ASCII artist name, exact normalized title, and duration within 1.5s.
        let expectedNormTitle = normalize(track.title)
        guard !expectedNormTitle.isEmpty, hasValidDuration else { return nil }
        let crossScript = nonVariant.filter { song in
            let hasNonASCIIArtist = song.artists.contains { artist in
                artist.unicodeScalars.contains { !$0.isASCII }
            }
            let durDiff = song.durationMs.map { abs($0 / 1000.0 - track.duration) } ?? 999
            return hasNonASCIIArtist && normalize(song.name) == expectedNormTitle && durDiff <= 1.5
        }
        return crossScript.min {
            abs(($0.durationMs ?? 0) / 1000.0 - track.duration) < abs(($1.durationMs ?? 0) / 1000.0 - track.duration)
        }
    }

    static func selectBestLRCLibRecord(
        _ records: [LyricsFetcher.LRCLibRecord],
        for track: TrackInfo
    ) -> LyricsFetcher.LRCLibRecord? {
        let hasValidDuration = hasValidDuration(track.duration)
        return records
            .compactMap { record -> (record: LyricsFetcher.LRCLibRecord, isAnnotated: Bool)? in
                guard let synced = record.syncedLyrics, !synced.isEmpty else { return nil }
                if let trackName = record.trackName {
                    guard !isUnwantedVariant(candidateTitle: trackName, expectedTitle: track.title),
                          titleMatches(candidateTitle: trackName, expectedTitle: track.title)
                    else { return nil }
                } else if !normalize(track.title).isEmpty {
                    return nil
                }
                if let artist = record.artistName,
                   !artistMatches(candidateArtists: [artist], expectedArtist: track.artist) {
                    return nil
                }
                if hasValidDuration, let dur = record.duration, abs(dur - track.duration) > 6.0 {
                    return nil
                }
                let parsed = LRCParser.parse(synced)
                guard parsed.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    return nil
                }
                return (record, AnnotatedLyrics.isAnnotated(parsed))
            }
            .min { lhs, rhs in
                // Prefer plain lyrics over annotated fan uploads, then the closest duration.
                if lhs.isAnnotated != rhs.isAnnotated { return !lhs.isAnnotated }
                guard hasValidDuration else { return false }
                let d1 = abs((lhs.record.duration ?? track.duration) - track.duration)
                let d2 = abs((rhs.record.duration ?? track.duration) - track.duration)
                return d1 < d2
            }?
            .record
    }
}

/// Fan uploads that annotate each line, e.g. `煩(わずら)い / 와즈라이 / 번역`: the original lyric,
/// then " / "-separated pronunciation or translation in another script.
enum AnnotatedLyrics {
    private static let separator = " / "

    static func isAnnotated(_ lines: [LyricLine]) -> Bool {
        let nonEmpty = lines.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !nonEmpty.isEmpty else { return false }
        let annotated = nonEmpty.filter { isAnnotated($0.text) }.count
        return annotated * 2 >= nonEmpty.count
    }

    /// The lyric segment is Japanese/CJK and some later segment is not.
    private static func isAnnotated(_ text: String) -> Bool {
        let segments = text.components(separatedBy: separator)
        guard segments.count >= 2, JapaneseRomanizer.containsJapaneseOrCJK(segments[0]) else { return false }
        return segments.dropFirst().contains { !JapaneseRomanizer.containsJapaneseOrCJK($0) }
    }

    /// Keeps each line's first segment and drops kana readings in brackets after kanji (`頭(あたま)` → `頭`).
    static func clean(_ lines: [LyricLine]) -> [LyricLine] {
        lines.map { line in
            let lyric = isAnnotated(line.text)
                ? line.text.components(separatedBy: separator)[0]
                : line.text
            let text = lyric
                .replacingOccurrences(
                    of: "([\\p{Han}々〆ヶ?？])[(（][\\p{Hiragana}\\p{Katakana}ー]+[)）]",
                    with: "$1",
                    options: .regularExpression
                )
                .trimmingCharacters(in: .whitespaces)
            guard text != line.text else { return line }
            return LyricLine(id: line.id, timestamp: line.timestamp, duration: line.duration, text: text)
        }
    }
}

actor LyricsFetcher {
    typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    struct LRCLibRecord: Decodable, Equatable {
        let syncedLyrics: String?
        let plainLyrics: String?
        let trackName: String?
        let artistName: String?
        let duration: Double?
    }

    private struct NetEaseArtist: Decodable {
        let name: String
    }

    private struct NetEaseSearchResponse: Decodable {
        struct Result: Decodable {
            struct Song: Decodable {
                let id: Int
                let name: String
                let duration: Double?
                let artists: [NetEaseArtist]?
            }
            let songs: [Song]?
        }
        let result: Result?
    }

    private struct NetEaseLyricResponse: Decodable {
        struct LyricBlock: Decodable {
            let lyric: String?
        }
        let yrc: LyricBlock?
        let lrc: LyricBlock?
    }

    private var cache: LRUMemoryCache<[LyricLine]>
    private let diskCache: LyricsDiskCache
    private let dataLoader: DataLoader

    init(
        diskCache: LyricsDiskCache = .default,
        memoryCapacity: Int = LRUMemoryCache<[LyricLine]>.defaultCapacity,
        dataLoader: @escaping DataLoader = { try await URLSession.shared.data(for: $0) }
    ) {
        self.diskCache = diskCache
        self.dataLoader = dataLoader
        cache = LRUMemoryCache(capacity: memoryCapacity)
    }

    func clearCache() {
        cache.removeAll()
        diskCache.clear()
    }

    func invalidateMemoryCache(trackId: String?) {
        if let trackId {
            cache.removeValue(forKey: trackId)
        } else {
            cache.removeAll()
        }
    }

    func fetchLyrics(for track: TrackInfo) async -> [LyricLine] {
        await lookupLyrics(for: track) ?? []
    }

    /// `nil` means a provider failed in a way worth retrying; an empty array means no provider has lyrics.
    func lookupLyrics(for track: TrackInfo) async -> [LyricLine]? {
        if let cached = cache[track.id] {
            return cached
        }

        var diskFallback: [LyricLine]?
        var needsYRCUpgrade = false
        if let diskEntry = diskCache.loadEntry(trackId: track.id) {
            let isAnnotated = AnnotatedLyrics.isAnnotated(diskEntry.lines)
            needsYRCUpgrade = diskEntry.lines.allSatisfy(\.words.isEmpty)
                && (diskEntry.cacheVersion ?? 0) < CachedLyricsEntry.currentCacheVersion
            if !isAnnotated, !needsYRCUpgrade {
                // Upgrade legacy cache files with track title/artist metadata on next play.
                if diskEntry.title == nil || diskEntry.trackId == nil {
                    diskCache.save(
                        trackId: track.id,
                        lines: diskEntry.lines,
                        title: track.title,
                        artist: track.artist,
                        cacheVersion: diskEntry.cacheVersion,
                        maxEntriesOverride: LyricsDiskCache.configuredMaxEntries()
                    )
                }
                cache[track.id] = diskEntry.lines
                return diskEntry.lines
            }
            diskFallback = diskEntry.lines
        }

        var transientFailure = false
        // An annotated fan upload is kept only in case no plain version turns up.
        var annotatedFallback: [LyricLine]?
        func accept(_ lines: [LyricLine]?) -> [LyricLine]? {
            guard let lines,
                  lines.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            else { return nil }
            if AnnotatedLyrics.isAnnotated(lines) {
                if annotatedFallback == nil { annotatedFallback = lines }
                return nil
            }
            return lines
        }
        do {
            // 1. NetEase YRC (word-by-word sync), 2. LRCLIB exact, 3. LRCLIB search, 4. NetEase line-level LRC
            try Task.checkCancellation()
            let netEase = try await fetchNetEase(track: track, transientFailure: &transientFailure)
            var found = accept(netEase.yrc)
            if found == nil {
                try Task.checkCancellation()
                found = try await accept(fetchLRCLibExact(track: track, transientFailure: &transientFailure))
            }
            if found == nil {
                try Task.checkCancellation()
                found = try await accept(fetchLRCLibSearch(track: track, transientFailure: &transientFailure))
            }
            if found == nil {
                try Task.checkCancellation()
                found = accept(netEase.lrc)
            }
            let fallback = annotatedFallback.map(AnnotatedLyrics.clean)
                ?? diskFallback.map { AnnotatedLyrics.isAnnotated($0) ? AnnotatedLyrics.clean($0) : $0 }
            if let lines = found ?? fallback {
                let isUnresolvedUpgradeFailure = needsYRCUpgrade
                    && transientFailure
                    && (found?.allSatisfy(\.words.isEmpty) ?? true)
                if !isUnresolvedUpgradeFailure, found != nil || !transientFailure {
                    cache[track.id] = lines
                    diskCache.save(
                        trackId: track.id,
                        lines: lines,
                        title: track.title,
                        artist: track.artist,
                        cacheVersion: CachedLyricsEntry.currentCacheVersion,
                        maxEntriesOverride: LyricsDiskCache.configuredMaxEntries()
                    )
                }
                return lines
            }

            if !transientFailure {
                cache[track.id] = []
            }
            return transientFailure ? nil : []
        } catch is CancellationError {
            return []
        } catch {
            return []
        }
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        error is CancellationError
            || (error as? URLError)?.code == .cancelled
            || Task.isCancelled
    }

    /// Returns the body of a 200 response; flags network errors and retryable statuses in `transientFailure`.
    private func send(_ request: URLRequest, transientFailure: inout Bool) async throws -> Data? {
        do {
            let (data, response) = try await dataLoader(request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 408 || http.statusCode == 429 || (500...599).contains(http.statusCode) {
                transientFailure = true
            }
            return http.statusCode == 200 ? data : nil
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            transientFailure = true
            return nil
        }
    }

    private static let userAgent: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return "BarTune/\(version) (macOS)"
    }()

    private func fetchNetEase(
        track: TrackInfo,
        transientFailure: inout Bool
    ) async throws -> (yrc: [LyricLine]?, lrc: [LyricLine]?) {
        try Task.checkCancellation()
        guard var searchComp = URLComponents(string: "https://music.163.com/api/search/get") else {
            return (nil, nil)
        }
        searchComp.queryItems = [
            URLQueryItem(name: "s", value: "\(track.title) \(track.artist)"),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "5")
        ]
        guard let searchURL = searchComp.url else { return (nil, nil) }

        var searchReq = URLRequest(url: searchURL)
        searchReq.timeoutInterval = 5
        searchReq.httpShouldHandleCookies = false
        searchReq.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        do {
            guard let searchData = try await send(searchReq, transientFailure: &transientFailure) else {
                return (nil, nil)
            }
            let decoded = try JSONDecoder().decode(NetEaseSearchResponse.self, from: searchData)
            guard let songs = decoded.result?.songs, !songs.isEmpty else { return (nil, nil) }

            let candidates = songs.map { song in
                NetEaseSongCandidate(
                    id: song.id,
                    name: song.name,
                    artists: (song.artists ?? []).map(\.name),
                    durationMs: song.duration
                )
            }
            guard let song = LyricsMatcher.selectBestNetEaseSong(candidates, for: track) else {
                return (nil, nil)
            }

            guard let lyricURL = URL(string: "https://music.163.com/api/song/lyric/v1?id=\(song.id)&lv=1&yv=1") else {
                return (nil, nil)
            }
            var lyricReq = URLRequest(url: lyricURL)
            lyricReq.timeoutInterval = 5
            lyricReq.httpShouldHandleCookies = false
            lyricReq.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

            guard let lyricData = try await send(lyricReq, transientFailure: &transientFailure) else {
                return (nil, nil)
            }
            let lyricObj = try JSONDecoder().decode(NetEaseLyricResponse.self, from: lyricData)

            let parsedYRC = lyricObj.yrc?.lyric.flatMap { str -> [LyricLine]? in
                let lines = YRCParser.parse(str)
                return lines.isEmpty ? nil : lines
            }
            let parsedLRC = lyricObj.lrc?.lyric.flatMap { str -> [LyricLine]? in
                let lines = LRCParser.parse(str)
                return lines.isEmpty ? nil : lines
            }
            return (parsedYRC, parsedLRC)
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            transientFailure = true
            return (nil, nil)
        }
    }

    private func fetchLRCLibExact(track: TrackInfo, transientFailure: inout Bool) async throws -> [LyricLine]? {
        try Task.checkCancellation()
        guard track.duration.isFinite,
              track.duration > 0,
              let durationSeconds = Int(exactly: track.duration.rounded())
        else { return nil }
        guard var components = URLComponents(string: "https://lrclib.net/api/get") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "artist_name", value: track.artist),
            URLQueryItem(name: "track_name", value: track.title),
            URLQueryItem(name: "album_name", value: track.album),
            URLQueryItem(name: "duration", value: String(durationSeconds))
        ]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        do {
            guard let data = try await send(request, transientFailure: &transientFailure) else {
                return nil
            }
            let record = try JSONDecoder().decode(LRCLibRecord.self, from: data)
            guard let synced = record.syncedLyrics, !synced.isEmpty else { return nil }
            return LRCParser.parse(synced)
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            transientFailure = true
            return nil
        }
    }

    private func fetchLRCLibSearch(track: TrackInfo, transientFailure: inout Bool) async throws -> [LyricLine]? {
        try Task.checkCancellation()
        guard var components = URLComponents(string: "https://lrclib.net/api/search") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "artist_name", value: track.artist),
            URLQueryItem(name: "track_name", value: track.title)
        ]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        do {
            guard let data = try await send(request, transientFailure: &transientFailure) else {
                return nil
            }
            let records = try JSONDecoder().decode([LRCLibRecord].self, from: data)
            let best = LyricsMatcher.selectBestLRCLibRecord(records, for: track)
            guard let synced = best?.syncedLyrics else { return nil }
            return LRCParser.parse(synced)
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            transientFailure = true
            return nil
        }
    }
}
