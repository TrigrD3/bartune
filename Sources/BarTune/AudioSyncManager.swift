import Accelerate
import AppKit
import AVFoundation
import Combine
import Foundation

enum SystemAudioCapturePermission: Equatable, Sendable {
    case unknown
    case granted
    case denied
}

struct CapturedAudio: Sendable {
    let samples: [Float]
    var side: [Float] = []
    let sampleRate: Double
    var captureDelay: Double?
    var capturedAt: Double?
    var startsNewSpan = false

    func firstSampleUptime(deliveredAt: Double) -> Double {
        capturedAt ?? (deliveredAt - (captureDelay ?? 0))
    }

    func trimmingBefore(_ boundary: Double, deliveredAt: Double) -> CapturedAudio? {
        guard deliveredAt > boundary else { return nil }
        let start = firstSampleUptime(deliveredAt: deliveredAt)
        guard start < boundary else { return self }

        guard sampleRate > 0, !samples.isEmpty,
              start + Double(samples.count - 1) / sampleRate >= boundary
        else { return nil }
        var count = Int((boundary - start) * sampleRate)
        if start + Double(count) / sampleRate < boundary { count += 1 }
        let retainedStart = start + Double(count) / sampleRate
        return CapturedAudio(
            samples: Array(samples.dropFirst(count)),
            side: Array(side.dropFirst(count)),
            sampleRate: sampleRate,
            captureDelay: max(0, deliveredAt - retainedStart),
            capturedAt: retainedStart,
            startsNewSpan: startsNewSpan
        )
    }
}

protocol AudioCaptureProviding: AnyObject {
    var onAudioSamples: (@Sendable (CapturedAudio) -> Void)? { get set }
    var onCaptureFailure: (@Sendable (Error) -> Void)? { get set }
    @MainActor func start(targetBundleIds: Set<String>, sampleRate: Int) async throws
    @MainActor func stop()
}

extension AudioCaptureProviding {
    var onCaptureFailure: (@Sendable (Error) -> Void)? {
        get { nil }
        set { _ = newValue }
    }
}

enum AudioLevel {
    static func normalizedForRecognition(_ samples: [Float], maxGain: Float = 100) -> [Float] {
        guard !samples.isEmpty else { return samples }
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
        var gain = normalizationGain(peak: peak, maxGain: maxGain)
        guard gain != 1 else { return samples }
        var scaled = [Float](repeating: 0, count: samples.count)
        vDSP_vsmul(samples, 1, &gain, &scaled, 1, vDSP_Length(samples.count))
        return scaled
    }

    static func normalizationGain(peak: Float, maxGain: Float = 100) -> Float {
        guard peak.isFinite, peak > 0.0001, maxGain.isFinite, maxGain > 0 else { return 1 }
        let gain = min(0.95 / peak, maxGain)
        return gain.isFinite && gain > 0 && (1 / gain).isFinite ? gain : 1
    }

    static func applySpanGain(
        _ samples: [Float],
        currentGain: inout Float?,
        maxGain: Float = 100,
        maxScaledPeak: Float = 10
    ) -> [Float] {
        guard !samples.isEmpty else { return samples }
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
        guard peak.isFinite, peak > 0.0001 else { return samples }
        if currentGain == nil {
            currentGain = normalizationGain(peak: peak, maxGain: maxGain)
        }
        guard var gain = currentGain, gain.isFinite, gain > 0 else { return samples }
        if peak * gain > maxScaledPeak {
            gain = maxScaledPeak / peak
            currentGain = gain
        }
        guard gain != 1 else { return samples }
        var scaled = [Float](repeating: 0, count: samples.count)
        vDSP_vsmul(samples, 1, &gain, &scaled, 1, vDSP_Length(samples.count))
        return scaled
    }
}

struct RawMixBuffer: Sendable {
    struct Segment: Sendable {
        var startTime: Double
        let rate: Double
        var samples: [Float]

        var endTime: Double {
            startTime + Double(samples.count) / Double(LyricsForcedAligner.sampleRate) * rate
        }
    }

    private static let maxSamples = 60 * LyricsForcedAligner.sampleRate
    private(set) var segments: [Segment] = []

    var latestEndTime: Double? { segments.last?.endTime }

    mutating func append(samples: [Float], startTime: Double, rate: Double) {
        guard !samples.isEmpty, rate > 0 else { return }
        if var last = segments.last,
           abs(startTime - last.endTime) <= 0.5,
           abs(rate - last.rate) <= 0.001 {
            last.samples.append(contentsOf: samples)
            segments[segments.count - 1] = last
        } else {
            segments.append(Segment(startTime: startTime, rate: rate, samples: samples))
        }
        trimToBudget()
    }

    mutating func merge(_ other: RawMixBuffer) {
        for segment in other.segments {
            append(samples: segment.samples, startTime: segment.startTime, rate: segment.rate)
        }
    }

    func slice(
        from startTime: Double,
        to endTime: Double,
        requiringStart: Double? = nil,
        requiringEnd: Double? = nil
    ) -> (startTime: Double, rate: Double, samples: [Float])? {
        guard endTime > startTime else { return nil }
        let reqStart = requiringStart ?? startTime
        let reqEnd = requiringEnd ?? endTime
        let sr = Double(LyricsForcedAligner.sampleRate)
        for segment in segments.reversed() {
            guard segment.startTime <= reqStart + 0.5, segment.endTime >= reqEnd - 0.5 else { continue }
            let clampedStart = max(segment.startTime, startTime)
            let clampedEnd = min(segment.endTime, endTime)
            guard clampedEnd > clampedStart else { continue }
            let startIdx = max(0, Int(((clampedStart - segment.startTime) / segment.rate * sr).rounded(.down)))
            let endIdx = min(segment.samples.count, Int(((clampedEnd - segment.startTime) / segment.rate * sr).rounded(.up)))
            guard endIdx > startIdx else { continue }
            let actualStart = segment.startTime + Double(startIdx) / sr * segment.rate
            return (actualStart, segment.rate, Array(segment.samples[startIdx..<endIdx]))
        }
        return nil
    }

    private mutating func trimToBudget() {
        var total = segments.reduce(0) { $0 + $1.samples.count }
        while total > Self.maxSamples, !segments.isEmpty {
            let excess = total - Self.maxSamples
            if segments[0].samples.count <= excess {
                total -= segments[0].samples.count
                segments.removeFirst()
            } else {
                let drop = excess
                let sr = Double(LyricsForcedAligner.sampleRate)
                segments[0].startTime += Double(drop) / sr * segments[0].rate
                segments[0].samples.removeFirst(drop)
                total -= drop
            }
        }
    }
}

enum AudioSampleExtractor {
    static func midSide(channels: [[Float]]) -> (mid: [Float], side: [Float]) {
        guard let first = channels.first else { return ([], []) }
        let count = channels.map(\.count).min() ?? 0
        guard channels.count > 1 else { return (Array(first.prefix(count)), []) }
        guard count > 0 else { return ([], []) }
        var mid = [Float](repeating: 0, count: count)
        var side = [Float](repeating: 0, count: count)
        let n = vDSP_Length(count)
        var half: Float = 0.5
        if channels.count == 2 {
            vDSP_vadd(channels[0], 1, channels[1], 1, &mid, 1, n)
            vDSP_vsmul(mid, 1, &half, &mid, 1, n)
            vDSP_vsub(channels[1], 1, channels[0], 1, &side, 1, n)
            vDSP_vsmul(side, 1, &half, &side, 1, n)
            return (mid, side)
        }
        var scale = 1 / Float(channels.count)
        for channel in channels {
            vDSP_vadd(mid, 1, channel, 1, &mid, 1, n)
        }
        vDSP_vsmul(mid, 1, &scale, &mid, 1, n)
        vDSP_vsub(channels[1], 1, channels[0], 1, &side, 1, n)
        vDSP_vsmul(side, 1, &half, &side, 1, n)
        return (mid, side)
    }

    static func deinterleave(_ samples: [Float], channelCount: Int) -> [[Float]] {
        guard channelCount > 1 else { return [samples] }
        let frames = samples.count / channelCount
        guard frames > 0 else { return Array(repeating: [], count: channelCount) }
        let stride = Int32(channelCount)
        let n = Int32(frames)
        return samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return Array(repeating: [], count: channelCount) }
            return (0..<channelCount).map { channel in
                var output = [Float](repeating: 0, count: frames)
                output.withUnsafeMutableBufferPointer { destination in
                    if let dst = destination.baseAddress {
                        cblas_scopy(n, base.advanced(by: channel), stride, dst, 1)
                    }
                }
                return output
            }
        }
    }
}

enum SystemAudioCaptureError: LocalizedError, Equatable {
    case unresolvedPlayer

    var errorDescription: String? {
        "Can't find the active music player."
    }
}

struct AudioCaptureBatcher {
    let targetDuration: Double
    private var samples: [Float] = []
    private var side: [Float] = []
    private var sampleRate: Double = 0
    private var firstCapturedAt: Double?
    private var firstCaptureDelay: Double?
    private var hasSide = false
    private var startsNewSpan = false

    init(targetDuration: Double = 0.20) {
        self.targetDuration = targetDuration
    }

    mutating func append(_ audio: CapturedAudio, deliveryUptime: Double = ProcessInfo.processInfo.systemUptime) -> [CapturedAudio] {
        guard !audio.samples.isEmpty, audio.sampleRate > 0 else { return [] }
        let incomingHasSide = audio.side.count == audio.samples.count
        var ready: [CapturedAudio] = []

        if !samples.isEmpty {
            let rateChanged = abs(audio.sampleRate - sampleRate) > 0.5
            let sideChanged = incomingHasSide != hasSide
            let gapDetected: Bool = if let firstAt = firstCapturedAt, let nextAt = audio.capturedAt {
                abs(nextAt - (firstAt + Double(samples.count) / sampleRate)) > 0.05
            } else {
                false
            }
            if rateChanged || sideChanged || gapDetected || audio.startsNewSpan,
               let flushed = flush(deliveryUptime: deliveryUptime) {
                ready.append(flushed)
            }
        }

        if samples.isEmpty {
            sampleRate = audio.sampleRate
            firstCapturedAt = audio.capturedAt
            firstCaptureDelay = audio.captureDelay
            hasSide = incomingHasSide
            startsNewSpan = audio.startsNewSpan
            let targetSamples = max(audio.samples.count, Int((audio.sampleRate * targetDuration).rounded()))
            samples.reserveCapacity(targetSamples)
            if incomingHasSide {
                side.reserveCapacity(targetSamples)
            }
        }

        samples.append(contentsOf: audio.samples)
        if hasSide {
            side.append(contentsOf: audio.side)
        }

        if Double(samples.count) / sampleRate >= targetDuration, let flushed = flush(deliveryUptime: deliveryUptime) {
            ready.append(flushed)
        }
        return ready
    }

    mutating func flush(deliveryUptime: Double = ProcessInfo.processInfo.systemUptime) -> CapturedAudio? {
        guard !samples.isEmpty else { return nil }
        let out = CapturedAudio(
            samples: samples,
            side: hasSide ? side : [],
            sampleRate: sampleRate,
            captureDelay: firstCapturedAt.map { max(firstCaptureDelay ?? 0, deliveryUptime - $0) } ?? firstCaptureDelay,
            capturedAt: firstCapturedAt,
            startsNewSpan: startsNewSpan
        )
        samples.removeAll(keepingCapacity: false)
        side.removeAll(keepingCapacity: false)
        sampleRate = 0
        firstCapturedAt = nil
        firstCaptureDelay = nil
        hasSide = false
        startsNewSpan = false
        return out
    }
}

protocol AudioChunkTranscribing: AnyObject, Sendable {
    func transcribe(_ request: AudioSyncManager.AudioChunkRequest) async throws -> [RecognizedAudioWord]
    func shutdown()
    var hasHeldAudio: Bool { get }
    func finishRun(continuesAfterGap: Bool) throws -> [RecognizedAudioWord]
}

extension AudioChunkTranscribing {
    var hasHeldAudio: Bool { false }

    // swiftlint:disable:next unneeded_throws_rethrows
    func finishRun(continuesAfterGap _: Bool) throws -> [RecognizedAudioWord] {
        []
    }
}

struct AudioSampleBuffer: Sendable {
    struct Span: Equatable, Sendable {
        var offset: Int
        var time: Double
        var followsDrop: Bool
    }

    private(set) var storage: [Float] = []
    private(set) var sampleBufferHead: Int = 0
    private var sideStorage: [Float] = []
    private var sideHead: Int = 0
    private(set) var spans: [Span] = []
    private var nextSpanFollowsDrop = false

    var count: Int { storage.count - sampleBufferHead }
    var sideCount: Int { sideStorage.count - sideHead }
    var isEmpty: Bool { storage.count == sampleBufferHead }
    var firstSpanTime: Double? { spans.first?.time }
    var hasFullSide: Bool { sideCount == count }

    func endPosition(sampleRate: Double, rate: Double) -> Double? {
        guard let last = spans.last else { return nil }
        let duration = Double(count - last.offset) / max(sampleRate, 1)
        return last.time + duration * rate
    }

    mutating func append(mid: [Float], side: [Float]) {
        storage.append(contentsOf: mid)
        if side.count == mid.count {
            sideStorage.append(contentsOf: side)
        } else {
            sideStorage.removeAll(keepingCapacity: true)
            sideHead = 0
        }
    }

    mutating func appendSpan(time: Double, followsDrop: Bool) {
        spans.append(Span(offset: count, time: time, followsDrop: followsDrop || nextSpanFollowsDrop))
        nextSpanFollowsDrop = false
    }

    mutating func clearFirstSpanDropFlag() {
        if !spans.isEmpty {
            spans[0].followsDrop = false
        }
    }

    mutating func markFirstSpanDropFlag() {
        if spans.isEmpty {
            nextSpanFollowsDrop = true
        } else {
            spans[0].followsDrop = true
        }
    }

    func prefix(_ frameCount: Int) -> (mid: [Float], side: [Float], spans: [Span]) {
        let clamped = max(0, min(frameCount, count))
        let midSlice = Array(storage[sampleBufferHead..<(sampleBufferHead + clamped)])
        let sideSlice = hasFullSide ? Array(sideStorage[sideHead..<(sideHead + clamped)]) : []
        let prefixSpans = Array(spans.prefix { $0.offset < clamped })
        return (midSlice, sideSlice, prefixSpans)
    }

    func allSamples() -> (mid: [Float], side: [Float], spans: [Span]) {
        prefix(count)
    }

    mutating func removePrefix(_ trimCount: Int, sampleRate: Double, rate: Double) {
        guard trimCount > 0 else { return }
        if trimCount >= count {
            discard(keepingCapacity: true)
            return
        }
        let unpairedCount = count - sideCount
        sampleBufferHead += trimCount
        if trimCount > unpairedCount {
            sideHead += trimCount - unpairedCount
        }
        if sampleBufferHead * 2 >= storage.count {
            storage.removeFirst(sampleBufferHead)
            sampleBufferHead = 0
        }
        if sideHead >= sideStorage.count {
            sideStorage.removeAll(keepingCapacity: true)
            sideHead = 0
        } else if sideHead > 0, sideHead * 2 >= sideStorage.count {
            sideStorage.removeFirst(sideHead)
            sideHead = 0
        }
        guard let index = spans.lastIndex(where: { $0.offset <= trimCount }) else { return }
        let span = spans[index]
        let start = span.time + Double(trimCount - span.offset) / max(sampleRate, 1) * rate
        spans.removeFirst(index)
        spans[0] = Span(offset: 0, time: start, followsDrop: span.followsDrop)
        for idx in spans.indices.dropFirst() {
            spans[idx].offset -= trimCount
        }
    }

    mutating func discard(keepingCapacity: Bool = true) {
        storage.removeAll(keepingCapacity: keepingCapacity)
        sampleBufferHead = 0
        sideStorage.removeAll(keepingCapacity: keepingCapacity)
        sideHead = 0
        spans.removeAll(keepingCapacity: keepingCapacity)
        nextSpanFollowsDrop = false
    }
}

@MainActor
final class AudioSyncManager {
    struct Dependencies {
        var capture: AudioCaptureProviding
        var cacheQueue = DispatchQueue(label: "com.arya.bartune.audiosynccache", qos: .utility)
        var chunkDurationSeconds: Double
        var sustainedSilenceThreshold: Double = 6.0
        var launchLyricsAligner: @Sendable (
            _ lines: [LyricLine],
            _ anchors: [Int: ClosedRange<Double>]
        ) async -> AudioChunkTranscribing? = {
            await LyricsAlignerModel.launch(lines: $0, anchors: $1)
        }
        var launchLyricsAlignerWithPriors: (
            @Sendable (
                _ lines: [LyricLine],
                _ anchors: [Int: ClosedRange<Double>],
                _ priorLines: [Int: LyricLine]
            ) async -> AudioChunkTranscribing?
        )?
        var activeAlignmentModel: @Sendable () -> String? = { nil }
        var isVocalSeparatorInstalled: @Sendable () -> Bool = { VocalSeparatorModel.hasPackage() }
        var launchVocalSeparator: @Sendable () async -> VocalIsolating? = { await VocalSeparatorModel.launch() }
        var resampleForRecognition: @Sendable ([Float], Double, Double) -> [Float]? = {
            AudioResampler.resample($0, from: $1, to: $2)
        }
        var vocalEnvelopeNow: @Sendable () -> ContinuousClock.Instant = { .now }
        var vocalEnvelopeSleep: @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await Task.sleep(until: $0, clock: .continuous)
        }
        var releaseCachedModel: @Sendable () -> Void = { LyricsAlignerModel.releaseCachedModel() }
        var releaseCachedVocalSeparator: @Sendable () -> Void = { VocalSeparatorModel.releaseCachedModel() }
        var idleModelReleaseDelay: Duration = .seconds(60)
        var pausedTailFlushDelay: Duration = .seconds(3)
        var idleModelReleaseSleep: @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
        var noAudioWatchdogSleep: @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
        var alignmentPersistInterval: TimeInterval = 30.0
        var alignmentPersistNow: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var audioSyncCacheLimit: @Sendable () -> Int = { LyricsDiskCache.configuredMaxEntries() }
        var backgroundTaskPriority: TaskPriority = .background
        var audioBatchQoS: DispatchQoS = .utility

        static func live() -> Dependencies {
            let launchWithPriors: @Sendable ([LyricLine], [Int: ClosedRange<Double>], [Int: LyricLine]) async -> AudioChunkTranscribing? = {
                await LyricsAlignerModel.launch(lines: $0, anchors: $1, priorLines: $2)
            }
            return Dependencies(
                capture: ProcessTapAudioCapture(),
                chunkDurationSeconds: 12.0,
                launchLyricsAlignerWithPriors: launchWithPriors,
                activeAlignmentModel: { LyricsAlignerModel.activeModelID() }
            )
        }
    }

    private let state: LyricsState
    private let cache: AudioSyncedLyricsCache
    private let dependencies: Dependencies
    let diagnostics: AudioSyncDiagnosticsModel
    private var capture: AudioCaptureProviding { dependencies.capture }

    private var activeTrackId: String?
    private var activeSourceBundleId: String?
    private var baseLines: [LyricLine] = []
    private var cachedAlignedLineCount = 0
    private var pendingResyncCacheRemoval: AudioSyncedLyricsRecord?
    private var sessionResumesSavedSync = false
    private var priorHeardWords: [RecognizedAudioWord] = []
    private var anchoredLines: [Int: LyricLine] = [:]
    private var lockedThisPlay: [Int: LyricLine] = [:]
    private var attemptedLineIDs: Set<Int> = []
    private var attemptedThisPlay: Set<Int> = []
    private var confidentLineIDs: Set<Int> = []
    private var nearlyConfidentLineIDs: Set<Int> = []
    private var acceptedSessionLines: [Int: LyricLine] = [:]
    private var priorUnlockedLines: [Int: LyricLine] = [:]
    private var refreshDisplayFallbackLines: [Int: LyricLine] = [:]
    private var sessionAlignmentModel: String?
    private var cachedChromaTemplates: [ChorusSelfSimilarity.CachedTemplate] = []
    private var activeTrackDuration: Double = 0
    private(set) var recognizedWords: [RecognizedAudioWord] = []
    var vocalEnvelope: VocalEnvelope { batchState.vocalEnvelopeSnapshot() }
    private(set) var vocalPitchContour = VocalPitchContour()
    private var publishedVocalEnvelope = VocalEnvelope()
    private var publishedVocalEnvelopeRevision: UInt64 = 0
    private var publishedVocalEnvelopeNeedsResync = false
    private var publishedEnvelopeBatchSequence: UInt64 = 0
    private var vocalEnvelopeSubscriberCount = 0
    private var vocalEnvelopeCache = LRUMemoryCache<VocalEnvelope>(capacity: 12)
    private var cachedDisplayEnvelope: (trackId: String, revision: UInt64, envelope: VocalEnvelope?)?
    private let vocalEnvelopeDidChangeSubject = PassthroughSubject<String, Never>()
    private var nextVocalEnvelopeNotifyAt = ContinuousClock.now
    private var pendingVocalEnvelopeNotification: Task<Void, Never>?

    var vocalEnvelopeDidChange: AnyPublisher<String, Never> {
        vocalEnvelopeDidChangeSubject
            .handleEvents(
                receiveSubscription: { [weak self] _ in
                    if Thread.isMainThread {
                        MainActor.assumeIsolated {
                            self?.vocalEnvelopeSubscriberCount += 1
                        }
                    } else {
                        Task { @MainActor [weak self] in
                            self?.vocalEnvelopeSubscriberCount += 1
                        }
                    }
                },
                receiveCancel: { [weak self] in
                    if Thread.isMainThread {
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.vocalEnvelopeSubscriberCount = max(0, self.vocalEnvelopeSubscriberCount - 1)
                        }
                    } else {
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.vocalEnvelopeSubscriberCount = max(0, self.vocalEnvelopeSubscriberCount - 1)
                        }
                    }
                }
            )
            .eraseToAnyPublisher()
    }

    private func notifyVocalEnvelopeChanged(for trackId: String, throttled: Bool) {
        guard vocalEnvelopeSubscriberCount > 0 else {
            publishedVocalEnvelopeNeedsResync = true
            publishedVocalEnvelopeRevision &+= 1
            return
        }
        let now = dependencies.vocalEnvelopeNow()
        let deadline = nextVocalEnvelopeNotifyAt
        if throttled, now < deadline {
            guard pendingVocalEnvelopeNotification == nil else { return }
            let sleepUntil = dependencies.vocalEnvelopeSleep
            pendingVocalEnvelopeNotification = Task { [weak self] in
                try? await sleepUntil(deadline)
                guard !Task.isCancelled, let self, self.activeTrackId == trackId else { return }
                self.notifyVocalEnvelopeChanged(for: trackId, throttled: false)
            }
            return
        }
        pendingVocalEnvelopeNotification?.cancel()
        pendingVocalEnvelopeNotification = nil
        nextVocalEnvelopeNotifyAt = now.advanced(by: .milliseconds(200))
        if publishedVocalEnvelopeNeedsResync {
            let (snapshot, seq) = batchState.vocalEnvelopeSnapshotWithSequence()
            publishedVocalEnvelope = snapshot
            publishedEnvelopeBatchSequence = seq
            publishedVocalEnvelopeNeedsResync = false
        }
        publishedVocalEnvelopeRevision &+= 1
        vocalEnvelopeDidChangeSubject.send(trackId)
    }

    func vocalEnvelope(for trackId: String?) -> VocalEnvelope? {
        if let trackId, trackId == activeTrackId {
            if publishedVocalEnvelopeNeedsResync {
                let (snapshot, seq) = batchState.vocalEnvelopeSnapshotWithSequence()
                publishedVocalEnvelope = snapshot
                publishedEnvelopeBatchSequence = seq
                publishedVocalEnvelopeNeedsResync = false
            }
            if let cached = cachedDisplayEnvelope,
               cached.trackId == trackId,
               cached.revision == publishedVocalEnvelopeRevision {
                return cached.envelope
            }
            let merged = VocalEnvelope.mergedForDisplay(cached: vocalEnvelopeCache[trackId], live: publishedVocalEnvelope)
            cachedDisplayEnvelope = (trackId, publishedVocalEnvelopeRevision, merged)
            return merged
        }
        guard let trackId else { return publishedVocalEnvelope.segments.isEmpty ? nil : publishedVocalEnvelope }
        return VocalEnvelope.mergedForDisplay(cached: vocalEnvelopeCache[trackId], live: VocalEnvelope())
    }
    private(set) var isLiveSyncActive: Bool = false
    private(set) var isCaptureRunning: Bool = false
    private var syncGeneration: UInt64 = 0
    private var captureTargetGeneration: UInt64 = 0
    private var captureStartAccepted = false

    private nonisolated static let seekTolerance: Double = 2.0
    private static let restartWindow: Double = 4.0
    nonisolated static let trackEndMargin: Double = 1.0

    let audioBatchQueue: DispatchQueue
    private let batchState = AudioBatchState()
    private var publishedBufferedSampleCount: Int = 0
    private var publishedChunkStartPos: Double?
    private var lastAppliedBatchSequence: UInt64 = 0
    private var lastPlayback: (position: Double, uptime: TimeInterval, rate: Double, isPlaying: Bool)?
    private struct ChunkOutcome: Sendable {
        let words: [RecognizedAudioWord]
        let pitch: VocalPitchContour.Segment?
        let chroma: AudioChromaProfile
        let usedVocalIsolation: Bool
        let rawMix: RawMixBuffer
        let rawMixRetriedLineIDs: Set<Int>
        let spanGain: Float?
    }

    private var cacheLoadTask: Task<Void, Never>?
    private var alignerStartupTask: Task<Void, Never>?
    private var chunkProcessingTask: Task<ChunkOutcome?, Never>?
    private var pendingTailFinalizations: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var pendingAlignmentSave: AudioSyncedLyricsRecord?
    private var lastAlignmentPersistTime: TimeInterval?
    private var modelIdleReleaseTask: Task<Void, Never>?
    private var pausedTailFlushTask: Task<Void, Never>?
    private var flushesPausedTail = false
    private var noAudioWatchdogTask: Task<Void, Never>?
    private var modelMayBeCached = false
    private var chunkEngine: AudioChunkTranscribing?
    private var vocalSeparator: VocalIsolating?
    private var sessionUsesVocalIsolation = false
    private var observedVocalIsolationInSession = false
    private var cachedRecordUsedVocalIsolation = false
    private var cachedPrecomputedLineTokens: [[LyricsAudioAligner.DisplayToken]] = []
    private var cachedPrecomputedChromaTokens: [[String]] = []
    private var chromaProfile = AudioChromaProfile()
    private var recognitionSpanGain: Float?
    private var rawMixBuffer = RawMixBuffer()
    private var rawMixRetriedLineIDs: Set<Int> = []
    private var silencePermissionFlagged = false
    private var chunkDurationSeconds: Double { dependencies.chunkDurationSeconds }

    var bufferedSampleCount: Int { publishedBufferedSampleCount }
    var currentChunkStartPos: Double? { publishedChunkStartPos }
    var isChunkProcessing: Bool { chunkProcessingTask != nil }

    init(
        state: LyricsState,
        cache: AudioSyncedLyricsCache = .default,
        dependencies: Dependencies = .live(),
        diagnostics: AudioSyncDiagnosticsModel? = nil
    ) {
        self.state = state
        self.cache = cache
        self.dependencies = dependencies
        self.diagnostics = diagnostics ?? AudioSyncDiagnosticsModel()
        self.nextVocalEnvelopeNotifyAt = dependencies.vocalEnvelopeNow()
        self.audioBatchQueue = DispatchQueue(label: "com.arya.bartune.audiobatch", qos: dependencies.audioBatchQoS)
    }

    func flushCacheOperations() async {
        flushPendingAlignmentIfNeeded()
        let tailTasks = pendingTailFinalizations.values.map(\.task)
        for task in tailTasks {
            await task.value
        }
        await cacheLoadTask?.value
        await withCheckedContinuation { continuation in
            dependencies.cacheQueue.async { continuation.resume() }
        }
    }

    private func removeCachedAlignment(trackId: String) {
        if trackId == activeTrackId {
            pendingAlignmentSave = nil
            lastAlignmentPersistTime = nil
        }
        dependencies.cacheQueue.async { [cache] in
            cache.remove(trackId: trackId)
        }
    }

    private func cacheActiveVocalEnvelopeIfNonEmpty() {
        let envelope = batchState.vocalEnvelopeSnapshot()
        guard let prevId = activeTrackId, !envelope.segments.isEmpty else { return }
        if let merged = VocalEnvelope.mergedPreservingCaptureOrder(cached: vocalEnvelopeCache[prevId], live: envelope) {
            vocalEnvelopeCache[prevId] = merged
            publishedVocalEnvelopeRevision &+= 1
            cachedDisplayEnvelope = nil
            notifyVocalEnvelopeChanged(for: prevId, throttled: false)
        }
    }

    private func schedulePausedTailFlush() {
        pausedTailFlushTask?.cancel()
        guard let trackId = activeTrackId else { return }
        let generation = syncGeneration
        let delay = dependencies.pausedTailFlushDelay
        pausedTailFlushTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.syncGeneration == generation, !self.state.isPlaying else { return }
            self.pausedTailFlushTask = nil
            self.flushesPausedTail = true
            self.dispatchChunkIfReady(trackId: trackId, generation: generation, flushingPartial: true)
        }
    }

    private func scheduleIdleModelReleaseIfNeeded() {
        guard modelMayBeCached, modelIdleReleaseTask == nil else { return }
        let delay = dependencies.idleModelReleaseDelay
        let sleepFor = dependencies.idleModelReleaseSleep
        let release = dependencies.releaseCachedModel
        let releaseSeparator = dependencies.releaseCachedVocalSeparator
        modelIdleReleaseTask = Task { [weak self] in
            do {
                try await sleepFor(delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.modelIdleReleaseTask = nil
            guard !self.isLiveSyncActive || (!self.state.isPlaying && !self.isCaptureRunning),
                  self.alignerStartupTask == nil
            else { return }
            if self.isLiveSyncActive {
                let generation = self.syncGeneration
                _ = await self.chunkProcessingTask?.value
                guard self.modelIdleReleaseTask == nil,
                      self.syncGeneration == generation,
                      self.isLiveSyncActive,
                      !self.state.isPlaying,
                      !self.isCaptureRunning
                else { return }
                self.chunkEngine?.shutdown()
                self.chunkEngine = nil
                self.vocalSeparator = nil
                self.batchState.setEngines(chunkEngine: nil, vocalSeparator: nil)
                self.discardBufferedAudio()
            }
            self.modelMayBeCached = false
            release()
            releaseSeparator()
        }
    }

    func stop() {
        for entry in pendingTailFinalizations.values {
            entry.task.cancel()
        }
        pendingTailFinalizations.removeAll()
        stopActiveSession()
    }

    func stopLiveSession() {
        stopActiveSession()
    }

    func cancelPendingTailFinalizations(cacheKey: String?) async {
        let trackIds = pendingTailFinalizations.keys.filter { trackId in
            cacheKey.map { AudioSyncedLyricsCache.cacheKey(forTrackId: trackId) == $0 } ?? true
        }
        for trackId in trackIds {
            pendingTailFinalizations.removeValue(forKey: trackId)?.task.cancel()
        }
        await withCheckedContinuation { continuation in
            dependencies.cacheQueue.async { continuation.resume() }
        }
    }

    func handleTrackChanged() {
        finalizeOutgoingTrackTailIfNeeded()
        stopActiveSession()
    }

    private func stopCapture(seekBoundary: TimeInterval? = nil) {
        captureTargetGeneration &+= 1
        captureStartAccepted = false
        isCaptureRunning = false
        batchState.stopCapture(captureTargetGeneration: captureTargetGeneration, seekBoundary: seekBoundary)
        capture.onAudioSamples = nil
        capture.onCaptureFailure = nil
        capture.stop()
        resetNoAudioWatchdog()
    }

    private func stopActiveSession() {
        flushPendingAlignmentIfNeeded()
        cacheActiveVocalEnvelopeIfNonEmpty()
        syncGeneration &+= 1
        isLiveSyncActive = false
        stopCapture()
        cacheLoadTask?.cancel()
        cacheLoadTask = nil
        alignerStartupTask?.cancel()
        alignerStartupTask = nil
        chunkProcessingTask?.cancel()
        chunkProcessingTask = nil
        pausedTailFlushTask?.cancel()
        pausedTailFlushTask = nil
        flushesPausedTail = false
        pendingVocalEnvelopeNotification?.cancel()
        pendingVocalEnvelopeNotification = nil
        chunkEngine?.shutdown()
        chunkEngine = nil
        vocalSeparator = nil
        sessionUsesVocalIsolation = false
        observedVocalIsolationInSession = false
        lastAppliedBatchSequence = batchState.stopSession(
            syncGeneration: syncGeneration,
            captureTargetGeneration: captureTargetGeneration
        )
        publishedBufferedSampleCount = 0
        publishedChunkStartPos = nil
        lastPlayback = nil
        silencePermissionFlagged = false
        scheduleIdleModelReleaseIfNeeded()
    }

    func handleTrackLoaded(
        track: TrackInfo,
        rawLines: [LyricLine],
        forceResync: Bool = false,
        onCacheLoad: (() -> Void)? = nil
    ) {
        let trackChanged = activeTrackId != track.id
        if trackChanged {
            finalizeOutgoingTrackTailIfNeeded()
        }
        if forceResync {
            if let pending = pendingTailFinalizations.removeValue(forKey: track.id) {
                pending.task.cancel()
            }
            if pendingAlignmentSave?.trackId == track.id {
                pendingAlignmentSave = nil
            }
            lastAlignmentPersistTime = nil
        }
        stopActiveSession()
        activeTrackId = track.id
        activeSourceBundleId = track.sourceBundleId
        pendingResyncCacheRemoval = nil
        baseLines = rawLines
        clearSessionAlignment()
        sessionAlignmentModel = dependencies.activeAlignmentModel()
        state.alignmentModelInstalled = sessionAlignmentModel != nil
        chromaProfile = AudioChromaProfile()
        recognitionSpanGain = nil
        rawMixBuffer = RawMixBuffer()
        rawMixRetriedLineIDs = []
        cachedChromaTemplates = []
        anchoredLines = [:]
        priorUnlockedLines = [:]
        activeTrackDuration = track.duration
        batchState.beginTrack(trackId: track.id, duration: track.duration, engine: state.audioSyncEngine)
        publishedVocalEnvelope = VocalEnvelope()
        publishedVocalEnvelopeRevision &+= 1
        vocalPitchContour = VocalPitchContour()
        if forceResync {
            vocalEnvelopeCache.removeValue(forKey: track.id)
        }
        cachedDisplayEnvelope = nil
        notifyVocalEnvelopeChanged(for: track.id, throttled: false)
        if trackChanged {
            diagnostics.clear()
        }

        let engine = state.audioSyncEngine
        guard engine != .off else {
            state.audioSyncStatus = .idle
            return
        }

        if forceResync {
            guard !rawLines.isEmpty else {
                state.audioSyncStatus = .idle
                return
            }
            let generation = syncGeneration
            let (removedRecord, removal) = AsyncStream<AudioSyncedLyricsRecord?>.makeStream()
            dependencies.cacheQueue.async { [cache] in
                removal.yield(cache.load(trackId: track.id))
                removal.finish()
            }
            cacheLoadTask = Task { [weak self] in
                var removed: AudioSyncedLyricsRecord?
                for await record in removedRecord {
                    removed = record
                }
                guard !Task.isCancelled,
                      let self,
                      self.syncGeneration == generation,
                      self.activeTrackId == track.id,
                      self.state.audioSyncEngine == engine
                else { return }
                self.cacheLoadTask = nil
                self.pendingResyncCacheRemoval = removed
                let cachedRecord = removed?.matchesSource(rawLines) == true
                    && removed?.needsRefresh(activeModel: self.sessionAlignmentModel) == false ? removed : nil
                self.startLiveSync(for: track, lines: rawLines, engine: engine, cachedRecord: cachedRecord)
            }
            return
        }

        state.audioSyncStatus = .idle
        let generation = syncGeneration
        let cacheQueue = dependencies.cacheQueue
        let pendingFinalization = pendingTailFinalizations[track.id]?.task
        cacheLoadTask = Task { [weak self, cache] in
            if let pendingFinalization {
                await pendingFinalization.value
            }
            let loaded: AudioSyncedLyricsRecord? = await withCheckedContinuation { continuation in
                cacheQueue.async {
                    continuation.resume(returning: cache.load(trackId: track.id))
                }
            }
            guard !Task.isCancelled,
                  let self,
                  self.syncGeneration == generation,
                  self.activeTrackId == track.id,
                  self.state.audioSyncEngine == engine
            else { return }
            self.cacheLoadTask = nil
            self.applyLoadedAlignment(loaded, track: track, rawLines: rawLines, engine: engine)
            onCacheLoad?()
        }
    }

    private func applyLoadedAlignment(
        _ loaded: AudioSyncedLyricsRecord?,
        track: TrackInfo,
        rawLines: [LyricLine],
        engine: AudioSyncEngine
    ) {
        let rawNonEmptyCount = rawLines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        let expectedSourceLineCount = rawNonEmptyCount > 0 ? rawNonEmptyCount : nil
        var cachedRecordForIsolation: AudioSyncedLyricsRecord?

        if !rawLines.isEmpty, loaded?.hasLowYieldLocks == true {
            if loaded?.matchesSource(rawLines) == true,
               loaded?.needsRefresh(activeModel: sessionAlignmentModel) == false {
                cachedRecordForIsolation = loaded
            }
            removeCachedAlignment(trackId: track.id)
            if rawLines != state.rawLyricLines {
                state.applyAudioSyncedLines(rawLines)
            }
        } else if let loaded {
            let current = rawLines.isEmpty
                || loaded.matchesSource(rawLines)
            let cached = (current && !rawLines.isEmpty) ? loaded.remapped(to: rawLines) : loaded
            let needsAlgorithmRefresh = current && !rawLines.isEmpty
                && cached.needsRefresh(activeModel: sessionAlignmentModel)
            if current, !needsAlgorithmRefresh {
                cachedRecordForIsolation = loaded
            }
            let reliable = current && cached.isReliable(expectedSourceLineCount: expectedSourceLineCount)
            let fillsIn = engine == .lyricsAlignment && cached.engine == .lyricsAlignment
            let canResume = reliable || (current && fillsIn && !rawLines.isEmpty
                && cached.canResumePartial(expectedSourceLineCount: expectedSourceLineCount))
            let locked = Set(cached.lockedLineIDs ?? [])
            let progress = Self.lyricsAlignmentProgress(lockedIDs: locked, settledIDs: cached.settledLineIDs, lines: rawLines)
            let complete = fillsIn ? progress.isFinished : cached.isComplete(expectedSourceLineCount: expectedSourceLineCount)
            let hasCurrentLockProgress = current && fillsIn && cached.lockedLineIDs != nil
            let isFullyLocked = progress.totalLines > 0 && progress.lockedLines == progress.totalLines
            let needsVocalIsolationRetry = current && !rawLines.isEmpty && fillsIn
                && !needsAlgorithmRefresh
                && !isFullyLocked
                && !cached.usedVocalIsolation
                && shouldIsolateVocals(for: cached)
            cachedRecordUsedVocalIsolation = (current && !needsAlgorithmRefresh) ? cached.usedVocalIsolation : false
            if rawLines.isEmpty ? reliable : complete && (canResume || hasCurrentLockProgress) && !needsVocalIsolationRetry && !needsAlgorithmRefresh {
                if baseLines.isEmpty {
                    baseLines = cached.lines
                }
                if canResume {
                    state.applyAudioSyncedLines(cached.lines)
                }
                state.audioSyncStatus = fillsIn && !rawLines.isEmpty
                    ? progress.status(engine: cached.engine)
                    : .cached(cached.engine)
                return
            }
            if needsAlgorithmRefresh {
                if canResume {
                    state.applyAudioSyncedLines(cached.lines)
                    cachedAlignedLineCount = 0
                    let aligned = cached.alignedLineIDs.map(Set.init) ?? Self.alignedLineIDs(in: cached.lines)
                    refreshDisplayFallbackLines = Dictionary(
                        cached.lines.filter { aligned.contains($0.id) }.map { ($0.id, $0) },
                        uniquingKeysWith: { _, latest in latest }
                    )
                }
            } else if canResume {
                state.applyAudioSyncedLines(cached.lines)
                cachedAlignedLineCount = cached.alignedLineCount
                if fillsIn {
                    let aligned = cached.alignedLineIDs.map(Set.init) ?? Self.alignedLineIDs(in: cached.lines)
                    anchoredLines = Dictionary(
                        cached.lines.filter { locked.contains($0.id) }.map { ($0.id, $0) },
                        uniquingKeysWith: { _, latest in latest }
                    )
                    acceptedSessionLines = Dictionary(
                        cached.lines.filter { aligned.contains($0.id) && !locked.contains($0.id) }.map { ($0.id, $0) },
                        uniquingKeysWith: { _, latest in latest }
                    )
                    priorUnlockedLines = acceptedSessionLines
                    cachedChromaTemplates = cached.chromaTemplates ?? []
                    attemptedLineIDs = needsVocalIsolationRetry ? [] : cached.settledLineIDs
                } else {
                    priorHeardWords = cached.heardWords ?? []
                }
                if needsVocalIsolationRetry {
                    cachedRecordForIsolation = cached
                }
            } else if needsVocalIsolationRetry {
                attemptedLineIDs = []
                cachedRecordForIsolation = cached
            } else if current {
                priorHeardWords = cached.heardWords ?? []
                let keepsAttempts = fillsIn && !rawLines.isEmpty && cached.lockedLineIDs != nil && !cached.settledLineIDs.isEmpty
                if keepsAttempts {
                    attemptedLineIDs = cached.settledLineIDs
                }
                if priorHeardWords.isEmpty, !cached.hasLowYieldLocks, !keepsAttempts {
                    removeCachedAlignment(trackId: track.id)
                }
            } else {
                removeCachedAlignment(trackId: track.id)
            }
        }

        guard !rawLines.isEmpty else {
            state.audioSyncStatus = .idle
            return
        }

        startLiveSync(for: track, lines: rawLines, engine: engine, cachedRecord: cachedRecordForIsolation)
    }

    func updateSourceBundle(for track: TrackInfo) {
        guard activeTrackId == track.id, activeSourceBundleId != track.sourceBundleId else { return }
        let previousTargets = Self.targetBundleIdentifiers(for: track.id, sourceBundleId: activeSourceBundleId)
        activeSourceBundleId = track.sourceBundleId
        let updatedTargets = Self.targetBundleIdentifiers(for: track.id, sourceBundleId: track.sourceBundleId)

        guard isLiveSyncActive, previousTargets != updatedTargets else { return }
        if isCaptureRunning {
            stopCapture()
        }
        clearNoAudioWarning()
        let boundary = ProcessInfo.processInfo.systemUptime
        discardBufferedAudio(seekBoundary: boundary, resetAudibleState: true)
        guard state.isPlaying else { return }
        startCaptureForCurrentTarget(trackId: track.id, engine: state.audioSyncEngine, generation: syncGeneration)
    }

    private func startCaptureForCurrentTarget(
        trackId: String,
        engine: AudioSyncEngine,
        generation: UInt64
    ) {
        captureTargetGeneration &+= 1
        captureStartAccepted = false
        isCaptureRunning = true
        resetNoAudioWatchdog()
        let captureGeneration = captureTargetGeneration
        batchState.beginCaptureTarget(captureGeneration: captureGeneration)
        installChunkHandler(trackId: trackId, generation: generation, captureGeneration: captureGeneration)
        capture.onCaptureFailure = { @Sendable [weak self] error in
            Task { @MainActor in
                self?.handleCaptureFailure(error, generation: generation, captureGeneration: captureGeneration)
            }
        }
        let targetBundles = Self.targetBundleIdentifiers(for: trackId, sourceBundleId: activeSourceBundleId)
        let sampleRate = sessionUsesVocalIsolation ? 44100 : 16000
        Task { [weak self] in
            guard let self,
                  self.syncGeneration == generation,
                  self.captureTargetGeneration == captureGeneration,
                  self.isLiveSyncActive,
                  self.activeTrackId == trackId,
                  self.state.audioSyncEngine == engine
            else { return }
            guard self.state.isPlaying else {
                self.stopCapture()
                return
            }
            do {
                try await self.capture.start(targetBundleIds: targetBundles, sampleRate: sampleRate)
                guard self.syncGeneration == generation,
                      self.captureTargetGeneration == captureGeneration,
                      self.isLiveSyncActive
                else { return }
                guard self.state.isPlaying else {
                    self.stopCapture()
                    return
                }
                self.captureStartAccepted = true
                self.armNoAudioWatchdogIfNeeded()
            } catch {
                self.handleCaptureFailure(error, generation: generation, captureGeneration: captureGeneration)
            }
        }
    }

    nonisolated static func targetBundleIdentifiers(for track: TrackInfo) -> Set<String> {
        targetBundleIdentifiers(for: track.id, sourceBundleId: track.sourceBundleId)
    }

    nonisolated static func targetBundleIdentifiers(for trackId: String, sourceBundleId: String? = nil) -> Set<String> {
        if trackId.hasPrefix("spotify:") {
            return ["com.spotify.client"]
        }
        if trackId.hasPrefix("music:") {
            return ["com.apple.Music"]
        }
        if trackId.hasPrefix("browser:") {
            if let sourceBundleId, !sourceBundleId.isEmpty {
                return [sourceBundleId]
            }
            return [
                "com.google.Chrome",
                "company.thebrowser.Browser",
                "com.brave.Browser",
                "com.microsoft.edgemac",
                "com.apple.Safari",
            ]
        }
        return []
    }

    func handlePlaybackStateChanged(isPlaying: Bool, position: Double, playbackRate: Double? = nil) {
        let resolvedRate = Self.sanitizedPlaybackRate(playbackRate ?? state.playbackRate)
        discardChunkIfSeeked(to: position, playbackRate: resolvedRate, isPlaying: isPlaying)
        guard isLiveSyncActive else { return }
        if isPlaying {
            modelIdleReleaseTask?.cancel()
            modelIdleReleaseTask = nil
            pausedTailFlushTask?.cancel()
            pausedTailFlushTask = nil
            flushesPausedTail = false
            if !isCaptureRunning, let trackId = activeTrackId {
                if chunkEngine != nil {
                    startCaptureForCurrentTarget(trackId: trackId, engine: state.audioSyncEngine, generation: syncGeneration)
                    dispatchChunkIfReady(trackId: trackId, generation: syncGeneration)
                } else if alignerStartupTask == nil, state.audioSyncEngine == .lyricsAlignment {
                    if dependencies.activeAlignmentModel() == sessionAlignmentModel {
                        startLyricsAlignmentSync(trackId: trackId, lines: baseLines, isolateVocals: sessionUsesVocalIsolation)
                    } else {
                        resumeNextPassFromCache()
                    }
                }
            }
            armNoAudioWatchdogIfNeeded()
        } else {
            if isCaptureRunning {
                stopCapture(seekBoundary: ProcessInfo.processInfo.systemUptime)
                persistCurrentAlignmentIfReady()
                schedulePausedTailFlush()
            } else {
                resetNoAudioWatchdog()
            }
            scheduleIdleModelReleaseIfNeeded()
        }
    }

    private nonisolated static func sanitizedPlaybackRate(_ rate: Double) -> Double {
        (rate.isFinite && rate > 0) ? rate : 1.0
    }

    private func discardBufferedAudio(
        keepingCapacity: Bool = true,
        chunkPlaybackRate: Double? = nil,
        pendingSeekPos: Double?? = nil,
        seekBoundary: TimeInterval? = nil,
        resetFinalChunk: Bool = false,
        resetAudibleState: Bool = false
    ) {
        let seq = batchState.discardBufferedAudio(
            keepingCapacity: keepingCapacity,
            chunkPlaybackRate: chunkPlaybackRate,
            pendingSeekPos: pendingSeekPos,
            seekBoundary: seekBoundary,
            resetFinalChunk: resetFinalChunk,
            resetAudibleState: resetAudibleState
        )
        lastAppliedBatchSequence = seq
        publishedBufferedSampleCount = 0
        publishedChunkStartPos = nil
    }

    private func discardChunkIfSeeked(to position: Double, playbackRate: Double, isPlaying: Bool) {
        guard state.audioSyncEngine == .lyricsAlignment, isLiveSyncActive || lastPlayback != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let last = lastPlayback
        lastPlayback = (position, now, playbackRate, isPlaying)
        if let last,
           position <= Self.restartWindow * max(1, playbackRate),
           last.position - position > Self.seekTolerance,
           !baseLines.isEmpty {
            if hasLowYieldLocks {
                state.applyAudioSyncedLines(baseLines)
                resyncCurrentTrack()
                return
            }
            if isLiveSyncActive,
               !lockedThisPlay.isEmpty,
               Self.lyricsAlignmentProgress(lockedIDs: lockedLineIDs, settledIDs: attemptedLineIDs, lines: baseLines).isFinished {
                resumeNextPassFromCache()
                return
            }
        }
        guard isLiveSyncActive else { return }
        let fallback = last.map {
            AudioBatchState.SeekFallback(
                expected: $0.position + ($0.isPlaying ? (now - $0.uptime) * $0.rate : 0),
                rate: $0.rate
            )
        }
        if let seq = batchState.discardChunkIfSeeked(
            to: position,
            playbackRate: playbackRate,
            now: now,
            seekTolerance: Self.seekTolerance,
            fallback: fallback
        ) {
            lastAppliedBatchSequence = seq
            publishedBufferedSampleCount = 0
            publishedChunkStartPos = nil
        }
    }

    private func resumeNextPassFromCache() {
        guard let trackId = activeTrackId, !baseLines.isEmpty else { return }
        let track = TrackInfo(
            id: trackId,
            title: "",
            artist: "",
            album: "",
            duration: activeTrackDuration,
            artworkURL: nil,
            sourceBundleId: activeSourceBundleId
        )
        handleTrackLoaded(track: track, rawLines: baseLines, forceResync: false)
    }

    func resyncCurrentTrack() {
        guard let trackId = activeTrackId, !baseLines.isEmpty else { return }
        let track = TrackInfo(
            id: trackId,
            title: "",
            artist: "",
            album: "",
            duration: activeTrackDuration,
            artworkURL: nil,
            sourceBundleId: activeSourceBundleId
        )
        handleTrackLoaded(track: track, rawLines: baseLines, forceResync: true)
    }

    nonisolated static let autoVocalIsolationMinAttemptedLines = 10

    nonisolated static func shouldAutoIsolate(for record: AudioSyncedLyricsRecord?) -> Bool {
        guard let record, record.engine == .lyricsAlignment else { return false }
        let lockedIDs = Set(record.lockedLineIDs ?? [])
        let attemptedIDs = lockedIDs.union(record.attemptedLineIDs ?? [])
        guard attemptedIDs.count >= autoVocalIsolationMinAttemptedLines else { return false }
        return lockedIDs.count * 5 < attemptedIDs.count * 2
    }

    nonisolated static func shouldIsolateVocals(
        mode: VocalIsolationMode,
        isModelInstalled: Bool,
        cachedRecord: AudioSyncedLyricsRecord?
    ) -> Bool {
        guard isModelInstalled else { return false }
        switch mode {
        case .off:
            return false
        case .automatic:
            return shouldAutoIsolate(for: cachedRecord)
        case .on:
            return true
        }
    }

    private func shouldIsolateVocals(for cachedRecord: AudioSyncedLyricsRecord?) -> Bool {
        Self.shouldIsolateVocals(
            mode: state.vocalIsolationMode,
            isModelInstalled: dependencies.isVocalSeparatorInstalled(),
            cachedRecord: cachedRecord
        )
    }

    private func startLiveSync(
        for track: TrackInfo,
        lines: [LyricLine],
        engine: AudioSyncEngine,
        cachedRecord: AudioSyncedLyricsRecord?
    ) {
        guard !Self.targetBundleIdentifiers(for: track).isEmpty else {
            state.audioSyncStatus = .unavailable("Can't identify the active music player.")
            return
        }

        diagnostics.begin(engine: engine, track: track, totalLines: lines.count)
        switch engine {
        case .off:
            state.audioSyncStatus = .idle
        case .lyricsAlignment:
            startLyricsAlignmentSync(
                trackId: track.id,
                lines: lines,
                isolateVocals: shouldIsolateVocals(for: cachedRecord)
            )
        }
    }

    private func handleCaptureFailure(_ error: Error, generation: UInt64, captureGeneration: UInt64) {
        guard syncGeneration == generation, captureTargetGeneration == captureGeneration else { return }
        persistCurrentAlignmentIfReady()
        stopActiveSession()
        if let captureError = error as? ProcessTapCaptureError, captureError.isPermissionError {
            state.systemAudioCapturePermission = .denied
            state.audioSyncStatus = .permissionRequired(error.localizedDescription)
        } else {
            state.audioSyncStatus = .unavailable(error.localizedDescription)
        }
    }

    private func startLyricsAlignmentSync(trackId: String, lines: [LyricLine], isolateVocals: Bool) {
        modelIdleReleaseTask?.cancel()
        modelIdleReleaseTask = nil
        modelMayBeCached = true
        let generation = syncGeneration
        let launch = dependencies.launchLyricsAligner
        let launchWithPriors = dependencies.launchLyricsAlignerWithPriors
        sessionUsesVocalIsolation = isolateVocals
        let launchSeparator = isolateVocals ? dependencies.launchVocalSeparator : nil
        discardBufferedAudio(
            chunkPlaybackRate: Self.sanitizedPlaybackRate(state.playbackRate),
            pendingSeekPos: nil,
            resetFinalChunk: true
        )
        sessionResumesSavedSync = !anchoredLines.isEmpty || cachedAlignedLineCount > 0
        state.audioSyncStatus = .syncing(
            engine: .lyricsAlignment,
            alignedLines: anchoredLines.count,
            totalLines: lines.count,
            resumesSavedSync: sessionResumesSavedSync
        )

        let anchors = anchoredLines.compactMapValues(Self.sungSpan)
        let priorLines = priorUnlockedLines
        let tokenized = lines.map { LyricsAudioAligner.tokenizeLine($0.text) }
        cachedPrecomputedLineTokens = tokenized
        cachedPrecomputedChromaTokens = tokenized.map { tokens in
            tokens.map(\.normalized).filter { !$0.isEmpty }
        }
        alignerStartupTask = Task { [weak self] in
            async let engineTask: AudioChunkTranscribing? = {
                if let launchWithPriors {
                    return await launchWithPriors(lines, anchors, priorLines)
                }
                return await launch(lines, anchors)
            }()
            async let separatorTask: VocalIsolating? = {
                guard let launchSeparator else { return nil }
                return await launchSeparator()
            }()
            let engine = await engineTask
            let separator = engine != nil ? await separatorTask : nil
            guard let self,
                  !Task.isCancelled,
                  self.syncGeneration == generation,
                  self.activeTrackId == trackId,
                  self.state.audioSyncEngine == .lyricsAlignment
            else {
                guard let engine else { return }
                engine.shutdown()
                if let self, !self.isLiveSyncActive, self.alignerStartupTask == nil {
                    self.modelMayBeCached = true
                    self.scheduleIdleModelReleaseIfNeeded()
                }
                return
            }
            self.alignerStartupTask = nil
            guard let engine else {
                self.scheduleIdleModelReleaseIfNeeded()
                self.state.audioSyncStatus = .unavailable("Alignment model not installed or unsupported on this Mac.")
                return
            }
            self.chunkEngine = engine
            self.vocalSeparator = separator
            self.batchState.setEngines(chunkEngine: engine, vocalSeparator: separator)
            self.diagnostics.update { $0.localeIdentifier = "lyrics alignment" }
            if let removedRecord = self.pendingResyncCacheRemoval {
                self.pendingResyncCacheRemoval = nil
                let removalTrackId = trackId
                let removalCache = self.cache
                let removalQueue = self.dependencies.cacheQueue
                removalQueue.async {
                    guard removalCache.load(trackId: removalTrackId) == removedRecord else { return }
                    removalCache.remove(trackId: removalTrackId)
                }
            }
            self.beginChunkCapture(trackId: trackId, generation: generation)
        }
    }

    private func beginChunkCapture(trackId: String, generation: UInt64) {
        isLiveSyncActive = true
        batchState.setLiveSyncActive(true)
        lastPlayback = (
            currentPlaybackPosition(),
            ProcessInfo.processInfo.systemUptime,
            Self.sanitizedPlaybackRate(state.playbackRate),
            state.isPlaying
        )
        guard state.isPlaying else {
            scheduleIdleModelReleaseIfNeeded()
            return
        }
        startCaptureForCurrentTarget(trackId: trackId, engine: .lyricsAlignment, generation: generation)
    }

    private func resetNoAudioWatchdog() {
        noAudioWatchdogTask?.cancel()
        noAudioWatchdogTask = nil
        batchState.clearSilenceWatchdog()
    }

    private func armNoAudioWatchdogIfNeeded() {
        guard captureStartAccepted,
              isLiveSyncActive,
              state.isPlaying,
              !batchState.hasReceivedAudibleAudio,
              !silencePermissionFlagged,
              noAudioWatchdogTask == nil
        else { return }
        let threshold = max(0.05, dependencies.sustainedSilenceThreshold)
        let sleepFor = dependencies.noAudioWatchdogSleep
        let captureGeneration = captureTargetGeneration
        batchState.setNoAudioObservationStartedAt(ProcessInfo.processInfo.systemUptime)
        noAudioWatchdogTask = Task { [weak self] in
            do {
                try await sleepFor(.seconds(threshold))
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.captureTargetGeneration == captureGeneration,
                  self.isLiveSyncActive,
                  self.state.isPlaying,
                  !self.batchState.hasReceivedAudibleAudio
            else { return }
            self.showNoAudioWarning()
        }
    }

    private func installChunkHandler(trackId: String, generation: UInt64, captureGeneration: UInt64) {
        let batchConfig = AudioBatchState.BatchConfig(
            trackId: trackId,
            generation: generation,
            captureGeneration: captureGeneration,
            sustainedSilenceThreshold: dependencies.sustainedSilenceThreshold,
            chunkDurationSeconds: dependencies.chunkDurationSeconds
        )
        let clockProvider: @Sendable () -> LyricsState.PlaybackClockSnapshot = { [state] in
            state.currentPlaybackClock()
        }
        let playbackNow = state.now
        capture.onAudioSamples = { @Sendable [weak self] batch in
            let deliveredAt = ProcessInfo.processInfo.systemUptime
            let playbackClock = clockProvider()
            guard playbackClock.isPlaying else { return }
            self?.enqueueAudioBatch(
                batch,
                deliveredAt: deliveredAt,
                deliveredPosition: playbackClock.position(at: playbackNow()),
                playbackClock: playbackClock,
                config: batchConfig
            )
        }
    }

    private nonisolated func enqueueAudioBatch(
        _ batch: CapturedAudio,
        deliveredAt: TimeInterval,
        deliveredPosition: Double,
        playbackClock: LyricsState.PlaybackClockSnapshot,
        config: AudioBatchState.BatchConfig
    ) {
        audioBatchQueue.async { [weak self] in
            guard let self else { return }
            guard let commit = self.batchState.processBatch(
                batch,
                deliveredAt: deliveredAt,
                deliveredPosition: deliveredPosition,
                playbackClock: playbackClock,
                config: config
            ) else { return }
            Task { @MainActor [weak self] in
                self?.applyBatchCommit(
                    commit,
                    trackId: config.trackId,
                    generation: config.generation,
                    captureGeneration: config.captureGeneration
                )
            }
        }
    }

    private func applyBatchCommit(
        _ commit: AudioBatchState.BatchCommit,
        trackId: String,
        generation: UInt64,
        captureGeneration: UInt64
    ) {
        guard syncGeneration == generation,
              captureTargetGeneration == captureGeneration,
              isLiveSyncActive,
              activeTrackId == trackId,
              state.audioSyncEngine == .lyricsAlignment
        else {
            if syncGeneration == generation, commit.readyChunk != nil {
                batchState.setChunkProcessingInFlight(false, generation: generation)
            }
            return
        }

        diagnostics.recordAudio(totalSeconds: commit.capturedSeconds)
        diagnostics.recordCaptureSampleRate(commit.sampleRate)
        if let delay = commit.captureDelay {
            diagnostics.recordCaptureDelay(delay)
        }
        if commit.becameAudible {
            resetNoAudioWatchdog()
            if state.systemAudioCapturePermission != .granted {
                state.systemAudioCapturePermission = .granted
            }
            clearNoAudioWarning()
        }
        if commit.triggerNoAudioWarning {
            showNoAudioWarning()
        }
        if let delta = commit.vocalEnvelopeDelta {
            if vocalEnvelopeSubscriberCount > 0 {
                if !publishedVocalEnvelopeNeedsResync, commit.batchSequence > publishedEnvelopeBatchSequence {
                    publishedVocalEnvelope.applyDelta(delta)
                    publishedEnvelopeBatchSequence = commit.batchSequence
                }
                notifyVocalEnvelopeChanged(for: trackId, throttled: commit.hadPreviousEnvelopeFrames)
            } else {
                publishedVocalEnvelopeNeedsResync = true
                publishedVocalEnvelopeRevision &+= 1
            }
        }

        if commit.batchSequence > lastAppliedBatchSequence,
           batchState.bufferGeneration == commit.bufferGeneration {
            lastAppliedBatchSequence = commit.batchSequence
            publishedBufferedSampleCount = commit.bufferedCount
            publishedChunkStartPos = commit.chunkStartPos
        }

        if let chunk = commit.readyChunk {
            if batchState.bufferGeneration == chunk.bufferGeneration, chunkProcessingTask == nil,
               batchState.claimDispatchedChunk(chunk) {
                startChunkProcessingTask(chunk, trackId: trackId, generation: generation)
            } else {
                if chunkProcessingTask == nil {
                    batchState.setChunkProcessingInFlight(false, generation: generation)
                }
                dispatchChunkIfReady(trackId: trackId, generation: generation)
            }
        }
    }

    private func showNoAudioWarning() {
        resetNoAudioWatchdog()
        silencePermissionFlagged = true
        state.audioSyncStatus = .processTapNoAudioWarning
    }

    private func clearNoAudioWarning() {
        guard silencePermissionFlagged else { return }
        silencePermissionFlagged = false
        state.audioSyncStatus = .syncing(
            engine: .lyricsAlignment,
            alignedLines: max(acceptedSessionLines.count, cachedAlignedLineCount),
            totalLines: baseLines.count,
            resumesSavedSync: sessionResumesSavedSync
        )
    }

    private func dispatchChunkIfReady(trackId: String, generation: UInt64, flushingPartial: Bool = false) {
        guard syncGeneration == generation,
              isLiveSyncActive,
              state.isPlaying || flushingPartial,
              activeTrackId == trackId,
              state.audioSyncEngine == .lyricsAlignment,
              chunkProcessingTask == nil
        else { return }
        let chunkDuration = chunkDurationSeconds
        let fallbackPosition = currentPlaybackPosition()
        audioBatchQueue.async { [weak self] in
            guard let self else { return }
            guard let dispatch = self.batchState.extractNextChunk(
                trackId: trackId,
                generation: generation,
                chunkDurationSeconds: chunkDuration,
                fallbackPosition: fallbackPosition,
                flushingPartial: flushingPartial
            ) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.syncGeneration == generation,
                      self.isLiveSyncActive,
                      self.activeTrackId == trackId,
                      self.state.audioSyncEngine == .lyricsAlignment
                else {
                    if self.syncGeneration == generation, dispatch.chunk != nil {
                        self.batchState.setChunkProcessingInFlight(false, generation: generation)
                    }
                    return
                }
                if dispatch.batchSequence > self.lastAppliedBatchSequence,
                   self.batchState.bufferGeneration == dispatch.bufferGeneration {
                    self.lastAppliedBatchSequence = dispatch.batchSequence
                    self.publishedBufferedSampleCount = dispatch.bufferedCount
                    self.publishedChunkStartPos = dispatch.chunkStartPos
                }
                if let chunk = dispatch.chunk {
                    if self.batchState.bufferGeneration == chunk.bufferGeneration, self.chunkProcessingTask == nil,
                       self.batchState.claimDispatchedChunk(chunk) {
                        self.startChunkProcessingTask(chunk, trackId: trackId, generation: generation)
                    } else if self.chunkProcessingTask == nil {
                        self.batchState.setChunkProcessingInFlight(false, generation: generation)
                        self.dispatchChunkIfReady(trackId: trackId, generation: generation, flushingPartial: flushingPartial)
                    }
                }
            }
        }
    }

    private func startChunkProcessingTask(
        _ chunk: AudioBatchState.ExtractedChunk,
        trackId: String,
        generation: UInt64
    ) {
        let resample = dependencies.resampleForRecognition
        let rawChunk = chunk.rawChunk
        let sideChunk = chunk.sideChunk
        let spans = chunk.spans
        let sampleRate = chunk.sampleRate
        let chunkStart = chunk.chunkStart
        let requestPlaybackRate = chunk.requestPlaybackRate
        let isFinal = chunk.isFinal
        let startsNewSpan = chunk.startsNewSpan
        let flushesRun = chunk.flushesRun
        let envelopeLocation = chunk.envelopeLocation
        let engine = chunk.engine
        let separator = chunk.separator

        let baseLines = baseLines
        let anchoredLines = anchoredLines
        let lockedThisPlay = lockedThisPlay
        let acceptedSessionLines = acceptedSessionLines
        let priorUnlockedLines = priorUnlockedLines
        let attemptedLineIDs = attemptedLineIDs
        let attemptedThisPlay = attemptedThisPlay
        let confidentLineIDs = confidentLineIDs
        let nearlyConfidentLineIDs = nearlyConfidentLineIDs
        let recognizedWords = recognizedWords
        let priorHeardWords = priorHeardWords
        let vocalPitchContour = vocalPitchContour
        let chromaProfile = chromaProfile
        let cachedChromaTemplates = cachedChromaTemplates
        let cachedAlignedLineCount = cachedAlignedLineCount
        let splitsSyllables = state.syllableTiming
        let batchState = batchState
        let precomputedLineTokens = cachedPrecomputedLineTokens
        let precomputedChromaTokens = cachedPrecomputedChromaTokens
        let snapshotObservedVocalIsolation = observedVocalIsolationInSession
        let snapshotCachedVocalIsolation = cachedRecordUsedVocalIsolation
        let snapshotAlignmentModel = sessionAlignmentModel
        let snapshotSpanGain = startsNewSpan ? nil : recognitionSpanGain
        let snapshotRawMix = rawMixBuffer
        let snapshotRawMixRetried = rawMixRetriedLineIDs
        let launchFallbackAligner = fallbackAlignerLauncher()

        chunkProcessingTask = Task.detached(priority: dependencies.backgroundTaskPriority) { [weak self] () -> ChunkOutcome? in
            async let chunkChromaTask: AudioChromaProfile = {
                var chroma = AudioChromaProfile()
                for index in spans.indices {
                    let span = spans[index]
                    let end = index + 1 < spans.endIndex ? spans[index + 1].offset : rawChunk.count
                    let samples = spans.count == 1 ? rawChunk : Array(rawChunk[span.offset..<end])
                    chroma.append(samples: samples, sampleRate: sampleRate, startTime: span.time, rate: requestPlaybackRate)
                }
                return chroma
            }()
            let recognized = Self.recognitionAudio(
                mid: rawChunk, side: sideChunk, sampleRate: sampleRate, separator: separator, resample: resample
            )
            guard !Task.isCancelled else { return nil }
            guard let audio = recognized else {
                await self?.stopAfterChunkFailure(
                    generation: generation, message: "Audio format error. Retries on the next track."
                )
                return nil
            }
            var updatedRawMix = snapshotRawMix
            var chunkRawMix = RawMixBuffer()
            if audio.vocalSeparationSeconds != nil,
               let raw16 = Self.rawMid16k(mid: rawChunk, sampleRate: sampleRate, resample: resample) {
                chunkRawMix.append(samples: raw16, startTime: chunkStart, rate: requestPlaybackRate)
                updatedRawMix.append(samples: raw16, startTime: chunkStart, rate: requestPlaybackRate)
            }
            let usedVocalIsolation = (audio.vocalSeparationSeconds != nil)
                || snapshotObservedVocalIsolation
                || snapshotCachedVocalIsolation
            if let envelopeLocation, audio.vocalSeparationSeconds != nil {
                var stem = VocalEnvelope()
                stem.append(mid: audio.samples, side: audio.side, sampleRate: Double(audio.sampleRate), startTime: 0, rate: requestPlaybackRate)
                if let segment = stem.segments.first,
                   batchState.replaceVocalEnvelopeFrames(
                       at: envelopeLocation,
                       with: segment,
                       trackId: trackId,
                       generation: generation
                   ) {
                    await self?.notifySeparatedEnvelopePublished(trackId: trackId, generation: generation)
                }
            }
            guard !Task.isCancelled else { return nil }
            async let pitchTask = Self.analyzePitch(
                raw: (rawChunk, sideChunk, sampleRate),
                recognitionAudio: audio,
                start: chunkStart,
                rate: requestPlaybackRate
            )
            var updatedSpanGain = snapshotSpanGain
            let scaledSamples = AudioLevel.applySpanGain(audio.samples, currentGain: &updatedSpanGain)
            let request = AudioChunkRequest(
                samples: scaledSamples,
                sampleRate: audio.sampleRate,
                chunkStartTime: chunkStart,
                playbackRate: requestPlaybackRate,
                isFinal: isFinal,
                startsNewSpan: startsNewSpan
            )
            var words: [RecognizedAudioWord] = []
            do {
                if startsNewSpan {
                    words += try engine.finishRun(continuesAfterGap: true)
                }
                if !request.samples.isEmpty {
                    words += try await engine.transcribe(request)
                }
                if flushesRun {
                    words += try engine.finishRun(continuesAfterGap: true)
                }
            } catch {
                await self?.stopAfterChunkFailure(
                    generation: generation,
                    message: "Sync stopped unexpectedly. Retries on the next track.",
                    failureNote: "Sync chunk failed: \(error.localizedDescription)"
                )
                return nil
            }
            let pitch = await pitchTask
            let chunkChroma = await chunkChromaTask

            var updatedPitch = vocalPitchContour
            if let pitch {
                updatedPitch.merge(pitch)
            }
            var updatedChroma = chromaProfile
            updatedChroma.merge(chunkChroma)
            let voicedFramePercent = updatedPitch.voicedFraction.map { $0 * 100 }
            var chunkWords = words
            var updatedRecognizedWords = recognizedWords + words

            var updatedAttemptedLineIDs = attemptedLineIDs
            var updatedAttemptedThisPlay = attemptedThisPlay
            var updatedConfidentLineIDs = confidentLineIDs
            var updatedNearlyConfidentLineIDs = nearlyConfidentLineIDs
            var updatedRawMixRetried = snapshotRawMixRetried
            var newAttempts: Set<Int> = []
            let reporter = engine as? LineAttemptReporting
            if let reporter {
                let reported = reporter.attemptedLineIDs
                newAttempts = reported.subtracting(updatedAttemptedThisPlay)
                updatedAttemptedLineIDs.formUnion(reported)
                updatedAttemptedThisPlay.formUnion(newAttempts)
                updatedConfidentLineIDs.formUnion(reporter.confidentLineIDs)
                updatedNearlyConfidentLineIDs.formUnion(reporter.nearlyConfidentLineIDs)
            }

            var alignmentUpdate: LyricsAlignmentUpdate?
            if !baseLines.isEmpty,
               !Task.isCancelled,
               batchState.isCurrentGeneration(generation, trackId: trackId) {
                let envelopeSnapshot = batchState.vocalEnvelopeSnapshot()
                let makeInput: ([RecognizedAudioWord], Set<Int>, Set<Int>) -> AlignmentInput = { heard, confident, nearly in
                    AlignmentInput(
                        trackId: trackId,
                        baseLines: baseLines,
                        anchoredLines: anchoredLines,
                        priorUnlockedLines: priorUnlockedLines,
                        priorHeardWords: priorHeardWords,
                        lockedThisPlay: lockedThisPlay,
                        acceptedSessionLines: acceptedSessionLines,
                        attemptedLineIDs: updatedAttemptedLineIDs,
                        attemptedThisPlay: updatedAttemptedThisPlay,
                        confidentLineIDs: confident,
                        nearlyConfidentLineIDs: nearly,
                        newAttempts: newAttempts,
                        recognizedWords: heard,
                        vocalEnvelope: envelopeSnapshot,
                        vocalPitchContour: updatedPitch,
                        chromaProfile: updatedChroma,
                        cachedChromaTemplates: cachedChromaTemplates,
                        cachedAlignedLineCount: cachedAlignedLineCount,
                        splitsSyllables: splitsSyllables,
                        reporter: reporter,
                        precomputedLineTokens: precomputedLineTokens,
                        precomputedChromaTokens: precomputedChromaTokens,
                        usedVocalIsolation: usedVocalIsolation,
                        alignmentModel: snapshotAlignmentModel
                    )
                }
                alignmentUpdate = Self.computeLyricsAlignmentUpdate(
                    makeInput(updatedRecognizedWords, updatedConfidentLineIDs, updatedNearlyConfidentLineIDs)
                )
                if usedVocalIsolation,
                   !Task.isCancelled,
                   batchState.isCurrentGeneration(generation, trackId: trackId),
                   let currentUpdate = alignmentUpdate,
                   case let .updated(result, _, _, _, _, _, _) = currentUpdate.outcome {
                    let lockedNow = anchoredLines.merging(currentUpdate.lockedThisPlay) { old, _ in old }
                    let lockedAnchors = lockedNow.compactMapValues(Self.sungSpan)
                    let fallback = await Self.recoverMissedLinesOnRawMix(RawMixFallbackInput(
                        baseLines: baseLines,
                        matchedLineIDs: Set(result.matchedLineIDs),
                        attemptedLineIDs: updatedAttemptedLineIDs,
                        lockedAnchors: lockedAnchors,
                        matchedOnsets: Self.matchedOnsets(in: result),
                        rawMixBuffer: updatedRawMix,
                        alreadyRetriedLineIDs: updatedRawMixRetried,
                        isFinal: isFinal,
                        launchAligner: launchFallbackAligner
                    ))
                    updatedRawMixRetried.formUnion(fallback.retriedLineIDs)
                    if !fallback.words.isEmpty, !Task.isCancelled, batchState.isCurrentGeneration(generation, trackId: trackId) {
                        chunkWords.append(contentsOf: fallback.words)
                        updatedRecognizedWords.append(contentsOf: fallback.words)
                        updatedRecognizedWords.sort { $0.startTime < $1.startTime }
                        updatedConfidentLineIDs.formUnion(fallback.confidentLineIDs)
                        updatedNearlyConfidentLineIDs.formUnion(fallback.nearlyConfidentLineIDs)
                        alignmentUpdate = Self.computeLyricsAlignmentUpdate(
                            makeInput(updatedRecognizedWords, updatedConfidentLineIDs, updatedNearlyConfidentLineIDs)
                        )
                    }
                }
            } else {
                alignmentUpdate = nil
            }

            let finalPitch = updatedPitch
            let finalChroma = updatedChroma
            let finalAttempted = updatedAttemptedLineIDs
            let finalAttemptedThisPlay = updatedAttemptedThisPlay
            let finalConfident = updatedConfidentLineIDs
            let finalNearlyConfident = updatedNearlyConfidentLineIDs
            let finalRecognizedWords = updatedRecognizedWords
            let finalChunkWords = chunkWords
            let finalAlignmentUpdate = alignmentUpdate
            let finalSpanGain = updatedSpanGain
            let finalRawMix = updatedRawMix
            let finalRawMixRetried = updatedRawMixRetried
            let appliedOnMain = await MainActor.run { [weak self] () -> Bool in
                guard let self, self.syncGeneration == generation else { return false }
                self.chunkProcessingTask = nil
                self.batchState.setChunkProcessingInFlight(false, generation: generation)
                guard self.activeTrackId == trackId,
                      self.isLiveSyncActive,
                      self.state.audioSyncEngine == .lyricsAlignment
                else { return true }
                self.vocalPitchContour = finalPitch
                self.chromaProfile = finalChroma
                self.recognitionSpanGain = finalSpanGain
                self.rawMixBuffer = finalRawMix
                self.rawMixRetriedLineIDs = finalRawMixRetried
                self.diagnostics.update {
                    $0.voicedFramePercent = voicedFramePercent
                    $0.vocalSeparationSeconds = audio.vocalSeparationSeconds
                    $0.record(words: finalChunkWords, replacing: false)
                }
                if audio.vocalSeparationSeconds != nil {
                    self.observedVocalIsolationInSession = true
                }
                self.recognizedWords = finalRecognizedWords
                self.attemptedLineIDs = finalAttempted
                self.attemptedThisPlay = finalAttemptedThisPlay
                self.confidentLineIDs = finalConfident
                self.nearlyConfidentLineIDs = finalNearlyConfident
                if !self.silencePermissionFlagged, !self.baseLines.isEmpty, let finalAlignmentUpdate {
                    self.applyLyricsAlignmentUpdate(finalAlignmentUpdate, trackId: trackId)
                }
                if self.state.isPlaying {
                    self.dispatchChunkIfReady(trackId: trackId, generation: generation)
                } else {
                    self.persistCurrentAlignmentIfReady()
                    if self.flushesPausedTail, !flushesRun {
                        self.dispatchChunkIfReady(trackId: trackId, generation: generation, flushingPartial: true)
                    }
                }
                return true
            }
            return appliedOnMain
                ? nil
                : ChunkOutcome(
                    words: finalChunkWords,
                    pitch: pitch,
                    chroma: chunkChroma,
                    usedVocalIsolation: audio.vocalSeparationSeconds != nil,
                    rawMix: chunkRawMix,
                    rawMixRetriedLineIDs: finalRawMixRetried,
                    spanGain: finalSpanGain
                )
        }
    }

    private func notifySeparatedEnvelopePublished(trackId: String, generation: UInt64) {
        guard syncGeneration == generation, activeTrackId == trackId, isLiveSyncActive,
              state.audioSyncEngine == .lyricsAlignment
        else { return }
        publishedVocalEnvelopeNeedsResync = true
        notifyVocalEnvelopeChanged(for: trackId, throttled: true)
    }

    private func stopAfterChunkFailure(generation: UInt64, message: String, failureNote: String? = nil) {
        guard syncGeneration == generation else { return }
        if let failureNote {
            diagnostics.note(failureNote)
        }
        chunkProcessingTask = nil
        batchState.setChunkProcessingInFlight(false, generation: generation)
        persistCurrentAlignmentIfReady()
        stopActiveSession()
        state.audioSyncStatus = .unavailable(message)
    }

    struct RecognitionAudioResult: Sendable {
        let samples: [Float]
        let side: [Float]
        let sampleRate: Int
        let vocalSeparationSeconds: Double?
    }

    nonisolated static func recognitionAudio(
        mid: [Float],
        side: [Float],
        sampleRate: Double,
        separator: VocalIsolating?,
        resample: ([Float], Double, Double) -> [Float]? = { AudioResampler.resample($0, from: $1, to: $2) }
    ) -> RecognitionAudioResult? {
        let target = Double(LyricsForcedAligner.sampleRate)
        guard !mid.isEmpty else {
            return RecognitionAudioResult(samples: [], side: [], sampleRate: Int(target), vocalSeparationSeconds: nil)
        }
        if let separator, side.count == mid.count {
            let start = ProcessInfo.processInfo.systemUptime
            let stemRate = VocalSeparation.sampleRate
            var leftMix = [Float](repeating: 0, count: mid.count)
            var rightMix = [Float](repeating: 0, count: mid.count)
            let n = vDSP_Length(mid.count)
            mid.withUnsafeBufferPointer { mBuf in
                side.withUnsafeBufferPointer { sBuf in
                    guard let m = mBuf.baseAddress, let s = sBuf.baseAddress else { return }
                    vDSP_vadd(m, 1, s, 1, &leftMix, 1, n)
                    vDSP_vsub(s, 1, m, 1, &rightMix, 1, n)
                }
            }
            let resampledStereo = sampleRate == stemRate
                ? (left: leftMix, right: rightMix)
                : AudioResampler.resampleStereo(left: leftMix, right: rightMix, from: sampleRate, to: stemRate)
            let resolvedPair: (left: [Float], right: [Float])? = if let resampledStereo {
                resampledStereo
            } else if let l = resample(leftMix, sampleRate, stemRate),
                      let r = resample(rightMix, sampleRate, stemRate) {
                (l, r)
            } else {
                nil
            }
            if let pair = resolvedPair,
               let vocals = try? separator.midSideVocals(left: pair.left, right: pair.right) {
                if let downsampled = AudioResampler.resampleStereo(left: vocals.mid, right: vocals.side, from: stemRate, to: target),
                   !downsampled.left.isEmpty {
                    return RecognitionAudioResult(
                        samples: downsampled.left,
                        side: downsampled.right,
                        sampleRate: Int(target),
                        vocalSeparationSeconds: ProcessInfo.processInfo.systemUptime - start
                    )
                }
                if let samples = resample(vocals.mid, stemRate, target), !samples.isEmpty {
                    let sideSamples = vocals.side.isEmpty ? [] : (resample(vocals.side, stemRate, target) ?? [])
                    return RecognitionAudioResult(
                        samples: samples,
                        side: sideSamples,
                        sampleRate: Int(target),
                        vocalSeparationSeconds: ProcessInfo.processInfo.systemUptime - start
                    )
                }
            }
        }
        guard sampleRate > target else {
            return RecognitionAudioResult(samples: mid, side: side, sampleRate: Int(sampleRate), vocalSeparationSeconds: nil)
        }
        if side.count == mid.count, !side.isEmpty,
           let stereo = AudioResampler.resampleStereo(left: mid, right: side, from: sampleRate, to: target),
           !stereo.left.isEmpty {
            return RecognitionAudioResult(
                samples: stereo.left, side: stereo.right, sampleRate: Int(target), vocalSeparationSeconds: nil
            )
        }
        guard let samples = resample(mid, sampleRate, target), !samples.isEmpty else { return nil }
        let sideSamples = (side.count == mid.count && !side.isEmpty) ? (resample(side, sampleRate, target) ?? []) : []
        return RecognitionAudioResult(samples: samples, side: sideSamples, sampleRate: Int(target), vocalSeparationSeconds: nil)
    }

    private nonisolated static func rawMid16k(
        mid: [Float],
        sampleRate: Double,
        resample: ([Float], Double, Double) -> [Float]?
    ) -> [Float]? {
        let target = Double(LyricsForcedAligner.sampleRate)
        guard !mid.isEmpty else { return nil }
        if abs(sampleRate - target) <= 0.5 { return mid }
        return resample(mid, sampleRate, target)
    }

    private struct RawMixFallbackInput: Sendable {
        let baseLines: [LyricLine]
        let matchedLineIDs: Set<Int>
        let attemptedLineIDs: Set<Int>
        let lockedAnchors: [Int: ClosedRange<Double>]
        let matchedOnsets: [Int: Double]
        let rawMixBuffer: RawMixBuffer
        let alreadyRetriedLineIDs: Set<Int>
        let isFinal: Bool
        let launchAligner: @Sendable ([LyricLine], [Int: ClosedRange<Double>]) async -> AudioChunkTranscribing?
    }

    private func fallbackAlignerLauncher() -> @Sendable ([LyricLine], [Int: ClosedRange<Double>]) async -> AudioChunkTranscribing? {
        let launch = dependencies.launchLyricsAligner
        let activeModel = dependencies.activeAlignmentModel
        let sessionModel = sessionAlignmentModel
        return { lines, anchors in
            activeModel() == sessionModel ? await launch(lines, anchors) : nil
        }
    }

    private struct RawMixFallbackResult: Sendable {
        let words: [RecognizedAudioWord]
        let retriedLineIDs: Set<Int>
        let confidentLineIDs: Set<Int>
        let nearlyConfidentLineIDs: Set<Int>
    }

    private nonisolated static func matchedOnsets(in result: AudioAlignmentResult) -> [Int: Double] {
        let matched = Set(result.matchedLineIDs)
        return Dictionary(
            result.lines.filter { matched.contains($0.id) }.map { ($0.id, $0.words.first?.timestamp ?? $0.timestamp) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private nonisolated static let rawMixMaxOffsetDeviation = 1.25

    nonisolated static func rawMixOutlierLineIDs(
        _ words: [RecognizedAudioWord],
        baseLines: [LyricLine],
        neighborOnsets: [Int: Double]
    ) -> Set<Int> {
        var neighborOffsets: [Int: Double] = [:]
        var firstStart: [Int: Double] = [:]
        for word in words {
            guard let id = word.sourceLineId else { continue }
            firstStart[id] = min(firstStart[id] ?? word.startTime, word.startTime)
        }
        for (index, line) in baseLines.enumerated() where firstStart[line.id] == nil {
            if let onset = neighborOnsets[line.id] { neighborOffsets[index] = onset - line.timestamp }
        }
        guard !neighborOffsets.isEmpty else { return [] }
        var outliers: Set<Int> = []
        for (index, line) in baseLines.enumerated() {
            guard let start = firstStart[line.id] else { continue }
            let expected = LyricsForcedAligner.localOffsetEstimate(
                around: index, in: baseLines.indices, using: neighborOffsets
            ).offset
            if abs(start - line.timestamp - expected) > rawMixMaxOffsetDeviation { outliers.insert(line.id) }
        }
        return outliers
    }

    private nonisolated static func recoverMissedLinesOnRawMix(
        _ input: RawMixFallbackInput
    ) async -> RawMixFallbackResult {
        let baseLines = input.baseLines
        let matchedLineIDs = input.matchedLineIDs
        let attemptedLineIDs = input.attemptedLineIDs
        let lockedAnchors = input.lockedAnchors
        let rawMixBuffer = input.rawMixBuffer
        let alreadyRetriedLineIDs = input.alreadyRetriedLineIDs
        let isFinal = input.isFinal
        let launchAligner = input.launchAligner
        guard !rawMixBuffer.segments.isEmpty else {
            return RawMixFallbackResult(words: [], retriedLineIDs: [], confidentLineIDs: [], nearlyConfidentLineIDs: [])
        }
        let maxMatchedID = matchedLineIDs.max()
        let latestRawEnd = rawMixBuffer.latestEndTime ?? -Double.infinity
        var eligibleIndices: [Int] = []
        for index in baseLines.indices {
            let line = baseLines[index]
            guard attemptedLineIDs.contains(line.id),
                  !matchedLineIDs.contains(line.id),
                  !alreadyRetriedLineIDs.contains(line.id),
                  lockedAnchors[line.id] == nil
            else { continue }
            let nextStart = index + 1 < baseLines.count ? baseLines[index + 1].timestamp : line.timestamp + 4.0
            let estimatedEnd = line.duration.map { $0 > 0 ? line.timestamp + $0 : nextStart } ?? nextStart
            let hasRightContext = isFinal
                || (maxMatchedID.map { $0 > line.id } ?? false)
                || latestRawEnd >= estimatedEnd + 2.0
            if hasRightContext {
                eligibleIndices.append(index)
            }
        }
        guard !eligibleIndices.isEmpty else {
            return RawMixFallbackResult(words: [], retriedLineIDs: [], confidentLineIDs: [], nearlyConfidentLineIDs: [])
        }

        var runs: [[Int]] = []
        for idx in eligibleIndices {
            if var lastRun = runs.last, let prev = lastRun.last,
               idx - prev <= 2 || baseLines[idx].timestamp - baseLines[prev].timestamp <= 4.0 {
                lastRun.append(idx)
                runs[runs.count - 1] = lastRun
            } else {
                runs.append([idx])
            }
        }

        var recoveredWords: [RecognizedAudioWord] = []
        var retriedIDs: Set<Int> = []
        var confidentIDs: Set<Int> = []
        var nearlyConfidentIDs: Set<Int> = []
        let chunkStep = 12 * LyricsForcedAligner.sampleRate

        for run in runs {
            guard !Task.isCancelled, let firstIdx = run.first, let lastIdx = run.last else { break }
            let firstID = baseLines[firstIdx].id
            let lastID = baseLines[lastIdx].id
            let prevAnchor = lockedAnchors.keys.filter { $0 < firstID }.max().flatMap { lockedAnchors[$0] }
            let nextAnchor = lockedAnchors.keys.filter { $0 > lastID }.min().flatMap { lockedAnchors[$0] }
            let winStart = max(0, (prevAnchor?.lowerBound ?? (baseLines[firstIdx].timestamp - 2.0)) - 1.0)
            let nextLineStart = lastIdx + 1 < baseLines.count ? baseLines[lastIdx + 1].timestamp : baseLines[lastIdx].timestamp + 5.0
            let runEnd = baseLines[lastIdx].duration.map { $0 > 0 ? baseLines[lastIdx].timestamp + $0 : nextLineStart } ?? nextLineStart
            let winEnd = (nextAnchor?.upperBound ?? max(nextLineStart, baseLines[lastIdx].timestamp + 5.0)) + 1.0
            guard let slice = rawMixBuffer.slice(
                from: winStart,
                to: winEnd,
                requiringStart: baseLines[firstIdx].timestamp,
                requiringEnd: runEnd
            ) else { continue }

            let runIDs = Set(run.map { baseLines[$0].id })
            retriedIDs.formUnion(runIDs)
            guard let fallbackEngine = await launchAligner(baseLines, lockedAnchors) else { continue }
            defer { fallbackEngine.shutdown() }

            var fbGain: Float?
            var fbWords: [RecognizedAudioWord] = []
            var offset = 0
            let sr = Double(LyricsForcedAligner.sampleRate)
            while offset < slice.samples.count {
                guard !Task.isCancelled else { break }
                let end = min(slice.samples.count, offset + chunkStep)
                let piece = AudioLevel.applySpanGain(Array(slice.samples[offset..<end]), currentGain: &fbGain)
                let request = AudioChunkRequest(
                    samples: piece,
                    sampleRate: LyricsForcedAligner.sampleRate,
                    chunkStartTime: slice.startTime + Double(offset) / sr * slice.rate,
                    playbackRate: slice.rate,
                    isFinal: end >= slice.samples.count,
                    startsNewSpan: offset == 0
                )
                if let words = try? await fallbackEngine.transcribe(request) {
                    fbWords.append(contentsOf: words)
                }
                offset = end
            }
            if !Task.isCancelled, let tailWords = try? fallbackEngine.finishRun(continuesAfterGap: false) {
                fbWords.append(contentsOf: tailWords)
            }
            let runWords = fbWords.filter { $0.sourceLineId.map(runIDs.contains) ?? false }
            let neighborOnsets = input.matchedOnsets.merging(lockedAnchors.mapValues(\.lowerBound)) { _, locked in locked }
            let keptIDs = runIDs.subtracting(
                rawMixOutlierLineIDs(runWords, baseLines: baseLines, neighborOnsets: neighborOnsets)
            )
            recoveredWords.append(contentsOf: runWords.filter { $0.sourceLineId.map(keptIDs.contains) ?? false })
            if let reporter = fallbackEngine as? LineAttemptReporting {
                confidentIDs.formUnion(reporter.confidentLineIDs.intersection(keptIDs))
                nearlyConfidentIDs.formUnion(reporter.nearlyConfidentLineIDs.intersection(keptIDs))
            }
        }
        return RawMixFallbackResult(
            words: recoveredWords,
            retriedLineIDs: retriedIDs,
            confidentLineIDs: confidentIDs,
            nearlyConfidentLineIDs: nearlyConfidentIDs
        )
    }

    private nonisolated static func analyzePitch(
        raw: (mid: [Float], side: [Float], sampleRate: Double),
        recognitionAudio: RecognitionAudioResult,
        start: Double,
        rate: Double
    ) -> VocalPitchContour.Segment? {
        if recognitionAudio.vocalSeparationSeconds != nil,
           recognitionAudio.sampleRate == VocalPitchContour.sampleRate {
            return VocalPitchContour.analyze(
                mid: recognitionAudio.samples, side: [], start: start, rate: rate, fromSeparatedVocals: true
            )
        }
        if Int(raw.sampleRate) == VocalPitchContour.sampleRate {
            return VocalPitchContour.analyze(mid: raw.mid, side: raw.side, start: start, rate: rate)
        }
        if recognitionAudio.sampleRate == VocalPitchContour.sampleRate {
            return VocalPitchContour.analyze(mid: recognitionAudio.samples, side: [], start: start, rate: rate)
        }
        return nil
    }

    nonisolated static func playbackPosition(_ position: Double, capturedAt: Double, now: Double, rate: Double) -> Double {
        position - max(0, now - capturedAt) * rate
    }

    private func currentPlaybackPosition() -> Double {
        state.extrapolatedPlaybackPosition()
    }

    nonisolated static func mergeHeardWords(
        prior: [RecognizedAudioWord],
        current: [RecognizedAudioWord],
        margin: Double = 1.0
    ) -> [RecognizedAudioWord] {
        guard !current.isEmpty else { return prior }
        let sortedCurrent = current.sorted { $0.startTime < $1.startTime }
        let maxCurrentDuration = sortedCurrent.reduce(0.0) { max($0, $1.duration) }
        let kept = prior.filter { old in
            let searchStart = old.startTime - margin - maxCurrentDuration
            var lo = 0
            var hi = sortedCurrent.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if sortedCurrent[mid].startTime < searchStart {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            let overlapEnd = old.endTime + margin
            for idx in lo..<sortedCurrent.count {
                let fresh = sortedCurrent[idx]
                if fresh.startTime >= overlapEnd { break }
                if let oldLineId = old.sourceLineId,
                   let freshLineId = fresh.sourceLineId,
                   oldLineId != freshLineId {
                    continue
                }
                if fresh.startTime - margin < old.endTime && old.startTime < fresh.endTime + margin {
                    return false
                }
            }
            return true
        }
        return (kept + sortedCurrent).sorted { $0.startTime < $1.startTime }
    }

    private var allHeardWords: [RecognizedAudioWord] {
        guard anchoredLines.isEmpty else {
            return (Self.recognizedWords(of: Array(anchoredLines.values)) + recognizedWords).sorted { $0.startTime < $1.startTime }
        }
        let unattemptedPriorWords = priorHeardWords.filter { word in
            word.sourceLineId.map { !attemptedThisPlay.contains($0) } ?? true
        }
        return Self.mergeHeardWords(prior: unattemptedPriorWords, current: recognizedWords)
    }

    private func refinedHeardWords() -> [RecognizedAudioWord] {
        let (words, stats) = WaveformTimingRefiner.refine(
            allHeardWords,
            envelope: vocalEnvelope,
            pitchContour: vocalPitchContour,
            timingError: 0.06
        )
        diagnostics.update { $0.waveformRefinement = stats }
        return words
    }

    private func currentAlignment(precomputedHeardWords: [RecognizedAudioWord]? = nil) -> AudioAlignmentResult {
        let fresh = alignHeardWords(precomputedHeardWords: precomputedHeardWords)
        let recovered = recoveringRepeatedLines(keepingLockedAndAccepted(fresh), fresh: fresh)
        let displayLines = LyricsAudioAligner.pacingUnalignedLines(
            LyricsAudioAligner.preservingTrustworthyProviderTimings(
                in: recovered.lines,
                sourceLines: baseLines,
                matchedLineIDs: Set(recovered.matchedLineIDs),
                lockedLineIDs: lockedLineIDs,
                medianOffset: recovered.medianOffset
            ),
            matchedLineIDs: Set(recovered.matchedLineIDs),
            envelope: vocalEnvelope
        )
        guard displayLines != recovered.lines else { return recovered }
        return AudioAlignmentResult(
            lines: displayLines,
            matchedLineCount: recovered.matchedLineCount,
            matchedWordCount: recovered.matchedWordCount,
            medianOffset: recovered.medianOffset,
            matchedLineIDs: recovered.matchedLineIDs,
            clampedRunawayLineIDs: recovered.clampedRunawayLineIDs
        )
    }

    private func recoveringRepeatedLines(_ result: AudioAlignmentResult, fresh: AudioAlignmentResult) -> AudioAlignmentResult {
        let locked = lockedLineIDs
        guard !locked.isEmpty, !chromaProfile.segments.isEmpty else { return result }
        let protectedTargetIDs = Set(fresh.matchedLineIDs)
            .intersection(result.matchedLineIDs)
            .subtracting(fresh.clampedRunawayLineIDs)
        let recovery = ChorusSelfSimilarity.recoverRepeatedLines(
            in: result.lines, lockedIDs: locked, protectedTargetIDs: protectedTargetIDs,
            chroma: chromaProfile, cachedTemplates: cachedChromaTemplates, medianOffset: result.medianOffset,
            sourceTimestamps: Dictionary(uniqueKeysWithValues: baseLines.map { ($0.id, $0.timestamp) })
        )
        diagnostics.update { $0.chorusRecoveredCount = recovery.recoveredLineIDs.count }
        guard !recovery.recoveredLineIDs.isEmpty else { return result }
        let matched = Set(result.matchedLineIDs).union(recovery.recoveredLineIDs)
        return AudioAlignmentResult(
            lines: recovery.lines,
            matchedLineCount: matched.count,
            matchedWordCount: result.matchedWordCount,
            medianOffset: result.medianOffset,
            matchedLineIDs: recovery.lines.map(\.id).filter(matched.contains),
            clampedRunawayLineIDs: result.clampedRunawayLineIDs.subtracting(recovery.recoveredLineIDs)
        )
    }

    private func alignHeardWords(precomputedHeardWords: [RecognizedAudioWord]? = nil) -> AudioAlignmentResult {
        LyricsAudioAligner.align(
            lines: baseLines,
            recognizedWords: precomputedHeardWords ?? refinedHeardWords(),
            regroupsCJKWords: false,
            splitsSyllables: state.syllableTiming
        )
    }

    private func keepingLockedAndAccepted(_ result: AudioAlignmentResult, replacingAttempts: Set<Int> = []) -> AudioAlignmentResult {
        Self.keepingLockedAndAccepted(
            result,
            baseLines: baseLines,
            anchoredLines: anchoredLines,
            lockedThisPlay: lockedThisPlay,
            acceptedSessionLines: acceptedSessionLines,
            replacingAttempts: replacingAttempts
        )
    }

    nonisolated static let maxKeptOffsetDeviation = 0.5

    nonisolated static func keepingLockedAndAccepted(
        _ result: AudioAlignmentResult,
        baseLines: [LyricLine],
        anchoredLines: [Int: LyricLine],
        lockedThisPlay: [Int: LyricLine],
        acceptedSessionLines: [Int: LyricLine],
        replacingAttempts: Set<Int> = []
    ) -> AudioAlignmentResult {
        let preserved = acceptedSessionLines
        guard !anchoredLines.isEmpty || !lockedThisPlay.isEmpty || !preserved.isEmpty else { return result }
        let minLineGap = 0.15
        let isNonEmpty: (LyricLine) -> Bool = {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !ForcedAlignmentText.isStructuralTag($0.text)
        }
        let lockedIDs = Set(anchoredLines.keys).union(lockedThisPlay.keys)
        let resultMatched = Set(result.matchedLineIDs)
        let baseByID = Dictionary(uniqueKeysWithValues: baseLines.map { ($0.id, $0) })
        let hasWordTimedTrack = baseLines.contains { $0.words.count > 1 }
        var lockedOffsets: [Int: Double] = [:]
        for (index, line) in baseLines.enumerated() {
            if let locked = anchoredLines[line.id] ?? lockedThisPlay[line.id] {
                lockedOffsets[index] = locked.timestamp - line.timestamp
            }
        }
        let baseIndexByID = Dictionary(baseLines.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        func lockedNeighborsAgree(with kept: LyricLine, reattempted: Bool) -> Bool {
            guard let index = baseIndexByID[kept.id] else { return !reattempted }
            guard let local = LyricsForcedAligner.coherentNeighborOffset(
                around: index, in: baseLines.indices, using: lockedOffsets, deviation: maxKeptOffsetDeviation * 2
            ) else { return !reattempted }
            return abs(kept.timestamp - baseLines[index].timestamp - local) <= maxKeptOffsetDeviation
        }

        var lines: [LyricLine] = []
        lines.reserveCapacity(result.lines.count)
        var freshUnlockedIndices: [Int] = []
        var restoredUnlockedIndices: [Int] = []
        var matched: Set<Int> = []
        for (idx, line) in result.lines.enumerated() {
            if let locked = anchoredLines[line.id] ?? lockedThisPlay[line.id] {
                lines.append(locked)
                matched.insert(line.id)
            } else if resultMatched.contains(line.id) {
                lines.append(line)
                matched.insert(line.id)
                freshUnlockedIndices.append(idx)
            } else if let kept = preserved[line.id],
                      replacingAttempts.contains(line.id) || lockedOffsets.count >= LyricsAudioAligner.minLockedLinesForTrackOffset
                      ? lockedNeighborsAgree(with: kept, reattempted: replacingAttempts.contains(line.id))
                      : true {
                lines.append(kept)
                matched.insert(line.id)
                restoredUnlockedIndices.append(idx)
            } else {
                lines.append(line)
            }
        }

        for idx in freshUnlockedIndices where isNonEmpty(lines[idx]) {
            let candidate = lines[idx]
            let role = candidate.effectiveVocalRole
            let isSameRoleNonEmpty: (LyricLine) -> Bool = { isNonEmpty($0) && $0.effectiveVocalRole == role }
            let conflictsPrevLocked: Bool = if let prevIdx = lines[..<idx].lastIndex(where: { isSameRoleNonEmpty($0) && lockedIDs.contains($0.id) }) {
                candidate.timestamp < lines[prevIdx].timestamp + Double(lines[(prevIdx + 1)..<idx].filter(isSameRoleNonEmpty).count + 1) * minLineGap
            } else {
                false
            }
            let conflictsNextLocked: Bool = if let nextIdx = lines[(idx + 1)...].firstIndex(where: { isSameRoleNonEmpty($0) && lockedIDs.contains($0.id) }) {
                candidate.timestamp + Double(lines[(idx + 1)..<nextIdx].filter(isSameRoleNonEmpty).count + 1) * minLineGap > lines[nextIdx].timestamp
            } else {
                false
            }
            if conflictsPrevLocked || conflictsNextLocked {
                lines[idx] = baseByID[candidate.id] ?? result.lines[idx]
                matched.remove(candidate.id)
            }
        }

        let authoritativeIDs = matched.subtracting(restoredUnlockedIndices.map { lines[$0].id })
        for idx in restoredUnlockedIndices {
            let candidate = lines[idx]
            guard isNonEmpty(candidate) else { continue }
            let role = candidate.effectiveVocalRole
            let isSameRoleNonEmpty: (LyricLine) -> Bool = { isNonEmpty($0) && $0.effectiveVocalRole == role }
            let conflictsPrev: Bool = if let prevIdx = lines[..<idx].lastIndex(where: { isSameRoleNonEmpty($0) && matched.contains($0.id) }) {
                candidate.timestamp < lines[prevIdx].timestamp + Double(lines[(prevIdx + 1)..<idx].filter(isSameRoleNonEmpty).count + 1) * minLineGap
            } else {
                false
            }
            let conflictsNext: Bool = if let nextIdx = lines[(idx + 1)...].firstIndex(where: { isSameRoleNonEmpty($0) && authoritativeIDs.contains($0.id) }) {
                candidate.timestamp + Double(lines[(idx + 1)..<nextIdx].filter(isSameRoleNonEmpty).count + 1) * minLineGap > lines[nextIdx].timestamp
            } else {
                false
            }
            if conflictsPrev || conflictsNext {
                lines[idx] = baseByID[candidate.id] ?? result.lines[idx]
                matched.remove(candidate.id)
            }
        }

        var lastMatchedNonEmptyIdxByRole: [VocalRole: Int] = [:]
        for idx in lines.indices where isNonEmpty(lines[idx]) && matched.contains(lines[idx].id) {
            let role = lines[idx].effectiveVocalRole
            if let prevIdx = lastMatchedNonEmptyIdxByRole[role] {
                let intervening = lines[(prevIdx + 1)..<idx].filter { isNonEmpty($0) && $0.effectiveVocalRole == role }.count
                let requiredGap = Double(intervening + 1) * minLineGap
                if lines[idx].timestamp < lines[prevIdx].timestamp + requiredGap {
                    if !lockedIDs.contains(lines[idx].id) {
                        let id = lines[idx].id
                        lines[idx] = baseByID[id] ?? result.lines[idx]
                        matched.remove(id)
                        continue
                    } else if !lockedIDs.contains(lines[prevIdx].id) {
                        let prevId = lines[prevIdx].id
                        lines[prevIdx] = baseByID[prevId] ?? result.lines[prevIdx]
                        matched.remove(prevId)
                    }
                }
            }
            lastMatchedNonEmptyIdxByRole[role] = idx
        }

        var leadNonEmptyPrefix = [Int](repeating: 0, count: lines.count + 1)
        var backingNonEmptyPrefix = [Int](repeating: 0, count: lines.count + 1)
        for idx in lines.indices {
            let role = lines[idx].effectiveVocalRole
            let nonEmpty = isNonEmpty(lines[idx])
            leadNonEmptyPrefix[idx + 1] = leadNonEmptyPrefix[idx] + (nonEmpty && role == .lead ? 1 : 0)
            backingNonEmptyPrefix[idx + 1] = backingNonEmptyPrefix[idx] + (nonEmpty && role == .backing ? 1 : 0)
        }
        var leadNextMatchedAfter = [Int?](repeating: nil, count: lines.count)
        var backingNextMatchedAfter = [Int?](repeating: nil, count: lines.count)
        var upcomingMatchedByRole: [VocalRole: Int] = [:]
        for idx in lines.indices.reversed() {
            leadNextMatchedAfter[idx] = upcomingMatchedByRole[.lead]
            backingNextMatchedAfter[idx] = upcomingMatchedByRole[.backing]
            if isNonEmpty(lines[idx]), matched.contains(lines[idx].id) {
                upcomingMatchedByRole[lines[idx].effectiveVocalRole] = idx
            }
        }

        var prevEmittedTimestampByRole: [VocalRole: Double] = [:]
        var prevLineEndByRole: [VocalRole: Double] = [:]
        var prevBlankTimestampByRole: [VocalRole: Double] = [:]
        var previousWasMatchedByRole: [VocalRole: Bool] = [:]
        for idx in lines.indices {
            let line = lines[idx]
            let role = line.effectiveVocalRole
            let nonEmptyPrefix = role == .lead ? leadNonEmptyPrefix : backingNonEmptyPrefix
            let nextMatchedAfter = role == .lead ? leadNextMatchedAfter : backingNextMatchedAfter
            let prevEmittedTimestamp = prevEmittedTimestampByRole[role]
            let prevLineEnd = prevLineEndByRole[role] ?? 0.0
            let prevBlankTimestamp = prevBlankTimestampByRole[role]
            let previousWasMatched = previousWasMatchedByRole[role] ?? false
            if isNonEmpty(line) {
                if matched.contains(line.id) {
                    prevEmittedTimestampByRole[role] = line.timestamp
                    let end = line.duration.map { line.timestamp + $0 }
                        ?? line.words.last.map { $0.timestamp + ($0.duration ?? 0) }
                        ?? (line.timestamp + 0.25)
                    prevLineEndByRole[role] = max(line.timestamp + 0.25, end)
                    prevBlankTimestampByRole[role] = nil
                    previousWasMatchedByRole[role] = true
                } else {
                    let hasPrev = prevEmittedTimestamp != nil || prevBlankTimestamp != nil
                    let blankFloor = previousWasMatched ? nil : prevBlankTimestamp
                    let preferredMin = max(
                        prevEmittedTimestamp.map { $0 + 0.25 } ?? 0,
                        previousWasMatched ? 0 : prevLineEnd,
                        blankFloor.map { $0 + 0.01 } ?? 0
                    )
                    let hardMin = max(
                        prevEmittedTimestamp.map { $0 + minLineGap } ?? 0,
                        blankFloor ?? 0
                    )
                    let nextMatchedIdx = nextMatchedAfter[idx]
                    let maxStart: Double? = nextMatchedIdx.map { nextIdx in
                        let remainingNonEmpty = nonEmptyPrefix[nextIdx] - nonEmptyPrefix[idx]
                        return max(0.0, lines[nextIdx].timestamp - Double(remainingNonEmpty) * minLineGap)
                    }
                    let source = baseByID[line.id]
                    let fallbackStart = source.map {
                        !hasWordTimedTrack || $0.words.isEmpty
                            ? LyricsAudioAligner.predictedFallbackStart(at: $0.timestamp, medianOffset: result.medianOffset)
                            : $0.timestamp
                    } ?? line.timestamp
                    let targetStart: Double
                    if let upper = maxStart {
                        if !hasPrev {
                            targetStart = min(upper, fallbackStart)
                        } else if hardMin <= upper {
                            let lower = max(hardMin, min(preferredMin, upper))
                            targetStart = min(upper, max(lower, fallbackStart))
                        } else if let nextIdx = nextMatchedIdx {
                            targetStart = min(lines[nextIdx].timestamp, max(prevEmittedTimestamp ?? 0, upper))
                        } else {
                            targetStart = fallbackStart
                        }
                    } else {
                        targetStart = hasPrev ? max(preferredMin, fallbackStart) : fallbackStart
                    }
                    let original = source ?? line
                    if targetStart != line.timestamp || original != line {
                        let shift = targetStart - original.timestamp
                        let shiftedWords = original.words.map { word in
                            WordTimestamp(
                                timestamp: max(0, word.timestamp + shift),
                                duration: word.duration,
                                text: word.text,
                                vocalRole: word.vocalRole
                            )
                        }
                        lines[idx] = LyricLine(
                            id: line.id,
                            timestamp: targetStart,
                            duration: original.duration,
                            text: line.text,
                            words: shiftedWords,
                            vocalRole: original.vocalRole,
                            parentLineId: original.parentLineId
                        )
                    }
                    let placed = lines[idx]
                    let needsBlankReconciliation = prevBlankTimestamp.map { $0 < prevLineEnd || $0 >= placed.timestamp } ?? false
                    if placed.timestamp < prevLineEnd || needsBlankReconciliation {
                        LyricsAudioAligner.reconcilePrecedingBoundary(
                            in: &lines,
                            before: idx,
                            targetStart: placed.timestamp,
                            ignoringStructuralTags: true,
                            matchingRole: placed.effectiveVocalRole
                        )
                    }
                    prevEmittedTimestampByRole[role] = placed.timestamp
                    let placedSpan = !hasWordTimedTrack || placed.words.isEmpty ? max(0.25, placed.duration ?? 0.25) : 0.25
                    let placedEnd = placed.timestamp + placedSpan
                    prevLineEndByRole[role] = nextMatchedIdx.map { min(lines[$0].timestamp, placedEnd) } ?? placedEnd
                    prevBlankTimestampByRole[role] = nil
                    previousWasMatchedByRole[role] = false
                }
            } else {
                let hasPrev = prevEmittedTimestamp != nil || prevBlankTimestamp != nil
                let hardBlankFloor = max(prevEmittedTimestamp ?? 0, prevBlankTimestamp ?? 0)
                let nextMatchedIdx = nextMatchedAfter[idx]
                let blankStep: Double
                let maxBlank: Double?
                if let nextIdx = nextMatchedIdx {
                    let remainingNonEmpty = nonEmptyPrefix[nextIdx] - nonEmptyPrefix[idx + 1]
                    let remainingBlanks = lines[(idx + 1)..<nextIdx].filter { !isNonEmpty($0) && $0.effectiveVocalRole == role }.count
                    let blanksToFit = remainingBlanks + 1
                    let nonEmptyCeiling = max(hardBlankFloor, lines[nextIdx].timestamp - Double(remainingNonEmpty) * minLineGap)
                    let availableSlack = max(0.0, nonEmptyCeiling - hardBlankFloor)
                    blankStep = min(0.01, availableSlack / Double(blanksToFit + 1))
                    maxBlank = max(hardBlankFloor, nonEmptyCeiling - Double(blanksToFit) * blankStep)
                } else {
                    blankStep = 0.01
                    maxBlank = nil
                }
                let minBlank = max(
                    prevLineEnd,
                    prevEmittedTimestamp.map { $0 + blankStep } ?? 0,
                    prevBlankTimestamp.map { $0 + blankStep } ?? 0
                )
                let targetBlank: Double?
                if let upper = maxBlank {
                    let lower = hasPrev ? max(hardBlankFloor, min(minBlank, upper)) : 0.0
                    let clamped = min(upper, max(lower, line.timestamp))
                    targetBlank = clamped != line.timestamp ? clamped : nil
                } else if hasPrev, line.timestamp < minBlank {
                    targetBlank = minBlank
                } else {
                    targetBlank = nil
                }
                if let targetBlank {
                    lines[idx] = LyricLine(
                        id: line.id,
                        timestamp: targetBlank,
                        duration: line.duration,
                        text: line.text,
                        words: line.words,
                        vocalRole: line.vocalRole,
                        parentLineId: line.parentLineId
                    )
                }
                prevBlankTimestampByRole[role] = lines[idx].timestamp
            }
        }

        for idx in lines.indices where isNonEmpty(lines[idx]) && matched.contains(lines[idx].id) {
            LyricsAudioAligner.reconcilePrecedingBoundary(
                in: &lines,
                before: idx,
                targetStart: lines[idx].timestamp,
                ignoringStructuralTags: true,
                matchingRole: lines[idx].effectiveVocalRole
            )
        }
        return AudioAlignmentResult(
            lines: lines,
            matchedLineCount: matched.count,
            matchedWordCount: result.matchedWordCount,
            medianOffset: result.medianOffset,
            matchedLineIDs: lines.map(\.id).filter(matched.contains)
        )
    }

    nonisolated static func alignedLineIDs(in lines: [LyricLine]) -> Set<Int> {
        Set(lines.filter { !$0.words.isEmpty }.map(\.id))
    }

    struct LockProgress: Equatable {
        let lockedLines: Int
        let totalLines: Int
        let isFinished: Bool

        func status(engine: AudioSyncEngine) -> AudioSyncStatus {
            lockedLines == totalLines
                ? .cached(engine)
                : .settled(engine: engine, lockedLines: lockedLines, totalLines: totalLines)
        }
    }

    nonisolated static func lyricsAlignmentProgress(lockedIDs: Set<Int>, settledIDs: Set<Int>, lines: [LyricLine]) -> LockProgress {
        let script = ForcedAlignmentText.Script.detect(in: lines)
        let readable = lines.filter { !ForcedAlignmentText.words(for: $0.text, script: script).isEmpty }.map(\.id)
        return LockProgress(
            lockedLines: readable.filter(lockedIDs.contains).count,
            totalLines: readable.count,
            isFinished: !readable.isEmpty && readable.allSatisfy { lockedIDs.contains($0) || settledIDs.contains($0) }
        )
    }

    private var lockedLineIDs: Set<Int> { Set(anchoredLines.keys).union(lockedThisPlay.keys) }

    private var hasLowYieldLocks: Bool {
        AudioSyncedLyricsRecord.hasLowYieldLocks(lockedIDs: lockedLineIDs, attemptedIDs: attemptedLineIDs)
    }

    private var settledLineIDs: Set<Int> {
        AudioSyncedLyricsRecord.settledLineIDs(
            attemptedIDs: attemptedLineIDs,
            newlyLockedIDs: Set(lockedThisPlay.keys),
            hadPriorAnchors: !anchoredLines.isEmpty,
            in: baseLines
        )
    }

    nonisolated static func sungSpan(of line: LyricLine) -> ClosedRange<Double>? {
        let lead = LyricsAudioAligner.leadTokenGroups(of: line)
        guard let first = lead.first?.first, let last = lead.last?.last else { return nil }
        return first.timestamp...max(first.timestamp, last.timestamp + (last.duration ?? 0))
    }

    nonisolated static func recognizedWords(of lines: [LyricLine]) -> [RecognizedAudioWord] {
        lines.flatMap { line in
            LyricsAudioAligner.leadTokenGroups(of: line).compactMap { group in
                guard let first = group.first, let last = group.last else { return nil }
                return RecognizedAudioWord(
                    text: group.map(\.text).joined().trimmingCharacters(in: .whitespaces),
                    startTime: first.timestamp,
                    duration: last.timestamp + (last.duration ?? 0.2) - first.timestamp,
                    confidence: 1,
                    syllables: group.count > 1
                        ? group.map { RecognizedAudioWord.Syllable(text: $0.text, startTime: $0.timestamp) }
                        : nil,
                    sourceLineId: line.id
                )
            }
        }
    }

    nonisolated static let onsetLockRise: Float = 3
    private nonisolated static let harmonicityLockRise: Float = 0.35
    nonisolated static let consensusStartTolerance = 0.15
    nonisolated static let consensusEndTolerance = 0.25
    nonisolated static let lrcAgreementTolerance = 0.30
    nonisolated static let minLrcAgreementNeighbors = 2

    nonisolated static func locks(
        _ line: LyricLine,
        confident: Set<Int>,
        nearlyConfident: Set<Int>,
        envelope: VocalEnvelope,
        pitchContour: VocalPitchContour? = nil,
        priorAlignedLine: LyricLine? = nil,
        sourceTimestamp: Double? = nil,
        localOffset: (offset: Double, neighborCount: Int)? = nil
    ) -> Bool {
        let groups = LyricsAudioAligner.leadTokenGroups(of: line)
        guard !groups.joined().contains(where: { word in
            (word.duration ?? 0) <= 0 && (!LyricsAudioAligner.normalizeToken(word.text).isEmpty || !ForcedAlignmentText.displaySymbols(in: word.text).isEmpty)
        }) else {
            return false
        }
        let spans = groups.compactMap { group -> (start: Double, end: Double)? in
            guard let first = group.first, let last = group.last else { return nil }
            return (first.timestamp, last.timestamp + (last.duration ?? 0))
        }
        let maxWordSpan = LyricsForcedAligner.maxWordSpan
        guard let first = spans.first, let last = spans.last else { return false }
        let finalDisplayEnd = line.words.last.map { $0.timestamp + ($0.duration ?? 0) } ?? last.end
        guard spans.allSatisfy({ $0.end - $0.start <= maxWordSpan }),
              last.end - first.start <= LyricsForcedAligner.maxLineSpan(wordCount: spans.count),
              !zip(spans, spans.dropFirst()).contains(where: { $1.start - $0.end > maxWordSpan }),
              line.timestamp + (line.duration ?? 0) - max(last.end, finalDisplayEnd) <= maxWordSpan
        else { return false }
        if confident.contains(line.id) { return true }
        guard nearlyConfident.contains(line.id) else { return false }
        if let priorAlignedLine,
           let priorSpan = sungSpan(of: priorAlignedLine),
           abs(first.start - priorSpan.lowerBound) <= consensusStartTolerance,
           abs(last.end - priorSpan.upperBound) <= consensusEndTolerance {
            return true
        }
        let onsetEnd = first.start + 0.25
        if let pitchContour, let clarity = pitchContour.meanHarmonicity(from: first.start, to: onsetEnd) {
            let floor = pitchContour.isSeparatedVocals(from: first.start, to: onsetEnd)
                ? VocalPitchContour.unvoicedFloor : VocalPitchContour.fullMixUnvoicedFloor
            if clarity < floor,
               let peak = pitchContour.maxHarmonicity(from: first.start, to: onsetEnd),
               peak < VocalPitchContour.voicedThreshold {
                return false
            }
            if clarity >= VocalPitchContour.voicedThreshold,
               let harmonicityRise = pitchContour.harmonicityRise(at: first.start),
               harmonicityRise >= harmonicityLockRise {
                return true
            }
        }
        if (envelope.onsetRise(at: first.start) ?? 0) >= onsetLockRise {
            return true
        }
        if let sourceTimestamp,
           let localOffset,
           localOffset.neighborCount >= minLrcAgreementNeighbors,
           abs(first.start - (sourceTimestamp + localOffset.offset)) <= lrcAgreementTolerance {
            return true
        }
        return false
    }

    struct LockContext {
        let baseLines: [LyricLine]
        let existingLocked: [Int: LyricLine]
        let confident: Set<Int>
        let nearlyConfident: Set<Int>
        let envelope: VocalEnvelope
        let pitchContour: VocalPitchContour?
        let priorUnlockedLines: [Int: LyricLine]

        nonisolated init(
            baseLines: [LyricLine],
            existingLocked: [Int: LyricLine],
            confident: Set<Int>,
            nearlyConfident: Set<Int>,
            envelope: VocalEnvelope,
            pitchContour: VocalPitchContour? = nil,
            priorUnlockedLines: [Int: LyricLine] = [:]
        ) {
            self.baseLines = baseLines
            self.existingLocked = existingLocked
            self.confident = confident
            self.nearlyConfident = nearlyConfident
            self.envelope = envelope
            self.pitchContour = pitchContour
            self.priorUnlockedLines = priorUnlockedLines
        }
    }

    nonisolated static func newlyLockedLines(
        in lines: [LyricLine],
        eligibleIDs: Set<Int>,
        context: LockContext
    ) -> [Int: LyricLine] {
        var baseIndexAndStartByID: [Int: (index: Int, start: Double)] = [:]
        baseIndexAndStartByID.reserveCapacity(context.baseLines.count)
        var lockedOffsets: [Int: Double] = [:]
        for (index, source) in context.baseLines.enumerated() {
            if baseIndexAndStartByID[source.id] == nil {
                baseIndexAndStartByID[source.id] = (index, source.timestamp)
            }
            if let locked = context.existingLocked[source.id] {
                let lockedStart = sungSpan(of: locked)?.lowerBound ?? locked.timestamp
                lockedOffsets[index] = lockedStart - source.timestamp
            }
        }

        var newlyLocked: [Int: LyricLine] = [:]
        func attemptLock(_ line: LyricLine) -> Bool {
            let baseInfo = baseIndexAndStartByID[line.id]
            func locksLine(sourceTimestamp: Double? = nil, localOffset: (offset: Double, neighborCount: Int)? = nil) -> Bool {
                locks(
                    line,
                    confident: context.confident,
                    nearlyConfident: context.nearlyConfident,
                    envelope: context.envelope,
                    pitchContour: context.pitchContour,
                    priorAlignedLine: context.priorUnlockedLines[line.id],
                    sourceTimestamp: sourceTimestamp,
                    localOffset: localOffset
                )
            }
            let independent = locksLine()
            if !independent {
                guard let baseInfo else { return false }
                let estimate = LyricsForcedAligner.localOffsetEstimate(
                    around: baseInfo.index, in: context.baseLines.indices, using: lockedOffsets
                )
                guard locksLine(
                    sourceTimestamp: baseInfo.start,
                    localOffset: (estimate.offset, estimate.neighborCount)
                ) else { return false }
            }
            newlyLocked[line.id] = line
            if independent, let baseInfo {
                let lockedStart = sungSpan(of: line)?.lowerBound ?? line.timestamp
                lockedOffsets[baseInfo.index] = lockedStart - baseInfo.start
            }
            return true
        }

        var deferred: [LyricLine] = []
        for line in lines where eligibleIDs.contains(line.id) {
            if !attemptLock(line), context.nearlyConfident.contains(line.id) {
                deferred.append(line)
            }
        }
        if !newlyLocked.isEmpty {
            for line in deferred {
                _ = attemptLock(line)
            }
        }
        return newlyLocked
    }

    private func clearSessionAlignment() {
        recognizedWords = []
        priorHeardWords = []
        lockedThisPlay = [:]
        attemptedLineIDs = []
        attemptedThisPlay = []
        confidentLineIDs = []
        nearlyConfidentLineIDs = []
        acceptedSessionLines = [:]
        priorUnlockedLines = [:]
        refreshDisplayFallbackLines = [:]
        cachedChromaTemplates = []
        cachedAlignedLineCount = 0
        observedVocalIsolationInSession = false
        cachedRecordUsedVocalIsolation = false
        recognitionSpanGain = nil
        rawMixBuffer = RawMixBuffer()
        rawMixRetriedLineIDs = []
        cachedPrecomputedLineTokens = []
        cachedPrecomputedChromaTokens = []
        pendingAlignmentSave = nil
        lastAlignmentPersistTime = nil
    }

    private func mergeRefreshDisplayFallback(into lines: [LyricLine]) -> [LyricLine] {
        var nextFixedByIndex = [Double?](repeating: nil, count: lines.count)
        var nextFixedByRole: [VocalRole: Double] = [:]
        for idx in lines.indices.reversed() {
            let line = lines[idx]
            let role = line.effectiveVocalRole
            nextFixedByIndex[idx] = nextFixedByRole[role]
            if refreshDisplayFallbackLines[line.id] == nil {
                nextFixedByRole[role] = line.timestamp
            }
        }

        var prevByRole: [VocalRole: Double] = [:]
        return lines.enumerated().map { idx, line in
            let role = line.effectiveVocalRole
            if let fallback = refreshDisplayFallbackLines[line.id] {
                let afterPrev = prevByRole[role].map { fallback.timestamp >= $0 } ?? true
                let beforeNext = nextFixedByIndex[idx].map { fallback.timestamp <= $0 } ?? true
                if afterPrev, beforeNext {
                    prevByRole[role] = fallback.timestamp
                    return fallback
                }
                refreshDisplayFallbackLines.removeValue(forKey: line.id)
            }
            prevByRole[role] = line.timestamp
            return line
        }
    }

    private struct LyricsAlignmentUpdate: Sendable {
        enum Outcome: Sendable {
            case staleOffsetDiscarded
            case unsupportedScript
            case updated(
                result: AudioAlignmentResult,
                progress: LockProgress,
                shouldApplyLines: Bool,
                newAcceptedSessionLines: [Int: LyricLine],
                newCachedAlignedLineCount: Int,
                newCachedChromaTemplates: [ChorusSelfSimilarity.CachedTemplate],
                recordToSave: AudioSyncedLyricsRecord?
            )
        }

        let refinementStats: WaveformTimingRefiner.Stats
        let chorusRecoveredCount: Int
        let lockedThisPlay: [Int: LyricLine]
        let hasLowYieldLocks: Bool
        let outcome: Outcome
    }

    private struct AlignmentInput: Sendable {
        let trackId: String
        let baseLines: [LyricLine]
        let anchoredLines: [Int: LyricLine]
        let priorUnlockedLines: [Int: LyricLine]
        let priorHeardWords: [RecognizedAudioWord]
        let lockedThisPlay: [Int: LyricLine]
        let acceptedSessionLines: [Int: LyricLine]
        let attemptedLineIDs: Set<Int>
        let attemptedThisPlay: Set<Int>
        let confidentLineIDs: Set<Int>
        let nearlyConfidentLineIDs: Set<Int>
        let newAttempts: Set<Int>
        let recognizedWords: [RecognizedAudioWord]
        let vocalEnvelope: VocalEnvelope
        let vocalPitchContour: VocalPitchContour
        let chromaProfile: AudioChromaProfile
        let cachedChromaTemplates: [ChorusSelfSimilarity.CachedTemplate]
        let cachedAlignedLineCount: Int
        let splitsSyllables: Bool
        let reporter: LineAttemptReporting?
        let precomputedLineTokens: [[LyricsAudioAligner.DisplayToken]]
        let precomputedChromaTokens: [[String]]
        let usedVocalIsolation: Bool
        let alignmentModel: String?
    }

    private nonisolated static func computeLyricsAlignmentUpdate(_ input: AlignmentInput) -> LyricsAlignmentUpdate {
        let trackId = input.trackId
        let baseLines = input.baseLines
        let anchoredLines = input.anchoredLines
        let priorUnlockedLines = input.priorUnlockedLines
        let priorHeardWords = input.priorHeardWords
        var lockedThisPlay = input.lockedThisPlay
        let acceptedSessionLines = input.acceptedSessionLines
        let attemptedLineIDs = input.attemptedLineIDs
        let attemptedThisPlay = input.attemptedThisPlay
        let confidentLineIDs = input.confidentLineIDs
        let nearlyConfidentLineIDs = input.nearlyConfidentLineIDs
        let newAttempts = input.newAttempts
        let recognizedWords = input.recognizedWords
        let vocalEnvelope = input.vocalEnvelope
        let vocalPitchContour = input.vocalPitchContour
        let chromaProfile = input.chromaProfile
        let cachedChromaTemplates = input.cachedChromaTemplates
        let cachedAlignedLineCount = input.cachedAlignedLineCount
        let splitsSyllables = input.splitsSyllables
        let reporter = input.reporter
        let allHeard: [RecognizedAudioWord]
        if anchoredLines.isEmpty {
            let unattemptedPrior = priorHeardWords.filter { word in
                word.sourceLineId.map { !attemptedThisPlay.contains($0) } ?? true
            }
            allHeard = mergeHeardWords(prior: unattemptedPrior, current: recognizedWords)
        } else {
            allHeard = (Self.recognizedWords(of: Array(anchoredLines.values)) + recognizedWords)
                .sorted { $0.startTime < $1.startTime }
        }
        let (refinedWords, refinementStats) = WaveformTimingRefiner.refine(
            allHeard,
            envelope: vocalEnvelope,
            pitchContour: vocalPitchContour,
            timingError: 0.06
        )
        let fresh = LyricsAudioAligner.align(
            lines: baseLines,
            recognizedWords: refinedWords,
            regroupsCJKWords: false,
            splitsSyllables: splitsSyllables,
            precomputedTokens: input.precomputedLineTokens.isEmpty ? nil : input.precomputedLineTokens
        )
        let direct = keepingLockedAndAccepted(
            fresh,
            baseLines: baseLines,
            anchoredLines: anchoredLines,
            lockedThisPlay: lockedThisPlay,
            acceptedSessionLines: acceptedSessionLines,
            replacingAttempts: newAttempts
        )
        let existingLocked = anchoredLines.merging(lockedThisPlay) { old, _ in old }
        let survivedNewMatches = Set(fresh.matchedLineIDs)
            .intersection(direct.matchedLineIDs)
            .subtracting(existingLocked.keys)
            .subtracting(fresh.clampedRunawayLineIDs)
        let newLocks = newlyLockedLines(
            in: direct.lines,
            eligibleIDs: survivedNewMatches,
            context: LockContext(
                baseLines: baseLines,
                existingLocked: existingLocked,
                confident: confidentLineIDs,
                nearlyConfident: nearlyConfidentLineIDs,
                envelope: vocalEnvelope,
                pitchContour: vocalPitchContour,
                priorUnlockedLines: priorUnlockedLines
            )
        )
        let lockedNewLine = !newLocks.isEmpty
        lockedThisPlay.merge(newLocks) { old, _ in old }
        let lockedIDs = Set(anchoredLines.keys).union(lockedThisPlay.keys)
        let lowYield = AudioSyncedLyricsRecord.hasLowYieldLocks(lockedIDs: lockedIDs, attemptedIDs: attemptedLineIDs)
        if reporter?.discardStaleOffset(lockedLineIDs: lockedIDs) == true {
            return LyricsAlignmentUpdate(
                refinementStats: refinementStats,
                chorusRecoveredCount: 0,
                lockedThisPlay: lockedThisPlay,
                hasLowYieldLocks: lowYield,
                outcome: .staleOffsetDiscarded
            )
        }

        var result = direct
        var chorusRecoveredCount = 0
        if !lockedIDs.isEmpty, !chromaProfile.segments.isEmpty {
            let protectedTargetIDs = Set(fresh.matchedLineIDs)
                .intersection(direct.matchedLineIDs)
                .subtracting(fresh.clampedRunawayLineIDs)
            let recovery = ChorusSelfSimilarity.recoverRepeatedLines(
                in: direct.lines,
                lockedIDs: lockedIDs,
                protectedTargetIDs: protectedTargetIDs,
                chroma: chromaProfile,
                cachedTemplates: cachedChromaTemplates,
                medianOffset: direct.medianOffset,
                sourceTimestamps: Dictionary(uniqueKeysWithValues: baseLines.map { ($0.id, $0.timestamp) }),
                precomputedTokens: input.precomputedChromaTokens.isEmpty ? nil : input.precomputedChromaTokens
            )
            chorusRecoveredCount = recovery.recoveredLineIDs.count
            if !recovery.recoveredLineIDs.isEmpty {
                let matched = Set(direct.matchedLineIDs).union(recovery.recoveredLineIDs)
                result = AudioAlignmentResult(
                    lines: recovery.lines,
                    matchedLineCount: matched.count,
                    matchedWordCount: direct.matchedWordCount,
                    medianOffset: direct.medianOffset,
                    matchedLineIDs: recovery.lines.map(\.id).filter(matched.contains),
                    clampedRunawayLineIDs: direct.clampedRunawayLineIDs.subtracting(recovery.recoveredLineIDs)
                )
            }
        }

        let settled = AudioSyncedLyricsRecord.settledLineIDs(
            attemptedIDs: attemptedLineIDs,
            newlyLockedIDs: Set(lockedThisPlay.keys),
            hadPriorAnchors: !anchoredLines.isEmpty,
            in: baseLines
        )
        let progress = lyricsAlignmentProgress(lockedIDs: lockedIDs, settledIDs: settled, lines: baseLines)
        guard progress.totalLines > 0 else {
            return LyricsAlignmentUpdate(
                refinementStats: refinementStats,
                chorusRecoveredCount: chorusRecoveredCount,
                lockedThisPlay: lockedThisPlay,
                hasLowYieldLocks: lowYield,
                outcome: .unsupportedScript
            )
        }

        let matchedIDs = Set(result.matchedLineIDs)
        let displayLines = LyricsAudioAligner.pacingUnalignedLines(
            LyricsAudioAligner.anchoringUnlockedGuesses(
                in: LyricsAudioAligner.preservingTrustworthyProviderTimings(
                    in: result.lines,
                    sourceLines: baseLines,
                    matchedLineIDs: matchedIDs,
                    lockedLineIDs: lockedIDs,
                    medianOffset: result.medianOffset
                ),
                sourceLines: baseLines,
                matchedLineIDs: matchedIDs,
                lockedLineIDs: lockedIDs
            ),
            matchedLineIDs: matchedIDs,
            envelope: vocalEnvelope
        )
        if displayLines != result.lines {
            result = AudioAlignmentResult(
                lines: displayLines,
                matchedLineCount: result.matchedLineCount,
                matchedWordCount: result.matchedWordCount,
                medianOffset: result.medianOffset,
                matchedLineIDs: result.matchedLineIDs,
                clampedRunawayLineIDs: result.clampedRunawayLineIDs
            )
        }
        let displacedAcceptedCount = acceptedSessionLines.keys.filter { !matchedIDs.contains($0) }.count
        let droppedPreviouslyAccepted = acceptedSessionLines.keys.contains {
            newAttempts.contains($0) && !matchedIDs.contains($0)
        }
        let droppedPreservedLines = acceptedSessionLines.keys.contains {
            !newAttempts.contains($0) && !matchedIDs.contains($0)
        }
        let droppedPriorWords = priorHeardWords.contains { word in
            word.sourceLineId.map { newAttempts.contains($0) && !matchedIDs.contains($0) } ?? false
        }
        let newLockDisplacedCache = lockedNewLine
            && (result.matchedLineCount + displacedAcceptedCount >= cachedAlignedLineCount)
        let shouldApplyLines = droppedPreviouslyAccepted || droppedPreservedLines
            || (result.matchedLineCount > 0 && (newLockDisplacedCache || result.matchedLineCount >= cachedAlignedLineCount))
        let shouldPersist = shouldApplyLines
            || droppedPriorWords
            || (cachedAlignedLineCount == 0 && (!newAttempts.isEmpty || progress.isFinished))

        var newAccepted = acceptedSessionLines
        var newCachedCount = cachedAlignedLineCount
        var newTemplates = cachedChromaTemplates
        var recordToSave: AudioSyncedLyricsRecord?
        if shouldApplyLines {
            newAccepted = Dictionary(
                result.lines.filter { matchedIDs.contains($0.id) }.map { ($0.id, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
        }
        if shouldPersist {
            let sourceCount = baseLines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
            let templates = ChorusSelfSimilarity.extractCachedTemplates(
                in: result.lines,
                lockedIDs: lockedIDs,
                chroma: chromaProfile,
                existing: cachedChromaTemplates,
                precomputedTokens: input.precomputedChromaTokens.isEmpty ? nil : input.precomputedChromaTokens
            )
            newTemplates = templates
            let forceUpdateCount = shouldApplyLines && (newLockDisplacedCache || droppedPreviouslyAccepted || droppedPreservedLines)
            newCachedCount = forceUpdateCount
                ? result.matchedLineCount
                : max(cachedAlignedLineCount, result.matchedLineCount)
            recordToSave = AudioSyncedLyricsRecord(
                trackId: trackId,
                engine: .lyricsAlignment,
                syncedAt: Date(),
                medianOffset: result.medianOffset,
                alignedLineCount: result.matchedLineCount,
                alignedLineIDs: result.matchedLineIDs,
                sourceLineCount: sourceCount,
                lines: result.lines,
                heardWords: refinedWords,
                lockedLineIDs: lockedIDs.sorted(),
                attemptedLineIDs: attemptedLineIDs.subtracting(lockedIDs).sorted(),
                lockedAtPlayStart: anchoredLines.count,
                newlyLockedLineIDs: lockedThisPlay.keys.sorted(),
                chromaTemplates: templates.isEmpty ? nil : templates,
                usedVocalIsolation: input.usedVocalIsolation,
                alignmentModel: input.alignmentModel
            )
        }

        return LyricsAlignmentUpdate(
            refinementStats: refinementStats,
            chorusRecoveredCount: chorusRecoveredCount,
            lockedThisPlay: lockedThisPlay,
            hasLowYieldLocks: lowYield,
            outcome: .updated(
                result: result,
                progress: progress,
                shouldApplyLines: shouldApplyLines,
                newAcceptedSessionLines: newAccepted,
                newCachedAlignedLineCount: newCachedCount,
                newCachedChromaTemplates: newTemplates,
                recordToSave: recordToSave
            )
        )
    }

    private func applyLyricsAlignmentUpdate(_ update: LyricsAlignmentUpdate, trackId: String) {
        lockedThisPlay = update.lockedThisPlay
        switch update.outcome {
        case .staleOffsetDiscarded:
            clearSessionAlignment()
            removeCachedAlignment(trackId: trackId)
            let lines = baseLines
            let fallback = AudioAlignmentResult(lines: lines, matchedLineCount: 0, matchedWordCount: 0, medianOffset: nil)
            diagnostics.update {
                $0.waveformRefinement = update.refinementStats
                $0.chorusRecoveredCount = update.chorusRecoveredCount
                $0.totalRecognizedWords = 0
                $0.recentWords.removeAll()
                $0.record(alignment: fallback, sourceLines: lines)
            }
            diagnostics.note("Released provisional lyric timing after consecutive missed lines")
            state.applyAudioSyncedLines(lines)
            state.audioSyncStatus = .syncing(
                engine: .lyricsAlignment,
                alignedLines: 0,
                totalLines: lines.count,
                resumesSavedSync: sessionResumesSavedSync
            )
        case .unsupportedScript:
            diagnostics.update {
                $0.waveformRefinement = update.refinementStats
                $0.chorusRecoveredCount = update.chorusRecoveredCount
            }
            stopActiveSession()
            state.audioSyncStatus = .unavailable("Lyrics language isn't supported by Audio Sync.")
        case let .updated(
            result,
            progress,
            shouldApplyLines,
            newAcceptedSessionLines,
            newCachedAlignedLineCount,
            newCachedChromaTemplates,
            recordToSave
        ):
            let lines = baseLines
            diagnostics.update {
                $0.waveformRefinement = update.refinementStats
                $0.chorusRecoveredCount = update.chorusRecoveredCount
                $0.record(alignment: result, sourceLines: lines)
            }
            acceptedSessionLines = newAcceptedSessionLines
            cachedAlignedLineCount = newCachedAlignedLineCount
            cachedChromaTemplates = newCachedChromaTemplates
            if let recordToSave {
                enqueueAlignmentRecordSave(recordToSave, immediate: progress.isFinished)
            } else if progress.isFinished {
                flushPendingAlignmentIfNeeded()
            }
            var retiredRefreshFallback = false
            if !refreshDisplayFallbackLines.isEmpty {
                let matchedIDs = Set(result.matchedLineIDs)
                for id in matchedIDs.union(attemptedLineIDs) where refreshDisplayFallbackLines.removeValue(forKey: id) != nil {
                    retiredRefreshFallback = true
                }
                if progress.isFinished, !refreshDisplayFallbackLines.isEmpty {
                    refreshDisplayFallbackLines = [:]
                    retiredRefreshFallback = true
                }
            }
            if shouldApplyLines || retiredRefreshFallback {
                if refreshDisplayFallbackLines.isEmpty {
                    state.applyAudioSyncedLines(result.lines)
                } else {
                    state.applyAudioSyncedLines(mergeRefreshDisplayFallback(into: result.lines))
                }
            }
            if progress.isFinished {
                let restartBoundary = update.hasLowYieldLocks ? lastPlayback : nil
                stopActiveSession()
                lastPlayback = restartBoundary
                state.audioSyncStatus = progress.status(engine: .lyricsAlignment)
            } else {
                state.audioSyncStatus = .syncing(
                    engine: .lyricsAlignment,
                    alignedLines: max(result.matchedLineCount, cachedAlignedLineCount),
                    totalLines: baseLines.count,
                    resumesSavedSync: sessionResumesSavedSync
                )
            }
        }
    }

    private func persistCurrentAlignmentIfReady() {
        let engine = state.audioSyncEngine
        guard engine != .off, !baseLines.isEmpty, !recognizedWords.isEmpty, let trackId = activeTrackId else {
            flushPendingAlignmentIfNeeded()
            return
        }
        if pendingAlignmentSave != nil {
            flushPendingAlignmentIfNeeded()
            return
        }
        let snapshotGeneration = syncGeneration
        let snapshotBaseLines = baseLines
        let snapshotWords = recognizedWords
        let snapshotEnvelope = batchState.vocalEnvelopeSnapshot()
        let snapshotPitch = vocalPitchContour
        let snapshotChroma = chromaProfile
        let snapshotAttemptedIDs = attemptedLineIDs
        let snapshotAnchored = anchoredLines
        let snapshotPriorUnlocked = priorUnlockedLines
        let snapshotAccepted = acceptedSessionLines
        let snapshotLockedThisPlay = lockedThisPlay
        let snapshotExistingTemplates = cachedChromaTemplates
        let snapshotCachedMatchedCount = cachedAlignedLineCount
        let snapshotPriorHeard = priorHeardWords
        let snapshotConfident = confidentLineIDs
        let snapshotNearlyConfident = nearlyConfidentLineIDs
        let snapshotAttemptedThisPlay = attemptedThisPlay
        let snapshotSyllables = state.syllableTiming
        let snapshotLineTokens = cachedPrecomputedLineTokens
        let snapshotChromaTokens = cachedPrecomputedChromaTokens
        let snapshotUsedVocalIsolation = observedVocalIsolationInSession || cachedRecordUsedVocalIsolation
        let snapshotAlignmentModel = sessionAlignmentModel
        let cacheQueue = dependencies.cacheQueue
        let cache = self.cache
        let cacheLimit = dependencies.audioSyncCacheLimit

        Task.detached(priority: .utility) { [weak self] in
            if engine == .lyricsAlignment {
                let update = Self.computeLyricsAlignmentUpdate(AlignmentInput(
                    trackId: trackId,
                    baseLines: snapshotBaseLines,
                    anchoredLines: snapshotAnchored,
                    priorUnlockedLines: snapshotPriorUnlocked,
                    priorHeardWords: snapshotPriorHeard,
                    lockedThisPlay: snapshotLockedThisPlay,
                    acceptedSessionLines: snapshotAccepted,
                    attemptedLineIDs: snapshotAttemptedIDs,
                    attemptedThisPlay: snapshotAttemptedThisPlay,
                    confidentLineIDs: snapshotConfident,
                    nearlyConfidentLineIDs: snapshotNearlyConfident,
                    newAttempts: [],
                    recognizedWords: snapshotWords,
                    vocalEnvelope: snapshotEnvelope,
                    vocalPitchContour: snapshotPitch,
                    chromaProfile: snapshotChroma,
                    cachedChromaTemplates: snapshotExistingTemplates,
                    cachedAlignedLineCount: snapshotCachedMatchedCount,
                    splitsSyllables: snapshotSyllables,
                    reporter: nil,
                    precomputedLineTokens: snapshotLineTokens,
                    precomputedChromaTokens: snapshotChromaTokens,
                    usedVocalIsolation: snapshotUsedVocalIsolation,
                    alignmentModel: snapshotAlignmentModel
                ))
                guard case let .updated(
                    result, _, _, _, newCachedCount, newTemplates, recordToSave
                ) = update.outcome,
                    let recordToSave,
                    result.matchedLineCount > snapshotCachedMatchedCount
                else {
                    await MainActor.run { [weak self] in
                        self?.flushPendingAlignmentIfNeeded()
                    }
                    return
                }
                let shouldDirectSave = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return true }
                    if self.syncGeneration == snapshotGeneration, self.activeTrackId == trackId {
                        self.cachedChromaTemplates = newTemplates
                        self.cachedAlignedLineCount = max(self.cachedAlignedLineCount, newCachedCount)
                        self.enqueueAlignmentRecordSave(recordToSave, immediate: true)
                        return false
                    }
                    return true
                }
                if shouldDirectSave {
                    let limit = cacheLimit()
                    await Self.enqueueUnlessCancelled(on: cacheQueue) {
                        cache.save(recordToSave, maxEntriesOverride: limit)
                    }
                }
                return
            }

            let allHeard = Self.mergeHeardWords(prior: snapshotPriorHeard, current: snapshotWords)
            let (refinedWords, _) = WaveformTimingRefiner.refine(
                allHeard,
                envelope: snapshotEnvelope,
                pitchContour: snapshotPitch,
                timingError: 0.06
            )
            let aligned = LyricsAudioAligner.align(
                lines: snapshotBaseLines,
                recognizedWords: refinedWords,
                regroupsCJKWords: false,
                splitsSyllables: snapshotSyllables,
                precomputedTokens: snapshotLineTokens.isEmpty ? nil : snapshotLineTokens
            )
            guard aligned.matchedLineCount > 0, aligned.matchedLineCount > snapshotCachedMatchedCount else {
                await MainActor.run { [weak self] in
                    self?.flushPendingAlignmentIfNeeded()
                }
                return
            }
            let sourceCount = snapshotBaseLines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
            let record = AudioSyncedLyricsRecord(
                trackId: trackId,
                engine: engine,
                syncedAt: Date(),
                medianOffset: aligned.medianOffset,
                alignedLineCount: aligned.matchedLineCount,
                alignedLineIDs: aligned.matchedLineIDs,
                sourceLineCount: sourceCount,
                lines: aligned.lines,
                heardWords: refinedWords,
                usedVocalIsolation: snapshotUsedVocalIsolation,
                alignmentModel: snapshotAlignmentModel
            )
            let shouldDirectSave = await MainActor.run { [weak self] () -> Bool in
                guard let self else { return true }
                if self.syncGeneration == snapshotGeneration, self.activeTrackId == trackId {
                    self.cachedAlignedLineCount = max(self.cachedAlignedLineCount, aligned.matchedLineCount)
                    self.enqueueAlignmentRecordSave(record, immediate: true)
                    return false
                }
                return true
            }
            if shouldDirectSave {
                let limit = cacheLimit()
                await Self.enqueueUnlessCancelled(on: cacheQueue) {
                    cache.save(record, maxEntriesOverride: limit)
                }
            }
        }
    }

    private func persistAlignment(
        _ result: AudioAlignmentResult,
        engine: AudioSyncEngine,
        forceUpdateCount: Bool = false,
        immediate: Bool = false,
        precomputedHeardWords: [RecognizedAudioWord]? = nil
    ) {
        guard let trackId = activeTrackId else { return }
        let sourceCount = baseLines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        let templates = engine == .lyricsAlignment
            ? ChorusSelfSimilarity.extractCachedTemplates(
                in: result.lines,
                lockedIDs: lockedLineIDs,
                chroma: chromaProfile,
                existing: cachedChromaTemplates,
                precomputedTokens: cachedPrecomputedChromaTokens.isEmpty ? nil : cachedPrecomputedChromaTokens
            )
            : []
        if engine == .lyricsAlignment {
            cachedChromaTemplates = templates
        }
        cachedAlignedLineCount = forceUpdateCount
            ? result.matchedLineCount
            : max(cachedAlignedLineCount, result.matchedLineCount)

        let record = AudioSyncedLyricsRecord(
            trackId: trackId,
            engine: engine,
            syncedAt: Date(),
            medianOffset: result.medianOffset,
            alignedLineCount: result.matchedLineCount,
            alignedLineIDs: result.matchedLineIDs,
            sourceLineCount: sourceCount,
            lines: result.lines,
            heardWords: precomputedHeardWords ?? refinedHeardWords(),
            lockedLineIDs: engine == .lyricsAlignment ? lockedLineIDs.sorted() : nil,
            attemptedLineIDs: engine == .lyricsAlignment ? attemptedLineIDs.subtracting(lockedLineIDs).sorted() : nil,
            lockedAtPlayStart: engine == .lyricsAlignment ? anchoredLines.count : nil,
            newlyLockedLineIDs: engine == .lyricsAlignment ? lockedThisPlay.keys.sorted() : nil,
            chromaTemplates: templates.isEmpty ? nil : templates,
            usedVocalIsolation: observedVocalIsolationInSession || cachedRecordUsedVocalIsolation,
            alignmentModel: sessionAlignmentModel
        )
        enqueueAlignmentRecordSave(record, immediate: immediate)
    }

    private func enqueueAlignmentRecordSave(_ record: AudioSyncedLyricsRecord, immediate: Bool) {
        var record = record
        if !record.usedVocalIsolation,
           (record.trackId == activeTrackId && (observedVocalIsolationInSession || cachedRecordUsedVocalIsolation))
           || (pendingAlignmentSave?.trackId == record.trackId && pendingAlignmentSave?.usedVocalIsolation == true) {
            record.usedVocalIsolation = true
        }
        let now = dependencies.alignmentPersistNow()
        let shouldWriteNow = immediate
            || lastAlignmentPersistTime.map { now - $0 >= dependencies.alignmentPersistInterval } ?? true
        if shouldWriteNow {
            writeAlignmentRecord(record, at: now)
        } else {
            pendingAlignmentSave = record
        }
    }

    private func flushPendingAlignmentIfNeeded() {
        guard let pending = pendingAlignmentSave else { return }
        writeAlignmentRecord(pending, at: dependencies.alignmentPersistNow())
    }

    private func writeAlignmentRecord(_ record: AudioSyncedLyricsRecord, at now: TimeInterval) {
        var record = record
        if !record.usedVocalIsolation,
           record.trackId == activeTrackId,
           observedVocalIsolationInSession || cachedRecordUsedVocalIsolation {
            record.usedVocalIsolation = true
        }
        pendingAlignmentSave = nil
        lastAlignmentPersistTime = now
        let limit = dependencies.audioSyncCacheLimit()
        dependencies.cacheQueue.async { [cache] in
            cache.save(record, maxEntriesOverride: limit)
        }
    }

    private func finalizeOutgoingTrackTailIfNeeded() {
        guard isLiveSyncActive,
              state.audioSyncEngine == .lyricsAlignment,
              !silencePermissionFlagged,
              let trackId = activeTrackId,
              !baseLines.isEmpty,
              let engine = chunkEngine
        else { return }
        let tailSnapshot = batchState.snapshotForTailFinalization(
            fallbackPosition: currentPlaybackPosition()
        )
        let hasRemainingAudio = tailSnapshot.hasRemainingAudio
        let inFlightTask = chunkProcessingTask
        guard inFlightTask != nil || hasRemainingAudio || engine.hasHeldAudio else { return }
        flushPendingAlignmentIfNeeded()

        chunkEngine = nil
        chunkProcessingTask = nil
        let separator = vocalSeparator
        let snapshotUsedVocalIsolation = observedVocalIsolationInSession || cachedRecordUsedVocalIsolation
        let snapshotAlignmentModel = sessionAlignmentModel
        vocalSeparator = nil
        batchState.setEngines(chunkEngine: nil, vocalSeparator: nil)

        let remainingMid = tailSnapshot.remainingMid
        let remainingSide = tailSnapshot.remainingSide
        let remainingSpans = tailSnapshot.remainingSpans
        let sampleRate = tailSnapshot.sampleRate
        let fallbackChunkStart = tailSnapshot.fallbackChunkStart
        let playbackRate = tailSnapshot.playbackRate
        let chunkFrames = max(1, Int(sampleRate * chunkDurationSeconds))
        let resample = dependencies.resampleForRecognition
        let cache = cache
        let cacheQueue = dependencies.cacheQueue
        let cacheLimit = dependencies.audioSyncCacheLimit

        let baseLines = baseLines
        let anchoredLines = anchoredLines
        let lockedThisPlay = lockedThisPlay
        let acceptedSessionLines = acceptedSessionLines
        let priorUnlockedLines = priorUnlockedLines
        var attemptedLineIDs = attemptedLineIDs
        var attemptedThisPlay = attemptedThisPlay
        var confidentLineIDs = confidentLineIDs
        var nearlyConfidentLineIDs = nearlyConfidentLineIDs
        var recognizedWords = recognizedWords
        let priorHeardWords = priorHeardWords
        let vocalEnvelope = tailSnapshot.vocalEnvelope
        var vocalPitchContour = vocalPitchContour
        var chromaProfile = chromaProfile
        var tailRawMix = rawMixBuffer
        var tailRawMixRetried = rawMixRetriedLineIDs
        var tailSpanGain = recognitionSpanGain
        let launchFallbackAligner = fallbackAlignerLauncher()
        let cachedChromaTemplates = cachedChromaTemplates
        let cachedAlignedLineCount = cachedAlignedLineCount
        let splitsSyllables = state.syllableTiming

        let taskID = UUID()
        let task = Task.detached(priority: dependencies.backgroundTaskPriority) { [weak self] in
            defer {
                engine.shutdown()
                Task { @MainActor [weak self] in
                    if self?.pendingTailFinalizations[trackId]?.id == taskID {
                        self?.pendingTailFinalizations.removeValue(forKey: trackId)
                    }
                }
            }

            var tailObservedVocalIsolation = snapshotUsedVocalIsolation
            if let inFlightTask, let outcome = await inFlightTask.value {
                if let pitch = outcome.pitch {
                    vocalPitchContour.merge(pitch)
                }
                chromaProfile.merge(outcome.chroma)
                tailRawMix.merge(outcome.rawMix)
                tailRawMixRetried.formUnion(outcome.rawMixRetriedLineIDs)
                tailSpanGain = outcome.spanGain
                recognizedWords.append(contentsOf: outcome.words)
                if outcome.usedVocalIsolation {
                    tailObservedVocalIsolation = true
                }
            }
            guard !Task.isCancelled else { return }

            let requests = remainingMid.isEmpty ? [] : Self.tailRequests(
                sampleCount: remainingMid.count,
                spans: remainingSpans.isEmpty ? [(0, fallbackChunkStart, false)] : remainingSpans,
                sampleRate: sampleRate,
                rate: playbackRate,
                chunkFrames: chunkFrames
            )
            for piece in requests {
                guard !Task.isCancelled else { return }
                if piece.startsNewSpan {
                    tailSpanGain = nil
                    if let words = try? engine.finishRun(continuesAfterGap: true) {
                        recognizedWords.append(contentsOf: words)
                    }
                }
                let segMid = Array(remainingMid[piece.range])
                let segSide = remainingSide.count == remainingMid.count ? Array(remainingSide[piece.range]) : []
                guard let audio = Self.recognitionAudio(
                    mid: segMid, side: segSide, sampleRate: sampleRate, separator: separator, resample: resample
                ) else { break }
                guard !Task.isCancelled else { return }

                if audio.vocalSeparationSeconds != nil,
                   let raw16 = Self.rawMid16k(mid: segMid, sampleRate: sampleRate, resample: resample) {
                    tailRawMix.append(samples: raw16, startTime: piece.startTime, rate: playbackRate)
                }

                let pitch = Self.analyzePitch(
                    raw: (segMid, segSide, sampleRate),
                    recognitionAudio: audio,
                    start: piece.startTime,
                    rate: playbackRate
                )
                if let pitch {
                    vocalPitchContour.merge(pitch)
                }
                for span in piece.chromaSpans {
                    chromaProfile.append(
                        samples: Array(remainingMid[span.range]), sampleRate: sampleRate, startTime: span.time, rate: playbackRate
                    )
                }

                let scaledTailSamples = AudioLevel.applySpanGain(audio.samples, currentGain: &tailSpanGain)
                let request = AudioChunkRequest(
                    samples: scaledTailSamples,
                    sampleRate: audio.sampleRate,
                    chunkStartTime: piece.startTime,
                    playbackRate: playbackRate,
                    isFinal: piece.isFinal,
                    startsNewSpan: piece.startsNewSpan
                )
                do {
                    let words = try await engine.transcribe(request)
                    recognizedWords.append(contentsOf: words)
                    if audio.vocalSeparationSeconds != nil {
                        tailObservedVocalIsolation = true
                    }
                } catch {}
            }
            guard !Task.isCancelled else { return }
            if let words = try? engine.finishRun(continuesAfterGap: false) {
                recognizedWords.append(contentsOf: words)
            }

            var newAttempts: Set<Int> = []
            let reporter = engine as? LineAttemptReporting
            if let reporter {
                let reported = reporter.attemptedLineIDs
                newAttempts = reported.subtracting(attemptedThisPlay)
                attemptedLineIDs.formUnion(reported)
                attemptedThisPlay.formUnion(newAttempts)
                confidentLineIDs.formUnion(reporter.confidentLineIDs)
                nearlyConfidentLineIDs.formUnion(reporter.nearlyConfidentLineIDs)
            }

            let makeTailInput: ([RecognizedAudioWord], Set<Int>, Set<Int>) -> AlignmentInput = { heard, confident, nearly in
                AlignmentInput(
                    trackId: trackId,
                    baseLines: baseLines,
                    anchoredLines: anchoredLines,
                    priorUnlockedLines: priorUnlockedLines,
                    priorHeardWords: priorHeardWords,
                    lockedThisPlay: lockedThisPlay,
                    acceptedSessionLines: acceptedSessionLines,
                    attemptedLineIDs: attemptedLineIDs,
                    attemptedThisPlay: attemptedThisPlay,
                    confidentLineIDs: confident,
                    nearlyConfidentLineIDs: nearly,
                    newAttempts: newAttempts,
                    recognizedWords: heard,
                    vocalEnvelope: vocalEnvelope,
                    vocalPitchContour: vocalPitchContour,
                    chromaProfile: chromaProfile,
                    cachedChromaTemplates: cachedChromaTemplates,
                    cachedAlignedLineCount: cachedAlignedLineCount,
                    splitsSyllables: splitsSyllables,
                    reporter: reporter,
                    precomputedLineTokens: [],
                    precomputedChromaTokens: [],
                    usedVocalIsolation: tailObservedVocalIsolation,
                    alignmentModel: snapshotAlignmentModel
                )
            }
            var update = Self.computeLyricsAlignmentUpdate(makeTailInput(recognizedWords, confidentLineIDs, nearlyConfidentLineIDs))
            if tailObservedVocalIsolation,
               !Task.isCancelled,
               case let .updated(result, _, _, _, _, _, _) = update.outcome {
                let lockedNow = anchoredLines.merging(update.lockedThisPlay) { old, _ in old }
                let lockedAnchors = lockedNow.compactMapValues(Self.sungSpan)
                let fallback = await Self.recoverMissedLinesOnRawMix(RawMixFallbackInput(
                    baseLines: baseLines,
                    matchedLineIDs: Set(result.matchedLineIDs),
                    attemptedLineIDs: attemptedLineIDs,
                    lockedAnchors: lockedAnchors,
                    matchedOnsets: Self.matchedOnsets(in: result),
                    rawMixBuffer: tailRawMix,
                    alreadyRetriedLineIDs: tailRawMixRetried,
                    isFinal: true,
                    launchAligner: launchFallbackAligner
                ))
                tailRawMixRetried.formUnion(fallback.retriedLineIDs)
                if !fallback.words.isEmpty, !Task.isCancelled {
                    recognizedWords.append(contentsOf: fallback.words)
                    recognizedWords.sort { $0.startTime < $1.startTime }
                    confidentLineIDs.formUnion(fallback.confidentLineIDs)
                    nearlyConfidentLineIDs.formUnion(fallback.nearlyConfidentLineIDs)
                    update = Self.computeLyricsAlignmentUpdate(makeTailInput(recognizedWords, confidentLineIDs, nearlyConfidentLineIDs))
                }
            }
            switch update.outcome {
            case .staleOffsetDiscarded:
                await Self.enqueueUnlessCancelled(on: cacheQueue) { cache.remove(trackId: trackId) }
            case .unsupportedScript:
                return
            case let .updated(_, _, _, _, _, _, recordToSave):
                guard let recordToSave, !Task.isCancelled else { return }
                await Self.enqueueUnlessCancelled(on: cacheQueue) { cache.save(recordToSave, maxEntriesOverride: cacheLimit()) }
            }
        }
        pendingTailFinalizations[trackId]?.task.cancel()
        for (existingTrackId, existing) in pendingTailFinalizations where existingTrackId != trackId {
            existing.task.cancel()
            pendingTailFinalizations.removeValue(forKey: existingTrackId)
        }
        pendingTailFinalizations[trackId] = (taskID, task)
    }

    struct TailRequest: Equatable {
        struct ChromaSpan: Equatable {
            let range: Range<Int>
            let time: Double
        }

        let range: Range<Int>
        let startTime: Double
        let startsNewSpan: Bool
        var isFinal: Bool
        let chromaSpans: [ChromaSpan]
    }

    nonisolated static func tailRequests(
        sampleCount: Int,
        spans: [(offset: Int, time: Double, followsDrop: Bool)],
        sampleRate: Double,
        rate: Double,
        chunkFrames: Int
    ) -> [TailRequest] {
        guard sampleCount > 0, let first = spans.first else { return [] }
        let spanEnds = spans.dropFirst().map(\.offset) + [sampleCount]
        func time(at offset: Int, in index: Int) -> Double {
            spans[index].time + Double(offset - spans[index].offset) / max(sampleRate, 1) * rate
        }

        var segments: [(range: Range<Int>, followsDrop: Bool)] = []
        var segmentStart = 0
        var segmentFollowsDrop = first.followsDrop
        for span in spans.dropFirst() where span.followsDrop && span.offset > segmentStart && span.offset < sampleCount {
            segments.append((segmentStart..<span.offset, segmentFollowsDrop))
            segmentStart = span.offset
            segmentFollowsDrop = true
        }
        segments.append((segmentStart..<sampleCount, segmentFollowsDrop))

        var requests: [TailRequest] = []
        for segment in segments {
            for start in stride(from: segment.range.lowerBound, to: segment.range.upperBound, by: max(1, chunkFrames)) {
                let range = start..<min(start + max(1, chunkFrames), segment.range.upperBound)
                let startSpan = spans.lastIndex { $0.offset <= start } ?? 0
                let chromaSpans = spans.indices.compactMap { index -> TailRequest.ChromaSpan? in
                    let lower = max(range.lowerBound, spans[index].offset)
                    let upper = min(range.upperBound, spanEnds[index])
                    return lower < upper ? TailRequest.ChromaSpan(range: lower..<upper, time: time(at: lower, in: index)) : nil
                }
                requests.append(TailRequest(
                    range: range,
                    startTime: time(at: start, in: startSpan),
                    startsNewSpan: segment.followsDrop && start == segment.range.lowerBound,
                    isFinal: false,
                    chromaSpans: chromaSpans
                ))
            }
        }
        requests[requests.count - 1].isFinal = true
        return requests
    }

    private nonisolated static func enqueueUnlessCancelled(
        on queue: DispatchQueue,
        _ operation: @escaping @Sendable () -> Void
    ) async {
        await MainActor.run {
            guard !Task.isCancelled else { return }
            queue.async(execute: operation)
        }
    }

    struct AudioChunkRequest: Sendable {
        let samples: [Float]
        let sampleRate: Int
        let chunkStartTime: Double
        let playbackRate: Double
        var isFinal = false
        var startsNewSpan = false
    }

    private final class AudioBatchState: @unchecked Sendable {
        struct BatchConfig: Sendable {
            let trackId: String
            let generation: UInt64
            let captureGeneration: UInt64
            let sustainedSilenceThreshold: Double
            let chunkDurationSeconds: Double
        }

        struct SeekFallback: Sendable {
            let expected: Double
            let rate: Double
        }

        struct ExtractedChunk: Sendable {
            let bufferGeneration: UInt64
            let batchSequence: UInt64
            let bufferedCountAfter: Int
            let chunkStartPosAfter: Double?
            let rawChunk: [Float]
            let sideChunk: [Float]
            let spans: [AudioSampleBuffer.Span]
            let sampleRate: Double
            let chunkStart: Double
            let requestPlaybackRate: Double
            let isFinal: Bool
            let startsNewSpan: Bool
            let flushesRun: Bool
            let envelopeLocation: VocalEnvelope.FrameLocation?
            let engine: AudioChunkTranscribing
            let separator: VocalIsolating?
        }

        struct BatchCommit: Sendable {
            let batchSequence: UInt64
            let bufferGeneration: UInt64
            let bufferedCount: Int
            let chunkStartPos: Double?
            let capturedSeconds: Double
            let sampleRate: Double
            let captureDelay: Double?
            let becameAudible: Bool
            let triggerNoAudioWarning: Bool
            let vocalEnvelopeDelta: VocalEnvelope.Delta?
            let hadPreviousEnvelopeFrames: Bool
            let readyChunk: ExtractedChunk?
        }

        struct ChunkDispatch: Sendable {
            let batchSequence: UInt64
            let bufferGeneration: UInt64
            let bufferedCount: Int
            let chunkStartPos: Double?
            let chunk: ExtractedChunk?
        }

        struct TailSnapshot {
            let hasRemainingAudio: Bool
            let remainingMid: [Float]
            let remainingSide: [Float]
            let remainingSpans: [(offset: Int, time: Double, followsDrop: Bool)]
            let sampleRate: Double
            let fallbackChunkStart: Double
            let playbackRate: Double
            let vocalEnvelope: VocalEnvelope
        }

        private let lock = NSLock()
        private var syncGeneration: UInt64 = 0
        private var captureTargetGeneration: UInt64 = 0
        private var _bufferGeneration: UInt64 = 0
        private var batchSequence: UInt64 = 0
        private var isLiveSyncActive = false
        private var activeTrackId: String?
        private var activeTrackDuration: Double = 0
        private var engine: AudioSyncEngine = .off
        private var seekBoundary: TimeInterval = 0
        private var pendingSeekPos: Double?
        private var chunkPlaybackRate: Double = 1.0
        private var activeSampleRate: Double = 16000.0
        private var sentFinalChunk = false
        private var _hasReceivedAudibleAudio = false
        private var noAudioObservationStartedAt: TimeInterval?
        private var consecutiveSilentSeconds: Double = 0
        private var capturedSeconds: Double = 0
        private var chunkProcessingInFlight = false
        private var chunkEngine: AudioChunkTranscribing?
        private var vocalSeparator: VocalIsolating?
        private var sampleBuffer = AudioSampleBuffer()
        private var dispatchedChunk: ExtractedChunk?
        private var vocalEnvelope = VocalEnvelope()

        var bufferGeneration: UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return _bufferGeneration
        }

        var hasReceivedAudibleAudio: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _hasReceivedAudibleAudio
        }

        func isCurrentGeneration(_ generation: UInt64, trackId: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return syncGeneration == generation && activeTrackId == trackId && isLiveSyncActive
        }

        func vocalEnvelopeSnapshot() -> VocalEnvelope {
            lock.lock()
            defer { lock.unlock() }
            return vocalEnvelope
        }

        func vocalEnvelopeSnapshotWithSequence() -> (VocalEnvelope, UInt64) {
            lock.lock()
            defer { lock.unlock() }
            return (vocalEnvelope, batchSequence)
        }

        func setLiveSyncActive(_ active: Bool) {
            lock.lock()
            isLiveSyncActive = active
            lock.unlock()
        }

        func setEngines(chunkEngine: AudioChunkTranscribing?, vocalSeparator: VocalIsolating?) {
            lock.lock()
            self.chunkEngine = chunkEngine
            self.vocalSeparator = vocalSeparator
            lock.unlock()
        }

        func setChunkProcessingInFlight(_ inFlight: Bool, generation: UInt64) {
            lock.lock()
            if syncGeneration == generation {
                chunkProcessingInFlight = inFlight
                if !inFlight { dispatchedChunk = nil }
            }
            lock.unlock()
        }

        func claimDispatchedChunk(_ chunk: ExtractedChunk) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard let pending = dispatchedChunk, pending.batchSequence == chunk.batchSequence else { return false }
            dispatchedChunk = nil
            return true
        }

        func beginTrack(trackId: String, duration: Double, engine: AudioSyncEngine) {
            lock.lock()
            activeTrackId = trackId
            activeTrackDuration = duration
            self.engine = engine
            vocalEnvelope = VocalEnvelope()
            lock.unlock()
        }

        func beginCaptureTarget(captureGeneration: UInt64) {
            lock.lock()
            captureTargetGeneration = captureGeneration
            noAudioObservationStartedAt = nil
            consecutiveSilentSeconds = 0
            lock.unlock()
        }

        func stopCapture(captureTargetGeneration: UInt64, seekBoundary: TimeInterval? = nil) {
            lock.lock()
            self.captureTargetGeneration = captureTargetGeneration
            if let seekBoundary { self.seekBoundary = seekBoundary }
            noAudioObservationStartedAt = nil
            consecutiveSilentSeconds = 0
            lock.unlock()
        }

        func setNoAudioObservationStartedAt(_ time: TimeInterval) {
            lock.lock()
            noAudioObservationStartedAt = time
            lock.unlock()
        }

        func clearSilenceWatchdog() {
            lock.lock()
            noAudioObservationStartedAt = nil
            consecutiveSilentSeconds = 0
            lock.unlock()
        }

        func discardChunkIfSeeked(
            to position: Double,
            playbackRate: Double,
            now: TimeInterval,
            seekTolerance: Double,
            fallback: SeekFallback?
        ) -> UInt64? {
            lock.lock()
            defer { lock.unlock() }
            if let expected = sampleBuffer.endPosition(sampleRate: activeSampleRate, rate: chunkPlaybackRate) {
                let seeked = abs(position - expected) > seekTolerance
                let rateChanged = abs(playbackRate - chunkPlaybackRate) > 0.01
                guard seeked || rateChanged else { return nil }
                sampleBuffer.discard(keepingCapacity: true)
                _bufferGeneration &+= 1
                batchSequence &+= 1
                chunkPlaybackRate = playbackRate
                pendingSeekPos = position
                seekBoundary = ProcessInfo.processInfo.systemUptime
                sentFinalChunk = false
                return batchSequence
            }
            if let fallback {
                let seeked = abs(position - fallback.expected) > seekTolerance
                let rateChanged = abs(playbackRate - fallback.rate) > 0.01
                if seeked || rateChanged {
                    pendingSeekPos = position
                    chunkPlaybackRate = playbackRate
                    seekBoundary = now
                    sentFinalChunk = false
                }
            }
            return nil
        }

        func discardBufferedAudio(
            keepingCapacity: Bool = true,
            chunkPlaybackRate: Double? = nil,
            pendingSeekPos: Double?? = nil,
            seekBoundary: TimeInterval? = nil,
            resetFinalChunk: Bool = false,
            resetAudibleState: Bool = false
        ) -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            sampleBuffer.discard(keepingCapacity: keepingCapacity)
            _bufferGeneration &+= 1
            batchSequence &+= 1
            if let chunkPlaybackRate { self.chunkPlaybackRate = chunkPlaybackRate }
            if let pendingSeekPos { self.pendingSeekPos = pendingSeekPos }
            if let seekBoundary { self.seekBoundary = seekBoundary }
            if resetFinalChunk { sentFinalChunk = false }
            if resetAudibleState {
                _hasReceivedAudibleAudio = false
                noAudioObservationStartedAt = nil
                consecutiveSilentSeconds = 0
            }
            return batchSequence
        }

        func stopSession(syncGeneration: UInt64, captureTargetGeneration: UInt64) -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            self.syncGeneration = syncGeneration
            self.captureTargetGeneration = captureTargetGeneration
            isLiveSyncActive = false
            chunkEngine = nil
            vocalSeparator = nil
            chunkProcessingInFlight = false
            dispatchedChunk = nil
            sampleBuffer.discard(keepingCapacity: false)
            _bufferGeneration &+= 1
            batchSequence &+= 1
            chunkPlaybackRate = 1.0
            pendingSeekPos = nil
            capturedSeconds = 0
            _hasReceivedAudibleAudio = false
            noAudioObservationStartedAt = nil
            consecutiveSilentSeconds = 0
            return batchSequence
        }

        func replaceVocalEnvelopeFrames(
            at location: VocalEnvelope.FrameLocation,
            with segment: VocalEnvelope.Segment,
            trackId: String,
            generation: UInt64
        ) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard syncGeneration == generation,
                  activeTrackId == trackId,
                  isLiveSyncActive,
                  engine == .lyricsAlignment,
                  vocalEnvelope.replaceFrames(at: location, with: segment)
            else { return false }
            return true
        }

        func snapshotForTailFinalization(fallbackPosition: Double) -> TailSnapshot {
            lock.lock()
            defer { lock.unlock() }
            let pending = dispatchedChunk.flatMap { $0.bufferGeneration == _bufferGeneration ? $0 : nil }
            dispatchedChunk = nil
            let hasBufferedAudio = !sentFinalChunk
                && !sampleBuffer.isEmpty
                && _hasReceivedAudibleAudio
            let head = pending.map { (mid: $0.rawChunk, side: $0.sideChunk, spans: $0.spans) } ?? (mid: [], side: [], spans: [])
            let rest = hasBufferedAudio ? sampleBuffer.allSamples() : (mid: [], side: [], spans: [])
            let hasFullSide = head.side.count == head.mid.count && rest.side.count == rest.mid.count
            let spans = head.spans + rest.spans.map {
                AudioSampleBuffer.Span(offset: $0.offset + head.mid.count, time: $0.time, followsDrop: $0.followsDrop)
            }
            return TailSnapshot(
                hasRemainingAudio: pending != nil || hasBufferedAudio,
                remainingMid: head.mid + rest.mid,
                remainingSide: hasFullSide ? head.side + rest.side : [],
                remainingSpans: spans.map { ($0.offset, $0.time, $0.followsDrop) },
                sampleRate: activeSampleRate,
                fallbackChunkStart: pending?.chunkStart ?? sampleBuffer.firstSpanTime ?? fallbackPosition,
                playbackRate: chunkPlaybackRate,
                vocalEnvelope: vocalEnvelope
            )
        }

        func extractNextChunk(
            trackId: String,
            generation: UInt64,
            chunkDurationSeconds: Double,
            fallbackPosition: Double,
            flushingPartial: Bool = false
        ) -> ChunkDispatch? {
            lock.lock()
            defer { lock.unlock() }
            let previousSeq = batchSequence
            let chunk = extractNextChunkLocked(
                trackId: trackId,
                generation: generation,
                chunkDurationSeconds: chunkDurationSeconds,
                fallbackPosition: fallbackPosition,
                flushingPartial: flushingPartial
            )
            guard chunk != nil || batchSequence != previousSeq else { return nil }
            return ChunkDispatch(
                batchSequence: batchSequence,
                bufferGeneration: _bufferGeneration,
                bufferedCount: sampleBuffer.count,
                chunkStartPos: sampleBuffer.firstSpanTime,
                chunk: chunk
            )
        }

        func processBatch(
            _ batch: CapturedAudio,
            deliveredAt: TimeInterval,
            deliveredPosition: Double,
            playbackClock: LyricsState.PlaybackClockSnapshot,
            config: BatchConfig
        ) -> BatchCommit? {
            guard playbackClock.isPlaying else { return nil }
            let preflight: (seekBoundary: TimeInterval, needsSilenceScan: Bool)? = {
                lock.lock()
                defer { lock.unlock() }
                guard syncGeneration == config.generation,
                      captureTargetGeneration == config.captureGeneration,
                      isLiveSyncActive,
                      activeTrackId == config.trackId,
                      engine == .lyricsAlignment
                else { return nil }
                return (seekBoundary, !_hasReceivedAudibleAudio)
            }()
            guard let preflight else { return nil }

            guard let trimmed = batch.trimmingBefore(preflight.seekBoundary, deliveredAt: deliveredAt),
                  !trimmed.samples.isEmpty,
                  trimmed.sampleRate.isFinite,
                  trimmed.sampleRate > 0
            else { return nil }

            let preScannedSignal = preflight.needsSilenceScan
                ? (trimmed.samples.contains { abs($0) > 0.00001 } || trimmed.side.contains { abs($0) > 0.00001 })
                : false

            lock.lock()
            defer { lock.unlock() }
            guard syncGeneration == config.generation,
                  captureTargetGeneration == config.captureGeneration,
                  isLiveSyncActive,
                  activeTrackId == config.trackId,
                  engine == .lyricsAlignment
            else { return nil }

            let audio: CapturedAudio
            let hasSignal: Bool
            if seekBoundary != preflight.seekBoundary {
                guard let retrimmed = trimmed.trimmingBefore(seekBoundary, deliveredAt: deliveredAt),
                      !retrimmed.samples.isEmpty
                else { return nil }
                audio = retrimmed
                hasSignal = !_hasReceivedAudibleAudio
                    ? (retrimmed.samples.contains { abs($0) > 0.00001 } || retrimmed.side.contains { abs($0) > 0.00001 })
                    : preScannedSignal
            } else {
                audio = trimmed
                hasSignal = preScannedSignal
            }

            let samples = audio.samples
            let sampleRate = audio.sampleRate
            capturedSeconds += Double(samples.count) / sampleRate

            var becameAudible = false
            var triggerNoAudioWarning = false
            if !_hasReceivedAudibleAudio {
                if hasSignal {
                    _hasReceivedAudibleAudio = true
                    becameAudible = true
                    noAudioObservationStartedAt = nil
                    consecutiveSilentSeconds = 0
                } else if let observationStart = noAudioObservationStartedAt, playbackClock.isPlaying {
                    let duration = Double(samples.count) / sampleRate
                    let earlySeconds = max(0, observationStart - audio.firstSampleUptime(deliveredAt: deliveredAt))
                    consecutiveSilentSeconds += max(0, duration - earlySeconds)
                    if consecutiveSilentSeconds >= config.sustainedSilenceThreshold {
                        triggerNoAudioWarning = true
                    }
                }
            }

            var vocalEnvelopeDelta: VocalEnvelope.Delta?
            var hadPreviousEnvelopeFrames = false
            var readyChunk: ExtractedChunk?

            if _hasReceivedAudibleAudio {
                if !sampleBuffer.isEmpty, sampleRate != activeSampleRate {
                    sampleBuffer.discard(keepingCapacity: true)
                    _bufferGeneration &+= 1
                }
                activeSampleRate = sampleRate
                let livePos = AudioSyncManager.playbackPosition(
                    deliveredPosition,
                    capturedAt: audio.firstSampleUptime(deliveredAt: deliveredAt),
                    now: deliveredAt,
                    rate: playbackClock.isPlaying ? playbackClock.rate : 0
                )
                var continuedStart = sampleBuffer.endPosition(sampleRate: sampleRate, rate: chunkPlaybackRate)
                if let expectedStart = continuedStart,
                   audio.captureDelay != nil || audio.capturedAt != nil,
                   abs(livePos - expectedStart) > 0.05 {
                    continuedStart = nil
                    if abs(livePos - expectedStart) > AudioSyncManager.seekTolerance {
                        sampleBuffer.discard(keepingCapacity: true)
                        _bufferGeneration &+= 1
                    }
                }
                if audio.startsNewSpan { continuedStart = nil }
                let deliveryStart: Double
                if let continuedStart {
                    deliveryStart = continuedStart
                } else {
                    var start = livePos
                    if sampleBuffer.isEmpty {
                        if let pending = pendingSeekPos {
                            pendingSeekPos = nil
                            if abs(livePos - pending) > AudioSyncManager.seekTolerance { start = pending }
                        }
                        chunkPlaybackRate = AudioSyncManager.sanitizedPlaybackRate(playbackClock.rate)
                    }
                    sampleBuffer.appendSpan(time: start, followsDrop: audio.startsNewSpan)
                    deliveryStart = start
                }

                let previousFrameCount = vocalEnvelope.totalFrameCount
                vocalEnvelopeDelta = vocalEnvelope.appendReturningDelta(
                    mid: audio.samples,
                    side: audio.side,
                    sampleRate: sampleRate,
                    startTime: deliveryStart,
                    rate: chunkPlaybackRate,
                    startsNewSpan: audio.startsNewSpan
                )
                if vocalEnvelopeDelta != nil {
                    hadPreviousEnvelopeFrames = previousFrameCount > 0
                }

                sampleBuffer.append(mid: samples, side: audio.side)
                let targetFrames = max(1, Int(sampleRate * config.chunkDurationSeconds))
                let maxFrames = targetFrames * 2
                if sampleBuffer.count > maxFrames {
                    sampleBuffer.removePrefix(sampleBuffer.count - maxFrames, sampleRate: sampleRate, rate: chunkPlaybackRate)
                }

                readyChunk = extractNextChunkLocked(
                    trackId: config.trackId,
                    generation: config.generation,
                    chunkDurationSeconds: config.chunkDurationSeconds,
                    fallbackPosition: deliveredPosition
                )
            }

            if readyChunk == nil {
                batchSequence &+= 1
            }

            return BatchCommit(
                batchSequence: batchSequence,
                bufferGeneration: _bufferGeneration,
                bufferedCount: sampleBuffer.count,
                chunkStartPos: sampleBuffer.firstSpanTime,
                capturedSeconds: capturedSeconds,
                sampleRate: sampleRate,
                captureDelay: audio.captureDelay,
                becameAudible: becameAudible,
                triggerNoAudioWarning: triggerNoAudioWarning,
                vocalEnvelopeDelta: vocalEnvelopeDelta,
                hadPreviousEnvelopeFrames: hadPreviousEnvelopeFrames,
                readyChunk: readyChunk
            )
        }

        private func extractNextChunkLocked(
            trackId: String,
            generation: UInt64,
            chunkDurationSeconds: Double,
            fallbackPosition: Double,
            flushingPartial: Bool = false
        ) -> ExtractedChunk? {
            guard syncGeneration == generation,
                  isLiveSyncActive,
                  activeTrackId == trackId,
                  engine == .lyricsAlignment,
                  _hasReceivedAudibleAudio,
                  !chunkProcessingInFlight,
                  let chunkEngine
            else { return nil }

            let sampleRate = activeSampleRate
            let targetFrames = max(1, Int(sampleRate * chunkDurationSeconds))

            while true {
                let chunkStart = sampleBuffer.firstSpanTime ?? fallbackPosition
                let bufferedEnd = sampleBuffer.endPosition(sampleRate: sampleRate, rate: chunkPlaybackRate) ?? chunkStart
                let reachesEnd = !sentFinalChunk && activeTrackDuration > 0
                    && bufferedEnd >= activeTrackDuration - AudioSyncManager.trackEndMargin
                let dropOffset = sampleBuffer.spans.dropFirst().first(where: \.followsDrop)?.offset
                let frameCount = min(targetFrames, dropOffset ?? sampleBuffer.count, sampleBuffer.count)
                let isFinal = reachesEnd && frameCount == sampleBuffer.count
                let flushesRun = flushingPartial && !isFinal && frameCount == sampleBuffer.count && frameCount != dropOffset
                    && (frameCount > 0 || chunkEngine.hasHeldAudio)
                guard frameCount > 0 || flushesRun,
                      frameCount == targetFrames || frameCount == dropOffset || isFinal || flushesRun
                else {
                    return nil
                }

                let requestPlaybackRate = chunkPlaybackRate
                let chunkEnd = chunkStart + Double(frameCount) / sampleRate * requestPlaybackRate
                let followsDrop = sampleBuffer.spans.first?.followsDrop == true
                if !isFinal, !flushesRun, let reporter = chunkEngine as? LineAttemptReporting, !reporter.needsAudio(from: chunkStart, to: chunkEnd) {
                    sampleBuffer.removePrefix(frameCount, sampleRate: sampleRate, rate: chunkPlaybackRate)
                    if followsDrop {
                        sampleBuffer.markFirstSpanDropFlag()
                    } else if frameCount != dropOffset {
                        sampleBuffer.clearFirstSpanDropFlag()
                    }
                    if isFinal { sentFinalChunk = true }
                    batchSequence &+= 1
                    continue
                }

                let (rawChunk, sideChunk, spans) = sampleBuffer.prefix(frameCount)
                let startsNewSpan = spans.first?.followsDrop == true
                let separator = vocalSeparator
                let envelopeLocation = separator != nil && sampleBuffer.spans.count == 1
                    ? vocalEnvelope.frameLocation(at: chunkStart)
                    : nil
                sampleBuffer.removePrefix(frameCount, sampleRate: sampleRate, rate: chunkPlaybackRate)
                if frameCount != dropOffset { sampleBuffer.clearFirstSpanDropFlag() }
                if isFinal { sentFinalChunk = true }
                chunkProcessingInFlight = true
                batchSequence &+= 1
                let chunk = ExtractedChunk(
                    bufferGeneration: _bufferGeneration,
                    batchSequence: batchSequence,
                    bufferedCountAfter: sampleBuffer.count,
                    chunkStartPosAfter: sampleBuffer.firstSpanTime,
                    rawChunk: rawChunk,
                    sideChunk: sideChunk,
                    spans: spans,
                    sampleRate: sampleRate,
                    chunkStart: chunkStart,
                    requestPlaybackRate: requestPlaybackRate,
                    isFinal: isFinal,
                    startsNewSpan: startsNewSpan,
                    flushesRun: flushesRun,
                    envelopeLocation: envelopeLocation,
                    engine: chunkEngine,
                    separator: separator
                )
                dispatchedChunk = chunk
                return chunk
            }
        }
    }
}
