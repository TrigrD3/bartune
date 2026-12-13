import CryptoKit
import Foundation
import NaturalLanguage

enum AudioSyncEngine: String, CaseIterable, Identifiable, Codable, Sendable {
    case off
    case lyricsAlignment = "lyricsAlignment" // swiftlint:disable:this redundant_string_enum_value

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .lyricsAlignment: return "Lyrics Alignment"
        }
    }

    var description: String {
        switch self {
        case .off:
            return "Uses fetched LRC/YRC timestamps only; syncing records no audio."
        case .lyricsAlignment:
            return "Aligns the fetched lyrics to the song's audio on the Neural Engine instead of transcribing it (Apple silicon, alignment model required)."
        }
    }
}

struct OverlaySyncBadge: Equatable, Sendable {
    let symbolName: String
    let text: String
    let isSynced: Bool
    let isAnimating: Bool
}

enum AudioSyncStatus: Equatable, Sendable {
    case idle
    case cached(AudioSyncEngine)
    /// `resumesSavedSync`: this play fills in a sync saved by an earlier play. The label is set when the
    /// play starts, so a first play reads Listening throughout and never flips to Syncing mid-song.
    case syncing(engine: AudioSyncEngine, alignedLines: Int, totalLines: Int, resumesSavedSync: Bool = false)
    /// Lyrics Alignment stopped listening: another play would hear the same audio, so it can't lock more lines.
    case settled(engine: AudioSyncEngine, lockedLines: Int, totalLines: Int)
    case permissionRequired(String)
    case unavailable(String)
    /// The song's lyric source overrides the enabled engine.
    case offForTrack(TrackLyricSource)

    static let processTapNoAudioWarning = AudioSyncStatus.permissionRequired(
        "No audio detected — check player volume or System Audio Recording permission in Privacy & Security"
    )

    /// No longer listening: the sync is as complete as the audio allows.
    var isFinished: Bool {
        switch self {
        case .cached, .settled: return true
        default: return false
        }
    }

    var allowsResync: Bool {
        if case .offForTrack = self { return false }
        return true
    }

    var overlayBadge: OverlaySyncBadge? {
        switch self {
        case .cached:
            return OverlaySyncBadge(symbolName: "checkmark.circle.fill", text: "Synced", isSynced: true, isAnimating: false)
        case let .settled(_, locked, total):
            return OverlaySyncBadge(symbolName: "checkmark.circle", text: "Synced \(locked)/\(total)", isSynced: false, isAnimating: false)
        case let .syncing(_, _, _, resumesSavedSync):
            return OverlaySyncBadge(
                symbolName: "waveform",
                text: resumesSavedSync ? "Syncing" : "Listening",
                isSynced: false,
                isAnimating: true
            )
        case .idle, .permissionRequired, .unavailable, .offForTrack:
            return nil
        }
    }

    var label: String {
        switch self {
        case .idle:
            return "Idle"
        case let .cached(engine):
            return "Cached (\(engine.title))"
        case let .settled(engine, locked, total):
            return "Cached (\(engine.title), \(locked)/\(total) lines locked)"
        case let .syncing(engine, aligned, total, resumesSavedSync):
            let verb = resumesSavedSync ? "Syncing" : "Listening"
            if aligned > 0 {
                return "\(verb) via \(engine.title) (\(aligned)/\(total) lines)…"
            }
            return "\(verb) via \(engine.title)…"
        case let .permissionRequired(detail):
            return detail
        case let .unavailable(detail):
            return detail
        case let .offForTrack(source):
            return "Off for this song (\(source.title) lyrics selected)"
        }
    }
}

struct RecognizedAudioWord: Equatable, Codable, Sendable {
    struct Syllable: Equatable, Codable, Sendable {
        let text: String
        let startTime: Double
    }

    let text: String
    let startTime: Double
    let duration: Double
    let confidence: Double
    /// Lyrics Alignment: the word's syllables when it has more than one; their texts spell `text`.
    var syllables: [Syllable]?
    /// Lyrics Alignment: originating `LyricLine.id` from forced alignment so wide windows never steal adjacent lines' words.
    var sourceLineId: Int?

    var endTime: Double { startTime + max(0.04, duration) }
}

struct AudioAlignmentResult: Equatable, Sendable {
    let lines: [LyricLine]
    let matchedLineCount: Int
    let matchedWordCount: Int
    let medianOffset: Double?
    /// IDs of the lines whose timing came from recognized audio, in line order.
    var matchedLineIDs: [Int] = []
    /// Lines shortened after their matched words ran well past the next expected row.
    var clampedRunawayLineIDs: Set<Int> = []
}

/// The two fields of a saved audio sync that decide whether it is outdated; playback and Settings → Storage share its rule.
struct AudioSyncRecordStamp: Equatable, Sendable {
    private static let algorithmVersionKey = Data(#""algorithmVersion":"#.utf8)
    private static let alignmentModelKey = Data(#""alignmentModel":""#.utf8)

    let algorithmVersion: Int
    let alignmentModel: String?

    init(algorithmVersion: Int, alignmentModel: String?) {
        self.algorithmVersion = algorithmVersion
        self.alignmentModel = alignmentModel
    }

    /// Reads the stamp from a record as `JSONEncoder` wrote it, by byte search rather than decoding its ~100 KB of lines (#401).
    /// Its keys come in any order, so the whole record is searched; a quote inside lyric text is escaped and never matches.
    init(encodedRecord data: Data) {
        // A record without the field predates it, as `AudioSyncedLyricsRecord.init(from:)` reads it.
        var algorithmVersion = 1
        if let key = data.range(of: Self.algorithmVersionKey) {
            let digits = data[key.upperBound...].prefix { (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) }
            algorithmVersion = String(bytes: digits, encoding: .ascii).flatMap { Int($0) } ?? 0
        }
        var alignmentModel: String?
        if let key = data.range(of: Self.alignmentModelKey) {
            alignmentModel = String(bytes: data[key.upperBound...].prefix { $0 != UInt8(ascii: "\"") }, encoding: .utf8)
        }
        self.init(algorithmVersion: algorithmVersion, alignmentModel: alignmentModel)
    }

    /// True when an older algorithm, or another model than the known `activeModel`, produced the record.
    func needsRefresh(activeModel: String?) -> Bool {
        algorithmVersion < AudioSyncedLyricsRecord.currentAlgorithmVersion || (activeModel != nil && alignmentModel != activeModel)
    }
}

/// How a cached song's audio sync compares with the model and algorithm in use, as Settings → Storage shows it.
enum AudioSyncCacheState: Equatable, Sendable {
    case upToDate
    /// The next play with Audio Sync on re-syncs it.
    case outdated
    /// The record could not be read, so its state is unknown.
    case unreadable
}

struct AudioSyncedLyricsRecord: Equatable, Codable, Sendable {
    /// Bump when an alignment accuracy improvement should transparently re-sync older cached
    /// tracks on their next play (while still displaying the old cached alignment immediately).
    static let currentAlgorithmVersion = 3

    let trackId: String
    let engine: AudioSyncEngine
    let syncedAt: Date
    let medianOffset: Double?
    let alignedLineCount: Int
    let alignedLineIDs: [Int]?
    let sourceLineCount: Int?
    let lines: [LyricLine]
    /// Words heard so far, so a later play can add to a partial sync instead of starting over.
    let heardWords: [RecognizedAudioWord]?
    /// Lyrics Alignment: lines aligned confidently enough that later plays keep them as they are.
    let lockedLineIDs: [Int]?
    /// Lyrics Alignment: unlocked lines whose audio was heard since the locked set last grew.
    let attemptedLineIDs: [Int]?
    /// Lyrics Alignment: how many lines were locked when the play that saved this record began.
    let lockedAtPlayStart: Int?
    /// Lyrics Alignment: lines newly locked during the play that saved this record.
    let newlyLockedLineIDs: [Int]?
    let chromaTemplates: [ChorusSelfSimilarity.CachedTemplate]?
    var usedVocalIsolation: Bool
    /// Alignment algorithm version that produced this record (`1` for legacy records without this field).
    let algorithmVersion: Int
    /// The model that produced this record, as `LyricsAlignerModel.activeModelID` names it; nil for older records.
    let alignmentModel: String?

    init(
        trackId: String,
        engine: AudioSyncEngine,
        syncedAt: Date,
        medianOffset: Double?,
        alignedLineCount: Int,
        alignedLineIDs: [Int]? = nil,
        sourceLineCount: Int? = nil,
        lines: [LyricLine],
        heardWords: [RecognizedAudioWord]? = nil,
        lockedLineIDs: [Int]? = nil,
        attemptedLineIDs: [Int]? = nil,
        lockedAtPlayStart: Int? = nil,
        newlyLockedLineIDs: [Int]? = nil,
        chromaTemplates: [ChorusSelfSimilarity.CachedTemplate]? = nil,
        usedVocalIsolation: Bool = false,
        algorithmVersion: Int = AudioSyncedLyricsRecord.currentAlgorithmVersion,
        alignmentModel: String? = nil
    ) {
        self.trackId = trackId
        self.engine = engine
        self.syncedAt = syncedAt
        self.medianOffset = medianOffset
        self.alignedLineCount = alignedLineCount
        self.alignedLineIDs = alignedLineIDs
        self.sourceLineCount = sourceLineCount
        self.lines = lines
        self.heardWords = heardWords
        self.lockedLineIDs = lockedLineIDs
        self.attemptedLineIDs = attemptedLineIDs
        self.lockedAtPlayStart = lockedAtPlayStart
        self.newlyLockedLineIDs = newlyLockedLineIDs
        self.chromaTemplates = chromaTemplates
        self.usedVocalIsolation = usedVocalIsolation
        self.algorithmVersion = algorithmVersion
        self.alignmentModel = alignmentModel
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        trackId = try container.decode(String.self, forKey: .trackId)
        engine = try container.decode(AudioSyncEngine.self, forKey: .engine)
        syncedAt = try container.decode(Date.self, forKey: .syncedAt)
        medianOffset = try container.decodeIfPresent(Double.self, forKey: .medianOffset)
        alignedLineCount = try container.decode(Int.self, forKey: .alignedLineCount)
        alignedLineIDs = try container.decodeIfPresent([Int].self, forKey: .alignedLineIDs)
        sourceLineCount = try container.decodeIfPresent(Int.self, forKey: .sourceLineCount)
        lines = try container.decode([LyricLine].self, forKey: .lines)
        heardWords = try container.decodeIfPresent([RecognizedAudioWord].self, forKey: .heardWords)
        lockedLineIDs = try container.decodeIfPresent([Int].self, forKey: .lockedLineIDs)
        attemptedLineIDs = try container.decodeIfPresent([Int].self, forKey: .attemptedLineIDs)
        lockedAtPlayStart = try container.decodeIfPresent(Int.self, forKey: .lockedAtPlayStart)
        newlyLockedLineIDs = try container.decodeIfPresent([Int].self, forKey: .newlyLockedLineIDs)
        chromaTemplates = try container.decodeIfPresent([ChorusSelfSimilarity.CachedTemplate].self, forKey: .chromaTemplates)
        usedVocalIsolation = try container.decodeIfPresent(Bool.self, forKey: .usedVocalIsolation) ?? false
        algorithmVersion = try container.decodeIfPresent(Int.self, forKey: .algorithmVersion) ?? 1
        alignmentModel = try container.decodeIfPresent(String.self, forKey: .alignmentModel)
    }

    var stamp: AudioSyncRecordStamp {
        AudioSyncRecordStamp(algorithmVersion: algorithmVersion, alignmentModel: alignmentModel)
    }

    /// True when an older algorithm, or another model than the known `activeModel`, produced this record.
    func needsRefresh(activeModel: String?) -> Bool {
        stamp.needsRefresh(activeModel: activeModel)
    }

    /// Evaluates whether a cached alignment is trustworthy enough to skip live re-syncing.
    /// Rejects incomplete transcript-only caches (fewer non-empty lines than the source lyrics),
    /// single-line partial matches on multi-line tracks, offsets beyond 5 s (8 s with two Lyrics Alignment locks), and
    /// duplicate/inverted line timestamps from cross-line bleed.
    var isReliable: Bool {
        isReliable(expectedSourceLineCount: nil)
    }

    /// Share of lyric lines that must be heard before a sync counts as complete and stops listening.
    static let completeLineFraction = 0.6

    static func linesNeededForCompletion(of lineCount: Int) -> Int {
        max(1, Int((Double(lineCount) * completeLineFraction).rounded(.up)))
    }

    /// False when the lyrics changed since this record was aligned (e.g. a different version was fetched).
    func matchesSource(_ sourceLines: [LyricLine]) -> Bool {
        func texts(_ lines: [LyricLine]) -> [String] {
            lines.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let source = texts(sourceLines)
        if let sourceLineCount, sourceLineCount != source.count {
            return false
        }
        return texts(lines) == source
    }

    /// Rebuilds the cached alignment onto `sourceLines`'s exact row layout and IDs (plus remapping
    /// heard-word `sourceLineId`, locked, and attempted IDs) when `matchesSource(sourceLines)` holds
    /// but blank rows shifted `LRCParser`'s row IDs.
    func remapped(to sourceLines: [LyricLine]) -> AudioSyncedLyricsRecord {
        let cachedNonEmpty = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let sourceNonEmpty = sourceLines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard cachedNonEmpty.count == sourceNonEmpty.count, !cachedNonEmpty.isEmpty else { return self }
        var idMap: [Int: Int] = [:]
        idMap.reserveCapacity(cachedNonEmpty.count)
        var changed = lines.count != sourceLines.count
        for (oldLine, newLine) in zip(cachedNonEmpty, sourceNonEmpty) {
            idMap[oldLine.id] = newLine.id
            if oldLine.id != newLine.id
                || oldLine.vocalRole != newLine.vocalRole
                || oldLine.parentLineId != newLine.parentLineId {
                changed = true
            }
        }
        guard changed else { return self }

        var cachedIter = cachedNonEmpty.makeIterator()
        var remappedLines: [LyricLine] = []
        remappedLines.reserveCapacity(sourceLines.count)
        var lastNonEmptyEndByRole: [VocalRole: Double] = [:]
        for source in sourceLines {
            let role = source.effectiveVocalRole
            if source.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let ts = lastNonEmptyEndByRole[role].map { max(source.timestamp, $0) } ?? source.timestamp
                remappedLines.append(LyricLine(
                    id: source.id,
                    timestamp: ts,
                    duration: source.duration,
                    text: source.text,
                    words: source.words,
                    vocalRole: source.vocalRole,
                    parentLineId: source.parentLineId
                ))
            } else if let oldLine = cachedIter.next() {
                LyricsAudioAligner.reconcilePrecedingBoundary(
                    in: &remappedLines,
                    before: remappedLines.count,
                    targetStart: oldLine.timestamp,
                    matchingRole: role
                )
                let remappedLine = LyricLine(
                    id: source.id,
                    timestamp: oldLine.timestamp,
                    duration: oldLine.duration,
                    text: oldLine.text,
                    words: oldLine.words,
                    vocalRole: source.vocalRole,
                    parentLineId: source.parentLineId
                )
                remappedLines.append(remappedLine)
                lastNonEmptyEndByRole[role] = oldLine.timestamp + (oldLine.duration ?? 0.25)
            }
        }
        let remappedWords = heardWords?.map { word -> RecognizedAudioWord in
            guard let oldId = word.sourceLineId, let mappedId = idMap[oldId], mappedId != oldId else { return word }
            var copy = word
            copy.sourceLineId = mappedId
            return copy
        }
        return AudioSyncedLyricsRecord(
            trackId: trackId,
            engine: engine,
            syncedAt: syncedAt,
            medianOffset: medianOffset,
            alignedLineCount: alignedLineCount,
            alignedLineIDs: alignedLineIDs?.compactMap { idMap[$0] },
            sourceLineCount: sourceLineCount,
            lines: remappedLines,
            heardWords: remappedWords,
            lockedLineIDs: lockedLineIDs?.compactMap { idMap[$0] },
            attemptedLineIDs: attemptedLineIDs?.compactMap { idMap[$0] },
            lockedAtPlayStart: lockedAtPlayStart,
            newlyLockedLineIDs: newlyLockedLineIDs?.compactMap { idMap[$0] },
            chromaTemplates: chromaTemplates?.compactMap { template in
                idMap[template.lineId].map { template.remapped(lineId: $0) }
            },
            usedVocalIsolation: usedVocalIsolation,
            algorithmVersion: algorithmVersion,
            alignmentModel: alignmentModel
        )
    }

    /// Settlement rule: a newly locked line reopens attempted lines up to this many non-empty lines away on each side.
    static let lockReopenRadius = 3

    /// Attempted lines that stay settled after a play.
    /// Reopens every attempted line when the play established the first anchors on the track,
    /// and otherwise only reopens lines within `lockReopenRadius` non-empty lines of a newly locked line.
    static func settledLineIDs(
        attemptedIDs: Set<Int>,
        newlyLockedIDs: Set<Int>,
        hadPriorAnchors: Bool,
        in lines: [LyricLine]
    ) -> Set<Int> {
        guard !attemptedIDs.isEmpty else { return [] }
        guard !newlyLockedIDs.isEmpty else { return attemptedIDs }
        guard hadPriorAnchors else { return [] }
        let nonEmptyIDs = lines
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map(\.id)
        guard !nonEmptyIDs.isEmpty else { return [] }
        var reopened: Set<Int> = []
        for (index, id) in nonEmptyIDs.enumerated() where newlyLockedIDs.contains(id) {
            let low = max(0, index - lockReopenRadius)
            let high = min(nonEmptyIDs.count - 1, index + lockReopenRadius)
            for neighbor in low...high {
                reopened.insert(nonEmptyIDs[neighbor])
            }
        }
        return attemptedIDs.subtracting(reopened)
    }

    /// Lyrics Alignment: attempted lines that stay settled after the play that saved this record.
    var settledLineIDs: Set<Int> {
        guard let lockedAtPlayStart else { return [] }
        let attempted = Set(attemptedLineIDs ?? [])
        if let newlyLockedLineIDs {
            return Self.settledLineIDs(
                attemptedIDs: attempted,
                newlyLockedIDs: Set(newlyLockedLineIDs),
                hadPriorAnchors: lockedAtPlayStart > 0,
                in: lines
            )
        }
        guard lockedAtPlayStart == (lockedLineIDs ?? []).count else { return [] }
        return attempted
    }

    var hasLowYieldLocks: Bool {
        engine == .lyricsAlignment && Self.hasLowYieldLocks(
            lockedIDs: Set(lockedLineIDs ?? []), attemptedIDs: Set(attemptedLineIDs ?? [])
        )
    }

    static func hasLowYieldLocks(lockedIDs: Set<Int>, attemptedIDs: Set<Int>) -> Bool {
        guard (1...4).contains(lockedIDs.count) else { return false }
        let missed = attemptedIDs.subtracting(lockedIDs).count
        // Wait for a substantial sample, then reject locks on fewer than one in five heard lines.
        return missed >= 10 && missed > lockedIDs.count * 4
    }

    /// A reliable record that matched enough lines to skip listening again on the next play.
    func isComplete(expectedSourceLineCount: Int?) -> Bool {
        guard isReliable(expectedSourceLineCount: expectedSourceLineCount) else { return false }
        let nonEmpty = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        let reference = max(nonEmpty, sourceLineCount ?? expectedSourceLineCount ?? 0)
        return alignedLineCount >= Self.linesNeededForCompletion(of: reference)
    }

    func isReliable(expectedSourceLineCount: Int?) -> Bool {
        isReliable(expectedSourceLineCount: expectedSourceLineCount, minimumAlignedLineCount: 2)
    }

    /// A single timed line can resume live fill-in when the record tracks locks.
    func canResumePartial(expectedSourceLineCount: Int?) -> Bool {
        guard engine == .lyricsAlignment, lockedLineIDs != nil,
              lines.contains(where: { !$0.words.isEmpty && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { return false }
        return isReliable(expectedSourceLineCount: expectedSourceLineCount, minimumAlignedLineCount: 1)
    }

    private func isReliable(expectedSourceLineCount: Int?, minimumAlignedLineCount: Int) -> Bool {
        guard !hasLowYieldLocks else { return false }
        if engine == .lyricsAlignment,
           let locked = lockedLineIDs, locked.isEmpty,
           Set(attemptedLineIDs ?? []).count >= 10 {
            return false
        }
        let nonEmpty = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmpty.isEmpty else { return false }
        let offsetLimit = engine == .lyricsAlignment && Set(lockedLineIDs ?? []).count >= 2
            ? LyricsAudioAligner.maxOwnedOffset : LyricsAudioAligner.standardOffsetLimit
        if let offset = medianOffset, abs(offset) > offsetLimit {
            return false
        }
        // Lyrics Alignment schedules section tags as markers, so only lyrics need the minimum gap.
        let lyrics = engine == .lyricsAlignment ? nonEmpty.filter { !ForcedAlignmentText.isStructuralTag($0.text) } : nonEmpty
        var prevTimestampByRole: [VocalRole: Double] = [:]
        for line in lyrics {
            let role = line.effectiveVocalRole
            if let previous = prevTimestampByRole[role], line.timestamp < previous + 0.15 {
                return false
            }
            prevTimestampByRole[role] = line.timestamp
        }
        // Playback lookup binary-searches each role's track, so timestamps must be non-decreasing per role.
        var lastTimestampByRole: [VocalRole: Double] = [:]
        for line in lines {
            let role = line.effectiveVocalRole
            if let previous = lastTimestampByRole[role], line.timestamp < previous {
                return false
            }
            lastTimestampByRole[role] = line.timestamp
        }
        let resolvedSourceCount = sourceLineCount ?? expectedSourceLineCount
        if let sourceCount = resolvedSourceCount, nonEmpty.count < sourceCount {
            return false
        }
        let referenceCount = max(nonEmpty.count, resolvedSourceCount ?? 0)
        let minRequired = min(minimumAlignedLineCount, referenceCount)
        return alignedLineCount >= minRequired
    }
}

struct AudioSyncedLyricsCache: Sendable {
    static let defaultMaxEntries = LyricsDiskCache.defaultMaxEntries
    private static let mtimeTouchThreshold: TimeInterval = 3600

    let directory: URL
    /// Maximum cached audio-sync records (`0` means unlimited).
    let maxEntries: Int

    private struct EngineHeader: Decodable {
        let engine: String?
    }

    static var `default`: AudioSyncedLyricsCache {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("com.arya.BarTune/audio-sync", isDirectory: true)
        return AudioSyncedLyricsCache(
            directory: dir,
            maxEntries: LyricsDiskCache.configuredMaxEntries()
        )
    }

    init(directory: URL, maxEntries: Int = defaultMaxEntries) {
        self.directory = directory
        self.maxEntries = max(0, maxEntries)
    }

    static func cacheKey(forTrackId trackId: String) -> String {
        SHA256.hash(data: Data(trackId.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func fileURL(for trackId: String) -> URL {
        fileURL(forCacheKey: Self.cacheKey(forTrackId: trackId))
    }

    func load(trackId: String) -> AudioSyncedLyricsRecord? {
        var url = fileURL(for: trackId)
        guard let data = try? Data(contentsOf: url) else { return nil }
        // A record that no longer decodes (e.g. from the removed Apple Speech engine) is dropped so the song syncs fresh.
        guard let record = try? JSONDecoder().decode(AudioSyncedLyricsRecord.self, from: data) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        guard !record.lines.isEmpty else { return nil }
        let now = Date()
        url.removeCachedResourceValue(forKey: .contentModificationDateKey)
        let modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if now.timeIntervalSince(modifiedAt) >= Self.mtimeTouchThreshold {
            var values = URLResourceValues()
            values.contentModificationDate = now
            try? url.setResourceValues(values)
        }
        return record
    }

    func save(_ record: AudioSyncedLyricsRecord, maxEntriesOverride: Int? = nil) {
        guard !record.lines.isEmpty else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(record) else { return }
        let url = fileURL(for: record.trackId)
        try? data.write(to: url, options: .atomic)
        prune(to: maxEntriesOverride ?? maxEntries)
    }

    func remove(trackId: String) {
        try? FileManager.default.removeItem(at: fileURL(for: trackId))
    }

    func fileURL(forCacheKey cacheKey: String) -> URL {
        directory.appendingPathComponent("\(cacheKey).json")
    }

    func removeByCacheKey(_ cacheKey: String) {
        try? FileManager.default.removeItem(at: fileURL(forCacheKey: cacheKey))
    }

    func syncEngine(forCacheKey cacheKey: String) -> AudioSyncEngine? {
        let url = fileURL(forCacheKey: cacheKey)
        guard let data = try? Data(contentsOf: url),
              let header = try? JSONDecoder().decode(EngineHeader.self, from: data),
              let rawEngine = header.engine
        else { return nil }
        return AudioSyncEngine(rawValue: rawEngine)
    }

    /// Each saved record's state by cache key, from its stamp alone: decoding every ~100 KB record made Storage slow (#401).
    /// Reads one file at a time, so memory stays flat on a large cache.
    func syncStates(activeModel: String?) -> [String: AudioSyncCacheState] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [:] }
        var states: [String: AudioSyncCacheState] = [:]
        for file in files where file.pathExtension == "json" {
            // A newer Settings refresh cancels this scan; its result is discarded anyway.
            guard !Task.isCancelled else { break }
            let cacheKey = file.deletingPathExtension().lastPathComponent
            guard let data = try? Data(contentsOf: file) else {
                states[cacheKey] = .unreadable
                continue
            }
            states[cacheKey] = AudioSyncRecordStamp(encodedRecord: data).needsRefresh(activeModel: activeModel) ? .outdated : .upToDate
        }
        return states
    }

    func prune(to limit: Int) {
        guard limit > 0 else { return }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let entries = files.filter { $0.pathExtension == "json" }
        guard entries.count > limit else { return }

        let sorted = entries
            .map { url -> (url: URL, modifiedAt: Date) in
                let modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return (url: url, modifiedAt: modifiedAt)
            }
            .sorted { $0.modifiedAt < $1.modifiedAt }

        let excess = sorted.count - limit
        for item in sorted.prefix(excess) {
            try? fm.removeItem(at: item.url)
        }
    }

    func clear() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "json" {
            try? fm.removeItem(at: file)
        }
    }

    func stats() -> (count: Int, bytes: Int64) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }

        var count = 0
        var totalBytes: Int64 = 0
        for file in files where file.pathExtension == "json" {
            count += 1
            if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                totalBytes += Int64(size)
            }
        }
        return (count, totalBytes)
    }
}

enum LyricsLanguageDetector {
    /// Detects the lyric language from fetched lyrics for Japanese, Korean, Chinese, or other non-English songs.
    static func detectSpeechLocale(for lines: [LyricLine]) -> Locale {
        guard !lines.isEmpty else { return .current }
        let nonEmpty = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let isCJK: (LyricLine) -> Bool = {
            JapaneseRomanizer.containsKana($0.text)
                || KoreanRomanizer.containsHangul($0.text)
                || ChineseRomanizer.containsHan($0.text)
        }
        let cjkLines = nonEmpty.filter(isCJK)
        // A few CJK lines in a mostly Latin song must not pick a CJK recognizer.
        if !cjkLines.isEmpty, cjkLines.count * 2 >= nonEmpty.count {
            if JapaneseRomanizer.isJapaneseTrack(cjkLines) {
                return Locale(identifier: "ja-JP")
            }
            if KoreanRomanizer.isKoreanTrack(cjkLines) {
                return Locale(identifier: "ko-KR")
            }
            return Locale(identifier: "zh-CN")
        }

        let sample = nonEmpty.filter { !isCJK($0) }.prefix(12).map(\.text).joined(separator: " ")
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        if let dominant = recognizer.dominantLanguage, dominant != .undetermined {
            let code = dominant.rawValue
            switch code {
            case "ja": return Locale(identifier: "ja-JP")
            case "ko": return Locale(identifier: "ko-KR")
            case "zh-Hans", "zh-Hant", "zh": return Locale(identifier: "zh-CN")
            case "id": return Locale(identifier: "id-ID")
            case "en": return Locale(identifier: "en-US")
            default: return Locale(identifier: code)
            }
        }
        return .current
    }
}

enum LyricsAudioAligner {
    static let standardOffsetLimit = 5.0
    static let maxOwnedOffset = 8.0

    struct DisplayToken: Equatable {
        let display: String
        let normalized: String
    }

    static func normalizeToken(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let scalars = folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(scalars))
    }

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3040...0x30FF).contains(v) || (0x4E00...0x9FFF).contains(v)
        }
    }

    /// Recognizers can return Japanese and Chinese as single characters or whole phrases.
    /// Each unspaced CJK run is re-split with the lyric tokenizer, timing each character by interpolation
    /// inside its recognized word, so recognized words line up with lyric tokens.
    static func regroupCJKWords(_ words: [RecognizedAudioWord], maxGap: Double = 1.0) -> [RecognizedAudioWord] {
        var out: [RecognizedAudioWord] = []
        var run: [RecognizedAudioWord] = []

        func flushRun() {
            defer { run.removeAll() }
            guard !run.isEmpty else { return }
            var chars: [(char: Character, start: Double, end: Double, confidence: Double)] = []
            for word in run {
                let wordChars = Array(word.text)
                let step = max(0.04, word.duration) / Double(wordChars.count)
                for (idx, char) in wordChars.enumerated() {
                    let start = word.startTime + Double(idx) * step
                    chars.append((char, start, start + step, word.confidence))
                }
            }
            var cursor = 0
            for token in tokenizeLine(String(chars.map(\.char))) {
                let count = token.display.count
                guard count > 0, cursor + count <= chars.count else { break }
                let slice = chars[cursor..<(cursor + count)]
                cursor += count
                guard let first = slice.first, let last = slice.last else { continue }
                out.append(
                    RecognizedAudioWord(
                        text: token.display,
                        startTime: first.start,
                        duration: last.end - first.start,
                        confidence: slice.map(\.confidence).reduce(0, +) / Double(count)
                    )
                )
            }
        }

        for word in words {
            if containsCJK(word.text), !word.text.contains(where: \.isWhitespace) {
                if let previous = run.last, word.startTime - previous.endTime > maxGap {
                    flushRun()
                }
                run.append(word)
            } else {
                flushRun()
                out.append(word)
            }
        }
        flushRun()
        return out
    }

    private static func containsCJKWithoutSpaces(_ text: String) -> Bool {
        let hasCJK = text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3040...0x30FF).contains(v) || (0x4E00...0x9FFF).contains(v)
        }
        guard hasCJK else { return false }
        let spaceCount = text.filter(\.isWhitespace).count
        return spaceCount * 4 < text.count
    }

    /// Splits a lyric line into tokens while preserving exact text so joining `.display` reproduces `text`.
    /// Uses `CFStringTokenizer` for CJK text without spaces so Japanese/Chinese words align accurately.
    static func tokenizeLine(_ text: String) -> [DisplayToken] {
        guard !text.isEmpty else { return [] }
        if containsCJKWithoutSpaces(text) {
            return tokenizeCJKLine(text)
        }

        var tokens: [DisplayToken] = []
        var idx = text.startIndex

        while idx < text.endIndex {
            var wordEnd = idx
            while wordEnd < text.endIndex, !text[wordEnd].isWhitespace {
                wordEnd = text.index(after: wordEnd)
            }
            var spaceEnd = wordEnd
            while spaceEnd < text.endIndex, text[spaceEnd].isWhitespace {
                spaceEnd = text.index(after: spaceEnd)
            }
            let slice = String(text[idx..<spaceEnd])
            tokens.append(DisplayToken(display: slice, normalized: normalizeToken(slice)))
            idx = spaceEnd
        }

        return tokens
    }

    private final class SynchronizedCJKTokenizer: @unchecked Sendable {
        private let lock = NSLock()
        private var tokenizer: CFStringTokenizer?

        func tokenize(_ text: String, normalize: (String) -> String) -> [DisplayToken] {
            let cfText = text as CFString
            let range = CFRange(location: 0, length: CFStringGetLength(cfText))
            let locale = Locale(identifier: "ja_JP") as CFLocale
            lock.lock()
            defer { lock.unlock() }
            let activeTokenizer: CFStringTokenizer
            if let existing = tokenizer {
                CFStringTokenizerSetString(existing, cfText, range)
                activeTokenizer = existing
            } else if let created = CFStringTokenizerCreate(
                kCFAllocatorDefault,
                cfText,
                range,
                kCFStringTokenizerUnitWord,
                locale
            ) {
                tokenizer = created
                activeTokenizer = created
            } else {
                return [DisplayToken(display: text, normalized: normalize(text))]
            }

            let nsText = text as NSString
            var tokens: [DisplayToken] = []
            var cursor = 0

            while !CFStringTokenizerAdvanceToNextToken(activeTokenizer).isEmpty {
                let tokenRange = CFStringTokenizerGetCurrentTokenRange(activeTokenizer)
                guard tokenRange.location != kCFNotFound, tokenRange.length > 0 else { continue }
                if tokenRange.location > cursor {
                    let gap = nsText.substring(with: NSRange(location: cursor, length: tokenRange.location - cursor))
                    if let last = tokens.popLast() {
                        let merged = last.display + gap
                        tokens.append(DisplayToken(display: merged, normalized: normalize(merged)))
                    } else {
                        tokens.append(DisplayToken(display: gap, normalized: normalize(gap)))
                    }
                }
                let word = nsText.substring(with: NSRange(location: tokenRange.location, length: tokenRange.length))
                tokens.append(DisplayToken(display: word, normalized: normalize(word)))
                cursor = tokenRange.location + tokenRange.length
            }

            if cursor < nsText.length {
                let tail = nsText.substring(from: cursor)
                if let last = tokens.popLast() {
                    let merged = last.display + tail
                    tokens.append(DisplayToken(display: merged, normalized: normalize(merged)))
                } else {
                    tokens.append(DisplayToken(display: tail, normalized: normalize(tail)))
                }
            }

            return tokens.isEmpty ? [DisplayToken(display: text, normalized: normalize(text))] : tokens
        }
    }

    private static let cjkTokenizer = SynchronizedCJKTokenizer()

    private static func tokenizeCJKLine(_ text: String) -> [DisplayToken] {
        cjkTokenizer.tokenize(text, normalize: normalizeToken)
    }

    /// Aligns fetched lyric lines against recognized audio words to produce precise word-level karaoke timings.
    /// With `splitsSyllables`, a matched word that carries syllables is timed one syllable at a time.
    static func align(
        lines: [LyricLine],
        recognizedWords: [RecognizedAudioWord],
        searchWindow: Double = 8.0,
        regroupsCJKWords: Bool = true,
        splitsSyllables: Bool = false,
        precomputedTokens: [[DisplayToken]]? = nil
    ) -> AudioAlignmentResult {
        guard !lines.isEmpty, !recognizedWords.isEmpty else {
            return AudioAlignmentResult(lines: lines, matchedLineCount: 0, matchedWordCount: 0, medianOffset: nil)
        }

        func normalizeHeardWord(_ word: RecognizedAudioWord) -> String {
            let normalized = normalizeToken(word.text)
            guard normalized.isEmpty, !regroupsCJKWords, word.sourceLineId != nil else { return normalized }
            return ForcedAlignmentText.displaySymbols(in: word.text)
        }
        let heardEntries: [(word: RecognizedAudioWord, normalized: String)] = recognizedWords
            .compactMap { word in
                let norm = normalizeHeardWord(word)
                return norm.isEmpty ? nil : (word, norm)
            }
            .sorted { $0.word.startTime < $1.word.startTime }
        // Lyric tokens from Lyrics Alignment keep their own boundaries; joining across lines would break them.
        let recognizedTokens: [RecognizedToken]
        if regroupsCJKWords {
            let regrouped = regroupCJKWords(heardEntries.map(\.word))
            recognizedTokens = regrouped.enumerated().map {
                RecognizedToken(id: $0.offset, word: $0.element, normalized: normalizeHeardWord($0.element))
            }
        } else {
            recognizedTokens = heardEntries.enumerated().map {
                RecognizedToken(id: $0.offset, word: $0.element.word, normalized: $0.element.normalized)
            }
        }

        guard !recognizedTokens.isEmpty else {
            return AudioAlignmentResult(lines: lines, matchedLineCount: 0, matchedWordCount: 0, medianOffset: nil)
        }
        let tokensByLine = Dictionary(grouping: recognizedTokens, by: \.word.sourceLineId)
        var consumedUnownedIDs = Set<Int>()
        // Try forced-aligned words before legacy words so a replay cannot consume another line's onset.
        func sources(for lineId: Int, excludingConsumedUnowned: Bool = false) -> [[RecognizedToken]] {
            let unowned: [RecognizedToken]? = tokensByLine[nil].flatMap { list in
                let filtered = excludingConsumedUnowned
                    ? list.filter { !consumedUnownedIDs.contains($0.id) }
                    : list
                return filtered.isEmpty ? nil : filtered
            }
            return [tokensByLine[lineId], unowned].compactMap { $0 }
        }
        let displayTokens = precomputedTokens.flatMap { $0.count == lines.count ? $0 : nil }
            ?? lines.map { tokenizeLine($0.text) }
        let structuralRows = lines.map { !regroupsCJKWords && ForcedAlignmentText.isStructuralTag($0.text) }
        let forcedTokens: [[DisplayToken]] = regroupsCJKWords ? [] : lines.indices.map { index in
            let tokens = displayTokens[index]
            let aligned = ForcedAlignmentText.alignmentDisplays(in: tokens.map(\.display)).displays
            return zip(tokens, aligned).map { token, spoken in
                let isSung = ForcedAlignmentText.containsLead(token.display, withBackingVocalsRemoved: spoken)
                let normal = token.normalized.isEmpty ? ForcedAlignmentText.displaySymbols(in: token.display) : token.normalized
                return DisplayToken(display: token.display, normalized: isSung ? normal : "")
            }
        }
        let leadTokenMask: [[Bool]] = regroupsCJKWords ? [] : displayTokens.map { tokens in
            let lead = ForcedAlignmentText.leadDisplays(in: tokens.map(\.display))
            return zip(tokens, lead).map { token, spoken in
                ForcedAlignmentText.containsLead(token.display, withBackingVocalsRemoved: spoken)
            }
        }

        var nextNonEmptyTimestamp: [Double?] = Array(repeating: nil, count: lines.count)
        var upcomingByRole: [VocalRole: Double] = [:]
        for idx in lines.indices.reversed() {
            let role = lines[idx].effectiveVocalRole
            nextNonEmptyTimestamp[idx] = upcomingByRole[role]
            if !isEmptyLine(lines[idx]) && !structuralRows[idx] {
                upcomingByRole[role] = lines[idx].timestamp
            }
        }

        // Pass 1: estimate global offset from confident, temporally coherent line matches.
        let maxOwnedOffset = min(searchWindow, Self.maxOwnedOffset)
        var offsetSamples: [Double] = []
        var ownedOffsetSamples: [Double] = []
        for (lineIdx, line) in lines.enumerated() where !structuralRows[lineIdx] {
            let nextTs = nextNonEmptyTimestamp[lineIdx] ?? (line.timestamp + max(5.0, line.duration ?? 5.0))
            let lineEnd = max(line.duration.map { line.timestamp + $0 } ?? nextTs, nextTs)
            let searchSpan = (line.timestamp - searchWindow)...(lineEnd + searchWindow)
            for source in sources(for: line.id) {
                let isLineOwned = !regroupsCJKWords && source.first?.word.sourceLineId == line.id
                let lineTokens = isLineOwned ? forcedTokens[lineIdx] : displayTokens[lineIdx]
                let meaningfulIndices = lineTokens.indices.filter { !lineTokens[$0].normalized.isEmpty }
                guard let firstMeaningfulIndex = meaningfulIndices.first else { continue }
                let meaningfulCount = meaningfulIndices.count
                let minMatches = meaningfulCount <= 2 ? 1 : max(2, meaningfulCount / 3)
                let matches = matchLineTokens(lineTokens, in: source, window: searchSpan, expectedStart: line.timestamp)
                guard matches.count >= minMatches, let first = matches.first, first.tokenIndex == firstMeaningfulIndex else { continue }
                let offset = first.word.startTime - line.timestamp
                if isLineOwned {
                    let leadMatches = matches.filter { leadTokenMask[lineIdx][$0.tokenIndex] }
                    let confidenceMatches = leadMatches.isEmpty ? matches : leadMatches
                    let leadMeaningful = meaningfulIndices.filter { leadTokenMask[lineIdx][$0] }
                    let checkIndices = leadMeaningful.isEmpty ? meaningfulIndices : leadMeaningful
                    guard abs(offset) <= maxOwnedOffset, hasConfidentWords(confidenceMatches) else { continue }
                    if abs(offset) > standardOffsetLimit, confidenceMatches.count < checkIndices.count {
                        guard checkIndices.count >= 4 else { continue }
                        let confidences = Dictionary(uniqueKeysWithValues: confidenceMatches.map { ($0.tokenIndex, $0.word.confidence) })
                        guard LyricsForcedAligner.hasAcousticSupport(in: checkIndices.map { confidences[$0] ?? 0 })
                        else { continue }
                    }
                    ownedOffsetSamples.append(offset)
                    if abs(offset) <= standardOffsetLimit { offsetSamples.append(offset) }
                } else {
                    guard abs(offset) <= standardOffsetLimit else { continue }
                    offsetSamples.append(offset)
                }
                break
            }
        }

        let ownedMedian = consistentMedian(ownedOffsetSamples)
        let medianOffset = consistentMedian(offsetSamples) ?? ownedMedian
        let shift = medianOffset ?? 0.0
        var recentOwnedOffset = ownedMedian ?? shift
        let firstLyricIndex = lines.indices.first { !isEmptyLine(lines[$0]) && !structuralRows[$0] }
        let hasWordTimedTrack = lines.contains { $0.words.count > 1 }
        let localPadding = min(searchWindow, regroupsCJKWords ? (medianOffset != nil ? 1.5 : 2.0) : 3.0)
        let maxLineShift = regroupsCJKWords ? 2.5 : 3.5
        // Before corroboration, a confident tagged onset can land in the coarse search's outer range.
        let maxConfidentOwnedShift = medianOffset == nil ? 5.5 : 4.0
        var alignedLines: [LyricLine] = []
        alignedLines.reserveCapacity(lines.count)
        var matchedLineCount = 0
        var matchedLineIDs: [Int] = []
        var clampedRunawayLineIDs = Set<Int>()
        var matchedWordCount = 0
        /// Later lines only match words starting after this: just past the last matched word's start, not
        /// its end, because a stretched last word can run right up to the next line's first word.
        /// Tagged matches are already isolated by line ID and can reconcile an overlapping predecessor.
        var lastConsumedWordStartByRole: [VocalRole: Double] = [:]
        var previousLineEndByRole: [VocalRole: Double] = [:]
        var previousEmittedTimestampByRole: [VocalRole: Double] = [:]
        var previousBlankTimestamp: Double?
        var previousMatchByRole: [VocalRole: (fallbackEnd: Double?, offsetBeforeMatch: Double)] = [:]

        // Pass 2: align each line inside a monotonic window so adjacent lines never steal words or overlap.
        lineLoop: for (lineIdx, line) in lines.enumerated() {
            let lineRole = line.effectiveVocalRole
            let lastConsumedWordStart = lastConsumedWordStartByRole[lineRole] ?? 0.0
            let previousLineEnd = previousLineEndByRole[lineRole] ?? 0.0
            let previousEmittedTimestamp = previousEmittedTimestampByRole[lineRole]
            let previousMatch = previousMatchByRole[lineRole]
            let lineTokens = displayTokens[lineIdx]
            let isNonEmpty = !isEmptyLine(line) && !structuralRows[lineIdx]
            let nextNonEmptyTs = nextNonEmptyTimestamp[lineIdx]
            let nominalEndTs = nextNonEmptyTs ?? (line.timestamp + max(5.0, line.duration ?? 5.0))
            // An early explicit `duration` or early blank marker in the fetched lyrics must not stop
            // Lyrics Alignment from matching words that continue through the actual vocal end.
            let rawLineDur: Double = if regroupsCJKWords {
                max(0.4, line.duration ?? (nominalEndTs - line.timestamp))
            } else {
                max(0.4, max(line.duration ?? 0, nominalEndTs - line.timestamp))
            }
            let shiftedStart = max(0, line.timestamp + shift)
            let shiftedEnd = shiftedStart + rawLineDur
            let ownedShiftedStart = max(0, line.timestamp + recentOwnedOffset)
            let nextShiftedStart = nextNonEmptyTs.map { max(0, $0 + shift) } ?? (shiftedEnd + localPadding)
            let nextAnyTs: Double? = (lineIdx + 1 < lines.count && lines[lineIdx + 1].effectiveVocalRole == lineRole)
                ? lines[lineIdx + 1].timestamp
                : nil
            let nextUntaggedBound = nextAnyTs.map { max(0, $0 + shift) } ?? nextShiftedStart
            // A blank marker only needs to stay ordered, so it adds no lyric spacing.
            let spacingFloor = max(
                previousEmittedTimestamp.map { $0 + 0.25 } ?? 0,
                previousBlankTimestamp.map { $0 + 0.01 } ?? 0
            )
            let minAllowedStart = max(spacingFloor, previousLineEnd)
            // Give tagged lines room for the phrase after an eligible late onset. Untagged matches use the
            // tighter next-row bound so adjacent lines cannot claim the same words.
            let untaggedWindowEnd = min(shiftedEnd + localPadding, nextUntaggedBound + 0.4)
            let latestOwnedOnset = min(
                line.timestamp + maxOwnedOffset,
                max(max(shiftedStart, line.timestamp) + maxLineShift, ownedShiftedStart + maxConfidentOwnedShift)
            )
            let ownedWindowEnd = max(max(shiftedStart, ownedShiftedStart, line.timestamp) + localPadding, latestOwnedOnset) + rawLineDur
            // The previous non-empty line's end (a held-note tail or an unmatched line's fetched duration)
            // can run past where this line's vocal actually begins, even across an intervening blank marker.
            // Allow a relaxed floor back to the previous line's last heard word (or timestamp + 0.25 s if
            // unmatched) and reconcile its tail + any intervening blanks when relaxing recovers earlier words.
            let trimmablePreviousIndex = alignedLines.indices.last {
                !isEmptyLine(alignedLines[$0]) && !structuralRows[$0] && alignedLines[$0].effectiveVocalRole == lineRole
            }
            let interveningBlankCount = trimmablePreviousIndex.map { alignedLines.count - 1 - $0 } ?? 0
            func floors(forLineOwned isLineOwnedMatch: Bool) -> [Double] {
                var result = [minAllowedStart]
                let consumedFloor = isLineOwnedMatch ? 0 : lastConsumedWordStart
                if let prevIdx = trimmablePreviousIndex {
                    let previous = alignedLines[prevIdx]
                    let relaxedBase = max(previous.timestamp + 0.25, consumedFloor)
                    let relaxed = relaxedBase + Double(interveningBlankCount) * 0.01
                    if relaxed < minAllowedStart { result.append(relaxed) }
                } else if !alignedLines.isEmpty, minAllowedStart > 0 {
                    // Leading blank markers before the first lyric line must not block early vocals;
                    // `reconcilePrecedingBoundary` pulls those blanks back before `best.start`.
                    result.append(0.0)
                }
                return result
            }

            var bestCandidate: LineCandidate?
            for source in sources(for: line.id, excludingConsumedUnowned: true) where isNonEmpty {
                let isLineOwnedMatch = !regroupsCJKWords && source.first?.word.sourceLineId == line.id
                let matchTokens = isLineOwnedMatch ? forcedTokens[lineIdx] : lineTokens
                let firstMeaningfulTokenIndex = matchTokens.firstIndex { !$0.normalized.isEmpty }
                let meaningfulTokenCount = matchTokens.filter { !$0.normalized.isEmpty }.count
                let minMatches = meaningfulTokenCount <= 2 ? 1 : max(2, meaningfulTokenCount / 3)
                let expectedStart = isLineOwnedMatch ? ownedShiftedStart : shiftedStart
                let earliestStart = isLineOwnedMatch ? min(shiftedStart, ownedShiftedStart, line.timestamp) : shiftedStart
                let leadingOwnedLine = isLineOwnedMatch && lineIdx == firstLyricIndex
                let maxEarlyOffset = leadingOwnedLine && line.timestamp <= LyricsForcedAligner.maxIntroStart
                    ? LyricsForcedAligner.maxIntroStart : maxOwnedOffset
                let padding = leadingOwnedLine ? maxEarlyOffset : localPadding
                let windowEnd = isLineOwnedMatch ? ownedWindowEnd : untaggedWindowEnd
                let consumedFloor = isLineOwnedMatch ? 0 : lastConsumedWordStart
                for floor in floors(forLineOwned: isLineOwnedMatch) {
                    let windowStart = max(0, consumedFloor, floor, earliestStart - padding)
                    guard windowEnd > windowStart else { continue }
                    let matches = matchLineTokens(matchTokens, in: source, window: windowStart...windowEnd, expectedStart: expectedStart)
                    guard matches.count >= minMatches else { continue }
                    let matchMap = Dictionary(uniqueKeysWithValues: matches.map { ($0.tokenIndex, $0.word) })
                    let backingTokenIndices: Set<Int> = isLineOwnedMatch
                        ? Set(lineTokens.indices.filter { idx in
                            !leadTokenMask[lineIdx][idx]
                                && (!lineTokens[idx].normalized.isEmpty
                                    || !ForcedAlignmentText.displaySymbols(in: lineTokens[idx].display).isEmpty)
                        })
                        : []
                    let builtWords = interpolateWordTimestamps(
                        tokens: lineTokens,
                        matches: matchMap,
                        fallbackSpan: max(shiftedStart, floor)...max(shiftedEnd, floor + 0.4),
                        minStart: floor,
                        splitsSyllables: splitsSyllables,
                        backingTokenIndices: backingTokenIndices
                    )
                    let newLineStart = builtWords.first?.timestamp ?? shiftedStart
                    let rawEnd = builtWords.last.map { $0.timestamp + ($0.duration ?? 0.2) } ?? shiftedEnd

                    let firstMatchedWord = firstMeaningfulTokenIndex.flatMap { matchMap[$0] }
                    let hasFirstToken = firstMatchedWord != nil
                    // Leading display tokens can start before the first owned word is sung.
                    let onsetForOffset = (isLineOwnedMatch ? firstMatchedWord?.startTime : nil) ?? newLineStart
                    let rawOffset = onsetForOffset - line.timestamp
                    let confidenceMatches: [TokenMatch] = if isLineOwnedMatch {
                        {
                            let leadMatches = matches.filter { leadTokenMask[lineIdx][$0.tokenIndex] }
                            return leadMatches.isEmpty ? matches : leadMatches
                        }()
                    } else {
                        matches
                    }
                    let hasConfidentLead = hasConfidentWords(confidenceMatches)
                    let confidentOnset = hasFirstToken && hasConfidentLead
                    let maxOwnedShift = confidentOnset ? maxConfidentOwnedShift : maxLineShift
                    let earlyIntro = leadingOwnedLine && rawOffset < 0 && hasFirstToken
                        && (confidentOnset || (matches.count == meaningfulTokenCount
                            && hasConfidentWords(confidenceMatches, minimum: LyricsForcedAligner.onsetLockConfidence)))
                    let withinShift = abs(onsetForOffset - shiftedStart) <= maxLineShift
                        || (isLineOwnedMatch && (abs(rawOffset) <= maxLineShift || abs(onsetForOffset - expectedStart) <= maxOwnedShift))
                        || earlyIntro
                    guard withinShift, newLineStart >= floor,
                          !isLineOwnedMatch || (-maxEarlyOffset...maxOwnedOffset).contains(rawOffset)
                    else { continue }
                    let candidate = LineCandidate(
                        matches: matches, words: builtWords, start: newLineStart, end: rawEnd,
                        hasFirstToken: hasFirstToken, hasConfidentLead: hasConfidentLead,
                        isLineOwned: isLineOwnedMatch, rawOffset: rawOffset
                    )
                    if let currentBest = bestCandidate {
                        let strictlyBetter = matches.count > currentBest.matches.count
                            || (matches.count == currentBest.matches.count && hasFirstToken && !currentBest.hasFirstToken)
                        if strictlyBetter {
                            bestCandidate = candidate
                        }
                    } else {
                        bestCandidate = candidate
                    }
                }
                if bestCandidate != nil { break }
            }

            if let best = bestCandidate {
                if let previousMatch, let previousIndex = trimmablePreviousIndex,
                   previousLineEnd > best.start + localPadding {
                    clampedRunawayLineIDs.insert(alignedLines[previousIndex].id)
                    recentOwnedOffset = previousMatch.offsetBeforeMatch
                }
                let clampedEnd = regroupsCJKWords && nextShiftedStart > best.start + 0.3
                    ? min(best.end, nextShiftedStart) : best.end
                let newDuration = max(0.3, clampedEnd - best.start)
                var emittedLine = LyricLine(
                    id: line.id,
                    timestamp: best.start,
                    duration: newDuration,
                    text: line.text,
                    words: best.words,
                    vocalRole: line.vocalRole,
                    parentLineId: line.parentLineId
                )
                if clampedEnd < best.end {
                    emittedLine = Self.trimmed(emittedLine, toEnd: best.start + newDuration)
                }
                Self.reconcilePrecedingBoundary(
                    in: &alignedLines,
                    before: alignedLines.count,
                    targetStart: best.start,
                    ignoringStructuralTags: !regroupsCJKWords,
                    matchingRole: lineRole
                )
                matchedLineCount += 1
                matchedLineIDs.append(line.id)
                matchedWordCount += best.matches.count
                if !best.isLineOwned {
                    for match in best.matches {
                        consumedUnownedIDs.insert(match.sourceID)
                    }
                }
                let maxMatchedStart = (best.matches.map(\.word.startTime).max() ?? best.start) + 0.001
                lastConsumedWordStartByRole[lineRole] = max(lastConsumedWordStart, maxMatchedStart)
                if !regroupsCJKWords {
                    // Keep the full tail until the next lyric's actual onset or fallback is known.
                    let boundary = nextAnyTs.map { nextTimestamp in
                        !hasWordTimedTrack || lines[lineIdx + 1].words.isEmpty
                            ? predictedFallbackStart(at: nextTimestamp, medianOffset: medianOffset)
                            : nextTimestamp
                    }
                    let fallbackEnd = boundary.flatMap { best.end > $0 + localPadding ? max(best.start + 0.3, $0) : nil }
                    previousMatchByRole[lineRole] = (fallbackEnd, recentOwnedOffset)
                }
                // A pickup well before the first LRC row can have a different offset from the verse.
                if best.isLineOwned, best.hasFirstToken, clampedEnd == best.end, best.hasConfidentLead,
                   lineIdx != firstLyricIndex || best.rawOffset >= -localPadding {
                    recentOwnedOffset = best.rawOffset
                }
                previousLineEndByRole[lineRole] = best.start + newDuration
                previousEmittedTimestampByRole[lineRole] = best.start
                previousBlankTimestamp = nil

                alignedLines.append(emittedLine)
                continue lineLoop
            }

            let baseStart = !hasWordTimedTrack || line.words.isEmpty
                ? predictedFallbackStart(at: line.timestamp, medianOffset: medianOffset)
                : line.timestamp
            let canTrimPreviousMatch = isNonEmpty && previousMatch != nil && previousMatch?.fallbackEnd == nil
            let fallbackEnd = previousMatch?.fallbackEnd ?? previousLineEnd
            if let match = previousMatch, match.fallbackEnd != nil, let previousIndex = trimmablePreviousIndex,
               isNonEmpty || nextNonEmptyTs == nil {
                let previous = alignedLines[previousIndex]
                alignedLines[previousIndex] = Self.trimmed(previous, toEnd: fallbackEnd)
                clampedRunawayLineIDs.insert(previous.id)
                previousLineEndByRole[lineRole] = fallbackEnd
                recentOwnedOffset = match.offsetBeforeMatch
                previousMatchByRole[lineRole] = nil
            }
            // A lyric's fallback timestamp can cut short the previous match and move provisional markers.
            let fallbackStart: Double = if canTrimPreviousMatch {
                max(baseStart, previousEmittedTimestamp.map { $0 + 0.25 } ?? 0)
            } else if previousEmittedTimestamp != nil || previousBlankTimestamp != nil {
                max(baseStart, spacingFloor, fallbackEnd)
            } else {
                baseStart
            }
            let wordShift = fallbackStart - line.timestamp
            let fallbackWords: [WordTimestamp] = abs(wordShift) >= 0.001
                ? line.words.map { word in
                    WordTimestamp(
                        timestamp: max(0, word.timestamp + wordShift),
                        duration: word.duration,
                        text: word.text,
                        vocalRole: word.vocalRole
                    )
                }
                : line.words

            if isNonEmpty {
                if canTrimPreviousMatch,
                   fallbackStart < previousLineEnd || previousBlankTimestamp.map({ $0 >= fallbackStart }) == true {
                    Self.reconcilePrecedingBoundary(
                        in: &alignedLines,
                        before: alignedLines.count,
                        targetStart: fallbackStart,
                        ignoringStructuralTags: true,
                        matchingRole: lineRole
                    )
                }
                previousMatchByRole[lineRole] = nil
                previousEmittedTimestampByRole[lineRole] = fallbackStart
                previousBlankTimestamp = nil
                previousLineEndByRole[lineRole] = fallbackStart + (!hasWordTimedTrack || line.words.isEmpty ? max(0.25, line.duration ?? 0.25) : 0.25)
            } else {
                previousBlankTimestamp = fallbackStart
            }
            alignedLines.append(
                LyricLine(
                    id: line.id,
                    timestamp: fallbackStart,
                    duration: line.duration,
                    text: line.text,
                    words: fallbackWords,
                    vocalRole: line.vocalRole,
                    parentLineId: line.parentLineId
                )
            )
        }

        let heardConfidence = tokensByLine.reduce(into: [Int: Double]()) { result, entry in
            if let id = entry.key { result[id] = LyricsForcedAligner.median(entry.value.map(\.word.confidence)) }
        }
        let backingIndices = Set(lines.indices.filter {
            !ForcedAlignmentText.backingDisplays(in: displayTokens[$0].map(\.display)).isEmpty
        })
        let outliers = hasWordTimedTrack ? [] : offsetOutlierLineIDs(
            alignedLines, sourceLines: lines, matchedLineIDs: matchedLineIDs,
            heardConfidence: heardConfidence, backingIndices: backingIndices
        )
        if !outliers.isEmpty {
            for (index, line) in alignedLines.enumerated() where outliers.contains(line.id) {
                let source = lines[index]
                alignedLines[index] = LyricLine(
                    id: source.id,
                    timestamp: predictedFallbackStart(at: source.timestamp, medianOffset: medianOffset),
                    duration: source.duration,
                    text: source.text,
                    vocalRole: source.vocalRole,
                    parentLineId: source.parentLineId
                )
            }
            matchedLineIDs.removeAll(where: outliers.contains)
            matchedLineCount -= outliers.count
        }

        return AudioAlignmentResult(
            lines: alignedLines,
            matchedLineCount: matchedLineCount,
            matchedWordCount: matchedWordCount,
            medianOffset: medianOffset,
            matchedLineIDs: matchedLineIDs,
            clampedRunawayLineIDs: clampedRunawayLineIDs
        )
    }

    /// How far a matched line's onset may stray from the provider timing its agreeing neighbours share.
    static let maxNeighborOffsetDeviation = 0.6
    /// Matched lines each side a line is judged against, so a few neighbouring bad matches can't outvote the rest.
    private static let neighborCount = 4

    /// Weakly heard matched lines next to a backing echo whose onset moves away from the provider time by much
    /// more than their neighbours' do, as when an echo sung over the next line is taken for that line's start.
    /// Such a line keeps its provider time, which the neighbours show is closer to the singing.
    static func offsetOutlierLineIDs(
        _ aligned: [LyricLine], sourceLines: [LyricLine], matchedLineIDs: [Int], heardConfidence: [Int: Double],
        backingIndices: Set<Int>
    ) -> Set<Int> {
        let matched = Set(matchedLineIDs)
        var offsets: [Int: Double] = [:]
        for index in aligned.indices where matched.contains(aligned[index].id) && aligned[index].id == sourceLines[index].id {
            offsets[index] = (aligned[index].words.first?.timestamp ?? aligned[index].timestamp) - sourceLines[index].timestamp
        }
        var outliers = Set<Int>()
        // Only a line with a backing echo in or beside it can be thrown off by one.
        for (index, offset) in offsets where !backingIndices.isDisjoint(with: (index - 1)...(index + 1)) {
            let before = aligned.indices[..<index].reversed().compactMap { offsets[$0] }.prefix(neighborCount)
            let after = aligned.indices[(index + 1)...].compactMap { offsets[$0] }.prefix(neighborCount)
            let neighbours = Array(before) + Array(after)
            // Only neighbours that agree with each other set the offset this line is judged against.
            guard neighbours.count >= 2, let center = LyricsForcedAligner.median(neighbours),
                  neighbours.filter({ abs($0 - center) <= maxNeighborOffsetDeviation / 2 }).count >= 2,
                  abs(offset - center) > maxNeighborOffsetDeviation,
                  // A line the model clearly heard there keeps its timing.
                  (heardConfidence[aligned[index].id] ?? 0) < LyricsForcedAligner.onsetLockConfidence,
                  // The provider time must still fall between the lines around it.
                  index == 0 || sourceLines[index].timestamp > aligned[index - 1].timestamp,
                  index + 1 == aligned.count || sourceLines[index].timestamp < aligned[index + 1].timestamp
            else { continue }
            outliers.insert(aligned[index].id)
        }
        return outliers
    }

    static func predictedFallbackStart(at timestamp: Double, medianOffset: Double?) -> Double {
        let shift = medianOffset ?? 0
        return abs(shift) >= 0.15 ? max(0, timestamp + shift) : timestamp
    }

    /// `line` cut to end at `end`, with any word running past it shortened to fit.
    static func trimmed(_ line: LyricLine, toEnd end: Double) -> LyricLine {
        let clampedEnd = max(line.timestamp, end)
        return LyricLine(
            id: line.id,
            timestamp: line.timestamp,
            duration: clampedEnd - line.timestamp,
            text: line.text,
            words: line.words.map { word in
                guard word.timestamp + (word.duration ?? 0) > clampedEnd else { return word }
                let clampedStart = min(word.timestamp, clampedEnd)
                return WordTimestamp(
                    timestamp: clampedStart,
                    duration: max(0.0, clampedEnd - clampedStart),
                    text: word.text,
                    vocalRole: word.vocalRole
                )
            },
            vocalRole: line.vocalRole,
            parentLineId: line.parentLineId
        )
    }

    /// Trims the preceding non-empty line (and pulls back any intervening blank markers) when a newly
    /// aligned or recovered line starts before the preceding line's end or an intervening blank's timestamp.
    static func reconcilePrecedingBoundary(
        in lines: inout [LyricLine],
        before targetIndex: Int,
        targetStart: Double,
        ignoringStructuralTags: Bool = false,
        matchingRole: VocalRole? = nil
    ) {
        guard targetIndex > 0, targetIndex <= lines.count else { return }
        func isMarker(_ line: LyricLine) -> Bool {
            isEmptyLine(line) || (ignoringStructuralTags && ForcedAlignmentText.isStructuralTag(line.text))
        }
        let precedingRange = 0..<targetIndex
        guard let prevIdx = precedingRange.last(where: {
            !isEmptyLine(lines[$0])
                && !(ignoringStructuralTags && ForcedAlignmentText.isStructuralTag(lines[$0].text))
                && (matchingRole == nil || lines[$0].effectiveVocalRole == matchingRole)
        }) else {
            let markerIndices = precedingRange.filter {
                isMarker(lines[$0]) && (matchingRole == nil || lines[$0].effectiveVocalRole == matchingRole)
            }
            let count = markerIndices.count
            guard count > 0 else { return }
            let eps = min(0.01, max(0.0, targetStart) / Double(count + 1))
            for (offset, idx) in markerIndices.enumerated() {
                let slot = max(0.0, targetStart - Double(count - offset) * eps)
                if lines[idx].timestamp >= slot {
                    lines[idx] = LyricLine(
                        id: lines[idx].id,
                        timestamp: slot,
                        duration: lines[idx].duration,
                        text: lines[idx].text,
                        words: lines[idx].words,
                        vocalRole: lines[idx].vocalRole,
                        parentLineId: lines[idx].parentLineId
                    )
                }
            }
            return
        }
        let prev = lines[prevIdx]
        guard targetStart >= prev.timestamp else { return }
        let prevEnd = prev.duration.map { prev.timestamp + $0 }
            ?? prev.words.last.map { $0.timestamp + ($0.duration ?? 0) }
            ?? prev.timestamp
        let blankIndices = ((prevIdx + 1)..<targetIndex).filter {
            isMarker(lines[$0]) && (matchingRole == nil || lines[$0].effectiveVocalRole == matchingRole)
        }
        let blankCount = blankIndices.count
        let eps = blankCount > 0 ? min(0.01, max(0.0, targetStart - prev.timestamp) / Double(blankCount + 2)) : 0.0
        var ceiling = targetStart
        if blankCount > 0 {
            for offset in stride(from: blankCount - 1, through: 0, by: -1) {
                let idx = blankIndices[offset]
                let maxAllowed = max(prev.timestamp, ceiling - eps)
                // Also clamp stale blanks sitting below `prevEnd` up into `[prev.timestamp, maxAllowed]`
                // so a shifted preceding line is never crushed down to an unadjusted earlier blank timestamp.
                let minAllowed = min(maxAllowed, max(prev.timestamp, prevEnd) + Double(offset) * eps)
                let currentTs = lines[idx].timestamp
                let adjusted: Double? = if currentTs > maxAllowed || currentTs >= ceiling {
                    maxAllowed
                } else if currentTs < minAllowed {
                    minAllowed
                } else {
                    nil
                }
                if let adjusted {
                    lines[idx] = LyricLine(
                        id: lines[idx].id,
                        timestamp: adjusted,
                        duration: lines[idx].duration,
                        text: lines[idx].text,
                        words: lines[idx].words,
                        vocalRole: lines[idx].vocalRole,
                        parentLineId: lines[idx].parentLineId
                    )
                }
                ceiling = lines[idx].timestamp
            }
        }
        if prevEnd > ceiling {
            lines[prevIdx] = trimmed(prev, toEnd: ceiling)
        }
    }

    private static func isEmptyLine(_ line: LyricLine) -> Bool {
        line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private struct RecognizedToken {
        let id: Int
        let word: RecognizedAudioWord
        let normalized: String
    }

    private struct TokenMatch {
        let sourceID: Int
        let tokenIndex: Int
        let word: RecognizedAudioWord
    }

    private struct LineCandidate {
        let matches: [TokenMatch]
        let words: [WordTimestamp]
        let start: Double
        let end: Double
        let hasFirstToken: Bool
        let hasConfidentLead: Bool
        let isLineOwned: Bool
        let rawOffset: Double
    }

    private static func consistentMedian(_ offsets: [Double]) -> Double? {
        guard offsets.count >= 2 else { return nil }
        let sorted = offsets.sorted()
        let median = sorted[sorted.count / 2]
        return sorted.filter { abs($0 - median) <= 1.5 }.count >= 2 ? median : nil
    }

    private static func hasConfidentWords(_ matches: [TokenMatch], minimum: Double = LyricsForcedAligner.lockConfidence) -> Bool {
        let confidences = matches.map(\.word.confidence)
        return confidences.reduce(0, +) >= Double(confidences.count) * minimum
            && LyricsForcedAligner.hasAcousticSupport(in: confidences)
    }

    private static func matchLineTokens(
        _ lineTokens: [DisplayToken],
        in source: [RecognizedToken],
        window: ClosedRange<Double>,
        expectedStart: Double
    ) -> [TokenMatch] {
        guard !source.isEmpty else { return [] }
        // `source` is sorted by `word.startTime`; binary search for the lower bound.
        var lo = 0
        var hi = source.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if source[mid].word.startTime < window.lowerBound {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        var end = lo
        while end < source.count && source[end].word.startTime <= window.upperBound {
            end += 1
        }
        guard lo < end else { return [] }
        let candidates = source[lo..<end]
        let tokenInParens = parenthesizedMask(in: lineTokens.map(\.display))
        let candidateInParens = parenthesizedMask(in: candidates.map(\.word.text))

        func scan(startingAt initialCursor: Int) -> [TokenMatch] {
            var matches: [TokenMatch] = []
            var cursor = initialCursor

            for (tokenIdx, token) in lineTokens.enumerated() {
                guard !token.normalized.isEmpty else { continue }
                let searchLimit = min(candidates.endIndex, cursor + 8)
                for cIdx in cursor..<searchLimit where tokensMatch(token.normalized, candidates[cIdx].normalized) {
                    if !tokenInParens[tokenIdx], candidateInParens[cIdx - candidates.startIndex] { continue }
                    let word = candidates[cIdx].word
                    if let previous = matches.last?.word {
                        let gapStart = word.sourceLineId == nil ? previous.startTime : previous.endTime
                        if word.startTime - gapStart > LyricsForcedAligner.maxWordSpan { break }
                    }
                    matches.append(TokenMatch(sourceID: candidates[cIdx].id, tokenIndex: tokenIdx, word: word))
                    cursor = cIdx + 1
                    break
                }
            }
            return matches
        }

        let trimmableMeaningfulCount = lineTokens.filter { !$0.normalized.isEmpty }.count
        let minKeptAfterTrim = trimmableMeaningfulCount <= 2 ? 1 : max(2, trimmableMeaningfulCount / 3)
        func trimmedWeakLeadingOutliers(in run: [TokenMatch]) -> [TokenMatch] {
            guard run.count >= 2 else { return run }
            let threshold = LyricsForcedAligner.onsetLockConfidence
            var cutIndex: Int?
            for idx in 0..<(run.count - 1) {
                let gap = run[idx + 1].word.startTime - run[idx].word.endTime
                if gap >= 0.55,
                   run[...idx].allSatisfy({ $0.word.confidence < threshold }) {
                    cutIndex = idx + 1
                }
            }
            guard let start = cutIndex else { return run }
            let suffix = Array(run[start...])
            let suffixMean = suffix.reduce(0.0) { $0 + $1.word.confidence } / Double(suffix.count)
            guard suffix.count >= max(minKeptAfterTrim, run.count / 2), suffixMean >= threshold else { return run }
            return suffix
        }

        // Try starting from each candidate matching the first meaningful token (plus cursor 0 fallback)
        // and pick the temporally coherent run with the most matches, breaking ties by proximity to expectedStart.
        var startIndices: [Int] = [candidates.startIndex]
        if let firstTokenIdx = lineTokens.firstIndex(where: { !$0.normalized.isEmpty }) {
            let firstNorm = lineTokens[firstTokenIdx].normalized
            let firstIsPlain = !tokenInParens[firstTokenIdx]
            for idx in candidates.indices where idx > candidates.startIndex && tokensMatch(firstNorm, candidates[idx].normalized) {
                if firstIsPlain, candidateInParens[idx - candidates.startIndex] { continue }
                startIndices.append(idx)
            }
        }

        var bestMatches: [TokenMatch] = []
        var bestDistance = Double.greatestFiniteMagnitude

        for startIdx in startIndices {
            let run = trimmedWeakLeadingOutliers(in: scan(startingAt: startIdx))
            guard !run.isEmpty else { continue }
            let distance = abs((run.first?.word.startTime ?? expectedStart) - expectedStart)
            if run.count > bestMatches.count || (run.count == bestMatches.count && distance < bestDistance) {
                bestMatches = run
                bestDistance = distance
            }
        }

        return bestMatches
    }

    private static func parenthesizedMask(in texts: some Sequence<String>) -> [Bool] {
        var depth = 0
        return texts.map { text in
            let wasInside = depth > 0
            var opens = false
            for ch in text {
                if ch == "(" {
                    depth += 1
                    opens = true
                } else if ch == ")" {
                    depth = max(0, depth - 1)
                }
            }
            return wasInside || opens
        }
    }

    static func tokensMatch(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        if lhs.count >= 4 && rhs.count >= 4 {
            if lhs.hasPrefix(rhs) || rhs.hasPrefix(lhs) {
                return true
            }
        }
        return false
    }

    private static func interpolateWordTimestamps(
        tokens: [DisplayToken],
        matches: [Int: RecognizedAudioWord],
        fallbackSpan: ClosedRange<Double>,
        minStart: Double = 0.0,
        splitsSyllables: Bool,
        backingTokenIndices: Set<Int> = []
    ) -> [WordTimestamp] {
        guard !tokens.isEmpty else { return [] }
        let anchorIndices = matches.keys.sorted()
        guard let firstAnchor = anchorIndices.first, let lastAnchor = anchorIndices.last else {
            return []
        }

        let avgWordDur: Double = {
            let durs = matches.values.map { max(0.08, $0.duration) }
            return durs.reduce(0, +) / Double(max(1, durs.count))
        }()

        var starts = Array(repeating: fallbackSpan.lowerBound, count: tokens.count)
        var ends = Array(repeating: fallbackSpan.upperBound, count: tokens.count)

        for idx in anchorIndices {
            if let word = matches[idx] {
                starts[idx] = word.startTime
                ends[idx] = word.endTime
            }
        }

        // Fill leading unmatched tokens before firstAnchor.
        if firstAnchor > 0 {
            let anchorStart = starts[firstAnchor]
            let step = max(0.08, min(0.35, avgWordDur))
            for i in 0..<firstAnchor {
                let offsetFromAnchor = Double(firstAnchor - i) * step
                starts[i] = max(minStart, anchorStart - offsetFromAnchor)
                ends[i] = max(starts[i], anchorStart - Double(firstAnchor - i - 1) * step)
            }
        }

        // Fill gaps between consecutive anchors without pushing words past the following anchor.
        for pairIdx in 0..<max(0, anchorIndices.count - 1) {
            let left = anchorIndices[pairIdx]
            let right = anchorIndices[pairIdx + 1]
            let gapCount = right - left - 1
            guard gapCount > 0 else { continue }
            let gapEnd = starts[right]
            let gapStart = min(ends[left], gapEnd)
            let step = (gapEnd - gapStart) / Double(gapCount)
            for offset in 1...gapCount {
                let idx = left + offset
                starts[idx] = gapStart + Double(offset - 1) * step
                ends[idx] = gapStart + Double(offset) * step
            }
        }

        // Fill trailing unmatched tokens after lastAnchor.
        if lastAnchor < tokens.count - 1 {
            let anchorEnd = ends[lastAnchor]
            let trailingCount = tokens.count - 1 - lastAnchor
            let step = max(0.08, min(0.35, avgWordDur))
            let trailingRange = (lastAnchor + 1)..<tokens.count
            let isTrailingBacking = trailingRange.contains { backingTokenIndices.contains($0) }
            if isTrailingBacking {
                // Inline backing vocals were stripped from CTC alignment, so the last lead word often
                // absorbs their tail energy. Place them proportionally inside the line span instead of
                // appending after `anchorEnd` where the next line's boundary crushes them to 0s.
                let lineStart = starts[0]
                let leadCharCount = tokens[0...lastAnchor].reduce(0) { $0 + $1.display.count }
                let totalCharCount = max(1, tokens.reduce(0) { $0 + $1.display.count })
                let fracStart = Double(leadCharCount) / Double(totalCharCount)
                let lastSylStart = matches[lastAnchor]?.syllables?.last?.startTime
                let lastAnchorMinEnd = max(
                    starts[lastAnchor] + min(0.25, avgWordDur),
                    lastSylStart.map { $0 + 0.12 } ?? 0
                )
                let minBackingRoom = Double(trailingCount) * 0.12
                let proportionalInAnchor = lineStart + max(0.2, anchorEnd - lineStart) * fracStart
                let backingEnd: Double = if anchorEnd - max(proportionalInAnchor, lastAnchorMinEnd) >= minBackingRoom {
                    anchorEnd
                } else {
                    max(anchorEnd, min(fallbackSpan.upperBound, anchorEnd + Double(trailingCount) * step))
                }
                let proportionalStart = lineStart + max(0.2, backingEnd - lineStart) * fracStart
                let availableAfterLastAnchor = max(0.0, backingEnd - starts[lastAnchor])
                let minStartForLead = min(lastAnchorMinEnd, starts[lastAnchor] + availableAfterLastAnchor * 0.5)
                let backingStart = min(
                    max(starts[lastAnchor] + min(0.05, availableAfterLastAnchor * 0.5), backingEnd - 0.05),
                    max(proportionalStart, minStartForLead)
                )
                let span = max(0.05 * Double(trailingCount), backingEnd - backingStart)
                let backingStep = span / Double(trailingCount)
                for offset in 1...trailingCount {
                    let idx = lastAnchor + offset
                    starts[idx] = backingStart + Double(offset - 1) * backingStep
                    ends[idx] = backingStart + Double(offset) * backingStep
                }
            } else {
                for offset in 1...trailingCount {
                    let idx = lastAnchor + offset
                    starts[idx] = anchorEnd + Double(offset - 1) * step
                    ends[idx] = anchorEnd + Double(offset) * step
                }
            }
        }

        return tokens.enumerated().flatMap { idx, token in
            let s = starts[idx]
            let rawDur = max(0, ends[idx] - s)
            let dur: Double
            if idx + 1 < tokens.count {
                let available = max(0, starts[idx + 1] - s)
                dur = min(max(0.05, rawDur), available)
            } else {
                dur = max(0.05, rawDur)
            }
            if splitsSyllables, let syllables = matches[idx]?.syllables,
               let split = syllableTimestamps(syllables, display: token.display, start: s, end: s + dur) {
                return split
            }
            return [WordTimestamp(timestamp: s, duration: dur, text: token.display)]
        }
    }

    /// A word's syllables kept inside its `start...end`, the last one carrying the token's trailing text;
    /// nil when the syllables don't spell the start of `display`.
    private static func syllableTimestamps(
        _ syllables: [RecognizedAudioWord.Syllable],
        display: String,
        start: Double,
        end: Double
    ) -> [WordTimestamp]? {
        let spelled = syllables.map(\.text).joined()
        guard syllables.count > 1, display.hasPrefix(spelled) else { return nil }
        var starts = [start]
        for syllable in syllables.dropFirst() {
            starts.append(min(end, max(starts[starts.count - 1], syllable.startTime)))
        }
        let trailing = String(display.dropFirst(spelled.count))
        return syllables.indices.map { index in
            let isLast = index == syllables.count - 1
            let syllableEnd = isLast ? end : starts[index + 1]
            return WordTimestamp(
                timestamp: starts[index],
                duration: syllableEnd - starts[index],
                text: syllables[index].text + (isLast ? trailing : "")
            )
        }
    }

    /// A line's timed words grouped into the tokens `tokenizeLine` splits its text into, so the
    /// syllables of one word come back together; nil when the words don't spell those tokens.
    static func tokenGroups(of line: LyricLine) -> [[WordTimestamp]]? {
        tokenGroups(of: line, tokens: tokenizeLine(line.text))
    }

    private static func tokenGroups(of line: LyricLine, tokens: [DisplayToken]) -> [[WordTimestamp]]? {
        var groups: [[WordTimestamp]] = []
        var index = 0
        for token in tokens {
            var group: [WordTimestamp] = []
            var spelled = ""
            while index < line.words.count, spelled != token.display {
                spelled += line.words[index].text
                guard token.display.hasPrefix(spelled) else { return nil }
                group.append(line.words[index])
                index += 1
            }
            guard spelled == token.display else { return nil }
            groups.append(group)
        }
        return index == line.words.count ? groups : nil
    }

    /// Timed lead words for audio anchors and confidence checks. Backing vocals keep their display timings.
    static func leadTokenGroups(of line: LyricLine) -> [[WordTimestamp]] {
        guard !ForcedAlignmentText.isStructuralTag(line.text) else { return [] }
        let groups = tokenGroups(of: line) ?? line.words.map { [$0] }
        guard line.text.contains("(") else { return groups }
        let displays = groups.map { $0.map(\.text).joined() }
        let lead = ForcedAlignmentText.leadDisplays(in: displays)
        return groups.indices.compactMap { index in
            ForcedAlignmentText.containsLead(displays[index], withBackingVocalsRemoved: lead[index]) ? groups[index] : nil
        }
    }

    static let identicalWordDurationTolerance = 0.005
    static let maxTrustworthyIntraLineGap = 2.5
    static let nextLineOverlapTolerance = 0.05
    static let defaultLockedStartTolerance = 0.25
    static let defaultTrackOffsetTolerance = 0.20
    static let minLockedLinesForTrackOffset = 4

    /// True when a provider word-timed line shows corruption signs: invalid/non-monotonic times,
    /// a run of >=2 consecutive words with identical durations spanning most of the line,
    /// an intra-line gap >= `maxTrustworthyIntraLineGap` (2.5 s), or words running past `nextLineTimestamp`.
    static func hasCorruptedWordTiming(_ line: LyricLine, nextLineTimestamp: Double?) -> Bool {
        guard !line.words.isEmpty else { return false }
        for word in line.words {
            let dur = word.duration ?? 0
            if !word.timestamp.isFinite || word.timestamp < 0 || !dur.isFinite || dur < 0 {
                return true
            }
        }
        for (prev, next) in zip(line.words, line.words.dropFirst()) {
            if next.timestamp < prev.timestamp { return true }
            let prevEnd = prev.timestamp + (prev.duration ?? 0)
            if next.timestamp - prevEnd >= maxTrustworthyIntraLineGap { return true }
        }
        if line.words.count >= 2 {
            let durations = line.words.compactMap(\.duration)
            if durations.count == line.words.count {
                var run = 1
                var maxRun = 1
                for idx in 1..<durations.count {
                    if durations[idx] > 0,
                       abs(durations[idx] - durations[idx - 1]) <= identicalWordDurationTolerance {
                        run += 1
                        maxRun = max(maxRun, run)
                    } else {
                        run = 1
                    }
                }
                if maxRun >= 3, maxRun * 2 > line.words.count {
                    return true
                }
            }
        }
        if let nextLineTimestamp,
           let last = line.words.last,
           last.timestamp + (last.duration ?? 0) > nextLineTimestamp + nextLineOverlapTolerance {
            return true
        }
        return false
    }

    /// Keeps provider timing on word-timed lines that look trustworthy, replacing corrupted lines,
    /// locked lines disagreeing by more than `lockedStartTolerance`, and (when `minLockedLinesForTrackOffset`
    /// locked lines show a median offset beyond `trackOffsetTolerance`) globally offset-shifted lines.
    /// Gives each unaligned line without its own duration the time the song's aligned lines take to sing
    /// as many characters, when that ends its sweep sooner than the default share of the gap to the next row.
    /// With an envelope, the sweep still runs until the voice band last drops, so a held note keeps its time.
    /// Where between the quiet and loud ends of the voice band a frame counts as a held note; the mix keeps
    /// the band busy between lines, so only a level close to the loud end is trusted.
    static let heldVoiceShare = 0.9

    static func pacingUnalignedLines(_ lines: [LyricLine], matchedLineIDs: Set<Int>, envelope: VocalEnvelope? = nil) -> [LyricLine] {
        let isLyric: (LyricLine) -> Bool = { !isEmptyLine($0) && !ForcedAlignmentText.isStructuralTag($0.text) }
        let paces: [Double] = lines.compactMap { line in
            guard matchedLineIDs.contains(line.id), isLyric(line),
                  let first = line.words.first, let last = line.words.last
            else { return nil }
            let span = last.timestamp + (last.duration ?? 0) - first.timestamp
            return span > 0 ? span / Double(line.text.count) : nil
        }
        // A pace needs a few aligned lines, or one odd line would set it.
        guard paces.count >= 3, let pace = LyricsForcedAligner.median(paces) else { return lines }
        let voiceThreshold = envelope?.percentiles(0.1, 0.9).map { $0.0 + Float(heldVoiceShare) * ($0.1 - $0.0) }
        return lines.enumerated().map { idx, line in
            guard !matchedLineIDs.contains(line.id), line.words.isEmpty, line.duration == nil, isLyric(line),
                  idx + 1 < lines.count
            else { return line }
            let next = lines[idx + 1].timestamp
            let usual = LyricsState.effectiveLineDuration(line: line, nextTimestamp: next)
            var sung = pace * Double(line.text.count)
            if let envelope, let voiceThreshold {
                guard let voiced = lastVoicedTime(in: envelope, from: line.timestamp + sung, to: line.timestamp + usual, threshold: voiceThreshold)
                else { return line }
                sung = max(sung, voiced - line.timestamp)
            }
            guard sung < usual else { return line }
            return LyricLine(
                id: line.id, timestamp: line.timestamp, duration: sung, text: line.text,
                words: line.words, vocalRole: line.vocalRole, parentLineId: line.parentLineId
            )
        }
    }

    /// The end of the last voice-band frame at or above `threshold` in `[from, to]`, `from` when there is none,
    /// or nil when the envelope doesn't cover the range.
    private static func lastVoicedTime(in envelope: VocalEnvelope, from: Double, to: Double, threshold: Float) -> Double? {
        guard from < to, let segment = envelope.segment(covering: from...to) else { return from < to ? nil : from }
        let low = max(0, segment.frame(at: from))
        let high = min(segment.levels.count - 1, segment.frame(at: to))
        guard low <= high else { return nil }
        guard let frame = (low...high).last(where: { segment.levels[$0] >= threshold }) else { return from }
        return segment.time(ofFrame: frame + 1)
    }

    static func preservingTrustworthyProviderTimings(
        in lines: [LyricLine],
        sourceLines: [LyricLine],
        matchedLineIDs: Set<Int>,
        lockedLineIDs: Set<Int>,
        medianOffset: Double? = nil,
        lockedStartTolerance: Double? = defaultLockedStartTolerance,
        trackOffsetTolerance: Double? = defaultTrackOffsetTolerance
    ) -> [LyricLine] {
        guard sourceLines.contains(where: { $0.words.count > 1 }) else { return lines }
        let sourceByID = Dictionary(uniqueKeysWithValues: sourceLines.map { ($0.id, $0) })
        var nextNonEmptySourceTimestamp: [Double?] = Array(repeating: nil, count: lines.count)
        var upcomingByRole: [VocalRole: Double] = [:]
        for idx in lines.indices.reversed() {
            let source = sourceByID[lines[idx].id] ?? lines[idx]
            let role = source.effectiveVocalRole
            nextNonEmptySourceTimestamp[idx] = upcomingByRole[role]
            if !isEmptyLine(source), !ForcedAlignmentText.isStructuralTag(source.text) {
                upcomingByRole[role] = source.timestamp
            }
        }

        let corruptedByID: [Int: Bool] = Dictionary(uniqueKeysWithValues: lines.indices.compactMap { idx in
            let line = lines[idx]
            guard let source = sourceByID[line.id], !source.words.isEmpty else { return nil }
            return (line.id, hasCorruptedWordTiming(source, nextLineTimestamp: nextNonEmptySourceTimestamp[idx]))
        })
        let lockedDiffs: [Double] = lines.compactMap { line in
            guard lockedLineIDs.contains(line.id),
                  matchedLineIDs.contains(line.id),
                  let source = sourceByID[line.id],
                  !source.words.isEmpty,
                  corruptedByID[line.id] != true
            else { return nil }
            return (line.words.first?.timestamp ?? line.timestamp) - (source.words.first?.timestamp ?? source.timestamp)
        }
        let lockedMedianOffset = LyricsForcedAligner.median(lockedDiffs)
        let hasTrackOffset: Bool = if let trackOffsetTolerance,
                                      lockedDiffs.count >= minLockedLinesForTrackOffset,
                                      let lockedMedianOffset {
            abs(lockedMedianOffset) > trackOffsetTolerance
        } else {
            false
        }
        let fallbackShift = hasTrackOffset ? (medianOffset ?? lockedMedianOffset) : nil

        var nextLockedAfter: [(timestamp: Double, minGap: Double)?] = Array(repeating: nil, count: lines.count)
        var nextLockedByRole: [VocalRole: (timestamp: Double, nonEmptySteps: Int)] = [:]
        for idx in lines.indices.reversed() {
            let line = lines[idx]
            let role = line.effectiveVocalRole
            let isNonEmpty = !isEmptyLine(line) && !ForcedAlignmentText.isStructuralTag(line.text)
            if let locked = nextLockedByRole[role] {
                nextLockedAfter[idx] = (locked.timestamp, isNonEmpty ? Double(locked.nonEmptySteps) * 0.15 : 0)
            }
            if isNonEmpty {
                if lockedLineIDs.contains(line.id) {
                    nextLockedByRole[role] = (line.timestamp, 1)
                } else if var locked = nextLockedByRole[role] {
                    locked.nonEmptySteps += 1
                    nextLockedByRole[role] = locked
                }
            }
        }

        var output: [LyricLine] = []
        output.reserveCapacity(lines.count)
        var keptSourceIDs = Set<Int>()
        var prevNonEmptyTimestampByRole: [VocalRole: Double] = [:]
        var prevTimestampByRole: [VocalRole: Double] = [:]

        func reconcilePreviousBoundaryIfNeeded(before targetStart: Double, isNonEmpty: Bool, role: VocalRole) {
            guard isNonEmpty,
                  let prevNonEmpty = output.last(where: {
                      !isEmptyLine($0) && !ForcedAlignmentText.isStructuralTag($0.text) && $0.effectiveVocalRole == role
                  })
            else { return }
            let prevEnd = max(
                prevNonEmpty.duration.map { prevNonEmpty.timestamp + $0 } ?? prevNonEmpty.timestamp,
                prevNonEmpty.words.last.map { $0.timestamp + ($0.duration ?? 0) } ?? prevNonEmpty.timestamp
            )
            // Keep existing untouched spans between kept lines unless the preceding tail actually overlaps this successor.
            if !keptSourceIDs.contains(prevNonEmpty.id) || prevEnd > targetStart {
                reconcilePrecedingBoundary(
                    in: &output,
                    before: output.count,
                    targetStart: targetStart,
                    ignoringStructuralTags: true,
                    matchingRole: role
                )
            }
        }

        for (idx, line) in lines.enumerated() {
            let role = line.effectiveVocalRole
            let prevNonEmptyTimestamp = prevNonEmptyTimestampByRole[role]
            let prevTimestamp = prevTimestampByRole[role]
            guard let source = sourceByID[line.id], !source.words.isEmpty else {
                var emitted = line
                if let prevTimestamp, emitted.timestamp < prevTimestamp {
                    emitted = shifted(emitted, to: prevTimestamp)
                }
                let isNonEmpty = !isEmptyLine(emitted) && !ForcedAlignmentText.isStructuralTag(emitted.text)
                reconcilePreviousBoundaryIfNeeded(before: emitted.timestamp, isNonEmpty: isNonEmpty, role: role)
                output.append(emitted)
                prevTimestampByRole[role] = emitted.timestamp
                if isNonEmpty {
                    prevNonEmptyTimestampByRole[role] = emitted.timestamp
                }
                continue
            }

            let corrupted = corruptedByID[line.id] == true
            let matched = matchedLineIDs.contains(line.id)
            let lockedDisagrees: Bool = if let tolerance = lockedStartTolerance,
                                           lockedLineIDs.contains(line.id),
                                           matched {
                abs((line.words.first?.timestamp ?? line.timestamp) - (source.words.first?.timestamp ?? source.timestamp)) > tolerance
            } else {
                false
            }
            let fitsAfterPrevious = (prevNonEmptyTimestamp.map { source.timestamp >= $0 + 0.15 } ?? true)
                && (prevTimestamp.map { source.timestamp >= $0 } ?? true)
            let fitsBeforeNextLocked = nextLockedAfter[idx].map { source.timestamp + $0.minGap < $0.timestamp } ?? true

            if !corrupted, !lockedDisagrees, !(hasTrackOffset && (matched || fallbackShift != nil)), fitsAfterPrevious, fitsBeforeNextLocked {
                let isNonEmpty = !isEmptyLine(source) && !ForcedAlignmentText.isStructuralTag(source.text)
                reconcilePreviousBoundaryIfNeeded(before: source.timestamp, isNonEmpty: isNonEmpty, role: role)
                output.append(source)
                keptSourceIDs.insert(source.id)
                prevTimestampByRole[role] = source.timestamp
                if isNonEmpty {
                    prevNonEmptyTimestampByRole[role] = source.timestamp
                }
            } else {
                var candidate = line
                if !matched, !corrupted, let fallbackShift {
                    let target = max(0, source.timestamp + fallbackShift)
                    candidate = shifted(source, to: target)
                }
                let isNonEmpty = !isEmptyLine(candidate) && !ForcedAlignmentText.isStructuralTag(candidate.text)
                let minAllowed = max(prevTimestamp ?? 0, isNonEmpty ? (prevNonEmptyTimestamp.map { $0 + 0.15 } ?? 0) : 0)
                let emitted = candidate.timestamp < minAllowed ? shifted(candidate, to: minAllowed) : candidate
                reconcilePreviousBoundaryIfNeeded(before: emitted.timestamp, isNonEmpty: isNonEmpty, role: role)
                output.append(emitted)
                prevTimestampByRole[role] = emitted.timestamp
                if isNonEmpty {
                    prevNonEmptyTimestampByRole[role] = emitted.timestamp
                }
            }
        }
        return output
    }

    /// An unlocked line whose guessed start strays further than the providers' own agreement
    /// (`LyricsFetcher.corroborationTolerance`) from a provider start that a second provider corroborates,
    /// shifted by the track offset its locked lines establish, returns to that start with its guessed word
    /// spacing: two agreeing providers outweigh a guess the aligner could not lock. Unlocked guesses never
    /// set the offset, since they can share one error.
    static func anchoringUnlockedGuesses(
        in lines: [LyricLine],
        sourceLines: [LyricLine],
        matchedLineIDs: Set<Int>,
        lockedLineIDs: Set<Int>
    ) -> [LyricLine] {
        guard sourceLines.contains(where: \.timingCorroborated) else { return lines }
        let sourceByID = Dictionary(sourceLines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func offset(_ line: LyricLine) -> Double? {
            guard matchedLineIDs.contains(line.id), let source = sourceByID[line.id], source.words.isEmpty else { return nil }
            return (line.words.first?.timestamp ?? line.timestamp) - source.timestamp
        }
        let lockedOffsets = lines.filter { lockedLineIDs.contains($0.id) }.compactMap(offset)
        let trackOffset = lockedOffsets.count >= minLockedLinesForTrackOffset
            ? LyricsForcedAligner.median(lockedOffsets) ?? 0 : 0
        var output = lines
        for idx in output.indices {
            let line = output[idx]
            guard !lockedLineIDs.contains(line.id), !line.words.isEmpty,
                  let source = sourceByID[line.id], source.timingCorroborated,
                  let lineOffset = offset(line),
                  abs(lineOffset - trackOffset) > LyricsFetcher.corroborationTolerance
            else { continue }
            let target = max(0, source.timestamp + trackOffset)
            let previousStart = idx > 0 ? output[idx - 1].timestamp : -Double.infinity
            let nextStart = idx + 1 < output.count ? output[idx + 1].timestamp : Double.infinity
            guard target > previousStart, target < nextStart else { continue }
            let start = line.words.first?.timestamp ?? line.timestamp
            output[idx] = shifted(line, to: line.timestamp + target - start)
            reconcilePrecedingBoundary(
                in: &output, before: idx, targetStart: target, ignoringStructuralTags: true, matchingRole: line.effectiveVocalRole
            )
        }
        return output
    }

    private static func shifted(_ line: LyricLine, to targetTimestamp: Double) -> LyricLine {
        let delta = targetTimestamp - line.timestamp
        guard abs(delta) >= 1e-6 else { return line }
        let words = line.words.map {
            WordTimestamp(timestamp: max(0, $0.timestamp + delta), duration: $0.duration, text: $0.text, vocalRole: $0.vocalRole)
        }
        return LyricLine(
            id: line.id,
            timestamp: targetTimestamp,
            duration: line.duration,
            text: line.text,
            words: words,
            vocalRole: line.vocalRole,
            parentLineId: line.parentLineId
        )
    }
}
