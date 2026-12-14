import Accelerate
import CoreGraphics
import Foundation

struct VisualizerLevels: Equatable, Sendable {
    static let bandCount = 8
    static let silent = VisualizerLevels(bands: Array(repeating: 0, count: bandCount), loudness: 0, pulse: 0)

    var bands: [Float]
    var loudness: Float
    var pulse: Float
    var beatPulse: Float = 0
    var beatCount: UInt32 = 0
}

struct VisualizerFrame: Equatable, Sendable {
    let uptime: Double
    let levels: VisualizerLevels
    let isAudible: Bool
}

final class VisualizerLevelAnalyzer {
    static let log2WindowSize: vDSP_Length = 10
    static let windowSize = 1 << Int(log2WindowSize)
    static let lowestHz = 60.0
    static let highestHz = 12000.0
    static let audiblePeak: Float = 1e-4
    static let dynamicRangeDB: Float = 24
    static let peakDecayDBPerSecond: Float = 4.5
    static let attackSeconds = 0.025
    static let releaseSeconds = 0.13
    static let pulseDecaySeconds = 0.18
    static let pulseRise: Float = 0.25
    static let pulseFloor: Float = 0.5
    static let beatFluxWeights: [Float] = [1.4, 1.2, 0.9, 0.7, 0.4, 0.2, 0, 0]
    static let beatFluxMeanSeconds = 0.45
    static let beatFluxRatio: Float = 1.65
    static let beatFluxMin: Float = 0.30
    static let beatRefractorySeconds = 0.20
    static let beatPulseDecaySeconds = 0.18
    static let gapTolerance = 0.1

    let sampleRate: Double
    private let fftSetup: FFTSetup
    private let windowEven: [Float]
    private let windowOdd: [Float]
    private let bandBins: [Range<Int>]
    private var even: [Float]
    private var odd: [Float]
    private var power: [Float]
    private var pending: [Float] = []
    private var pendingStartUptime: Double?
    private var referencePeakDB: Float = -.infinity
    private var loudnessPeakDB: Float = -.infinity
    private var smoothed = VisualizerLevels.silent
    private var previousRawBass: Float = 0
    private var previousLinearBands = [Float](repeating: 0, count: VisualizerLevels.bandCount)
    private var beatFluxMean: Float = 0
    private var secondsSinceLastBeat = Double.infinity

    init?(sampleRate: Double) {
        guard sampleRate.isFinite, sampleRate >= 8000,
              let setup = vDSP_create_fftsetup(Self.log2WindowSize, FFTRadix(kFFTRadix2))
        else { return nil }
        self.sampleRate = sampleRate
        fftSetup = setup
        let half = Self.windowSize / 2
        var window = [Float](repeating: 0, count: Self.windowSize)
        vDSP_hann_window(&window, vDSP_Length(Self.windowSize), Int32(vDSP_HANN_NORM))
        windowEven = stride(from: 0, to: Self.windowSize, by: 2).map { window[$0] }
        windowOdd = stride(from: 1, to: Self.windowSize, by: 2).map { window[$0] }
        even = [Float](repeating: 0, count: half)
        odd = [Float](repeating: 0, count: half)
        power = [Float](repeating: 0, count: half)
        bandBins = Self.bandBins(sampleRate: sampleRate, windowSize: Self.windowSize, bandCount: VisualizerLevels.bandCount)
        pending.reserveCapacity(Self.windowSize * 2)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    static func bandBins(sampleRate: Double, windowSize: Int, bandCount: Int) -> [Range<Int>] {
        let binWidth = sampleRate / Double(windowSize)
        let binLimit = windowSize / 2
        let top = min(highestHz, sampleRate / 2 * 0.95)
        let ratio = pow(top / lowestHz, 1 / Double(bandCount))
        var lower = max(1, Int(lowestHz / binWidth))
        return (1...bandCount).map { band in
            let edge = Int(lowestHz * pow(ratio, Double(band)) / binWidth)
            let upper = min(binLimit, max(lower + 1, edge))
            defer { lower = upper }
            return lower..<upper
        }
    }

    static func monoMix(_ channels: [[Float]]) -> [Float] {
        let count = channels.map(\.count).min() ?? 0
        var mix = [Float](repeating: 0, count: count)
        for channel in channels {
            mix = vDSP.add(mix, channel.prefix(count))
        }
        return vDSP.multiply(1 / Float(channels.count), mix)
    }

    func process(_ samples: [Float], firstSampleUptime: Double) -> [VisualizerFrame] {
        let expectedUptime = pendingStartUptime.map { $0 + Double(pending.count) / sampleRate }
        if expectedUptime.map({ abs(firstSampleUptime - $0) > Self.gapTolerance }) ?? true {
            pending.removeAll(keepingCapacity: true)
            pendingStartUptime = firstSampleUptime
        }
        pending.append(contentsOf: samples)

        let windowCount = pending.count / Self.windowSize
        guard windowCount > 0, let start = pendingStartUptime else { return [] }
        let frames = (0..<windowCount).map { index in
            let offset = index * Self.windowSize
            return analyzeWindow(at: offset, endUptime: start + Double(offset + Self.windowSize - 1) / sampleRate)
        }
        let consumed = windowCount * Self.windowSize
        pending.removeFirst(consumed)
        pendingStartUptime = start + Double(consumed) / sampleRate
        return frames
    }

    private func analyzeWindow(at offset: Int, endUptime: Double) -> VisualizerFrame {
        let windowSeconds = Double(Self.windowSize) / sampleRate
        let half = vDSP_Length(Self.windowSize / 2)
        var peak: Float = 0
        var meanSquare: Float = 0
        pending.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress.map({ $0 + offset }) else { return }
            vDSP_maxmgv(base, 1, &peak, vDSP_Length(Self.windowSize))
            vDSP_measqv(base, 1, &meanSquare, vDSP_Length(Self.windowSize))
            vDSP_vmul(base, 2, windowEven, 1, &even, 1, half)
            vDSP_vmul(base + 1, 2, windowOdd, 1, &odd, 1, half)
        }
        even.withUnsafeMutableBufferPointer { real in
            odd.withUnsafeMutableBufferPointer { imaginary in
                guard let realBase = real.baseAddress, let imaginaryBase = imaginary.baseAddress else { return }
                var split = DSPSplitComplex(realp: realBase, imagp: imaginaryBase)
                vDSP_fft_zrip(fftSetup, &split, 1, Self.log2WindowSize, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &power, 1, half)
            }
        }

        let isAudible = peak > Self.audiblePeak
        let decay = Self.peakDecayDBPerSecond * Float(windowSeconds)
        let bandDB = bandBins.map { bins in
            Self.decibels(power[bins].reduce(0, +))
        }
        referencePeakDB = max(bandDB.max() ?? -.infinity, referencePeakDB - decay)
        let linearBands = bandDB.map { isAudible ? Self.normalizedLinear($0, peakDB: referencePeakDB) : 0 }
        let rawBands = linearBands.map { $0 * $0 }
        let loudnessDB = Self.decibels(meanSquare)
        loudnessPeakDB = max(loudnessDB, loudnessPeakDB - decay)
        let rawLoudness = isAudible ? Self.normalized(loudnessDB, peakDB: loudnessPeakDB) : 0

        let attack = Float(1 - exp(-windowSeconds / Self.attackSeconds))
        let release = Float(1 - exp(-windowSeconds / Self.releaseSeconds))
        func smooth(_ current: Float, toward target: Float) -> Float {
            current + (target - current) * (target > current ? attack : release)
        }
        smoothed.bands = zip(smoothed.bands, rawBands).map { smooth($0, toward: $1) }
        smoothed.loudness = smooth(smoothed.loudness, toward: rawLoudness)

        let rawBass = max(rawBands[0], rawBands[1])
        let isBassHit = rawBass - previousRawBass >= Self.pulseRise && rawBass >= Self.pulseFloor
        smoothed.pulse = isBassHit ? 1 : smoothed.pulse * Float(exp(-windowSeconds / Self.pulseDecaySeconds))
        previousRawBass = rawBass

        secondsSinceLastBeat += windowSeconds
        let weightedFlux = zip(zip(linearBands, previousLinearBands), Self.beatFluxWeights)
            .reduce(Float(0)) { total, item in
                total + max(0, item.0.0 - item.0.1) * item.1
            }
        previousLinearBands = linearBands
        let fluxAlpha = Float(1 - exp(-windowSeconds / Self.beatFluxMeanSeconds))
        let beatThreshold = max(Self.beatFluxMin, beatFluxMean * Self.beatFluxRatio)
        let isBeatHit = isAudible
            && weightedFlux >= beatThreshold
            && secondsSinceLastBeat >= Self.beatRefractorySeconds
        if isBeatHit {
            secondsSinceLastBeat = 0
            smoothed.beatPulse = 1
            smoothed.beatCount &+= 1
        } else {
            smoothed.beatPulse *= Float(exp(-windowSeconds / Self.beatPulseDecaySeconds))
        }
        beatFluxMean += (weightedFlux - beatFluxMean) * fluxAlpha

        return VisualizerFrame(uptime: endUptime, levels: smoothed, isAudible: isAudible)
    }

    private static func decibels(_ energy: Float) -> Float {
        10 * log10(energy + 1e-20)
    }

    private static func normalizedLinear(_ decibels: Float, peakDB: Float) -> Float {
        min(1, max(0, (decibels - (peakDB - dynamicRangeDB)) / dynamicRangeDB))
    }

    private static func normalized(_ decibels: Float, peakDB: Float) -> Float {
        let linear = normalizedLinear(decibels, peakDB: peakDB)
        return linear * linear
    }
}

struct VisualizerLevelTimeline {
    static let capacity = 128
    static let staleAfter = 0.5

    private(set) var frames: [VisualizerFrame] = []

    mutating func append(_ newFrames: [VisualizerFrame]) {
        frames.append(contentsOf: newFrames)
        if frames.count > Self.capacity {
            frames.removeFirst(frames.count - Self.capacity)
        }
    }

    func levels(at uptime: Double) -> VisualizerLevels? {
        guard let match = frames.last(where: { $0.uptime <= uptime }), uptime - match.uptime <= Self.staleAfter else {
            return nil
        }
        return match.levels
    }
}

final class VisualizerLevelStore: @unchecked Sendable {
    private let lock = NSLock()
    private var timeline = VisualizerLevelTimeline()

    func append(_ frames: [VisualizerFrame]) {
        lock.withLock { timeline.append(frames) }
    }

    func levels(at uptime: Double) -> VisualizerLevels? {
        lock.withLock { timeline.levels(at: uptime) }
    }

    func reset() {
        lock.withLock { timeline = VisualizerLevelTimeline() }
    }
}

enum VisualizerPose {
    static let barFloor: CGFloat = 0.25
    static let dotFloor: CGFloat = 0.55
    static let restingWaveAmplitude: CGFloat = 0.6

    static func bandGroups(_ bands: [Float], count: Int) -> [Float] {
        (0..<count).map { index in
            let lower = index * bands.count / count
            let upper = min(bands.count, max(lower + 1, (index + 1) * bands.count / count))
            return bands[lower..<upper].max() ?? 0
        }
    }

    static func barScales(_ levels: VisualizerLevels, count: Int) -> [CGFloat] {
        bandGroups(levels.bands, count: count).map { barFloor + (1 - barFloor) * CGFloat($0) }
    }

    static func dotScales(_ levels: VisualizerLevels, count: Int) -> [CGFloat] {
        bandGroups(levels.bands, count: count).map { dotFloor + (1 - dotFloor) * CGFloat($0) }
    }

    static func noteScale(_ levels: VisualizerLevels) -> CGFloat {
        0.88 + 0.16 * CGFloat(max(levels.pulse, levels.loudness * 0.5))
    }

    static func vinylScale(_ levels: VisualizerLevels) -> CGFloat {
        1 + 0.08 * CGFloat(levels.pulse)
    }

    static func waveCycles(width: CGFloat) -> Double {
        max(2.2, Double(width) / 9.0)
    }

    static func waveLength(width: CGFloat) -> CGFloat {
        2 * width / CGFloat(waveCycles(width: width))
    }

    static func wavePointCount(width: CGFloat) -> Int {
        max(14, Int(width)) + 1
    }

    static func animatedWavePoints(width: CGFloat, height: CGFloat, amplitude: CGFloat) -> [CGPoint] {
        let cycles = waveCycles(width: width)
        let pathWidth = width + waveLength(width: width)
        let count = wavePointCount(width: pathWidth)
        return (0..<count).map { index in
            let x = pathWidth * CGFloat(index) / CGFloat(count - 1)
            let angle: Double = Double(x / width) * Double.pi * cycles
            return CGPoint(x: x, y: height / 2 + CGFloat(sin(angle)) * amplitude)
        }
    }

    static func wavePoints(_ levels: VisualizerLevels, phase: Double, width: CGFloat, height: CGFloat, pointCount: Int) -> [CGPoint] {
        let cycles = waveCycles(width: width)
        let lastIndex = max(1, pointCount - 1)
        return (0..<pointCount).map { index in
            let frac = Double(index) / Double(lastIndex)
            let level = CGFloat(interpolated(levels.bands, at: frac))
            let amplitude = max(restingWaveAmplitude, height * 0.38 * level)
            let angle: Double = frac * Double.pi * cycles + phase
            return CGPoint(x: CGFloat(frac) * width, y: height / 2 + CGFloat(sin(angle)) * amplitude)
        }
    }

    static func interpolated(_ values: [Float], at position: Double) -> Float {
        let scaled = min(1, max(0, position)) * Double(values.count - 1)
        let lower = Int(scaled)
        let upper = min(values.count - 1, lower + 1)
        let weight = Float(scaled - Double(lower))
        return values[lower] + (values[upper] - values[lower]) * weight
    }
}

struct VisualizerMotionState: Equatable {
    static let waveRadiansPerSecond = 6.0
    static let spinRadiansPerSecond = 2 * Double.pi / 3
    static let spinThreshold: Float = 0.02

    var wavePhase = 0.0
    var vinylAngle = 0.0

    mutating func advance(by seconds: Double, levels: VisualizerLevels) {
        let loudness = Double(levels.loudness)
        let waveSpeed: Double = Self.waveRadiansPerSecond * (0.6 + 0.8 * loudness)
        wavePhase = (wavePhase + waveSpeed * seconds).truncatingRemainder(dividingBy: 2 * Double.pi)
        let spin: Double = levels.loudness > Self.spinThreshold ? Self.spinRadiansPerSecond * (0.8 + 0.4 * loudness) : 0
        vinylAngle = (vinylAngle - spin * seconds).truncatingRemainder(dividingBy: 2 * Double.pi)
    }
}
