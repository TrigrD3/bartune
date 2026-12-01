import Foundation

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
    private var inFlight: [String: Task<[LyricLine]?, Never>] = [:]
    private var inFlightTaskId: [String: Int] = [:]
    private var nextTaskId: Int = 0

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

        let key = track.id
        if let existing = inFlight[key] {
            // If the existing worker was already cancelled by a previous caller,
            // the replacement must not join it (would get `[]` and treat it
            // as a confirmed miss). Remove it and start a fresh worker.
            if existing.isCancelled {
                inFlight.removeValue(forKey: key)
                inFlightTaskId.removeValue(forKey: key)
            } else {
                return await existing.value
            }
        }

        let task = Task { [weak self] () -> [LyricLine]? in
            guard let self else { return [] }
            return await self.performLookup(for: track)
        }
        let taskId = nextTaskId
        nextTaskId += 1
        inFlight[key] = task
        inFlightTaskId[key] = taskId
        defer {
            if inFlightTaskId[key] == taskId {
                inFlightTaskId.removeValue(forKey: key)
                inFlight.removeValue(forKey: key)
            }
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performLookup(for track: TrackInfo) async -> [LyricLine]? {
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
            // 1. NetEase YRC (word-by-word sync), 2. LRCLIB exact + search (parallel), 3. NetEase line-level LRC
            try Task.checkCancellation()
            let netEase = try await fetchNetEase(track: track, transientFailure: &transientFailure)
            var found = accept(netEase.yrc)
            if found == nil {
                try Task.checkCancellation()
                let exactTask = Task { () throws -> (lines: [LyricLine]?, transientFailure: Bool) in
                    var failed = false
                    let lines = try await self.fetchLRCLibExact(track: track, transientFailure: &failed)
                    return (lines, failed)
                }
                let searchTask = Task { () throws -> (lines: [LyricLine]?, transientFailure: Bool) in
                    var failed = false
                    let lines = try await self.fetchLRCLibSearch(track: track, transientFailure: &failed)
                    return (lines, failed)
                }
                let (exactLines, exactFailed, searchLines, searchFailed) = try await withTaskCancellationHandler {
                    let e = try await exactTask.value
                    if let exactLines = accept(e.lines) {
                        searchTask.cancel()
                        return (exactLines as [LyricLine]?, e.transientFailure, nil as [LyricLine]?, false)
                    }
                    let s = try await searchTask.value
                    return (nil, e.transientFailure, s.lines, s.transientFailure)
                } onCancel: {
                    exactTask.cancel()
                    searchTask.cancel()
                }
                transientFailure = transientFailure || exactFailed || searchFailed
                found = exactLines ?? accept(searchLines)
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
            return LyricsMatcher.selectBestLRCLibRecordWithLines(records, for: track)?.lines
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            transientFailure = true
            return nil
        }
    }
}
