import Accelerate
import AVFoundation
@testable import BarTune
import XCTest

final class AlignmentStudyTests: XCTestCase {
    private static let chunkSeconds = 12.0
    private static let sampleRate = 16000

    private struct ProviderLine: Codable {
        let t: Double
        let text: String
    }

    private struct SongMeta: Codable {
        let stem: String
        let language: String
        let artist: String
        let title: String
        let audioDuration: Double
        let lines: [ProviderLine]
    }

    private struct OnsetRef: Codable {
        let refOnsets: [Double?]
        let wordRefs: [String: WordRef]?
    }

    private struct WordRef: Codable {
        let texts: [String]
        let onsets: [Double]
    }

    private struct OnsetMap: Decodable {
        let songs: [String: OnsetRef]
    }

    private struct SongMetrics: Codable {
        var stem: String
        var language: String
        var providerLineCount: Int = 0
        var refLineCount: Int = 0
        var matchedLineCount: Int = 0
        var provider: MetricSet?
        var firstPlay: MetricSet?
        var replay: MetricSet?
        var wordsFirstPlay: MetricSet?
        var wordsReplay: MetricSet?
        var providerKeep: MetricSet?
        var snapProvider: MetricSet?
        var failure: String?
    }

    private struct MetricSet: Codable {
        var count: Int = 0
        var median: Double = 0
        var p90: Double = 0
        var bias: Double = 0
        var meanAbs: Double = 0
        var within300: Double = 0
        var within500: Double = 0
        var drift: Double = 0
    }

    private struct PlayResult {
        let finalLines: [LyricLine]
        let locked: [Int: LyricLine]
        let attempted: Set<Int>
    }

    func testAlignmentStudy() async throws {
        guard let dirPath = ProcessInfo.processInfo.environment["BARTUNE_STUDY_DIR"] else {
            throw XCTSkip("Set BARTUNE_STUDY_DIR to a folder with wav/, songs/ and ref/onsets.json")
        }
        let dir = URL(fileURLWithPath: dirPath)
        let label = ProcessInfo.processInfo.environment["BARTUNE_STUDY_LABEL"] ?? "baseline"
        let only = ProcessInfo.processInfo.environment["BARTUNE_STUDY_ONLY"]?
            .split(separator: ",").map(String.init)
        let onsetData = try Data(contentsOf: dir.appendingPathComponent("ref/onsets.json"))
        let onsetMap = try JSONDecoder().decode(OnsetMap.self, from: onsetData)

        var allSongs: [SongMetrics] = []
        let songFiles = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("songs").path)
            .filter { $0.hasSuffix(".json") }
            .map { String($0.dropLast(5)) }
            .sorted()
        for stem in songFiles {
            guard only == nil || only?.contains(stem) == true else { continue }
            let meta = try JSONDecoder().decode(SongMeta.self, from: Data(contentsOf: dir.appendingPathComponent("songs/\(stem).json")))
            let refs = onsetMap.songs[stem]
            let (mid, side, duration) = try await Self.loadAudio(
                dir.appendingPathComponent("wav/\(stem).wav"),
                separate: ProcessInfo.processInfo.environment["BARTUNE_STUDY_SEPARATE"] == "1"
            )
            let providerLines = meta.lines.enumerated().map { index, line in
                LyricLine(id: index, timestamp: max(0, line.t), text: line.text)
            }

            let started = Date()
            let firstPlay = try await Self.runPass(lines: providerLines, locked: [:], mid: mid, side: side)
            let replay = try await Self.runPass(lines: providerLines, locked: firstPlay.locked, mid: mid, side: side)
            let elapsed = Date().timeIntervalSince(started)

            var metrics = SongMetrics(stem: stem, language: meta.language)
            metrics.providerLineCount = providerLines.count
            if let refs {
                metrics.refLineCount = refs.refOnsets.compactMap { $0 }.count
                metrics.provider = Self.lineMetrics(providerLines, refs: refs, duration: duration)
                metrics.firstPlay = Self.lineMetrics(firstPlay.finalLines, refs: refs, duration: duration)
                metrics.replay = Self.lineMetrics(replay.finalLines, refs: refs, duration: duration)
                metrics.wordsFirstPlay = Self.wordMetrics(firstPlay.finalLines, refs: refs, duration: duration)
                metrics.wordsReplay = Self.wordMetrics(replay.finalLines, refs: refs, duration: duration)
                let matchedIDs = AudioSyncManager.alignedLineIDs(in: replay.finalLines)
                let lockedIDs = Set(replay.locked.keys)
                var keep = replay.finalLines
                for index in keep.indices where index < providerLines.count && !matchedIDs.contains(keep[index].id) && !lockedIDs.contains(keep[index].id) {
                    keep[index] = providerLines[index]
                }
                metrics.providerKeep = Self.lineMetrics(keep, refs: refs, duration: duration)
                let anchors: [Double] = replay.finalLines.enumerated().compactMap { index, line in
                    guard index < providerLines.count, matchedIDs.contains(line.id) || lockedIDs.contains(line.id) else { return nil }
                    return (line.words.first?.timestamp ?? line.timestamp) - providerLines[index].timestamp
                }
                if let median = Self.median(anchors), abs(median) > 0.5 {
                    let shifted = replay.finalLines.map { line in
                        LyricLine(
                            id: line.id,
                            timestamp: line.timestamp - median,
                            duration: line.duration,
                            text: line.text,
                            words: line.words.map {
                                WordTimestamp(
                                    timestamp: $0.timestamp - median,
                                    duration: $0.duration,
                                    text: $0.text,
                                    vocalRole: $0.vocalRole
                                )
                            },
                            vocalRole: line.vocalRole,
                            parentLineId: line.parentLineId,
                            timingCorroborated: line.timingCorroborated
                        )
                    }
                    metrics.snapProvider = Self.lineMetrics(shifted, refs: refs, duration: duration)
                }
                let matched = AudioSyncManager.alignedLineIDs(in: replay.finalLines)
                metrics.matchedLineCount = matched.count
                let total = providerLines.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }.count
                if matched.count < total {
                    metrics.failure = "matched \(matched.count)/\(total) lines"
                }
            } else {
                metrics.failure = "no reference onsets"
            }
            allSongs.append(metrics)
            let detailStems = ProcessInfo.processInfo.environment["BARTUNE_STUDY_DETAIL"]?
                .split(separator: ",")
                .map(String.init)
            if let detailStems, detailStems.contains(stem), let refs {
                for (index, line) in firstPlay.finalLines.enumerated() where index < refs.refOnsets.count {
                    let reference = refs.refOnsets[index]
                    let start = line.words.first?.timestamp ?? line.timestamp
                    let error = reference.map { String(format: "%+.2f", start - $0) } ?? "—"
                    let refText = reference.map { String(format: "%.2f", $0) } ?? "nil"
                    let providerTime = String(format: "%.2f", providerLines[index].timestamp)
                    let usedTime = String(format: "%.2f", start)
                    print("DETAIL \(stem) line \(index) ref \(refText)\tu\(usedTime)\tprov \(providerTime)\terr \(error ?? "—")\t\(line.text.prefix(40))")
                }
            }
            print("STUDY \(stem) done in \(String(format: "%.1f", elapsed))s")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let resultsDir = dir.appendingPathComponent("results", isDirectory: true)
        try FileManager.default.createDirectory(at: resultsDir, withIntermediateDirectories: true)
        let data = try encoder.encode(allSongs)
        try data.write(to: resultsDir.appendingPathComponent("\(label).json"))
        print("STUDY wrote \(label).json with \(allSongs.count) songs")
    }

    func testWriteSeparatedVocals() async throws {
        guard let dirPath = ProcessInfo.processInfo.environment["BARTUNE_STUDY_DIR"],
              ProcessInfo.processInfo.environment["BARTUNE_STUDY_PREP"] == "1" else {
            throw XCTSkip("Set BARTUNE_STUDY_PREP=1 with BARTUNE_STUDY_DIR")
        }
        let dir = URL(fileURLWithPath: dirPath)
        let sepDir = dir.appendingPathComponent("sep", isDirectory: true)
        try FileManager.default.createDirectory(at: sepDir, withIntermediateDirectories: true)
        guard let separator = await VocalSeparatorModel.launch() else {
            throw XCTSkip("The vocal separator model isn't installed")
        }
        let songFiles = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("songs").path)
            .filter { $0.hasSuffix(".json") }
            .map { String($0.dropLast(5)) }
            .sorted()
        for stem in songFiles {
            let target = sepDir.appendingPathComponent("\(stem).wav")
            guard FileManager.default.fileExists(atPath: target.path) == false else { continue }
            let (mid, side, duration) = try await Self.loadAudio(dir.appendingPathComponent("wav/\(stem).wav"), separate: false)
            guard let vocals = Self.separateVocals(mid: mid, side: side, separator: separator) else {
                XCTFail("separation failed for \(stem)")
                continue
            }
            let destination = try AVAudioFile(
                forWriting: target,
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: Double(Self.sampleRate),
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ],
                commonFormat: .pcmFormatFloat32,
                interleaved: true
            )
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: destination.processingFormat,
                frameCapacity: AVAudioFrameCount(vocals.mid.count)
            ) else {
                XCTFail("buffer allocation failed for \(stem)")
                continue
            }
            buffer.floatChannelData?[0].initialize(from: vocals.mid, count: vocals.mid.count)
            buffer.floatChannelData?[1].initialize(from: vocals.side, count: vocals.side.count)
            buffer.frameLength = AVAudioFrameCount(vocals.mid.count)
            try destination.write(from: buffer)
            print("PREP separated \(stem) (\(String(format: "%.1f", duration))s)")
        }
    }

    private static func lineMetrics(_ lines: [LyricLine], refs: OnsetRef, duration: Double) -> MetricSet? {
        var signed: [(error: Double, index: Int)] = []
        for (index, line) in lines.enumerated() where index < refs.refOnsets.count {
            guard let reference = refs.refOnsets[index],
                  !line.text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let start = line.words.first?.timestamp ?? line.timestamp
            signed.append((start - reference, index))
        }
        guard !signed.isEmpty else { return nil }
        return Self.summarize(signed)
    }

    private static func wordMetrics(_ lines: [LyricLine], refs: OnsetRef, duration: Double) -> MetricSet? {
        guard let wordRefs = refs.wordRefs else { return nil }
        var signed: [(error: Double, index: Int)] = []
        for (key, ref) in wordRefs {
            guard let lineIndex = Int(key), lineIndex < lines.count else { continue }
            let line = lines[lineIndex]
            guard !line.words.isEmpty else { continue }
            let text = line.text
            var charsBefore = 0
            for (wordIndex, onset) in ref.onsets.enumerated() {
                let fraction = Double(charsBefore) / Double(max(1, text.count))
                let entry = sweepEntry(line: lineIndex, fraction: fraction, in: lines, songEnd: duration)
                signed.append((entry - onset, lineIndex))
                guard wordIndex < ref.texts.count else { break }
                charsBefore += ref.texts[wordIndex].count + 1
            }
        }
        guard !signed.isEmpty else { return nil }
        return Self.summarize(signed)
    }

    private static func sweepEntry(line index: Int, fraction: Double, in lines: [LyricLine], songEnd: Double) -> Double {
        let line = lines[index]
        let next = index + 1 < lines.count ? lines[index + 1].timestamp : songEnd
        var position = line.timestamp
        while position < next {
            if LyricsState.computeLineProgress(line: line, nextTimestamp: next, position: position) > fraction + 1e-9 {
                return position
            }
            position += 0.005
        }
        return next
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    private static func summarize(_ signed: [(error: Double, index: Int)]) -> MetricSet {
        let errors = signed.map { abs($0.error) }.sorted()
        let bias = signed.map(\.error).reduce(0, +) / Double(signed.count)
        let absolute = errors.reduce(0, +) / Double(errors.count)
        func quantile(_ q: Double) -> Double {
            guard !errors.isEmpty else { return 0 }
            let position = min(errors.count - 1, Int((Double(errors.count) - 1) * q + 0.5))
            return errors[position]
        }
        let within = { (limit: Double) -> Double in
            Double(errors.filter { $0 <= limit }.count) / Double(errors.count) * 100
        }
        let half = signed.count / 2
        let firstHalf = signed.prefix(half).map(\.error)
        let secondHalf = signed.suffix(signed.count - half).map(\.error)
        func median(_ values: [Double]) -> Double {
            guard !values.isEmpty else { return 0 }
            return values.sorted()[values.count / 2]
        }
        var set = MetricSet()
        set.count = signed.count
        set.median = quantile(0.5)
        set.p90 = quantile(0.9)
        set.bias = bias
        set.meanAbs = absolute
        set.within300 = within(0.3)
        set.within500 = within(0.5)
        set.drift = median(secondHalf) - median(firstHalf)
        return set
    }

    private static func runPass(lines: [LyricLine], locked: [Int: LyricLine], mid: [Float], side: [Float]) async throws -> PlayResult {
        let launched = await LyricsAlignerModel.launch(
            lines: lines,
            anchors: locked.compactMapValues(AudioSyncManager.sungSpan)
        )
        let engine = try XCTUnwrap(launched, "The Lyrics Alignment model isn't installed")
        defer { engine.shutdown() }
        let reporter = try XCTUnwrap(engine as? LineAttemptReporting)

        let initialLocked = Set(locked.keys)
        let initialShown = LyricsAudioAligner.preservingTrustworthyProviderTimings(
            in: lines.map { locked[$0.id] ?? $0 },
            sourceLines: lines,
            matchedLineIDs: initialLocked,
            lockedLineIDs: initialLocked
        )
        var finalLines = initialShown
        var envelope = VocalEnvelope()
        var heard = AudioSyncManager.recognizedWords(of: Array(locked.values))
        var accepted: [Int: LyricLine] = [:]
        var lockedNow: [Int: LyricLine] = [:]
        var bestMatchedCount = 0
        let chunkLength = Int(chunkSeconds) * sampleRate
        var start = 0
        while start < mid.count {
            let range = start..<min(start + chunkLength, mid.count)
            let startTime = Double(start) / Double(sampleRate)
            let midChunk = Array(mid[range])
            envelope.append(mid: midChunk, side: Array(side[range]), sampleRate: Double(sampleRate), startTime: startTime, rate: 1)
            heard += try await engine.transcribe(AudioSyncManager.AudioChunkRequest(
                samples: AudioLevel.normalizedForRecognition(midChunk),
                sampleRate: sampleRate,
                chunkStartTime: startTime,
                playbackRate: 1,
                isFinal: range.upperBound == mid.count
            ))
            start += chunkLength

            let refined = WaveformTimingRefiner.refine(heard.sorted { $0.startTime < $1.startTime }, envelope: envelope, timingError: 0.06).words
            let result = LyricsAudioAligner.align(lines: lines, recognizedWords: refined, regroupsCJKWords: false)
            let matchedNow = Set(result.matchedLineIDs)
            let frozen = locked.merging(lockedNow) { old, _ in old }
            let matched = matchedNow.union(accepted.keys).union(frozen.keys)
            var shown = result.lines.map { frozen[$0.id] ?? (matchedNow.contains($0.id) ? $0 : accepted[$0.id] ?? $0) }
            let confident = reporter.confidentLineIDs, nearlyConfident = reporter.nearlyConfidentLineIDs
            let eligible = matched.subtracting(frozen.keys)
            let newLocks = AudioSyncManager.newlyLockedLines(
                in: shown,
                eligibleIDs: eligible,
                context: AudioSyncManager.LockContext(
                    baseLines: lines,
                    existingLocked: frozen,
                    confident: confident,
                    nearlyConfident: nearlyConfident,
                    envelope: envelope
                )
            )
            lockedNow.merge(newLocks) { old, _ in old }
            shown = shown.map { locked[$0.id] ?? lockedNow[$0.id] ?? $0 }
            guard !matched.isEmpty, matched.count >= bestMatchedCount else { continue }
            for line in shown where matched.contains(line.id) {
                accepted[line.id] = line
            }
            bestMatchedCount = matched.count
            let allLocked = Set(frozen.keys).union(lockedNow.keys)
            finalLines = LyricsAudioAligner.pacingUnalignedLines(
                LyricsAudioAligner.preservingTrustworthyProviderTimings(
                    in: shown,
                    sourceLines: lines,
                    matchedLineIDs: matched,
                    lockedLineIDs: allLocked,
                    medianOffset: result.medianOffset
                ),
                matchedLineIDs: matched,
                envelope: envelope
            )
        }
        return PlayResult(finalLines: finalLines, locked: lockedNow, attempted: reporter.attemptedLineIDs)
    }

    private static func loadAudio(_ url: URL, separate: Bool) async throws -> (mid: [Float], side: [Float], duration: Double) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let frames = AVAudioFrameCount(file.length)
        guard format.sampleRate == Double(sampleRate),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw XCTSkip("unexpected audio format at \(url.path)")
        }
        try file.read(into: buffer)
        guard let data = buffer.floatChannelData else { throw XCTSkip("no float channel data") }
        let channels = (0..<Int(format.channelCount)).map { Array(UnsafeBufferPointer(start: data[$0], count: Int(buffer.frameLength))) }
        let (mid, side) = AudioSampleExtractor.midSide(channels: channels)
        guard separate, let separator = await VocalSeparatorModel.launch() else {
            return (mid, side, Double(frames) / Double(sampleRate))
        }
        guard let separated = Self.separateVocals(mid: mid, side: side, separator: separator) else {
            return (mid, side, Double(frames) / Double(sampleRate))
        }
        return (separated.mid, separated.side, Double(frames) / Double(sampleRate))
    }

    private static func separateVocals(mid: [Float], side: [Float], separator: VocalIsolating) -> (mid: [Float], side: [Float])? {
        var left = [Float](repeating: 0, count: mid.count)
        var right = [Float](repeating: 0, count: mid.count)
        let n = vDSP_Length(mid.count)
        mid.withUnsafeBufferPointer { mBuf in
            side.withUnsafeBufferPointer { sBuf in
                guard let m = mBuf.baseAddress, let s = sBuf.baseAddress else { return }
                vDSP_vadd(m, 1, s, 1, &left, 1, n)
                vDSP_vsub(s, 1, m, 1, &right, 1, n)
            }
        }
        guard let resampled = AudioResampler.resampleStereo(left: left, right: right, from: Double(sampleRate), to: VocalSeparation.sampleRate),
              let vocals = try? separator.midSideVocals(left: resampled.left, right: resampled.right),
              let down = AudioResampler.resampleStereo(left: vocals.mid, right: vocals.side, from: VocalSeparation.sampleRate, to: Double(sampleRate)),
              !down.left.isEmpty else { return nil }
        return (down.left, down.right)
    }
}
