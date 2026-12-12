import CryptoKit
import Foundation

enum TranslationLanguage: String, CaseIterable, Identifiable, Sendable {
    case english = "en"
    case indonesian = "id"
    case japanese = "ja"
    case korean = "ko"
    case chinese = "zh-CN"
    case spanish = "es"
    case french = "fr"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .english: return "English"
        case .indonesian: return "Indonesian"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .chinese: return "Chinese (Simplified)"
        case .spanish: return "Spanish"
        case .french: return "French"
        }
    }
}

enum LyricsTranslationParser {
    /// Extracts the joined translated text from Google Translate's `translate_a/single` JSON payload.
    static func parseTranslatedText(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let sentences = root.first as? [Any]
        else { return nil }

        var output = ""
        for entry in sentences {
            if let pair = entry as? [Any], let segment = pair.first as? String {
                output += segment
            }
        }
        return output.isEmpty ? nil : output
    }

    /// Maps translated lines back onto the original `LyricLine` timestamps while keeping empty/instrumental lines intact.
    static func applyTranslatedLines(_ translatedTexts: [String], to original: [LyricLine]) -> [LyricLine] {
        guard translatedTexts.count == original.count else { return original }
        return zip(original, translatedTexts).map { line, translated in
            let cleaned = translated.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return line }
            // Translated word boundaries differ from source word timestamps, so clear word-level timing
            // and let KaraokeLineView sweep smoothly across the translated line duration.
            return LyricLine(
                id: line.id,
                timestamp: line.timestamp,
                duration: line.duration,
                text: cleaned,
                words: [],
                vocalRole: line.vocalRole,
                parentLineId: line.parentLineId
            )
        }
    }
}

actor LyricsTranslator {
    typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// Reports the bundle version like LyricsFetcher instead of the stale BarTune/0.2 constant.
    private static let userAgent: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return "BarTune/\(version) (macOS)"
    }()

    private let diskCache: LyricsDiskCache
    private let dataLoader: DataLoader
    private var memoryCache: LRUMemoryCache<[LyricLine]>
    private var inFlight: [String: Task<[LyricLine], Never>] = [:]
    private var activeWaiters: [String: Set<Int>] = [:]
    private var nextWaiterId = 0

    init(
        diskCache: LyricsDiskCache = .default,
        memoryCapacity: Int = LRUMemoryCache<[LyricLine]>.defaultCapacity,
        dataLoader: @escaping DataLoader = { try await URLSession.shared.data(for: $0) }
    ) {
        self.diskCache = diskCache
        self.dataLoader = dataLoader
        memoryCache = LRUMemoryCache(capacity: memoryCapacity)
    }

    func clearCache() {
        memoryCache.removeAll()
    }

    /// Drops a track's translations, or a single translation row's key; `nil` clears everything.
    func invalidateMemoryCache(trackId: String?) {
        guard let trackId else {
            memoryCache.removeAll()
            return
        }
        memoryCache.removeAll { $0 == trackId || $0.hasPrefix("\(trackId):tr:") }
    }

    /// Keys on line IDs and source text, not timing, so realigned lines reuse the translation but edited text does not.
    static func cacheKey(trackId: String, targetLanguage: TranslationLanguage, lines: [LyricLine]) -> String {
        let source = lines.map { "\($0.id)\u{1F}\($0.text)" }.joined(separator: "\u{1E}")
        let digest = SHA256.hash(data: Data(source.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(trackId):tr:\(targetLanguage.rawValue):\(digest)"
    }

    /// Extracts the owning song `trackId` from a translation cache key (`<trackId>:tr:<lang>:<16-hex>`).
    static func sourceTrackId(fromCacheKey key: String) -> String? {
        for language in TranslationLanguage.allCases {
            let marker = ":tr:\(language.rawValue):"
            guard let markerRange = key.range(of: marker, options: .backwards) else { continue }
            let digest = key[markerRange.upperBound...]
            guard digest.count == 16, digest.allSatisfy(\.isHexDigit) else { continue }
            return String(key[..<markerRange.lowerBound])
        }
        return nil
    }

    func translate(
        lines: [LyricLine],
        trackId: String,
        targetLanguage: TranslationLanguage
    ) async -> [LyricLine] {
        guard !lines.isEmpty else { return [] }
        let cacheKey = Self.cacheKey(trackId: trackId, targetLanguage: targetLanguage, lines: lines)

        if let mem = memoryCache[cacheKey] {
            return mem
        }
        let task: Task<[LyricLine], Never>
        if let existing = inFlight[cacheKey], !existing.isCancelled {
            task = existing
        } else {
            task = Task { [weak self] () -> [LyricLine] in
                guard let self else { return lines }
                return await self.performTranslate(lines: lines, cacheKey: cacheKey, targetLanguage: targetLanguage)
            }
            inFlight[cacheKey] = task
        }

        // The shared worker is cancelled once every caller waiting on it has been cancelled.
        let waiterId = nextWaiterId
        nextWaiterId += 1
        activeWaiters[cacheKey, default: []].insert(waiterId)
        defer {
            activeWaiters[cacheKey]?.remove(waiterId)
            if activeWaiters[cacheKey]?.isEmpty ?? true {
                activeWaiters.removeValue(forKey: cacheKey)
                if inFlight[cacheKey] == task {
                    inFlight.removeValue(forKey: cacheKey)
                }
            }
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.waiterCancelled(waiterId, cacheKey: cacheKey, task: task) }
        }
    }

    private func waiterCancelled(_ waiterId: Int, cacheKey: String, task: Task<[LyricLine], Never>) {
        guard inFlight[cacheKey] == task else { return }
        activeWaiters[cacheKey]?.remove(waiterId)
        if activeWaiters[cacheKey]?.isEmpty ?? true {
            task.cancel()
        }
    }

    private func performTranslate(
        lines: [LyricLine],
        cacheKey: String,
        targetLanguage: TranslationLanguage
    ) async -> [LyricLine] {
        if let mem = memoryCache[cacheKey] {
            return mem
        }
        if let disk = diskCache.load(trackId: cacheKey) {
            memoryCache[cacheKey] = disk
            return disk
        }

        // Batch lines in chunks of 25 to stay well within URL query limits, with bounded concurrency.
        let chunkSize = 25
        let chunks: [(index: Int, lines: [LyricLine])] = stride(from: 0, to: lines.count, by: chunkSize)
            .enumerated()
            .map { index, start in
                let end = min(start + chunkSize, lines.count)
                return (index: index, lines: Array(lines[start..<end]))
            }
        var translatedByChunk = [[LyricLine]?](repeating: nil, count: chunks.count)
        var allBatchesSucceeded = true
        let maxConcurrency = 4

        await withTaskGroup(of: (Int, [LyricLine]?).self) { group in
            var nextChunk = 0
            func enqueue(_ item: (index: Int, lines: [LyricLine])) {
                let chunkTexts = item.lines.map { line -> String in
                    let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? "♪" : trimmed.replacingOccurrences(of: "\n", with: " ")
                }
                group.addTask {
                    guard !Task.isCancelled,
                          let translatedChunk = await self.translateBatch(chunkTexts, to: targetLanguage),
                          translatedChunk.count == item.lines.count
                    else { return (item.index, nil) }
                    return (item.index, LyricsTranslationParser.applyTranslatedLines(translatedChunk, to: item.lines))
                }
            }

            while nextChunk < min(maxConcurrency, chunks.count) {
                enqueue(chunks[nextChunk])
                nextChunk += 1
            }

            for await (idx, translated) in group {
                translatedByChunk[idx] = translated
                if translated == nil {
                    allBatchesSucceeded = false
                }
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if nextChunk < chunks.count {
                    enqueue(chunks[nextChunk])
                    nextChunk += 1
                }
            }
        }

        if Task.isCancelled {
            return lines
        }

        var resultLines: [LyricLine] = []
        resultLines.reserveCapacity(lines.count)
        for (idx, chunk) in chunks.enumerated() {
            if let translated = translatedByChunk[idx] {
                resultLines.append(contentsOf: translated)
            } else {
                allBatchesSucceeded = false
                resultLines.append(contentsOf: chunk.lines)
            }
        }

        if allBatchesSucceeded, !Task.isCancelled, resultLines != lines {
            memoryCache[cacheKey] = resultLines
            diskCache.save(trackId: cacheKey, lines: resultLines, maxEntriesOverride: LyricsDiskCache.configuredMaxEntries())
        }
        return resultLines
    }

    private func translateBatch(_ texts: [String], to target: TranslationLanguage) async -> [String]? {
        let joined = texts.joined(separator: "\n")
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        components?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: target.rawValue),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: joined),
        ]
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await dataLoader(request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            guard let translated = LyricsTranslationParser.parseTranslatedText(from: data) else {
                return nil
            }
            let split = translated.components(separatedBy: "\n")
            return split.count == texts.count ? split : nil
        } catch {
            return nil
        }
    }
}
