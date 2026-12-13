@testable import BarTune
import CoreGraphics
import XCTest

final class VisualizerLevelAnalyzerTests: XCTestCase {
    private let sampleRate = 48000.0
    private var windowSeconds: Double { Double(VisualizerLevelAnalyzer.windowSize) / sampleRate }

    private func tone(_ hertz: Double, amplitude: Float = 0.5, windows: Int, startWindow: Int = 0) -> [Float] {
        let count = windows * VisualizerLevelAnalyzer.windowSize
        let offset = startWindow * VisualizerLevelAnalyzer.windowSize
        let step: Double = 2 * Double.pi * hertz / sampleRate
        return (0..<count).map { index -> Float in
            let angle: Double = step * Double(offset + index)
            return amplitude * Float(sin(angle))
        }
    }

    private func silence(windows: Int) -> [Float] {
        [Float](repeating: 0, count: windows * VisualizerLevelAnalyzer.windowSize)
    }

    private func makeAnalyzer() throws -> VisualizerLevelAnalyzer {
        try XCTUnwrap(VisualizerLevelAnalyzer(sampleRate: sampleRate))
    }

    // MARK: - Bands

    func testBassToneLightsTheLowBandAndLeavesTheTrebleDark() throws {
        let analyzer = try makeAnalyzer()
        let frames = analyzer.process(tone(50, windows: 30), firstSampleUptime: 10)
        let last = try XCTUnwrap(frames.last).levels
        XCTAssertGreaterThan(last.bands[0], 0.9)
        XCTAssertLessThan(last.bands[7], 0.1)
        XCTAssertLessThan(last.bands[4], 0.1)
        XCTAssertGreaterThan(last.loudness, 0.9)
    }

    func testTrebleToneLightsTheTopBandAndLeavesTheBassDark() throws {
        let analyzer = try makeAnalyzer()
        let frames = analyzer.process(tone(8000, windows: 30), firstSampleUptime: 10)
        let last = try XCTUnwrap(frames.last).levels
        XCTAssertGreaterThan(last.bands[7], 0.9)
        XCTAssertLessThan(last.bands[0], 0.1)
    }

    func testQuietPlayerVolumeStillFillsTheRange() throws {
        let analyzer = try makeAnalyzer()
        let frames = analyzer.process(tone(50, amplitude: 0.004, windows: 30), firstSampleUptime: 10)
        let last = try XCTUnwrap(frames.last)
        XCTAssertTrue(last.isAudible)
        XCTAssertGreaterThan(last.levels.bands[0], 0.9)
    }

    func testSilenceIsInaudibleAndLevelsFallSlowerThanTheyRise() throws {
        let analyzer = try makeAnalyzer()
        let rising = analyzer.process(tone(50, windows: 1), firstSampleUptime: 10)
        let firstRise = try XCTUnwrap(rising.first).levels.bands[0]
        let loud = analyzer.process(tone(50, windows: 29, startWindow: 1), firstSampleUptime: 10 + windowSeconds)
        let peak = try XCTUnwrap(loud.last).levels.bands[0]

        let quiet = analyzer.process(silence(windows: 30), firstSampleUptime: 10 + 30 * windowSeconds)
        let firstFall = try XCTUnwrap(quiet.first)
        XCTAssertFalse(firstFall.isAudible)
        // One window rises most of the way but falls only a little.
        XCTAssertGreaterThan(firstRise, 0.4)
        XCTAssertGreaterThan(firstFall.levels.bands[0], peak - 0.2)
        let settled = try XCTUnwrap(quiet.last).levels
        XCTAssertLessThan(settled.bands[0], 0.1)
        XCTAssertLessThan(settled.loudness, 0.1)
    }

    func testBassHitPulsesThenDecaysWhileTheNoteHolds() throws {
        let analyzer = try makeAnalyzer()
        _ = analyzer.process(silence(windows: 5), firstSampleUptime: 10)
        let frames = analyzer.process(tone(50, windows: 15), firstSampleUptime: 10 + 5 * windowSeconds)
        XCTAssertEqual(frames.first?.levels.pulse, 1)
        XCTAssertLessThan(try XCTUnwrap(frames.last).levels.pulse, 0.5)
    }

    func testTrebleOnsetDoesNotPulse() throws {
        let analyzer = try makeAnalyzer()
        _ = analyzer.process(silence(windows: 5), firstSampleUptime: 10)
        let frames = analyzer.process(tone(8000, windows: 3), firstSampleUptime: 10 + 5 * windowSeconds)
        XCTAssertEqual(frames.map(\.levels.pulse).max() ?? 1, 0, accuracy: 0.001)
    }

    // MARK: - Windows and timestamps

    func testEachFullWindowBecomesAFrameStampedWithItsLastSample() throws {
        let analyzer = try makeAnalyzer()
        let size = VisualizerLevelAnalyzer.windowSize
        let first = analyzer.process(tone(440, windows: 2).prefix(1500).map { $0 }, firstSampleUptime: 100)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(try XCTUnwrap(first.first).uptime, 100 + Double(size - 1) / sampleRate, accuracy: 1e-9)

        let continued = analyzer.process([Float](repeating: 0.1, count: 2 * size - 1500), firstSampleUptime: 100 + 1500 / sampleRate)
        XCTAssertEqual(continued.count, 1)
        XCTAssertEqual(try XCTUnwrap(continued.first).uptime, 100 + Double(2 * size - 1) / sampleRate, accuracy: 1e-9)
    }

    func testAGapInCaptureDropsThePartialWindow() throws {
        let analyzer = try makeAnalyzer()
        let size = VisualizerLevelAnalyzer.windowSize
        XCTAssertTrue(analyzer.process([Float](repeating: 0.1, count: 1000), firstSampleUptime: 100).isEmpty)
        // A continuous buffer would complete the window; one arriving after a gap starts a new one.
        let afterGap = analyzer.process([Float](repeating: 0.1, count: size - 1000), firstSampleUptime: 105)
        XCTAssertTrue(afterGap.isEmpty)
        let completed = analyzer.process([Float](repeating: 0.1, count: 1000), firstSampleUptime: 105 + Double(size - 1000) / sampleRate)
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(try XCTUnwrap(completed.first).uptime, 105 + Double(size - 1) / sampleRate, accuracy: 1e-9)
    }

    func testAnalyzerRejectsUnusableSampleRates() {
        XCTAssertNil(VisualizerLevelAnalyzer(sampleRate: 4000))
        XCTAssertNil(VisualizerLevelAnalyzer(sampleRate: .nan))
        XCTAssertNotNil(VisualizerLevelAnalyzer(sampleRate: 44100))
    }

    func testBandsAreContiguousLogSpacedAndNeverEmpty() {
        let bins = VisualizerLevelAnalyzer.bandBins(sampleRate: 48000, windowSize: 1024, bandCount: 8)
        XCTAssertEqual(bins.count, 8)
        XCTAssertEqual(bins.first?.lowerBound, 1)
        XCTAssertEqual(bins.last?.upperBound, 256)
        for (lower, upper) in zip(bins, bins.dropFirst()) {
            XCTAssertEqual(lower.upperBound, upper.lowerBound)
        }
        XCTAssertTrue(bins.allSatisfy { !$0.isEmpty })
        XCTAssertLessThan(bins[1].count, bins[6].count)

        // A low sample rate stops the top band just under Nyquist.
        let low = VisualizerLevelAnalyzer.bandBins(sampleRate: 8000, windowSize: 1024, bandCount: 8)
        XCTAssertLessThanOrEqual(low.last?.upperBound ?? 0, 512)
        XCTAssertGreaterThan(low.last?.upperBound ?? 0, 480)
    }

    func testMonoMixAveragesChannelsTrimmedToTheShortest() {
        XCTAssertEqual(VisualizerLevelAnalyzer.monoMix([[1, 3], [3, 5, 7]]), [2, 4])
        XCTAssertEqual(VisualizerLevelAnalyzer.monoMix([[0.5, 0.25]]), [0.5, 0.25])
        XCTAssertEqual(VisualizerLevelAnalyzer.monoMix([]), [])
    }

    // MARK: - Timeline

    private func frame(_ uptime: Double, _ level: Float) -> VisualizerFrame {
        VisualizerFrame(
            uptime: uptime,
            levels: VisualizerLevels(bands: Array(repeating: level, count: VisualizerLevels.bandCount), loudness: level, pulse: 0),
            isAudible: true
        )
    }

    func testTimelineReturnsTheFrameHeardAtTheRequestedTime() {
        var timeline = VisualizerLevelTimeline()
        timeline.append([frame(1.0, 0.1), frame(1.1, 0.2), frame(1.2, 0.3)])
        XCTAssertEqual(timeline.levels(at: 1.15)?.loudness, 0.2)
        XCTAssertEqual(timeline.levels(at: 1.2)?.loudness, 0.3)
        XCTAssertNil(timeline.levels(at: 0.9))
        XCTAssertEqual(timeline.levels(at: 1.2 + VisualizerLevelTimeline.staleAfter)?.loudness, 0.3)
        XCTAssertNil(timeline.levels(at: 1.21 + VisualizerLevelTimeline.staleAfter))
    }

    func testTimelineKeepsOnlyTheNewestFrames() {
        var timeline = VisualizerLevelTimeline()
        timeline.append((0..<(VisualizerLevelTimeline.capacity + 10)).map { frame(Double($0), 0.5) })
        XCTAssertEqual(timeline.frames.count, VisualizerLevelTimeline.capacity)
        XCTAssertEqual(timeline.frames.first?.uptime, 10)
    }

    func testStoreResetForgetsEarlierFrames() {
        let store = VisualizerLevelStore()
        store.append([frame(5, 0.7)])
        XCTAssertEqual(store.levels(at: 5.1)?.loudness, 0.7)
        store.reset()
        XCTAssertNil(store.levels(at: 5.1))
    }

    // MARK: - Poses

    func testBandGroupsTakeTheLoudestBandOfEachGroup() {
        let bands: [Float] = [0.1, 0.9, 0.2, 0.3, 0.8, 0.4, 0.5, 0.6]
        XCTAssertEqual(VisualizerPose.bandGroups(bands, count: 3), [0.9, 0.8, 0.6])
        XCTAssertEqual(VisualizerPose.bandGroups(bands, count: 8), bands)
    }

    func testBarsAndDotsRestAtThePausedPoseInSilenceAndFillWhenLoud() {
        let loud = VisualizerLevels(bands: Array(repeating: 1, count: 8), loudness: 1, pulse: 0)
        XCTAssertEqual(VisualizerPose.barScales(.silent, count: 4), Array(repeating: 0.25, count: 4))
        XCTAssertEqual(VisualizerPose.barScales(loud, count: 4), Array(repeating: 1, count: 4))
        XCTAssertEqual(VisualizerPose.dotScales(.silent, count: 3), Array(repeating: 0.55, count: 3))
        XCTAssertEqual(VisualizerPose.dotScales(loud, count: 3), Array(repeating: 1, count: 3))
    }

    func testNoteAndVinylSwellOnBassHits() {
        let hit = VisualizerLevels(bands: Array(repeating: 0, count: 8), loudness: 0, pulse: 1)
        XCTAssertEqual(VisualizerPose.noteScale(.silent), 0.88, accuracy: 1e-6)
        XCTAssertEqual(VisualizerPose.noteScale(hit), 1.04, accuracy: 1e-6)
        XCTAssertEqual(VisualizerPose.vinylScale(.silent), 1, accuracy: 1e-6)
        XCTAssertEqual(VisualizerPose.vinylScale(hit), 1.08, accuracy: 1e-6)
    }

    func testWaveFollowsTheBandsAcrossItsWidth() {
        let bassOnly = VisualizerLevels(bands: [1, 1, 0, 0, 0, 0, 0, 0], loudness: 1, pulse: 0)
        let points = VisualizerPose.wavePoints(bassOnly, phase: 0.4, width: 30, height: 12, pointCount: 31)
        XCTAssertEqual(points.count, 31)
        XCTAssertEqual(points.first?.x, 0)
        XCTAssertEqual(points.last?.x, 30)
        let leftSwing = points.prefix(8).map { abs($0.y - 6) }.max() ?? 0
        let rightSwing = points.suffix(8).map { abs($0.y - 6) }.max() ?? 0
        XCTAssertGreaterThan(leftSwing, 3)
        XCTAssertLessThanOrEqual(rightSwing, VisualizerPose.restingWaveAmplitude + 1e-6)

        let silent = VisualizerPose.wavePoints(.silent, phase: 0, width: 30, height: 12, pointCount: 31)
        XCTAssertTrue(silent.allSatisfy { abs($0.y - 6) <= VisualizerPose.restingWaveAmplitude + 1e-6 })
    }

    func testAnimatedWaveSpansOneExtraCycleAtFullHeight() throws {
        let points = VisualizerPose.animatedWavePoints(width: 20, height: 12, amplitude: 4)
        let wavelength = VisualizerPose.waveLength(width: 20)
        XCTAssertEqual(points.last?.x ?? 0, 20 + wavelength, accuracy: 1e-6)
        XCTAssertEqual(points.map(\.y).max() ?? 0, 10, accuracy: 0.2)
        // One cycle later the line repeats, so scrolling by a wavelength loops seamlessly.
        let oneCycleLater = try XCTUnwrap(points.firstIndex { abs($0.x - wavelength) < 1e-6 })
        XCTAssertEqual(points[0].y, points[oneCycleLater].y, accuracy: 1e-6)
        XCTAssertEqual(VisualizerPose.wavePointCount(width: 20), 21)
        XCTAssertEqual(VisualizerPose.wavePointCount(width: 5), 15)
    }

    func testInterpolationReadsBetweenNeighbours() {
        XCTAssertEqual(VisualizerPose.interpolated([0, 1], at: 0.25), 0.25, accuracy: 1e-6)
        XCTAssertEqual(VisualizerPose.interpolated([0, 1, 0], at: 0.5), 1, accuracy: 1e-6)
        XCTAssertEqual(VisualizerPose.interpolated([0.3], at: 0.9), 0.3)
        XCTAssertEqual(VisualizerPose.interpolated([0, 1], at: 2), 1)
    }

    func testRecordSpinsWithLoudnessAndStopsInSilence() {
        var motion = VisualizerMotionState()
        motion.advance(by: 0.5, levels: .silent)
        XCTAssertEqual(motion.vinylAngle, 0)
        XCTAssertGreaterThan(motion.wavePhase, 0)

        let quietPhase = motion.wavePhase
        let loud = VisualizerLevels(bands: Array(repeating: 1, count: 8), loudness: 1, pulse: 0)
        motion.advance(by: 0.5, levels: loud)
        XCTAssertEqual(motion.vinylAngle, -VisualizerMotionState.spinRadiansPerSecond * 1.2 * 0.5, accuracy: 1e-9)
        XCTAssertGreaterThan(motion.wavePhase - quietPhase, quietPhase)
    }
}
