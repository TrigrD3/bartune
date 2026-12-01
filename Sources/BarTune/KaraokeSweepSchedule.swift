import CoreGraphics
import Foundation

/// Precomputed keyframe schedule for driving the karaoke sweep, scroll offset, caret, and word pop
/// via Core Animation without per-frame main-thread SwiftUI evaluation.
struct KaraokeSweepSchedule: Equatable {
    struct ProgressKeyframe: Equatable {
        let time: Double
        let progress: Double
    }

    struct OffsetKeyframe: Equatable {
        let time: Double
        let offset: CGFloat
    }

    struct WaitingInterval: Equatable {
        /// Seconds from schedule start.
        let start: Double
        /// Seconds from schedule start, or `nil` for an open-ended wait after all words finish.
        let end: Double?
    }

    struct WordPopEvent: Equatable {
        let wordIndex: Int
        let startFraction: Double
        let endFraction: Double
        let startTime: Double
        let peakTime: Double
        let endTime: Double
        let initialStrength: Double
        let peakStrength: Double
        let finalStrength: Double
    }

    struct ScheduleKey: Equatable {
        let line: LyricLine
        let nextTimestamp: Double
        let anchorPosition: Double
        let anchorDate: Date
        let playbackRate: Double
        let offsetSeconds: Double
        let outputLatencyCompensation: Double
        let isPlaying: Bool
        let boundaries: [Double]?
        let textWidth: CGFloat
        let availableWidth: CGFloat
        let karaokeEnabled: Bool
        let glowEnabled: Bool
        let wordPopEnabled: Bool
        let typingCaretEnabled: Bool
        let lowCPUMode: Bool
        let sweepFrameRate: SweepFrameRate
        let displayMaxFPS: Int
    }

    /// Base sampling interval in seconds; refined recursively when Hermite chord error exceeds `maxChordError`.
    static let sampleStep: Double = 1.0 / 30.0
    static let maxChordError: Double = 0.001
    static let flatEpsilon: Double = 1e-9
    static let maxSampleSteps: Int = 2048

    let keyframes: [ProgressKeyframe]
    let waitingIntervals: [WaitingInterval]
    let wordPopEvents: [WordPopEvent]
    let isStatic: Bool

    init(
        line: LyricLine,
        nextTimestamp: Double,
        boundaries: [Double]?,
        currentPosition: Double,
        playbackRate: Double,
        isPlaying: Bool
    ) {
        let initialProgress = LyricsState.computeLineProgress(
            line: line,
            nextTimestamp: nextTimestamp,
            position: currentPosition,
            boundaries: boundaries
        )

        guard isPlaying, playbackRate.isFinite, playbackRate > 0 else {
            self.keyframes = [ProgressKeyframe(time: 0, progress: initialProgress)]
            self.waitingIntervals = []
            self.wordPopEvents = []
            self.isStatic = true
            return
        }

        let knots = Self.sweepKnotPositions(line: line, nextTimestamp: nextTimestamp, boundaries: boundaries)
        let endPosition = knots.last ?? currentPosition

        if currentPosition >= endPosition - Self.flatEpsilon || initialProgress >= 1.0 - Self.flatEpsilon {
            self.keyframes = [ProgressKeyframe(time: 0, progress: initialProgress)]
            self.isStatic = true
        } else {
            let raw = Self.sampleProgress(
                line: line,
                nextTimestamp: nextTimestamp,
                boundaries: boundaries,
                startPosition: currentPosition,
                playbackRate: playbackRate
            )
            let collapsed = Self.collapseFlatProgressRuns(raw)
            self.keyframes = collapsed.isEmpty ? [ProgressKeyframe(time: 0, progress: initialProgress)] : collapsed
            self.isStatic = self.keyframes.count <= 1
        }

        self.waitingIntervals = Self.buildWaitingIntervals(
            line: line,
            nextTimestamp: nextTimestamp,
            currentPosition: currentPosition,
            playbackRate: playbackRate
        )

        self.wordPopEvents = Self.buildWordPopEvents(
            words: line.words,
            boundaries: boundaries,
            currentPosition: currentPosition,
            playbackRate: playbackRate
        )
    }

    /// Evaluates the linearly interpolated schedule progress at `time` seconds from schedule start.
    func progress(at time: Double) -> Double {
        guard let first = keyframes.first else { return 0 }
        if time <= first.time { return first.progress }
        guard let last = keyframes.last else { return first.progress }
        if time >= last.time { return last.progress }

        var lo = 0
        var hi = keyframes.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if keyframes[mid].time <= time {
                lo = mid
            } else {
                hi = mid
            }
        }
        let a = keyframes[lo]
        let b = keyframes[hi]
        let dt = b.time - a.time
        guard dt > 0 else { return b.progress }
        let frac = (time - a.time) / dt
        return a.progress + (b.progress - a.progress) * frac
    }

    /// Horizontal scroll offset keyframes matching `Self.scrollOffset` at every instant.
    func scrollOffsets(
        textWidth: CGFloat,
        availableWidth: CGFloat,
        trailingInset: CGFloat = 0
    ) -> [OffsetKeyframe] {
        let overflow = max(0, textWidth + trailingInset - availableWidth)
        guard overflow > 0, textWidth > 0 else {
            return [OffsetKeyframe(time: 0, offset: 0)]
        }

        let knee1Progress = Double((availableWidth * 0.45) / textWidth)
        let knee2Progress = Double((overflow + availableWidth * 0.45) / textWidth)

        var raw: [OffsetKeyframe] = []
        raw.reserveCapacity(keyframes.count + 2)

        for idx in keyframes.indices {
            let curr = keyframes[idx]
            if idx > 0 {
                let prev = keyframes[idx - 1]
                let dp = curr.progress - prev.progress
                if dp > Self.flatEpsilon {
                    let dt = curr.time - prev.time
                    var crossings: [Double] = []
                    if prev.progress < knee1Progress, curr.progress > knee1Progress {
                        crossings.append(prev.time + dt * ((knee1Progress - prev.progress) / dp))
                    }
                    if prev.progress < knee2Progress, curr.progress > knee2Progress {
                        crossings.append(prev.time + dt * ((knee2Progress - prev.progress) / dp))
                    }
                    for crossTime in crossings.sorted() {
                        let p = progress(at: crossTime)
                        raw.append(OffsetKeyframe(
                            time: crossTime,
                            offset: Self.scrollOffset(
                                progress: p,
                                textWidth: textWidth,
                                availableWidth: availableWidth,
                                trailingInset: trailingInset
                            )
                        ))
                    }
                }
            }
            raw.append(OffsetKeyframe(
                time: curr.time,
                offset: Self.scrollOffset(
                    progress: curr.progress,
                    textWidth: textWidth,
                    availableWidth: availableWidth,
                    trailingInset: trailingInset
                )
            ))
        }

        return Self.collapseFlatOffsetRuns(raw)
    }

    /// Caret leading x-coordinate keyframes across the line.
    func caretXKeyframes(textWidth: CGFloat) -> [OffsetKeyframe] {
        keyframes.map { keyframe in
            OffsetKeyframe(
                time: keyframe.time,
                offset: CGFloat(max(0, min(1, keyframe.progress))) * textWidth
            )
        }
    }

    static func scrollOffset(
        progress: Double,
        textWidth: CGFloat,
        availableWidth: CGFloat,
        trailingInset: CGFloat = 0
    ) -> CGFloat {
        let overflow = max(0, textWidth + trailingInset - availableWidth)
        return overflow > 0
            ? -min(overflow, max(0, CGFloat(progress) * textWidth - availableWidth * 0.45))
            : 0
    }

    // MARK: - Sampling & Collapsing

    /// Returns monotonically non-decreasing knot positions matching `LyricsState.computeLineProgress`.
    private static func sweepKnotPositions(
        line: LyricLine,
        nextTimestamp: Double,
        boundaries: [Double]?
    ) -> [Double] {
        if line.words.isEmpty {
            let endPos = line.timestamp + LyricsState.effectiveLineDuration(line: line, nextTimestamp: nextTimestamp)
            return [line.timestamp, endPos]
        }

        let lineEnd = line.duration.map { line.timestamp + $0 } ?? nextTimestamp
        return LyricsState.wordProgressKnots(words: line.words, lineEnd: lineEnd, boundaries: boundaries).times
    }

    private static func sampleProgress(
        line: LyricLine,
        nextTimestamp: Double,
        boundaries: [Double]?,
        startPosition: Double,
        playbackRate: Double
    ) -> [ProgressKeyframe] {
        let precomputedKnots: (times: [Double], shares: [Double])?
        let knots: [Double]
        if !line.words.isEmpty {
            let lineEnd = line.duration.map { line.timestamp + $0 } ?? nextTimestamp
            let computed = LyricsState.wordProgressKnots(words: line.words, lineEnd: lineEnd, boundaries: boundaries)
            precomputedKnots = computed
            knots = computed.times
        } else {
            precomputedKnots = nil
            knots = sweepKnotPositions(line: line, nextTimestamp: nextTimestamp, boundaries: boundaries)
        }
        guard let endPosition = knots.last else { return [] }
        let effectiveDuration = precomputedKnots == nil
            ? LyricsState.effectiveLineDuration(line: line, nextTimestamp: nextTimestamp)
            : 0
        func eval(_ pos: Double) -> Double {
            if let precomputedKnots {
                return LyricsState.evaluateWordProgress(
                    times: precomputedKnots.times,
                    shares: precomputedKnots.shares,
                    position: pos
                )
            }
            let elapsed = max(0.0, pos - line.timestamp)
            return min(1.0, max(0.0, elapsed / effectiveDuration))
        }

        // Collect segment anchors: startPosition, interior knots, endPosition.
        var anchors: [Double] = [startPosition]
        for knot in knots where knot > startPosition + 1e-9 && knot < endPosition - 1e-9 {
            if let last = anchors.last, knot - last > 1e-9 {
                anchors.append(knot)
            }
        }
        if let last = anchors.last, endPosition - last > 1e-9 {
            anchors.append(endPosition)
        } else if anchors.isEmpty {
            anchors.append(endPosition)
        }

        // Step at 1/30 s in wall time (and <= 1/30 s in track time so fast rates stay dense).
        let trackStep = min(sampleStep, sampleStep * playbackRate)
        let segmentCount = max(1, anchors.count - 1)
        let maxStepsPerSegment = max(1, maxSampleSteps / segmentCount)

        var result: [ProgressKeyframe] = []

        /// Maximum absolute chord error over `[p0, p1]` assuming `eval` is a cubic Hermite segment.
        func maxCubicChordError(p0: Double, v0: Double, p1: Double, v1: Double) -> Double {
            let dp = p1 - p0
            let dv = v1 - v0
            let e1 = eval(p0 + dp / 3.0) - (v0 + dv / 3.0)
            let e2 = eval(p0 + dp * (2.0 / 3.0)) - (v0 + dv * (2.0 / 3.0))
            // Any cubic vanishing at u = 0 and u = 1 has the form e(u) = u * (1 - u) * (a + b * u).
            let b = 13.5 * (e2 - e1)
            let a = 4.5 * (2.0 * e1 - e2)
            var worst = max(abs(e1), abs(e2))
            if abs(b) > 1e-12 {
                let rootDisc = max(0.0, a * a + a * b + b * b).squareRoot()
                for u in [((b - a) + rootDisc) / (3.0 * b), ((b - a) - rootDisc) / (3.0 * b)] where u > 0 && u < 1 {
                    worst = max(worst, abs(u * (1.0 - u) * (a + b * u)))
                }
            } else {
                worst = max(worst, abs(0.25 * a))
            }
            return worst
        }

        func appendSubdivided(p0: Double, v0: Double, p1: Double, v1: Double, depth: Int) {
            if depth >= 6 || abs(v1 - v0) <= maxChordError || (p1 - p0) <= 1e-4 {
                result.append(ProgressKeyframe(time: (p1 - startPosition) / playbackRate, progress: v1))
                return
            }
            if maxCubicChordError(p0: p0, v0: v0, p1: p1, v1: v1) > maxChordError {
                let mid = (p0 + p1) * 0.5
                let vMid = eval(mid)
                appendSubdivided(p0: p0, v0: v0, p1: mid, v1: vMid, depth: depth + 1)
                appendSubdivided(p0: mid, v0: vMid, p1: p1, v1: v1, depth: depth + 1)
            } else {
                result.append(ProgressKeyframe(time: (p1 - startPosition) / playbackRate, progress: v1))
            }
        }

        let firstVal = eval(anchors[0])
        result.append(ProgressKeyframe(time: 0, progress: firstVal))

        for i in 0..<(anchors.count - 1) {
            let segStart = anchors[i]
            let segEnd = anchors[i + 1]
            let span = segEnd - segStart
            guard span > 1e-9 else { continue }

            let vStart = eval(segStart)
            let vEnd = eval(segEnd)
            // Flat segment between knots needs only its endpoints.
            if abs(vEnd - vStart) <= flatEpsilon {
                result.append(ProgressKeyframe(time: (segEnd - startPosition) / playbackRate, progress: vEnd))
                continue
            }

            let stepCount: Int
            if trackStep.isFinite, trackStep > 0 {
                let rawSteps = ceil(span / trackStep)
                if rawSteps.isFinite, rawSteps < Double(maxStepsPerSegment) {
                    stepCount = max(1, Int(rawSteps))
                } else {
                    stepCount = maxStepsPerSegment
                }
            } else {
                stepCount = maxStepsPerSegment
            }
            var prevPos = segStart
            var prevVal = vStart
            for step in 1...stepCount {
                let nextPos = (step == stepCount) ? segEnd : (segStart + span * Double(step) / Double(stepCount))
                let nextVal = (step == stepCount) ? vEnd : eval(nextPos)
                appendSubdivided(p0: prevPos, v0: prevVal, p1: nextPos, v1: nextVal, depth: 0)
                prevPos = nextPos
                prevVal = nextVal
            }
        }

        return result
    }

    private static func collapseFlatProgressRuns(_ samples: [ProgressKeyframe]) -> [ProgressKeyframe] {
        guard samples.count > 1 else { return samples }
        var out: [ProgressKeyframe] = []
        out.reserveCapacity(samples.count)

        for sample in samples {
            // Stop once progress reaches 1.
            let clamped = ProgressKeyframe(time: sample.time, progress: min(1.0, max(0.0, sample.progress)))
            if let last = out.last, abs(clamped.time - last.time) <= flatEpsilon {
                out[out.count - 1] = clamped
                continue
            }
            if out.count >= 2 {
                let prev = out[out.count - 1]
                let prev2 = out[out.count - 2]
                if abs(prev.progress - prev2.progress) <= flatEpsilon,
                   abs(clamped.progress - prev.progress) <= flatEpsilon {
                    out[out.count - 1] = clamped
                    continue
                }
            }
            out.append(clamped)
            if clamped.progress >= 1.0 - flatEpsilon {
                break
            }
        }

        return out
    }

    private static func collapseFlatOffsetRuns(_ samples: [OffsetKeyframe]) -> [OffsetKeyframe] {
        guard samples.count > 1 else { return samples }
        var out: [OffsetKeyframe] = []
        out.reserveCapacity(samples.count)

        for sample in samples {
            if let last = out.last, abs(sample.time - last.time) <= flatEpsilon {
                out[out.count - 1] = sample
                continue
            }
            if out.count >= 2 {
                let prev = out[out.count - 1]
                let prev2 = out[out.count - 2]
                if abs(prev.offset - prev2.offset) <= 1e-6,
                   abs(sample.offset - prev.offset) <= 1e-6 {
                    out[out.count - 1] = sample
                    continue
                }
            }
            out.append(sample)
        }

        if out.count == 2, abs(out[0].offset - out[1].offset) <= 1e-6 {
            return [out[0]]
        }
        return out
    }

    // MARK: - Caret Waiting & Word Pop

    private static func buildWaitingIntervals(
        line: LyricLine,
        nextTimestamp: Double,
        currentPosition: Double,
        playbackRate: Double
    ) -> [WaitingInterval] {
        var sungIntervals: [(start: Double, end: Double)] = []
        if line.words.isEmpty {
            let endPos = line.timestamp + LyricsState.effectiveLineDuration(line: line, nextTimestamp: nextTimestamp)
            if endPos > line.timestamp {
                sungIntervals.append((line.timestamp, endPos))
            }
        } else {
            let lineEnd = line.duration.map { line.timestamp + $0 } ?? nextTimestamp
            var rawIntervals: [(start: Double, end: Double)] = []
            for (i, word) in line.words.enumerated() {
                let fallbackEnd = (i + 1 < line.words.count) ? line.words[i + 1].timestamp : lineEnd
                let wordEnd = word.duration.map { word.timestamp + $0 } ?? fallbackEnd
                guard wordEnd > word.timestamp else { continue }
                rawIntervals.append((word.timestamp, wordEnd))
            }
            // Word starts can run backwards in text order (edited or out-of-order markers).
            rawIntervals.sort { $0.start < $1.start }
            for interval in rawIntervals {
                if let last = sungIntervals.last, interval.start <= last.end + 1e-9 {
                    sungIntervals[sungIntervals.count - 1].end = max(last.end, interval.end)
                } else {
                    sungIntervals.append(interval)
                }
            }
        }

        var waiting: [WaitingInterval] = []
        var cursor = currentPosition
        for interval in sungIntervals where interval.end > currentPosition + 1e-9 {
            if interval.start > cursor + 1e-9 {
                waiting.append(WaitingInterval(
                    start: (cursor - currentPosition) / playbackRate,
                    end: (interval.start - currentPosition) / playbackRate
                ))
            }
            cursor = max(cursor, interval.end)
        }
        waiting.append(WaitingInterval(
            start: max(0, (cursor - currentPosition) / playbackRate),
            end: nil
        ))
        return waiting
    }

    private static func buildWordPopEvents(
        words: [WordTimestamp],
        boundaries: [Double]?,
        currentPosition: Double,
        playbackRate: Double,
        attack: Double = 0.08,
        release: Double = 0.32
    ) -> [WordPopEvent] {
        guard let boundaries, boundaries.count == words.count + 1 else { return [] }
        var events: [WordPopEvent] = []
        let totalDur = attack + release

        for (i, word) in words.enumerated() {
            let startFrac = boundaries[i]
            let endFrac = boundaries[i + 1]
            let nextWordStart = (i + 1 < words.count) ? words[i + 1].timestamp : .infinity
            let effectiveEnd = min(word.timestamp + totalDur, nextWordStart)
            guard effectiveEnd > currentPosition + 1e-9,
                  effectiveEnd > word.timestamp + 1e-9,
                  endFrac > startFrac
            else { continue }

            let effectiveStart = max(currentPosition, word.timestamp)
            let startTime = (effectiveStart - currentPosition) / playbackRate
            let endTime = (effectiveEnd - currentPosition) / playbackRate

            func strength(at pos: Double) -> Double {
                let elapsed = pos - word.timestamp
                if elapsed <= 0 { return 0 }
                if elapsed < attack { return elapsed / attack }
                return max(0, 1.0 - (elapsed - attack) / release)
            }

            let initialStrength = strength(at: effectiveStart)
            let finalStrength = strength(at: effectiveEnd)
            let peakPos = word.timestamp + attack
            let peakTime: Double
            let peakStrength: Double
            if effectiveStart < peakPos, effectiveEnd > peakPos {
                peakTime = (peakPos - currentPosition) / playbackRate
                peakStrength = 1.0
            } else if effectiveEnd <= peakPos {
                peakTime = endTime
                peakStrength = finalStrength
            } else {
                peakTime = startTime
                peakStrength = initialStrength
            }

            events.append(WordPopEvent(
                wordIndex: i,
                startFraction: startFrac,
                endFraction: endFrac,
                startTime: startTime,
                peakTime: peakTime,
                endTime: endTime,
                initialStrength: initialStrength,
                peakStrength: peakStrength,
                finalStrength: finalStrength
            ))
        }

        return events
    }
}
