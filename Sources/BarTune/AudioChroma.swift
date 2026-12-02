import Accelerate
import Foundation

/// Octave-independent pitch energy on a shared 20 Hz track-time grid.
struct AudioChromaProfile: Sendable {
    struct Segment: Sendable {
        fileprivate let startFrame: Int
        var start: Double { Double(startFrame) * step }
        let step = AudioChromaProfile.frameSeconds
        fileprivate(set) var frames: [Float]

        var frameCount: Int { frames.count / AudioChromaProfile.pitchClasses }
        fileprivate var endFrame: Int { startFrame + frameCount }
        var end: Double { Double(endFrame) * step }
    }

    struct Match {
        let lagFrames: Double
        let similarity: Double
        let margin: Double
        let separatePeak: Double
    }

    static let frameSeconds = 0.05
    static let pitchClasses = 12
    fileprivate static let peakNeighborhoodFrames = 3
    /// Twenty minutes of chroma frames, about 1.1 MB.
    static let maxFrames = 24000

    private(set) var segments: [Segment] = []

    private static let fftCacheLock = NSLock()
    private static var cachedFFTSetups: [vDSP_Length: (fft: FFTSetup, windowEven: [Float], windowOdd: [Float])] = [:]

    private static func fftResources(for log2Size: vDSP_Length) -> (fft: FFTSetup, windowEven: [Float], windowOdd: [Float])? {
        fftCacheLock.lock()
        defer { fftCacheLock.unlock() }
        if let existing = cachedFFTSetups[log2Size] {
            return existing
        }
        guard let fft = vDSP_create_fftsetup(log2Size, FFTRadix(kFFTRadix2)) else { return nil }
        let size = 1 << Int(log2Size)
        let half = size / 2
        var window = [Float](repeating: 0, count: size)
        vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_NORM))
        var windowEven = [Float](repeating: 0, count: half)
        var windowOdd = [Float](repeating: 0, count: half)
        for idx in 0..<half {
            windowEven[idx] = window[idx * 2]
            windowOdd[idx] = window[idx * 2 + 1]
        }
        let entry = (fft: fft, windowEven: windowEven, windowOdd: windowOdd)
        cachedFFTSetups[log2Size] = entry
        return entry
    }

    mutating func append(samples: [Float], sampleRate: Double, startTime: Double, rate: Double = 1) {
        guard !samples.isEmpty, sampleRate.isFinite, sampleRate > 130,
              startTime.isFinite, rate.isFinite, rate > 0
        else { return }
        let decimatedSamples: [Float]
        let effectiveSampleRate: Double
        if sampleRate > 24000 {
            let factor = max(1, Int((sampleRate / 16000.0).rounded(.down)))
            let outCount = samples.count / factor
            guard outCount > 0 else { return }
            if factor > 1 {
                var decimated = [Float](repeating: 0, count: outCount)
                let filter = [Float](repeating: 1 / Float(factor), count: factor)
                samples.withUnsafeBufferPointer { src in
                    filter.withUnsafeBufferPointer { flt in
                        decimated.withUnsafeMutableBufferPointer { dst in
                            guard let s = src.baseAddress, let f = flt.baseAddress, let d = dst.baseAddress else { return }
                            vDSP_desamp(s, vDSP_Stride(factor), f, d, vDSP_Length(outCount), vDSP_Length(factor))
                        }
                    }
                }
                decimatedSamples = decimated
                effectiveSampleRate = sampleRate / Double(factor)
            } else {
                decimatedSamples = samples
                effectiveSampleRate = sampleRate
            }
        } else {
            decimatedSamples = samples
            effectiveSampleRate = sampleRate
        }
        let firstFrame = Self.frameCeiling(max(0, startTime))
        let endFrame = Self.frameCeiling(startTime + Double(samples.count) / sampleRate * rate)
        let startFrame = max(firstFrame, endFrame - Self.maxFrames)
        guard startFrame < endFrame else { return }

        // Keep roughly the same window duration and frequency resolution at other sample rates.
        let log2Size = vDSP_Length(max(5, log2(effectiveSampleRate * 2048 / 16000).rounded()))
        let size = 1 << Int(log2Size)
        guard let resources = Self.fftResources(for: log2Size) else { return }
        let fft = resources.fft
        let windowEven = resources.windowEven
        let windowOdd = resources.windowOdd

        let half = size / 2
        let nHalf = vDSP_Length(half)
        let binWidth = effectiveSampleRate / Double(size)
        let firstBin = max(1, Int((65 / binWidth).rounded()))
        let lastBin = min(half - 2, Int((2093 / binWidth).rounded()))
        guard firstBin <= lastBin else { return }

        var real = [Float](repeating: 0, count: half)
        var imaginary = [Float](repeating: 0, count: half)
        var power = [Float](repeating: 0, count: half)
        var frames = [Float](repeating: 0, count: (endFrame - startFrame) * Self.pitchClasses)

        decimatedSamples.withUnsafeBufferPointer { sBuf in
            windowEven.withUnsafeBufferPointer { weBuf in
                windowOdd.withUnsafeBufferPointer { woBuf in
                    real.withUnsafeMutableBufferPointer { real in
                        imaginary.withUnsafeMutableBufferPointer { imaginary in
                            guard let srcBase = sBuf.baseAddress,
                                  let wEven = weBuf.baseAddress,
                                  let wOdd = woBuf.baseAddress,
                                  let even = real.baseAddress,
                                  let odd = imaginary.baseAddress
                            else { return }
                            var split = DSPSplitComplex(realp: even, imagp: odd)
                            for frame in startFrame..<endFrame {
                                let centerTime = Double(frame) * Self.frameSeconds
                                let center = Int(((centerTime - startTime) * effectiveSampleRate / rate).rounded())
                                let sampleStart = center - half
                                // Real FFT input packs even and odd samples in separate buffers. Zero-pad
                                // the chunk edges so the 50 ms grid can stay contiguous across chunks.
                                if sampleStart >= 0 && sampleStart + size <= decimatedSamples.count {
                                    vDSP_vmul(srcBase + sampleStart, 2, wEven, 1, even, 1, nHalf)
                                    vDSP_vmul(srcBase + sampleStart + 1, 2, wOdd, 1, odd, 1, nHalf)
                                } else {
                                    vDSP_vclr(even, 1, nHalf)
                                    vDSP_vclr(odd, 1, nHalf)
                                    let validStart = max(0, sampleStart)
                                    let validEnd = min(decimatedSamples.count, sampleStart + size)
                                    for source in validStart..<validEnd {
                                        let local = source - sampleStart
                                        let index = local >> 1
                                        if (local & 1) == 0 {
                                            even[index] = srcBase[source] * wEven[index]
                                        } else {
                                            odd[index] = srcBase[source] * wOdd[index]
                                        }
                                    }
                                }
                                vDSP_fft_zrip(fft, &split, 1, log2Size, FFTDirection(FFT_FORWARD))
                                vDSP_zvmags(&split, 1, &power, 1, nHalf)
                                power[0] = 0 // Packed DC and Nyquist are outside the chroma band.
                                Self.foldPitchPeaks(
                                    power, bins: firstBin...lastBin, binWidth: binWidth,
                                    into: &frames, at: (frame - startFrame) * Self.pitchClasses
                                )
                            }
                        }
                    }
                }
            }
        }

        insert(Segment(startFrame: startFrame, frames: frames))
        trimToCapacity()
    }

    private static func foldPitchPeaks(
        _ power: [Float], bins: ClosedRange<Int>, binWidth: Double, into frames: inout [Float], at offset: Int
    ) {
        for bin in bins {
            let left = power[bin - 1]
            let center = power[bin]
            let right = power[bin + 1]
            // Assign each peak once. Interpolation keeps low notes and off-bin pitches from
            // spreading their Hann main lobe across several neighboring pitch classes.
            guard center.isFinite, center > left, center >= right, center > 0 else { continue }
            let fraction = Double(0.5 * (right - left) / (2 * center - left - right))
            let frequency = (Double(bin) + fraction) * binWidth
            let midi = Int((69 + 12 * log2(frequency / 440)).rounded())
            let pitchClass = (midi % pitchClasses + pitchClasses) % pitchClasses
            frames[offset + pitchClass] += sqrt(center)
        }
        let range = offset..<(offset + pitchClasses)
        let norm = sqrt(frames[range].reduce(Float(0)) { $0 + $1 * $1 })
        guard norm > 0 else { return }
        for index in range {
            frames[index] /= norm
        }
    }

    /// Keeps the first capture of overlapping grid frames and joins touching segments.
    mutating func merge(_ other: Self) {
        for segment in other.segments {
            insert(segment)
        }
        trimToCapacity()
    }

    private mutating func insert(_ segment: Segment) {
        guard let index = segments.firstIndex(where: { $0.endFrame >= segment.startFrame }) else {
            segments.append(segment)
            return
        }
        if segment.endFrame < segments[index].startFrame {
            segments.insert(segment, at: index)
            return
        }
        if segment.startFrame < segments[index].startFrame {
            let prefixCount = (segments[index].startFrame - segment.startFrame) * Self.pitchClasses
            segments[index] = Segment(
                startFrame: segment.startFrame, frames: Array(segment.frames.prefix(prefixCount)) + segments[index].frames
            )
        }
        while index + 1 < segments.count, segments[index + 1].startFrame <= segment.endFrame {
            let next = segments[index + 1]
            let gapStart = (segments[index].endFrame - segment.startFrame) * Self.pitchClasses
            let gapEnd = (next.startFrame - segment.startFrame) * Self.pitchClasses
            segments[index].frames.append(contentsOf: segment.frames[gapStart..<gapEnd])
            segments[index].frames.append(contentsOf: next.frames)
            segments.remove(at: index + 1)
        }
        let overlap = (segments[index].endFrame - segment.startFrame) * Self.pitchClasses
        segments[index].frames.append(contentsOf: segment.frames.dropFirst(overlap))
    }

    private mutating func trimToCapacity() {
        var excess = segments.reduce(-Self.maxFrames) { $0 + $1.frameCount }
        while excess > 0, let first = segments.first {
            if first.frameCount <= excess {
                excess -= first.frameCount
                segments.removeFirst()
            } else {
                segments[0] = Segment(
                    startFrame: first.startFrame + excess, frames: Array(first.frames.dropFirst(excess * Self.pitchClasses))
                )
                break
            }
        }
    }

    /// Frames in the half-open range, only when one segment covers the entire slice.
    func slice(from start: Double, to end: Double) -> (frames: [Float], startTime: Double)? {
        guard start.isFinite, end.isFinite, end > start,
              let segment = segments.first(where: { start >= $0.start - 1e-8 && end <= $0.end + 1e-8 })
        else { return nil }
        let first = max(segment.startFrame, Self.frameCeiling(start))
        let limit = min(segment.endFrame, Self.frameCeiling(end))
        guard first < limit else { return nil }
        let lower = (first - segment.startFrame) * Self.pitchClasses
        let upper = (limit - segment.startFrame) * Self.pitchClasses
        return (Array(segment.frames[lower..<upper]), Double(first) * Self.frameSeconds)
    }

    fileprivate static func frameCeiling(_ time: Double) -> Int {
        Int((time / frameSeconds - 1e-8).rounded(.up))
    }

    /// Cosine over a window of L2-normalized frames. Silent frames contribute zero energy.
    static func cosineSimilarity(template: [Float], target: [Float], lagFrames: Int) -> Double {
        guard !template.isEmpty, template.count.isMultiple(of: pitchClasses),
              target.count.isMultiple(of: pitchClasses), lagFrames >= 0,
              lagFrames <= (target.count - template.count) / pitchClasses
        else { return 0 }
        return template.withUnsafeBufferPointer { template in
            target.withUnsafeBufferPointer { target in
                guard let source = template.baseAddress, let target = target.baseAddress else { return 0 }
                let shifted = target + lagFrames * pitchClasses
                let count = vDSP_Length(template.count)
                var dot: Float = 0
                var sourceEnergy: Float = 0
                var targetEnergy: Float = 0
                vDSP_dotpr(source, 1, shifted, 1, &dot, count)
                vDSP_svesq(source, 1, &sourceEnergy, count)
                vDSP_svesq(shifted, 1, &targetEnergy, count)
                let norm = sqrt(Double(sourceEnergy) * Double(targetEnergy))
                return norm > 0 ? min(1, max(0, Double(dot) / norm)) : 0
            }
        }
    }

    /// Searches only lags for which the whole template fits in the target. Lag is relative to the
    /// first target frame. The median uses all searched lags, including the peak.
    static func bestMatch(
        template: [Float],
        in target: [Float],
        expectedLagFrames: Int,
        maxLagDeltaFrames: Int,
        allowTransposition: Bool = false
    ) -> Match? {
        let lower = max(0, expectedLagFrames - maxLagDeltaFrames)
        let upper = min((target.count - template.count) / pitchClasses, expectedLagFrames + maxLagDeltaFrames)
        guard !template.isEmpty, template.count.isMultiple(of: pitchClasses),
              target.count.isMultiple(of: pitchClasses), lower <= upper
        else { return nil }
        let templateFrames = template.count / pitchClasses
        let targetFrames = target.count / pitchClasses
        let count = vDSP_Length(template.count)

        var sourceEnergy: Float = 0
        template.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_svesq(base, 1, &sourceEnergy, count)
        }
        guard sourceEnergy > 0 else {
            return Match(lagFrames: Double(lower), similarity: 0, margin: 0, separatePeak: 0)
        }

        var prefixEnergies = [Double](repeating: 0, count: targetFrames + 1)
        target.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let nClasses = vDSP_Length(pitchClasses)
            var frameEnergy: Float = 0
            for f in 0..<targetFrames {
                vDSP_svesq(base + f * pitchClasses, 1, &frameEnergy, nClasses)
                prefixEnergies[f + 1] = prefixEnergies[f] + Double(frameEnergy)
            }
        }

        let shifts = allowTransposition ? [0, -1, 1, -2, 2] : [0]
        let lagCount = upper - lower + 1
        var shiftedTemplate = allowTransposition ? [Float](repeating: 0, count: template.count) : []
        var scores = [Double](repeating: 0, count: lagCount)
        var combinedScores = [Double](repeating: 0, count: lagCount)
        var bestShiftAtLag = [Int](repeating: 0, count: lagCount)
        var scoresByShift: [[Double]] = []
        scoresByShift.reserveCapacity(shifts.count)
        let sourceEnergyDouble = Double(sourceEnergy)

        for (shiftIndex, shift) in shifts.enumerated() {
            if shift != 0 {
                for f in 0..<templateFrames {
                    let baseOffset = f * pitchClasses
                    for pc in 0..<pitchClasses {
                        let dstPC = (pc + shift + pitchClasses) % pitchClasses
                        shiftedTemplate[baseOffset + dstPC] = template[baseOffset + pc]
                    }
                }
            }
            let activeTemplate = shift == 0 ? template : shiftedTemplate
            activeTemplate.withUnsafeBufferPointer { templateBuf in
                target.withUnsafeBufferPointer { targetBuf in
                    guard let source = templateBuf.baseAddress, let targetBase = targetBuf.baseAddress else { return }
                    for (idx, lag) in (lower...upper).enumerated() {
                        var dot: Float = 0
                        vDSP_dotpr(source, 1, targetBase + lag * pitchClasses, 1, &dot, count)
                        let targetEnergy = max(0, prefixEnergies[lag + templateFrames] - prefixEnergies[lag])
                        let norm = sqrt(sourceEnergyDouble * targetEnergy)
                        scores[idx] = norm > 0 ? min(1, max(0, Double(dot) / norm)) : 0
                    }
                }
            }
            scoresByShift.append(scores)
            for idx in 0..<lagCount where scores[idx] > combinedScores[idx] {
                combinedScores[idx] = scores[idx]
                bestShiftAtLag[idx] = shiftIndex
            }
        }

        guard let peakIndex = combinedScores.indices.max(by: { combinedScores[$0] < combinedScores[$1] }) else {
            return nil
        }
        let peak = combinedScores[peakIndex]
        let sortedScores = combinedScores.sorted()
        let median = (sortedScores[(combinedScores.count - 1) / 2] + sortedScores[combinedScores.count / 2]) / 2
        // Nearby lags are part of the same peak (three frames are 150 ms).
        let separatePeak = combinedScores.indices.lazy
            .filter { abs($0 - peakIndex) > peakNeighborhoodFrames }
            .map { combinedScores[$0] }
            .max() ?? 0

        let winningScores = scoresByShift[bestShiftAtLag[peakIndex]]
        var correction = 0.0
        if peakIndex > 0, peakIndex + 1 < winningScores.count {
            let left = winningScores[peakIndex - 1]
            let right = winningScores[peakIndex + 1]
            let curvature = 2 * winningScores[peakIndex] - left - right
            if curvature > 0 {
                correction = 0.5 * (right - left) / curvature
            }
        }
        return Match(lagFrames: Double(lower + peakIndex) + correction, similarity: peak, margin: peak - median, separatePeak: separatePeak)
    }
}

enum ChorusSelfSimilarity {
    struct CachedTemplate: Equatable, Codable, Sendable {
        let lineId: Int
        let startTime: Double
        let quantizedFrames: Data

        init(lineId: Int, startTime: Double, frames: [Float]) {
            self.lineId = lineId
            self.startTime = startTime
            quantizedFrames = Data(frames.map { UInt8((min(1, max(0, $0)) * 255).rounded()) })
        }

        var frames: [Float] {
            quantizedFrames.map { Float($0) / 255.0 }
        }

        func remapped(lineId: Int) -> CachedTemplate {
            CachedTemplate(lineId: lineId, startTime: startTime, quantizedFrames: quantizedFrames)
        }

        private init(lineId: Int, startTime: Double, quantizedFrames: Data) {
            self.lineId = lineId
            self.startTime = startTime
            self.quantizedFrames = quantizedFrames
        }
    }

    struct Result {
        let lines: [LyricLine]
        let recoveredLineIDs: Set<Int>
    }

    private struct Template {
        let line: LyricLine
        let tail: Double
        let frames: [Float]
        let startTime: Double
    }

    private static let padding = 0.5
    private static let maxLagShift = 4.0
    private static let minLineGap = 0.15
    private static let peakNeighborhood = Double(AudioChromaProfile.peakNeighborhoodFrames) * AudioChromaProfile.frameSeconds
    private static let minPeakSeparationMargin = 0.04

    static func extractCachedTemplates(
        in lines: [LyricLine],
        lockedIDs: Set<Int>,
        chroma: AudioChromaProfile,
        existing: [CachedTemplate] = [],
        precomputedTokens: [[String]]? = nil
    ) -> [CachedTemplate] {
        guard !lockedIDs.isEmpty else { return [] }
        let tokens = precomputedTokens ?? lines.map { LyricsAudioAligner.tokenizeLine($0.text).map(\.normalized).filter { !$0.isEmpty } }
        let repeated = Dictionary(grouping: lines.indices.filter {
            tokens[$0].count >= 2 || (tokens[$0].first?.count ?? 0) >= 8
        }) { tokens[$0].joined(separator: " ") }
        let repeatedIndices = Set(repeated.values.filter { $0.count > 1 }.joined())
        let existingByID = Dictionary(existing.map { ($0.lineId, $0) }, uniquingKeysWith: { _, latest in latest })

        var result: [CachedTemplate] = []
        for index in lines.indices where repeatedIndices.contains(index) && lockedIDs.contains(lines[index].id) {
            let line = lines[index]
            if let template = makeTemplate(line, chroma: chroma) {
                result.append(CachedTemplate(lineId: line.id, startTime: template.startTime, frames: template.frames))
            } else if let kept = existingByID[line.id],
                      !kept.quantizedFrames.isEmpty,
                      kept.quantizedFrames.count.isMultiple(of: AudioChromaProfile.pitchClasses) {
                result.append(kept)
            }
        }
        return result
    }

    static func recoverRepeatedLines(
        in lines: [LyricLine],
        lockedIDs: Set<Int>,
        protectedTargetIDs: Set<Int> = [],
        chroma: AudioChromaProfile,
        cachedTemplates: [CachedTemplate] = [],
        medianOffset: Double?,
        sourceTimestamps: [Int: Double] = [:],
        precomputedTokens: [[String]]? = nil
    ) -> Result {
        let offsetLimit = lockedIDs.count >= 2 ? LyricsAudioAligner.maxOwnedOffset : LyricsAudioAligner.standardOffsetLimit
        let offset = medianOffset ?? 0
        guard abs(offset) <= offsetLimit, !lockedIDs.isEmpty, !chroma.segments.isEmpty else {
            return Result(lines: lines, recoveredLineIDs: [])
        }

        let cachedByID = Dictionary(cachedTemplates.map { ($0.lineId, $0) }, uniquingKeysWith: { _, latest in latest })
        let tokens = precomputedTokens ?? lines.map { LyricsAudioAligner.tokenizeLine($0.text).map(\.normalized).filter { !$0.isEmpty } }
        let repeated = Dictionary(grouping: lines.indices.filter {
            tokens[$0].count >= 2 || (tokens[$0].first?.count ?? 0) >= 8
        }) { tokens[$0].joined(separator: " ") }
        var templatesByTarget: [Int: [Template]] = [:]
        let excludedTargets = lockedIDs.union(protectedTargetIDs)
        for indices in repeated.values where indices.count > 1 {
            let targets = indices.filter { !excludedTargets.contains(lines[$0].id) }
            guard !targets.isEmpty else { continue }
            let templates = indices.compactMap { index -> Template? in
                guard lockedIDs.contains(lines[index].id) else { return nil }
                return makeTemplate(lines[index], chroma: chroma)
                    ?? cachedByID[lines[index].id].flatMap { makeTemplate(lines[index], cached: $0) }
            }
            guard !templates.isEmpty else { continue }
            for index in targets {
                templatesByTarget[index] = templates
            }
        }

        var updated = lines
        var recovered: Set<Int> = []
        let nonEmpty = lines.indices.filter { !lines[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var previousLocked: LyricLine?
        var remainingLocks = nonEmpty.filter { lockedIDs.contains(lines[$0].id) }[...]
        for (position, index) in nonEmpty.enumerated() {
            let target = lines[index]
            if lockedIDs.contains(target.id) {
                previousLocked = target
                remainingLocks = remainingLocks.dropFirst()
                continue
            }
            guard let templates = templatesByTarget[index] else { continue }
            let source = sourceTimestamps[target.id] ?? target.timestamp
            let expected = source + offset
            var lower = max(0, expected - maxLagShift, source - offsetLimit)
            var upper = min(expected + maxLagShift, source + offsetLimit)
            if index > 0 {
                lower = max(lower, updated[index - 1].timestamp)
            }
            if index + 1 < lines.count {
                upper = min(upper, updated[index + 1].timestamp)
            }
            if position > 0 {
                let previous = updated[nonEmpty[position - 1]]
                lower = max(lower, previous.timestamp + minLineGap)
                if !previous.words.isEmpty {
                    lower = max(lower, lineEnd(previous))
                }
            }
            let nextStart = position + 1 < nonEmpty.count ? updated[nonEmpty[position + 1]].timestamp : .infinity
            upper = min(upper, nextStart - minLineGap)
            if let previousLocked {
                lower = max(lower, lineEnd(previousLocked))
            }
            let nextLockedStart = remainingLocks.first.map { lines[$0].timestamp } ?? .infinity
            let candidates = templates.compactMap { template -> (template: Template, start: Double, similarity: Double)? in
                let latest = min(upper, min(nextStart, nextLockedStart) - template.tail)
                guard lower <= latest,
                      let candidate = match(template, in: chroma, lower: lower, upper: latest)
                else { return nil }
                return (template, candidate.start, candidate.similarity)
            }
            guard let best = candidates.max(by: { $0.similarity < $1.similarity }), best.start + minLineGap <= nextStart,
                  !candidates.contains(where: {
                      abs($0.start - best.start) > peakNeighborhood && best.similarity - $0.similarity < minPeakSeparationMargin
                  })
            else { continue }
            let words = shiftedWords(from: best.template.line, to: target.text, start: best.start)
            updated[index] = LyricLine(
                id: target.id,
                timestamp: best.start,
                duration: best.template.line.duration,
                text: target.text,
                words: words,
                vocalRole: target.vocalRole,
                parentLineId: target.parentLineId
            )
            recovered.insert(target.id)
        }

        return Result(lines: updated, recoveredLineIDs: recovered)
    }

    /// Keep the target's spelling and punctuation while transferring each timed part, including syllables.
    private static func shiftedWords(from template: LyricLine, to text: String, start: Double) -> [WordTimestamp] {
        let shift = start - template.timestamp
        var cursor = text.startIndex
        return template.words.enumerated().map { index, word in
            let display: String
            if text == template.text {
                display = word.text
            } else {
                let partStart = cursor
                var remaining = LyricsAudioAligner.normalizeToken(word.text).count
                while cursor < text.endIndex, remaining > 0 {
                    remaining -= LyricsAudioAligner.normalizeToken(String(text[cursor])).count
                    text.formIndex(after: &cursor)
                }
                while cursor < text.endIndex, LyricsAudioAligner.normalizeToken(String(text[cursor])).isEmpty {
                    text.formIndex(after: &cursor)
                }
                if index == template.words.count - 1 { cursor = text.endIndex }
                display = String(text[partStart..<cursor])
            }
            return WordTimestamp(timestamp: word.timestamp + shift, duration: word.duration, text: display)
        }
    }

    private static func lineEnd(_ line: LyricLine) -> Double {
        let wordsEnd = line.words.map { $0.timestamp + ($0.duration ?? 0) }.max() ?? line.timestamp
        return max(wordsEnd, line.timestamp + (line.duration ?? 0))
    }

    private static func makeTemplate(_ line: LyricLine, chroma: AudioChromaProfile) -> Template? {
        guard let firstWord = line.words.first, let lastWord = line.words.last,
              firstWord.timestamp >= line.timestamp,
              zip(line.words, line.words.dropFirst()).allSatisfy({ $0.timestamp <= $1.timestamp })
        else { return nil }
        let sungEnd = lastWord.timestamp + (lastWord.duration ?? 0)
        guard sungEnd - firstWord.timestamp >= 1,
              let segment = chroma.segments.first(where: { $0.start <= firstWord.timestamp && sungEnd <= $0.end }),
              let slice = chroma.slice(
                  from: max(segment.start, firstWord.timestamp - padding), to: min(segment.end, sungEnd + padding)
              )
        else { return nil }
        return Template(line: line, tail: lineEnd(line) - line.timestamp, frames: slice.frames, startTime: slice.startTime)
    }

    private static func makeTemplate(_ line: LyricLine, cached: CachedTemplate) -> Template? {
        guard let firstWord = line.words.first, let lastWord = line.words.last,
              firstWord.timestamp >= line.timestamp,
              zip(line.words, line.words.dropFirst()).allSatisfy({ $0.timestamp <= $1.timestamp })
        else { return nil }
        let sungEnd = lastWord.timestamp + (lastWord.duration ?? 0)
        let frames = cached.frames
        guard sungEnd - firstWord.timestamp >= 1,
              !frames.isEmpty,
              frames.count.isMultiple(of: AudioChromaProfile.pitchClasses)
        else { return nil }
        return Template(line: line, tail: lineEnd(line) - line.timestamp, frames: frames, startTime: cached.startTime)
    }

    private static func match(
        _ template: Template, in chroma: AudioChromaProfile, lower: Double, upper: Double
    ) -> (start: Double, similarity: Double)? {
        let step = AudioChromaProfile.frameSeconds
        let contextOffset = template.startTime - template.line.timestamp
        let templateDuration = Double(template.frames.count / AudioChromaProfile.pitchClasses) * step
        let first = AudioChromaProfile.frameCeiling(lower + contextOffset)
        let last = -AudioChromaProfile.frameCeiling(-(upper + contextOffset))
        guard first <= last else { return nil }
        var best: (start: Double, peak: AudioChromaProfile.Match)?
        var otherSegmentPeak = 0.0
        for segment in chroma.segments {
            let from = max(Double(first) * step, segment.start)
            let to = min(Double(last) * step + templateDuration, segment.end)
            guard to - from >= templateDuration - 1e-8,
                  let target = chroma.slice(from: from, to: to)
            else { continue }
            let lags = (target.frames.count - template.frames.count) / AudioChromaProfile.pitchClasses
            guard let peak = AudioChromaProfile.bestMatch(
                template: template.frames,
                in: target.frames,
                expectedLagFrames: lags / 2,
                maxLagDeltaFrames: (lags + 1) / 2,
                allowTransposition: true
            )
            else { continue }
            if let best, best.peak.similarity >= peak.similarity {
                otherSegmentPeak = max(otherSegmentPeak, peak.similarity)
                continue
            }
            otherSegmentPeak = max(otherSegmentPeak, best?.peak.similarity ?? 0)
            let start = target.startTime + peak.lagFrames * step - contextOffset
            best = (min(upper, max(lower, start)), peak)
        }
        guard let best, best.peak.similarity >= 0.85, best.peak.margin >= 0.08,
              best.peak.similarity - max(best.peak.separatePeak, otherSegmentPeak) >= minPeakSeparationMargin
        else { return nil }
        return (best.start, best.peak.similarity)
    }
}
