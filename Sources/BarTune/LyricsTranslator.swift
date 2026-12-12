import CryptoKit
import Foundation
import NaturalLanguage
import os
#if canImport(Translation) && compiler(>=6.2)
    import Translation
#endif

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
    /// Translates a batch on the Mac; `nil` (or a throw) means unavailable, so the batch goes to Google Translate.
    typealias OnDeviceTranslator = @Sendable ([String], TranslationLanguage) async throws -> [String]?

    /// Which route (on-device or Google) translated each batch.
    private static let logger = Logger(subsystem: "com.arya.BarTune", category: "translation")

    private static let userAgent: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return "BarTune/\(version) (macOS)"
    }()

    /// Apple's Translation framework on macOS 26+, only for language pairs already downloaded to the Mac.
    static let appleOnDeviceTranslator: OnDeviceTranslator = { texts, target in
        #if canImport(Translation) && compiler(>=6.2)
            if #available(macOS 26.0, *) {
                return try await AppleOnDeviceTranslation.translate(texts, to: target)
            }
        #endif
        return nil
    }

    /// Confidence a batch's language detection must reach for its language to pick an on-device pair.
    private static let onDeviceDetectionConfidenceFloor: Double = 0.5

    /// Chooses the on-device source language for a batch; `nil` sends the batch to Google Translate.
    /// The detection must clear the confidence floor and its language code must differ from the
    /// target's, so a zh-Hant passage with a zh-CN target stays on Google.
    static func onDeviceSource(for texts: [String], target: TranslationLanguage) -> Locale.Language? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(texts.joined(separator: "\n"))
        guard let hypothesis = recognizer.languageHypotheses(withMaximum: 1).max(by: { $0.value < $1.value }),
              hypothesis.value >= onDeviceDetectionConfidenceFloor
        else { return nil }
        let source = Locale.Language(identifier: hypothesis.key.rawValue)
        let targetLanguage = Locale.Language(identifier: target.rawValue)
        // Same-language batches keep today's Google behaviour rather than returning the source unchanged.
        guard source.languageCode != targetLanguage.languageCode else { return nil }
        Self.logger.debug(
            "On-device translation source \(source.languageCode?.identifier ?? "?", privacy: .public) for target \(target.rawValue, privacy: .public)"
        )
        return source
    }

    private let diskCache: LyricsDiskCache
    private let dataLoader: DataLoader
    /// Readable outside the actor so a test can check the app wires on-device translation.
    nonisolated let onDeviceTranslator: OnDeviceTranslator?
    private var memoryCache: LRUMemoryCache<[LyricLine]>
    private var inFlight: [String: Task<[LyricLine], Never>] = [:]
    private var activeWaiters: [String: Set<Int>] = [:]
    private var nextWaiterId = 0

    init(
        diskCache: LyricsDiskCache = .default,
        memoryCapacity: Int = LRUMemoryCache<[LyricLine]>.defaultCapacity,
        onDeviceTranslator: OnDeviceTranslator? = nil,
        dataLoader: @escaping DataLoader = { try await URLSession.shared.data(for: $0) }
    ) {
        self.diskCache = diskCache
        self.onDeviceTranslator = onDeviceTranslator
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
        targetLanguage: TranslationLanguage,
        onPartialResults: (@Sendable ([LyricLine]) -> Void)? = nil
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
                return await self.performTranslate(
                    lines: lines,
                    cacheKey: cacheKey,
                    targetLanguage: targetLanguage,
                    onPartialResults: onPartialResults
                )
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
        targetLanguage: TranslationLanguage,
        onPartialResults: (@Sendable ([LyricLine]) -> Void)?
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
        // The system translation service handles on-device sessions one at a time (measured),
        // so concurrency only helps the Google-only path; wired on-device runs batches in order.
        let maxConcurrency = onDeviceTranslator == nil ? 4 : 1

        func assembledResult() -> [LyricLine] {
            var resultLines: [LyricLine] = []
            resultLines.reserveCapacity(lines.count)
            for (idx, chunk) in chunks.enumerated() {
                resultLines.append(contentsOf: translatedByChunk[idx] ?? chunk.lines)
            }
            return resultLines
        }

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
                if !Task.isCancelled {
                    onPartialResults?(assembledResult())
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

        let resultLines = assembledResult()

        if allBatchesSucceeded, !Task.isCancelled, resultLines != lines {
            memoryCache[cacheKey] = resultLines
            diskCache.save(trackId: cacheKey, lines: resultLines, maxEntriesOverride: LyricsDiskCache.configuredMaxEntries())
        }
        return resultLines
    }

    private func translateBatch(_ texts: [String], to target: TranslationLanguage) async -> [String]? {
        var onDeviceError: Error?
        var onDeviceResult: [String]?
        do {
            onDeviceResult = try await onDeviceTranslator?(texts, target)
        } catch {
            onDeviceError = error
        }
        if let onDeviceResult, onDeviceResult.count == texts.count {
            Self.logger.debug("Translation route: on-device (\(texts.count, format: .decimal) lines)")
            return onDeviceResult
        }
        if Task.isCancelled {
            return nil
        }
        let onDeviceReason = onDeviceError?.localizedDescription ?? "unavailable"
        Self.logger.debug(
            "Translation route: Google (\(texts.count, format: .decimal) lines; on-device \(onDeviceReason, privacy: .public))"
        )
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

#if canImport(Translation) && compiler(>=6.2)
    @available(macOS 26.0, *)
    private enum AppleOnDeviceTranslation {
        static func translate(_ texts: [String], to target: TranslationLanguage) async throws -> [String]? {
            guard let source = LyricsTranslator.onDeviceSource(for: texts, target: target) else { return nil }
            let targetLanguage = Locale.Language(identifier: target.rawValue)
            guard await LanguageAvailability().status(from: source, to: targetLanguage) == .installed
            else { return nil }

            let session = TranslationSession(installedSource: source, target: targetLanguage)
            let requests = texts.enumerated().map { index, text in
                TranslationSession.Request(sourceText: text, clientIdentifier: String(index))
            }
            var translated = [String?](repeating: nil, count: texts.count)
            for response in try await session.translations(from: requests) {
                guard let id = response.clientIdentifier, let index = Int(id), translated.indices.contains(index)
                else { continue }
                translated[index] = response.targetText
            }
            let lines = translated.compactMap { $0 }
            return lines.count == texts.count ? lines : nil
        }
    }
#endif
