import Accelerate
import CoreGraphics
import Foundation

/// What the visualizer draws for one moment of the player's audio.
struct VisualizerLevels: Equatable, Sendable {
    static let bandCount = 8
    static let silent = VisualizerLevels(bands: Array(repeating: 0, count: bandCount), loudness: 0, pulse: 0)

    /// Energy per frequency band, bass first, each 0...1.
    var bands: [Float]
    /// Overall loudness, 0...1.
    var loudness: Float
    /// Jumps to 1 on a bass hit and decays, 0...1.
    var pulse: Float
    /// Jumps to 1 on a gated rhythmic beat onset (kick or percussive mid) and decays, 0...1.
    var beatPulse: Float = 0
    /// Monotonic counter incremented on each gated beat onset so low-fps pollers never miss a beat and can alternate L/R.
    var beatCount: UInt32 = 0
}

/// One analysis window, stamped with the uptime (`ProcessInfo.systemUptime`) of its last captured sample.
struct VisualizerFrame: Equatable, Sendable {
    let uptime: Double
    let levels: VisualizerLevels
    /// Whether the window held any sound; a tap without System Audio Recording access hears only silence.
    let isAudible: Bool
}

/// Turns mono player audio into `VisualizerLevels`: a windowed FFT summed into log-spaced bands, auto-gain
/// against the loudest recent band (the tap follows the player's own volume), and fast-attack, slow-release smoothing.
/// Not thread-safe: the visualizer's tap sink feeds it on the tap's IO queue.
final class VisualizerLevelAnalyzer {
    static let log2WindowSize: vDSP_Length = 10
    static let windowSize = 1 << Int(log2WindowSize)
    static let lowestHz = 60.0
    static let highestHz = 12000.0
    /// A window whose peak stays at or below this is silence.
    static let audiblePeak: Float = 1e-4
    /// Levels span this many dB below the reference peak.
    static let dynamicRangeDB: Float = 24
    /// How fast the reference peak falls after a loud passage, so quieter music fills the range again.
    static let peakDecayDBPerSecond: Float = 4.5
    static let attackSeconds = 0.025
    static let releaseSeconds = 0.13
    static let pulseDecaySeconds = 0.18
    /// A rise in the raw bass level this large, up to at least `pulseFloor`, counts as a bass hit.
    static let pulseRise: Float = 0.25
    static let pulseFloor: Float = 0.5
    /// Percussive band weights for rhythmic onset detection (kick through snare/clap; excludes top-end hiss).
    static let beatFluxWeights: [Float] = [1.4, 1.2, 0.9, 0.7, 0.4, 0.2, 0, 0]
    static let beatFluxMeanSeconds = 0.45
    static let beatFluxRatio: Float = 1.65
    static let beatFluxMin: Float = 0.30
    /// Minimum spacing between detected beats so rapid transients don't double-trigger.
    static let beatRefractorySeconds = 0.20
    static let beatPulseDecaySeconds = 0.18
    /// Audio arriving further than this from where the last buffer ended starts a fresh window.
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

    /// FFT bins of each band: log-spaced from `lowestHz` to `highestHz` (or just under Nyquist), at least one bin each.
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

    /// The average of all channels, trimmed to the shortest.
    static func monoMix(_ channels: [[Float]]) -> [Float] {
        let count = channels.map(\.count).min() ?? 0
        var mix = [Float](repeating: 0, count: count)
        for channel in channels {
            mix = vDSP.add(mix, channel.prefix(count))
        }
        return vDSP.multiply(1 / Float(channels.count), mix)
    }

    /// Analyzes `samples`, whose first sample was captured at `firstSampleUptime`; returns one frame per full window.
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
            // A real FFT takes even and odd samples as the real and imaginary halves of a complex input.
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
        // Log-spaced octave bands already integrate bandwidth ∝ f, balancing pink-noise music across bands.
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
        // Squaring expands the upper ~12 dB where active music lives so mastered tracks bounce instead of pegging.
        return linear * linear
    }
}

/// The latest frames, looked up by time so the drawing can trail the capture by the output latency.
struct VisualizerLevelTimeline {
    static let capacity = 128
    /// A frame older than this, at the time asked for, means the capture stalled.
    static let staleAfter = 0.5

    private(set) var frames: [VisualizerFrame] = []

    mutating func append(_ newFrames: [VisualizerFrame]) {
        frames.append(contentsOf: newFrames)
        if frames.count > Self.capacity {
            frames.removeFirst(frames.count - Self.capacity)
        }
    }

    /// The newest frame captured at or before `uptime`; nil when none is that old or the newest is stale.
    func levels(at uptime: Double) -> VisualizerLevels? {
        guard let match = frames.last(where: { $0.uptime <= uptime }), uptime - match.uptime <= Self.staleAfter else {
            return nil
        }
        return match.levels
    }
}

/// The timeline shared between the tap's IO queue, which writes it, and the overlay, which reads it.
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

/// How each style draws a set of levels; the overlay applies these to its layers.
enum VisualizerPose {
    /// The resting heights match the paused poses, so silence looks like a pause.
    static let barFloor: CGFloat = 0.25
    static let dotFloor: CGFloat = 0.55
    /// The flat line a silent or paused wave draws, in points either side of the middle.
    static let restingWaveAmplitude: CGFloat = 0.6

    /// The loudest band in each of `count` equal groups, bass first.
    static func bandGroups(_ bands: [Float], count: Int) -> [Float] {
        (0..<count).map { index in
            let lower = index * bands.count / count
            let upper = min(bands.count, max(lower + 1, (index + 1) * bands.count / count))
            return bands[lower..<upper].max() ?? 0
        }
    }

    /// Bar heights as a fraction of the full height, bass on the left.
    static func barScales(_ levels: VisualizerLevels, count: Int) -> [CGFloat] {
        bandGroups(levels.bands, count: count).map { barFloor + (1 - barFloor) * CGFloat($0) }
    }

    /// Dot sizes as a fraction of the full size, bass on the left.
    static func dotScales(_ levels: VisualizerLevels, count: Int) -> [CGFloat] {
        bandGroups(levels.bands, count: count).map { dotFloor + (1 - dotFloor) * CGFloat($0) }
    }

    /// The Note symbol's size: it swells on bass hits and a little with loudness.
    static func noteScale(_ levels: VisualizerLevels) -> CGFloat {
        0.88 + 0.16 * CGFloat(max(levels.pulse, levels.loudness * 0.5))
    }

    /// The Vinyl record's size: it pulses on bass hits.
    static func vinylScale(_ levels: VisualizerLevels) -> CGFloat {
        1 + 0.08 * CGFloat(levels.pulse)
    }

    /// Half-cycles of the Wave sine across the visualizer's width.
    static func waveCycles(width: CGFloat) -> Double {
        max(2.2, Double(width) / 9.0)
    }

    /// The width of one full Wave cycle.
    static func waveLength(width: CGFloat) -> CGFloat {
        2 * width / CGFloat(waveCycles(width: width))
    }

    /// Enough points for a smooth line: about one per point of width.
    static func wavePointCount(width: CGFloat) -> Int {
        max(14, Int(width)) + 1
    }

    /// The Animated Wave: a steady sine one cycle wider than the visualizer, scrolled left by one cycle per loop.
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

    /// The Wave line: a sine whose height across the width follows the bands, bass on the left.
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

    /// Non-empty `values` read at `position` (0...1 across them), linearly between neighbours.
    static func interpolated(_ values: [Float], at position: Double) -> Float {
        let scaled = min(1, max(0, position)) * Double(values.count - 1)
        let lower = Int(scaled)
        let upper = min(values.count - 1, lower + 1)
        let weight = Float(scaled - Double(lower))
        return values[lower] + (values[upper] - values[lower]) * weight
    }
}

/// The Wave phase and Vinyl angle, carried from one drawn frame to the next.
struct VisualizerMotionState: Equatable {
    /// The Animated styles' pace: the wave moves 6 radians a second and the record turns once every 3 seconds.
    static let waveRadiansPerSecond = 6.0
    static let spinRadiansPerSecond = 2 * Double.pi / 3
    /// Below this loudness the record stands still.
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
