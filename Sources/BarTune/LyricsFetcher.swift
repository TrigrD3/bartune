import Foundation

actor LyricsFetcher {
    typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    struct LRCLibRecord: Decodable, Equatable {
        let syncedLyrics: String?
        let plainLyrics: String?
        let trackName: String?
        let artistName: String?
        let duration: Double?
        // swiftlint:disable:next discouraged_optional_boolean
        var instrumental: Bool?
    }

    private struct NetEaseArtist: Decodable {
        let name: String
    }

    private struct NetEaseSong: Decodable {
        let id: Int
        let name: String
        let duration: Double?
        let artists: [NetEaseArtist]?
    }

    private struct NetEaseSearchResponse: Decodable {
        struct Result: Decodable {
            let songs: [NetEaseSong]?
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

    func lookupLyrics(for track: TrackInfo) async -> [LyricLine]? {
        if let cached = cache[track.id] {
            return cached
        }

        let key = track.id
        if let existing = inFlight[key] {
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

    private func performLookup(for track: TrackInfo, allowRoleSwapRetry: Bool = true) async -> [LyricLine]? {
        if let cached = cache[track.id] {
            return cached
        }
        if LyricsMatcher.isInstrumentalVersion(title: track.title) {
            cache[track.id] = []
            return []
        }

        var diskFallback: [LyricLine]?
        var needsYRCUpgrade = false
        if let diskEntry = diskCache.loadEntry(trackId: track.id) {
            let isAnnotated = AnnotatedLyrics.isAnnotated(diskEntry.lines)
            needsYRCUpgrade = diskEntry.lines.allSatisfy(\.words.isEmpty)
                && (diskEntry.cacheVersion ?? 0) < CachedLyricsEntry.currentCacheVersion
            if !isAnnotated, !needsYRCUpgrade {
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
        var netEaseTransientFailure = false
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
            try Task.checkCancellation()
            let netEaseTask = Task { () throws -> (yrc: [LyricLine]?, lrc: [LyricLine]?, transientFailure: Bool) in
                var failed = false
                let result = try await self.fetchNetEase(track: track, transientFailure: &failed)
                return (result.yrc, result.lrc, failed)
            }
            let exactTask = Task { () throws -> (record: LRCLibRecord?, transientFailure: Bool) in
                var failed = false
                let record = try await self.fetchLRCLibExact(track: track, transientFailure: &failed)
                return (record, failed)
            }
            let searchTask = Task { () throws -> (lines: [LyricLine]?, transientFailure: Bool) in
                var failed = false
                let lines = try await self.fetchLRCLibSearch(track: track, transientFailure: &failed)
                return (lines, failed)
            }
            defer {
                netEaseTask.cancel()
                exactTask.cancel()
                searchTask.cancel()
            }

            let found: [LyricLine]? = try await withTaskCancellationHandler {
                let netEase = try await netEaseTask.value
                netEaseTransientFailure = netEase.transientFailure
                transientFailure = transientFailure || netEase.transientFailure
                if let yrc = accept(netEase.yrc) {
                    exactTask.cancel()
                    searchTask.cancel()
                    return yrc
                }

                let exact = try await exactTask.value
                transientFailure = transientFailure || exact.transientFailure
                if LyricsMatcher.isInstrumentalVersion(title: track.title, lrclibInstrumental: exact.record?.instrumental == true) {
                    searchTask.cancel()
                    return []
                }
                if let exactLines = accept(exact.record?.syncedLyrics.map(LRCParser.parse)) {
                    searchTask.cancel()
                    return Self.corroboratingTimings(of: exactLines, with: netEase.lrc)
                }

                let search = try await searchTask.value
                transientFailure = transientFailure || search.transientFailure
                return accept(search.lines).map { Self.corroboratingTimings(of: $0, with: netEase.lrc) } ?? accept(netEase.lrc)
            } onCancel: {
                netEaseTask.cancel()
                exactTask.cancel()
                searchTask.cancel()
            }
            try Task.checkCancellation()

            let fallback = annotatedFallback.map(AnnotatedLyrics.clean)
                ?? diskFallback.map { AnnotatedLyrics.isAnnotated($0) ? AnnotatedLyrics.clean($0) : $0 }
            if let lines = found ?? fallback {
                let isUnresolvedUpgradeFailure = needsYRCUpgrade
                    && transientFailure
                    && (found?.allSatisfy(\.words.isEmpty) ?? true)
                let awaitsNetEaseRetry = netEaseTransientFailure && lines.allSatisfy(\.words.isEmpty)
                if !isUnresolvedUpgradeFailure, found != nil || !transientFailure {
                    if !awaitsNetEaseRetry { cache[track.id] = lines }
                    diskCache.save(
                        trackId: track.id,
                        lines: lines,
                        title: track.title,
                        artist: track.artist,
                        cacheVersion: awaitsNetEaseRetry ? nil : CachedLyricsEntry.currentCacheVersion,
                        maxEntriesOverride: LyricsDiskCache.configuredMaxEntries()
                    )
                }
                return lines
            }

            let swappedArtist = LyricsMatcher.stripTitleDecorations(track.title)
            if !transientFailure, allowRoleSwapRetry,
               !track.artist.isEmpty, !swappedArtist.isEmpty, track.artist != swappedArtist {
                let swappedLines = await performLookup(
                    for: TrackInfo(
                        id: track.id,
                        title: track.artist,
                        artist: swappedArtist,
                        album: track.album,
                        duration: track.duration,
                        artworkURL: track.artworkURL,
                        sourceBundleId: track.sourceBundleId
                    ),
                    allowRoleSwapRetry: false
                )
                if let swappedLines, !swappedLines.isEmpty {
                    cache[track.id] = swappedLines
                    return swappedLines
                }
                let confirmedMiss = swappedLines != nil && !Task.isCancelled
                return confirmedMiss ? [] : nil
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

    static let corroborationTolerance = 0.15

    static func corroboratingTimings(of lines: [LyricLine], with other: [LyricLine]?) -> [LyricLine] {
        guard let other, !other.isEmpty else { return lines }
        func key(_ text: String) -> String {
            let lead = text.replacingOccurrences(of: #"\([^)]*\)|（[^）]*）"#, with: "", options: .regularExpression)
            return String(lead.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains).map(Character.init))
        }
        var timestampsByKey: [String: [Double]] = [:]
        for line in other {
            let lineKey = key(line.text)
            if !lineKey.isEmpty { timestampsByKey[lineKey, default: []].append(line.timestamp) }
        }
        return lines.map { line in
            guard line.words.isEmpty,
                  let timestamps = timestampsByKey[key(line.text)],
                  timestamps.contains(where: { abs($0 - line.timestamp) <= corroborationTolerance })
            else { return line }
            return LyricLine(
                id: line.id,
                timestamp: line.timestamp,
                duration: line.duration,
                text: line.text,
                words: line.words,
                vocalRole: line.vocalRole,
                parentLineId: line.parentLineId,
                timingCorroborated: true
            )
        }
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        error is CancellationError
            || (error as? URLError)?.code == .cancelled
            || Task.isCancelled
    }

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

    private func searchNetEaseCandidates(
        query: String,
        transientFailure: inout Bool
    ) async throws -> [NetEaseSongCandidate] {
        try Task.checkCancellation()
        guard var searchComp = URLComponents(string: "https://music.163.com/api/search/get") else {
            return []
        }
        searchComp.queryItems = [
            URLQueryItem(name: "s", value: query),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "5")
        ]
        guard let searchURL = searchComp.url else { return [] }

        var searchReq = URLRequest(url: searchURL)
        searchReq.timeoutInterval = 5
        searchReq.httpShouldHandleCookies = false
        searchReq.setBarTuneUserAgent()

        guard let searchData = try await send(searchReq, transientFailure: &transientFailure) else {
            return []
        }
        let decoded: NetEaseSearchResponse
        do {
            decoded = try JSONDecoder().decode(NetEaseSearchResponse.self, from: searchData)
        } catch {
            transientFailure = true
            return []
        }
        guard let songs = decoded.result?.songs, !songs.isEmpty else { return [] }
        return songs.map { song in
            NetEaseSongCandidate(
                id: song.id,
                name: song.name,
                artists: (song.artists ?? []).map(\.name),
                durationMs: song.duration
            )
        }
    }

    private func fetchNetEase(
        track: TrackInfo,
        transientFailure: inout Bool
    ) async throws -> (yrc: [LyricLine]?, lrc: [LyricLine]?) {
        try Task.checkCancellation()
        do {
            let rawQuery = "\(track.title) \(track.artist)"
            let rawCandidates = try await searchNetEaseCandidates(query: rawQuery, transientFailure: &transientFailure)
            let rawRanked = LyricsMatcher.rankedNetEaseSongs(rawCandidates, for: track)

            var plainYRC: [LyricLine]?
            var annotatedYRC: [LyricLine]?
            var plainLRC: [LyricLine]?
            var annotatedLRC: [LyricLine]?

            func collect(from ranked: [NetEaseSongCandidate]) async throws -> Bool {
                for song in ranked.prefix(3) {
                    try Task.checkCancellation()
                    guard let lyricURL = URL(string: "https://music.163.com/api/song/lyric/v1?id=\(song.id)&lv=1&yv=1") else {
                        continue
                    }
                    var lyricReq = URLRequest(url: lyricURL)
                    lyricReq.timeoutInterval = 5
                    lyricReq.httpShouldHandleCookies = false
                    lyricReq.setBarTuneUserAgent()

                    guard let lyricData = try await send(lyricReq, transientFailure: &transientFailure) else {
                        continue
                    }
                    let lyricObj: NetEaseLyricResponse
                    do {
                        lyricObj = try JSONDecoder().decode(NetEaseLyricResponse.self, from: lyricData)
                    } catch {
                        transientFailure = true
                        continue
                    }

                    let parsedYRC = lyricObj.yrc?.lyric.flatMap { str -> [LyricLine]? in
                        let lines = YRCParser.parse(str)
                        return lines.isEmpty ? nil : lines
                    }
                    let parsedLRC = lyricObj.lrc?.lyric.flatMap { str -> [LyricLine]? in
                        let lines = LRCParser.parse(str)
                        return lines.isEmpty ? nil : lines
                    }
                    if let parsedLRC {
                        if AnnotatedLyrics.isAnnotated(parsedLRC) {
                            if annotatedLRC == nil { annotatedLRC = parsedLRC }
                        } else if plainLRC == nil {
                            plainLRC = parsedLRC
                        }
                    }
                    if let parsedYRC {
                        if !AnnotatedLyrics.isAnnotated(parsedYRC) {
                            plainYRC = parsedYRC
                            return true
                        }
                        if annotatedYRC == nil {
                            annotatedYRC = parsedYRC
                        }
                    }
                }
                return false
            }

            if !rawRanked.isEmpty, try await collect(from: rawRanked), let plainYRC {
                return (plainYRC, plainLRC ?? annotatedLRC)
            }

            let cleanedTitle = LyricsMatcher.stripTitleDecorations(track.title)
            let cleanedArtist = LyricsMatcher.primaryArtist(of: track.artist)
            let cleanedQuery = "\(cleanedTitle) \(cleanedArtist)"
            if cleanedQuery != rawQuery, !cleanedTitle.isEmpty || !cleanedArtist.isEmpty {
                let rawIDs = Set(rawRanked.prefix(3).map(\.id))
                let cleanedCandidates = try await searchNetEaseCandidates(
                    query: cleanedQuery,
                    transientFailure: &transientFailure
                )
                let cleanedRanked = LyricsMatcher.rankedNetEaseSongs(cleanedCandidates, for: track)
                    .filter { !rawIDs.contains($0.id) }
                if !cleanedRanked.isEmpty, try await collect(from: cleanedRanked), let plainYRC {
                    return (plainYRC, plainLRC ?? annotatedLRC)
                }
            }

            return (plainYRC ?? annotatedYRC, plainLRC ?? annotatedLRC)
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            transientFailure = true
            return (nil, nil)
        }
    }

    private func fetchLRCLibExact(track: TrackInfo, transientFailure: inout Bool) async throws -> LRCLibRecord? {
        try Task.checkCancellation()
        guard track.duration.isFinite,
              track.duration > 0,
              let durationSeconds = Int(exactly: track.duration.rounded())
        else { return nil }

        if let record = try await queryLRCLibExact(
            artist: track.artist,
            title: track.title,
            album: track.album,
            durationSeconds: durationSeconds,
            transientFailure: &transientFailure
        ) {
            return record
        }

        let cleanedTitle = LyricsMatcher.stripTitleDecorations(track.title)
        let cleanedArtist = LyricsMatcher.primaryArtist(of: track.artist)
        guard cleanedTitle != track.title || cleanedArtist != track.artist,
              !cleanedTitle.isEmpty || !cleanedArtist.isEmpty
        else { return nil }

        return try await queryLRCLibExact(
            artist: cleanedArtist,
            title: cleanedTitle,
            album: track.album,
            durationSeconds: durationSeconds,
            transientFailure: &transientFailure
        )
    }

    private func queryLRCLibExact(
        artist: String,
        title: String,
        album: String,
        durationSeconds: Int,
        transientFailure: inout Bool
    ) async throws -> LRCLibRecord? {
        guard var components = URLComponents(string: "https://lrclib.net/api/get") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "album_name", value: album),
            URLQueryItem(name: "duration", value: String(durationSeconds))
        ]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setBarTuneUserAgent()

        do {
            guard let data = try await send(request, transientFailure: &transientFailure) else {
                return nil
            }
            return try JSONDecoder().decode(LRCLibRecord.self, from: data)
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            transientFailure = true
            return nil
        }
    }

    private func queryLRCLibSearch(
        artist: String,
        title: String,
        track: TrackInfo,
        transientFailure: inout Bool
    ) async throws -> [LyricLine]? {
        try Task.checkCancellation()
        guard var components = URLComponents(string: "https://lrclib.net/api/search") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "track_name", value: title)
        ]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setBarTuneUserAgent()

        guard let data = try await send(request, transientFailure: &transientFailure) else {
            return nil
        }
        let records: [LRCLibRecord]
        do {
            records = try JSONDecoder().decode([LRCLibRecord].self, from: data)
        } catch {
            transientFailure = true
            return nil
        }
        return LyricsMatcher.selectBestLRCLibRecordWithLines(records, for: track)?.lines
    }

    private func fetchLRCLibSearch(track: TrackInfo, transientFailure: inout Bool) async throws -> [LyricLine]? {
        try Task.checkCancellation()
        do {
            let rawLines = try await queryLRCLibSearch(
                artist: track.artist,
                title: track.title,
                track: track,
                transientFailure: &transientFailure
            )
            if let rawLines, !AnnotatedLyrics.isAnnotated(rawLines) {
                return rawLines
            }
            let cleanedTitle = LyricsMatcher.stripTitleDecorations(track.title)
            let cleanedArtist = LyricsMatcher.primaryArtist(of: track.artist)
            guard cleanedTitle != track.title || cleanedArtist != track.artist,
                  !cleanedTitle.isEmpty || !cleanedArtist.isEmpty
            else { return rawLines }
            let cleanedLines = try await queryLRCLibSearch(
                artist: cleanedArtist,
                title: cleanedTitle,
                track: track,
                transientFailure: &transientFailure
            )
            return cleanedLines ?? rawLines
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            transientFailure = true
            return nil
        }
    }
}
