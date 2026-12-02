import Accelerate
@testable import BarTune
import XCTest

final class DSPAccuracyAndPerfTests: XCTestCase {
    private final class CountingPassThroughMaskModel: VocalMaskPredicting, @unchecked Sendable {
        let windowFrameCount = 8
        let nbBins = SpectralSTFT.nbBins
        private let lock = NSLock()
        private(set) var predictCallCount = 0

        func predictVocalMagnitude(mixMagnitude: [Float]) -> [Float] {
            lock.withLock {
                predictCallCount += 1
            }
            return mixMagnitude
        }
    }

    func testSpectralVocalSeparatorMidSideVocalsSeparatesCenterAndSideWithSinglePrediction() throws {
        let model = CountingPassThroughMaskModel()
        let separator = SpectralVocalSeparator(model: model)
        let count = 4096
        let sampleRate = VocalSeparation.sampleRate
        let center = (0..<count).map { idx -> Float in
            0.3 * sinf(2 * .pi * 440 * Float(idx) / Float(sampleRate))
        }
        let panned = (0..<count).map { idx -> Float in
            0.2 * sinf(2 * .pi * 880 * Float(idx) / Float(sampleRate))
        }
        // Center signal in both L/R; panned signal in L only -> side = 0.5 * panned.
        let left = zip(center, panned).map(+)
        let right = center

        let result = try separator.midSideVocals(left: left, right: right)
        XCTAssertEqual(model.predictCallCount, 1)
        XCTAssertEqual(result.mid.count, count)
        XCTAssertEqual(result.side.count, count)

        let stereo = try separator.vocals(left: left, right: right)
        for index in 512..<(count - 512) {
            let expectedMid = 0.5 * (stereo.left[index] + stereo.right[index])
            let expectedSide = 0.5 * (stereo.left[index] - stereo.right[index])
            XCTAssertEqual(result.mid[index], expectedMid, accuracy: 1e-4)
            XCTAssertEqual(result.side[index], expectedSide, accuracy: 1e-4)
        }
    }

    func testVocalEnvelopeSideLevelsAndSideDominance() throws {
        let sampleRate = 16000.0
        let count = 16000 // 1.0 s
        let tone = (0..<count).map { idx -> Float in
            0.25 * sinf(2 * .pi * 800 * Float(idx) / Float(sampleRate))
        }
        let quiet = [Float](repeating: 0, count: count)

        var centreEnv = VocalEnvelope()
        centreEnv.append(mid: tone, side: quiet, sampleRate: sampleRate, startTime: 0, rate: 1)
        XCTAssertEqual(centreEnv.segments[0].sideLevels.count, centreEnv.segments[0].levels.count)
        let centreDom = try XCTUnwrap(centreEnv.sideDominance(from: 0.2, to: 0.8))
        XCTAssertLessThan(centreDom, -20)

        var wideEnv = VocalEnvelope()
        wideEnv.append(mid: quiet, side: tone, sampleRate: sampleRate, startTime: 0, rate: 1)
        XCTAssertEqual(wideEnv.segments[0].sideLevels.count, wideEnv.segments[0].levels.count)
        let wideDom = try XCTUnwrap(wideEnv.sideDominance(from: 0.2, to: 0.8))
        XCTAssertGreaterThan(wideDom, 0)

        // Delta application preserves sideLevels.
        var deltaSource = VocalEnvelope()
        var deltaTarget = VocalEnvelope()
        let delta = try XCTUnwrap(deltaSource.appendReturningDelta(mid: quiet, side: tone, sampleRate: sampleRate, startTime: 0, rate: 1))
        deltaTarget.applyDelta(delta)
        XCTAssertEqual(deltaTarget.segments[0].sideLevels, deltaSource.segments[0].sideLevels)
    }

    func testVocalEnvelopePercentilesQuickselectMatchesSort() {
        let sampleRate = 16000.0
        let totalSamples = 16000 * 6 // 6 s -> 600 frames (>= 500)
        var mid = [Float](repeating: 0, count: totalSamples)
        for index in mid.indices {
            let amp = 0.01 + 0.4 * Float((index * 37) % 100) / 100.0
            mid[index] = amp * sinf(2 * .pi * 600 * Float(index) / Float(sampleRate))
        }
        var env = VocalEnvelope()
        env.append(mid: mid, side: [], sampleRate: sampleRate, startTime: 0, rate: 1)

        var sorted = env.segments.flatMap(\.levels).sorted()
        let p10Idx = min(sorted.count - 1, max(0, Int(Double(sorted.count) * 0.1)))
        let p90Idx = min(sorted.count - 1, max(0, Int(Double(sorted.count) * 0.9)))
        let result = env.percentiles(0.1, 0.9)
        XCTAssertEqual(result?.0, sorted[p10Idx])
        XCTAssertEqual(result?.1, sorted[p90Idx])

        // Also test duplicates / constant array fast-path.
        var constants = [Float](repeating: -42.5, count: 1000)
        XCTAssertEqual(VocalEnvelope.quickselect(&constants, k: 0), -42.5)
        XCTAssertEqual(VocalEnvelope.quickselect(&constants, k: 999), -42.5)
        sorted = [Float](repeating: 1, count: 500) + [Float](repeating: 5, count: 500)
        var copy = sorted.shuffled()
        XCTAssertEqual(VocalEnvelope.quickselect(&copy, k: 499), 1)
        XCTAssertEqual(VocalEnvelope.quickselect(&copy, k: 500), 5)
    }

    func testWaveformTimingRefinerLocalWindowPreventsRetroactiveVerseDrop() {
        let sampleRate = 16000.0
        // 0-40 s: quiet verse (-40 dB) with a quiet sung word at 5.0-5.4 s (-28 dB) and silence (-80 dB) around it.
        // 40-80 s: loud chorus (-5 dB) that would raise global P90 and global floor if global percentiles were used.
        func sine(seconds: Double, amp: Float) -> [Float] {
            let count = Int(seconds * sampleRate)
            return (0..<count).map { idx in
                amp * sinf(2 * .pi * 700 * Float(idx) / Float(sampleRate))
            }
        }
        var env = VocalEnvelope()
        env.append(mid: sine(seconds: 5.0, amp: 0.002), side: [], sampleRate: sampleRate, startTime: 0, rate: 1)
        // Quiet verse word: ~14 dB above verse floor, but much quieter than chorus.
        env.append(mid: sine(seconds: 0.5, amp: 0.012), side: [], sampleRate: sampleRate, startTime: 5.0, rate: 1)
        env.append(mid: sine(seconds: 34.5, amp: 0.002), side: [], sampleRate: sampleRate, startTime: 5.5, rate: 1)
        // Loud chorus (40-80 s) raises global P90 dramatically.
        env.append(mid: sine(seconds: 40.0, amp: 0.6), side: [], sampleRate: sampleRate, startTime: 40.0, rate: 1)

        let verseWord = RecognizedAudioWord(text: "whisper", startTime: 5.05, duration: 0.3, confidence: 0.9)
        let silentWord = RecognizedAudioWord(text: "ghost", startTime: 15.0, duration: 0.3, confidence: 0.9)
        let refined = WaveformTimingRefiner.refine([verseWord, silentWord], envelope: env, timingError: 0.06)

        XCTAssertTrue(refined.words.contains(where: { $0.text == "whisper" }))
        XCTAssertFalse(refined.words.contains(where: { $0.text == "ghost" }))
    }

    func testAudioChromaProfileBestMatchRecoversModulatedChorus() throws {
        let sampleRate = 16000.0
        func makeMelody(semitoneShift: Int, duration: Double) -> [Float] {
            let freqs: [Double] = [261.63, 293.66, 329.63, 349.23, 392.00]
            let stepSamples = Int(0.4 * sampleRate)
            var out: [Float] = []
            for (idx, freq) in freqs.enumerated() {
                let shifted = freq * pow(2.0, Double(semitoneShift) / 12.0)
                let noteSamples = (0..<stepSamples).map { s -> Float in
                    0.3 * sinf(2 * .pi * Float(shifted) * Float(s + idx * stepSamples) / Float(sampleRate))
                }
                out.append(contentsOf: noteSamples)
            }
            let targetCount = Int(duration * sampleRate)
            if out.count < targetCount {
                out.append(contentsOf: [Float](repeating: 0, count: targetCount - out.count))
            }
            return Array(out.prefix(targetCount))
        }

        let originalChorus = makeMelody(semitoneShift: 0, duration: 2.0)
        let modulatedChorus = [Float](repeating: 0, count: Int(1.0 * sampleRate))
            + makeMelody(semitoneShift: 2, duration: 2.0)
            + [Float](repeating: 0, count: Int(1.0 * sampleRate))

        var templateProfile = AudioChromaProfile()
        templateProfile.append(samples: originalChorus, sampleRate: sampleRate, startTime: 0, rate: 1)
        var targetProfile = AudioChromaProfile()
        targetProfile.append(samples: modulatedChorus, sampleRate: sampleRate, startTime: 0, rate: 1)

        let templateSlice = try XCTUnwrap(templateProfile.slice(from: 0.1, to: 1.9))
        let targetSlice = try XCTUnwrap(targetProfile.slice(from: 0.0, to: 4.0))
        let lags = (targetSlice.frames.count - templateSlice.frames.count) / AudioChromaProfile.pitchClasses

        let withoutTransposition = AudioChromaProfile.bestMatch(
            template: templateSlice.frames,
            in: targetSlice.frames,
            expectedLagFrames: lags / 2,
            maxLagDeltaFrames: (lags + 1) / 2,
            allowTransposition: false
        )
        let withTransposition = try XCTUnwrap(AudioChromaProfile.bestMatch(
            template: templateSlice.frames,
            in: targetSlice.frames,
            expectedLagFrames: lags / 2,
            maxLagDeltaFrames: (lags + 1) / 2,
            allowTransposition: true
        ))

        XCTAssertLessThan(withoutTransposition?.similarity ?? 0, 0.75)
        XCTAssertGreaterThan(withTransposition.similarity, (withoutTransposition?.similarity ?? 0) + 0.2)
        XCTAssertGreaterThan(withTransposition.similarity, 0.9)
        let expectedLag = (1.1 - targetSlice.startTime) / AudioChromaProfile.frameSeconds
        XCTAssertEqual(withTransposition.lagFrames, expectedLag, accuracy: 2.0)
    }

    func testAudioResamplerResampleStereoMatchesMonoPerChannel() throws {
        let count = 4800
        let left = (0..<count).map { idx -> Float in
            0.4 * sinf(2 * .pi * 440 * Float(idx) / 48000)
        }
        let right = (0..<count).map { idx -> Float in
            0.3 * sinf(2 * .pi * 880 * Float(idx) / 48000)
        }

        let stereo = try XCTUnwrap(AudioResampler.resampleStereo(left: left, right: right, from: 48000, to: 16000))
        let monoLeft = try XCTUnwrap(AudioResampler.resample(left, from: 48000, to: 16000))
        let monoRight = try XCTUnwrap(AudioResampler.resample(right, from: 48000, to: 16000))

        XCTAssertEqual(stereo.left.count, monoLeft.count)
        XCTAssertEqual(stereo.right.count, monoRight.count)
        for index in 32..<(monoLeft.count - 32) {
            XCTAssertEqual(stereo.left[index], monoLeft[index], accuracy: 1e-4)
            XCTAssertEqual(stereo.right[index], monoRight[index], accuracy: 1e-4)
        }
    }

    func testWaveformTimingRefinerDropsWordsInLongQuietPassage() {
        let sampleRate = 16000.0
        func sine(seconds: Double, amp: Float) -> [Float] {
            let count = Int(seconds * sampleRate)
            return (0..<count).map { idx in
                amp * sinf(2 * .pi * 700 * Float(idx) / Float(sampleRate))
            }
        }
        var env = VocalEnvelope()
        // 0-20 s: loud chorus so global dynamic range exceeds minimumDynamicRange.
        env.append(mid: sine(seconds: 20.0, amp: 0.5), side: [], sampleRate: sampleRate, startTime: 0, rate: 1)
        // 20-100 s: 80 s uniform quiet passage where the local ±30 s window has near-zero dynamic range.
        env.append(mid: sine(seconds: 80.0, amp: 0.001), side: [], sampleRate: sampleRate, startTime: 20.0, rate: 1)

        let ghostWord = RecognizedAudioWord(text: "ghost", startTime: 60.0, duration: 0.3, confidence: 0.9)
        let refined = WaveformTimingRefiner.refine([ghostWord], envelope: env, timingError: 0.06)

        XCTAssertTrue(refined.words.isEmpty)
        XCTAssertEqual(refined.stats.dropped, 1)
    }

    func testWaveformTimingRefinerKeepsLoudWidePannedBackingWordViaSideLevels() {
        let sampleRate = 16000.0
        func sine(seconds: Double, amp: Float) -> [Float] {
            let count = Int(seconds * sampleRate)
            return (0..<count).map { idx in
                amp * sinf(2 * .pi * 700 * Float(idx) / Float(sampleRate))
            }
        }
        var env = VocalEnvelope()
        // 0-5 s: loud center vocal; 5-12 s: quiet; 12-13 s: loud wide-panned backing (silent mid, loud side); 13-16 s: quiet.
        env.append(mid: sine(seconds: 5.0, amp: 0.5), side: sine(seconds: 5.0, amp: 0.0), sampleRate: sampleRate, startTime: 0, rate: 1)
        env.append(mid: sine(seconds: 7.0, amp: 0.001), side: sine(seconds: 7.0, amp: 0.0), sampleRate: sampleRate, startTime: 5.0, rate: 1)
        env.append(mid: sine(seconds: 1.0, amp: 0.001), side: sine(seconds: 1.0, amp: 0.4), sampleRate: sampleRate, startTime: 12.0, rate: 1)
        env.append(mid: sine(seconds: 3.0, amp: 0.001), side: sine(seconds: 3.0, amp: 0.0), sampleRate: sampleRate, startTime: 13.0, rate: 1)

        let wideBackingWord = RecognizedAudioWord(text: "ooh", startTime: 12.2, duration: 0.4, confidence: 0.9)
        let refined = WaveformTimingRefiner.refine([wideBackingWord], envelope: env, timingError: 0.06)

        XCTAssertEqual(refined.words.count, 1)
        XCTAssertEqual(refined.stats.dropped, 0)
    }
}
