import Accelerate
import AVFoundation
import CoreML
import Foundation

/// Separates the lead vocals from a stereo music excerpt.
protocol VocalIsolating: AnyObject, Sendable {
    /// Returns the vocal stem at 44.1 kHz, with the same length as the stereo excerpt.
    func vocals(left: [Float], right: [Float]) throws -> (left: [Float], right: [Float])
    /// Returns a mono vocal stem at 44.1 kHz, with the same length as the stereo excerpt.
    func monoVocals(left: [Float], right: [Float]) throws -> [Float]
    /// Returns mid and side vocal stems (`0.5 * (L + R)`, `0.5 * (L - R)`) at 44.1 kHz.
    func midSideVocals(left: [Float], right: [Float]) throws -> (mid: [Float], side: [Float])
}

extension VocalIsolating {
    func monoVocals(left: [Float], right: [Float]) throws -> [Float] {
        let stem = try vocals(left: left, right: right)
        let count = min(stem.left.count, stem.right.count)
        guard count > 0 else { return [] }
        var mono = [Float](repeating: 0, count: count)
        var half: Float = 0.5
        let n = vDSP_Length(count)
        stem.left.withUnsafeBufferPointer { lBuf in
            stem.right.withUnsafeBufferPointer { rBuf in
                guard let l = lBuf.baseAddress, let r = rBuf.baseAddress else { return }
                vDSP_vadd(l, 1, r, 1, &mono, 1, n)
                vDSP_vsmul(mono, 1, &half, &mono, 1, n)
            }
        }
        return mono
    }

    func midSideVocals(left: [Float], right: [Float]) throws -> (mid: [Float], side: [Float]) {
        let stem = try vocals(left: left, right: right)
        let count = min(stem.left.count, stem.right.count)
        guard count > 0 else { return ([], []) }
        var mid = [Float](repeating: 0, count: count)
        var side = [Float](repeating: 0, count: count)
        var half: Float = 0.5
        let n = vDSP_Length(count)
        stem.left.withUnsafeBufferPointer { lBuf in
            stem.right.withUnsafeBufferPointer { rBuf in
                mid.withUnsafeMutableBufferPointer { mBuf in
                    side.withUnsafeMutableBufferPointer { sBuf in
                        guard let l = lBuf.baseAddress, let r = rBuf.baseAddress,
                              let m = mBuf.baseAddress, let s = sBuf.baseAddress else { return }
                        vDSP_vadd(l, 1, r, 1, m, 1, n)
                        vDSP_vsmul(m, 1, &half, m, 1, n)
                        vDSP_vsub(r, 1, l, 1, s, 1, n)
                        vDSP_vsmul(s, 1, &half, s, 1, n)
                    }
                }
            }
        }
        return (mid, side)
    }
}

enum VocalSeparation {
    static let sampleRate = 44100.0
}

protocol VocalMaskPredicting: AnyObject, Sendable {
    var windowFrameCount: Int { get }
    var nbBins: Int { get }
    /// Frame-major stereo magnitudes, with the bins of each channel stored contiguously.
    func predictVocalMagnitude(mixMagnitude: [Float]) throws -> [Float]
}

private enum VocalSeparationError: Error {
    case invalidWindow
    case invalidOutput
}

enum AudioResampler {
    private struct ConverterKey: Hashable {
        let from: Double
        let to: Double
        let channels: AVAudioChannelCount
    }

    private final class ConverterEntry: @unchecked Sendable {
        let lock = NSLock()
        let converter: AVAudioConverter
        let source: AVAudioFormat
        let target: AVAudioFormat

        init(converter: AVAudioConverter, source: AVAudioFormat, target: AVAudioFormat) {
            self.converter = converter
            self.source = source
            self.target = target
        }
    }

    private final class ConverterCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [ConverterKey: ConverterEntry] = [:]

        func entry(from sourceRate: Double, to targetRate: Double, channels: AVAudioChannelCount) -> ConverterEntry? {
            let key = ConverterKey(from: sourceRate, to: targetRate, channels: channels)
            lock.lock()
            defer { lock.unlock() }
            if let cached = entries[key] {
                return cached
            }
            guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: channels, interleaved: false),
                  let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: channels, interleaved: false),
                  let converter = AVAudioConverter(from: source, to: target)
            else { return nil }
            converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            let entry = ConverterEntry(converter: converter, source: source, target: target)
            entries[key] = entry
            return entry
        }
    }

    private static let converterCache = ConverterCache()

    /// Mono `samples` converted from `sourceRate` to `targetRate` with Core Audio's sample rate converter.
    static func resample(_ samples: [Float], from sourceRate: Double, to targetRate: Double) -> [Float]? {
        guard sourceRate.isFinite, targetRate.isFinite, sourceRate > 0, targetRate > 0 else { return nil }
        guard sourceRate != targetRate, !samples.isEmpty else { return samples }
        let outputFrames = (Double(samples.count) * targetRate / sourceRate).rounded(.up)
        guard outputFrames <= Double(AVAudioFrameCount.max - 64),
              let inputFrames = AVAudioFrameCount(exactly: samples.count),
              let entry = converterCache.entry(from: sourceRate, to: targetRate, channels: 1),
              let input = AVAudioPCMBuffer(pcmFormat: entry.source, frameCapacity: inputFrames),
              let channel = input.floatChannelData?[0]
        else { return nil }
        input.frameLength = inputFrames
        samples.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress { channel.update(from: base, count: buffer.count) }
        }
        let capacity = AVAudioFrameCount(outputFrames) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: entry.target, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        entry.lock.lock()
        entry.converter.reset()
        let status = entry.converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .endOfStream
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return input
        }
        entry.lock.unlock()
        guard status != .error, error == nil, output.frameLength > 0, let data = output.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
    }

    /// Stereo `left`/`right` channels converted from `sourceRate` to `targetRate` with a 2-channel non-interleaved converter.
    static func resampleStereo(
        left: [Float],
        right: [Float],
        from sourceRate: Double,
        to targetRate: Double
    ) -> (left: [Float], right: [Float])? {
        guard sourceRate.isFinite, targetRate.isFinite, sourceRate > 0, targetRate > 0, left.count == right.count else {
            return nil
        }
        guard sourceRate != targetRate, !left.isEmpty else { return (left, right) }
        let outputFrames = (Double(left.count) * targetRate / sourceRate).rounded(.up)
        guard outputFrames <= Double(AVAudioFrameCount.max - 64),
              let inputFrames = AVAudioFrameCount(exactly: left.count),
              let entry = converterCache.entry(from: sourceRate, to: targetRate, channels: 2),
              let input = AVAudioPCMBuffer(pcmFormat: entry.source, frameCapacity: inputFrames),
              let channelData = input.floatChannelData
        else { return nil }
        input.frameLength = inputFrames
        left.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress { channelData[0].update(from: base, count: buffer.count) }
        }
        right.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress { channelData[1].update(from: base, count: buffer.count) }
        }
        let capacity = AVAudioFrameCount(outputFrames) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: entry.target, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        entry.lock.lock()
        entry.converter.reset()
        let status = entry.converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .endOfStream
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return input
        }
        entry.lock.unlock()
        guard status != .error, error == nil, output.frameLength > 0, let data = output.floatChannelData else { return nil }
        let outCount = Int(output.frameLength)
        return (
            Array(UnsafeBufferPointer(start: data[0], count: outCount)),
            Array(UnsafeBufferPointer(start: data[1], count: outCount))
        )
    }
}

/// Centered real FFT matching PyTorch's periodic Hann window and reflect padding.
final class SpectralSTFT: @unchecked Sendable {
    static let nFFT = 4096
    static let hopLength = 1024
    static let nbBins = 1487
    static let spectrumBins = nFFT / 2 + 1
    private static let log2FFT: vDSP_Length = 12
    private let setup: FFTSetup
    private let windowEven: [Float]
    private let windowOdd: [Float]
    private let scaledWindow: [Float]
    private let windowSquared: [Float]

    init() {
        guard let setup = vDSP_create_fftsetup(Self.log2FFT, FFTRadix(kFFTRadix2)) else {
            preconditionFailure("Could not allocate vocal separator FFT setup.")
        }
        self.setup = setup
        var window = [Float](repeating: 0, count: Self.nFFT)
        vDSP_hann_window(&window, vDSP_Length(Self.nFFT), Int32(vDSP_HANN_DENORM))
        let half = Self.nFFT / 2
        var even = [Float](repeating: 0, count: half)
        var odd = [Float](repeating: 0, count: half)
        for index in 0..<half {
            even[index] = 0.5 * window[index * 2]
            odd[index] = 0.5 * window[index * 2 + 1]
        }
        windowEven = even
        windowOdd = odd
        scaledWindow = vDSP.multiply(1 / Float(Self.nFFT), window)
        windowSquared = vDSP.multiply(window, window)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
    }

    struct Spectrum {
        var real: [Float]
        var imag: [Float]

        var magnitudes: [Float] {
            guard !real.isEmpty else { return [] }
            let count = real.count
            var sq = [Float](repeating: 0, count: count)
            var out = [Float](repeating: 0, count: count)
            let n = vDSP_Length(count)
            vDSP_vsq(real, 1, &sq, 1, n)
            vDSP_vma(imag, 1, imag, 1, sq, 1, &sq, 1, n)
            var n32 = Int32(count)
            vvsqrtf(&out, sq, &n32)
            return out
        }

        func activeMagnitudes(nbBins: Int) -> [Float] {
            guard !real.isEmpty else { return [] }
            let stride = SpectralSTFT.spectrumBins
            let frameCount = real.count / stride
            let activeCount = min(nbBins, stride)
            var out = [Float](repeating: 0, count: frameCount * activeCount)
            var n32 = Int32(activeCount)
            let n = vDSP_Length(activeCount)
            real.withUnsafeBufferPointer { rBuf in
                imag.withUnsafeBufferPointer { iBuf in
                    out.withUnsafeMutableBufferPointer { oBuf in
                        guard let r = rBuf.baseAddress, let i = iBuf.baseAddress, let o = oBuf.baseAddress else { return }
                        for frame in 0..<frameCount {
                            let srcOffset = frame * stride
                            let dstOffset = frame * activeCount
                            let rp = r.advanced(by: srcOffset)
                            let ip = i.advanced(by: srcOffset)
                            let op = o.advanced(by: dstOffset)
                            vDSP_vsq(rp, 1, op, 1, n)
                            vDSP_vma(ip, 1, ip, 1, op, 1, op, 1, n)
                            vvsqrtf(op, op, &n32)
                        }
                    }
                }
            }
            return out
        }

        func magnitude(at index: Int) -> Float {
            let re = real[index]
            let im = imag[index]
            return (re * re + im * im).squareRoot()
        }

        mutating func applyMask(
            _ vocals: ArraySlice<Float>,
            magnitudes: [Float],
            frame: Int,
            magOffset: Int? = nil,
            scratch: UnsafeMutablePointer<Float>? = nil
        ) {
            let offset = frame * SpectralSTFT.spectrumBins
            let mOffset = magOffset ?? offset
            let count = vocals.count
            if let scratch {
                applyMaskWithScratch(vocals, magnitudes: magnitudes, frame: frame, magOffset: mOffset, scratch: scratch)
                return
            }
            withUnsafeTemporaryAllocation(of: Float.self, capacity: count * 2) { temp in
                guard let base = temp.baseAddress else { return }
                applyMaskWithScratch(vocals, magnitudes: magnitudes, frame: frame, magOffset: mOffset, scratch: base)
            }
        }

        private mutating func applyMaskWithScratch(
            _ vocals: ArraySlice<Float>,
            magnitudes: [Float],
            frame: Int,
            magOffset: Int,
            scratch: UnsafeMutablePointer<Float>
        ) {
            let offset = frame * SpectralSTFT.spectrumBins
            let count = vocals.count
            var eps: Float = 1e-8
            var zero: Float = 0
            var one: Float = 1
            let n = vDSP_Length(count)
            let denom = scratch
            let scales = scratch.advanced(by: count)
            vocals.withUnsafeBufferPointer { vBuf in
                magnitudes.withUnsafeBufferPointer { mBuf in
                    real.withUnsafeMutableBufferPointer { rBuf in
                        imag.withUnsafeMutableBufferPointer { iBuf in
                            guard let v = vBuf.baseAddress, let m = mBuf.baseAddress,
                                  let r = rBuf.baseAddress, let im = iBuf.baseAddress
                            else { return }
                            vDSP_vthr(m.advanced(by: magOffset), 1, &eps, denom, 1, n)
                            vDSP_vdiv(denom, 1, v, 1, scales, 1, n)
                            vDSP_vclip(scales, 1, &zero, &one, scales, 1, n)
                            vDSP_vmul(r.advanced(by: offset), 1, scales, 1, r.advanced(by: offset), 1, n)
                            vDSP_vmul(im.advanced(by: offset), 1, scales, 1, im.advanced(by: offset), 1, n)
                            let zeroCount = SpectralSTFT.spectrumBins - count
                            if zeroCount > 0 {
                                vDSP_vclr(r.advanced(by: offset + count), 1, vDSP_Length(zeroCount))
                                vDSP_vclr(im.advanced(by: offset + count), 1, vDSP_Length(zeroCount))
                            }
                        }
                    }
                }
            }
        }

        mutating func applyMask(_ vocals: ArraySlice<Float>, frame: Int) {
            let offset = frame * SpectralSTFT.spectrumBins
            for (bin, vocal) in vocals.enumerated() {
                let index = offset + bin
                let scale = min(1, max(0, vocal) / max(magnitude(at: index), 1e-8))
                real[index] *= scale
                imag[index] *= scale
            }
            for bin in vocals.count..<SpectralSTFT.spectrumBins {
                real[offset + bin] = 0
                imag[offset + bin] = 0
            }
        }
    }

    func stft(samples: [Float], scale: Float = 1) -> Spectrum {
        guard !samples.isEmpty else { return Spectrum(real: [], imag: []) }
        let half = Self.nFFT / 2
        let frameCount = samples.count / Self.hopLength + 1
        let bins = Self.spectrumBins
        var real = [Float](repeating: 0, count: frameCount * bins)
        var imag = [Float](repeating: 0, count: frameCount * bins)
        let wEven = scale == 1 ? windowEven : vDSP.multiply(scale, windowEven)
        let wOdd = scale == 1 ? windowOdd : vDSP.multiply(scale, windowOdd)
        var even = [Float](repeating: 0, count: half)
        var odd = [Float](repeating: 0, count: half)
        let nHalf = vDSP_Length(half)
        let binCopyCount = half - 1
        for frame in 0..<frameCount {
            let start = frame * Self.hopLength - half
            if start >= 0 && start + Self.nFFT <= samples.count {
                samples.withUnsafeBufferPointer { src in
                    even.withUnsafeMutableBufferPointer { eBuf in
                        odd.withUnsafeMutableBufferPointer { oBuf in
                            wEven.withUnsafeBufferPointer { weBuf in
                                wOdd.withUnsafeBufferPointer { woBuf in
                                    guard let base = src.baseAddress,
                                          let e = eBuf.baseAddress,
                                          let o = oBuf.baseAddress,
                                          let we = weBuf.baseAddress,
                                          let wo = woBuf.baseAddress
                                    else { return }
                                    vDSP_vmul(base.advanced(by: start), 2, we, 1, e, 1, nHalf)
                                    vDSP_vmul(base.advanced(by: start + 1), 2, wo, 1, o, 1, nHalf)
                                }
                            }
                        }
                    }
                }
            } else {
                for index in 0..<half {
                    let sample = index * 2
                    even[index] = samples[Self.reflect(start + sample, count: samples.count)] * wEven[index]
                    odd[index] = samples[Self.reflect(start + sample + 1, count: samples.count)] * wOdd[index]
                }
            }
            fft(real: &even, imag: &odd, direction: FFT_FORWARD)
            let offset = frame * bins
            // vDSP returns twice the unnormalized DFT, with Nyquist packed into the imaginary DC slot.
            // Pre-scaling the analysis window by 0.5 avoids multiplying every output bin by 0.5.
            real[offset] = even[0]
            real[offset + half] = odd[0]
            real.withUnsafeMutableBufferPointer { dst in
                even.withUnsafeBufferPointer { src in
                    guard let d = dst.baseAddress, let s = src.baseAddress else { return }
                    d.advanced(by: offset + 1).update(from: s.advanced(by: 1), count: binCopyCount)
                }
            }
            imag.withUnsafeMutableBufferPointer { dst in
                odd.withUnsafeBufferPointer { src in
                    guard let d = dst.baseAddress, let s = src.baseAddress else { return }
                    d.advanced(by: offset + 1).update(from: s.advanced(by: 1), count: binCopyCount)
                }
            }
        }
        return Spectrum(real: real, imag: imag)
    }

    func istft(real: [Float], imag: [Float], outputLength: Int) -> [Float] {
        guard outputLength > 0 else { return [] }
        let half = Self.nFFT / 2
        let bins = Self.spectrumBins
        let frameCount = real.count / bins
        var output = [Float](repeating: 0, count: outputLength)
        let leftBoundEnd = min(half, outputLength)
        let rightBoundStart = max(leftBoundEnd, outputLength - half)
        var leftWeights = [Float](repeating: 0, count: leftBoundEnd)
        var rightWeights = [Float](repeating: 0, count: outputLength - rightBoundStart)
        var even = [Float](repeating: 0, count: half)
        var odd = [Float](repeating: 0, count: half)
        var interleaved = [Float](repeating: 0, count: Self.nFFT)
        let nHalf = vDSP_Length(half)
        for frame in 0..<frameCount {
            let start = frame * Self.hopLength - half
            if start >= outputLength { break }
            let offset = frame * bins
            even[0] = real[offset]
            odd[0] = real[offset + half]
            even.withUnsafeMutableBufferPointer { dst in
                real.withUnsafeBufferPointer { src in
                    guard let d = dst.baseAddress, let s = src.baseAddress else { return }
                    d.advanced(by: 1).update(from: s.advanced(by: offset + 1), count: half - 1)
                }
            }
            odd.withUnsafeMutableBufferPointer { dst in
                imag.withUnsafeBufferPointer { src in
                    guard let d = dst.baseAddress, let s = src.baseAddress else { return }
                    d.advanced(by: 1).update(from: s.advanced(by: offset + 1), count: half - 1)
                }
            }
            fft(real: &even, imag: &odd, direction: FFT_INVERSE)
            even.withUnsafeMutableBufferPointer { eBuf in
                odd.withUnsafeMutableBufferPointer { oBuf in
                    interleaved.withUnsafeMutableBufferPointer { dst in
                        guard let e = eBuf.baseAddress, let o = oBuf.baseAddress, let base = dst.baseAddress else { return }
                        var split = DSPSplitComplex(realp: e, imagp: o)
                        base.withMemoryRebound(to: DSPComplex.self, capacity: half) { complexPtr in
                            vDSP_ztoc(&split, 1, complexPtr, 2, nHalf)
                        }
                    }
                }
            }
            let sampleStart = max(0, -start)
            let sampleEnd = min(Self.nFFT, outputLength - start)
            let count = sampleEnd - sampleStart
            guard count > 0 else { continue }
            let outStart = start + sampleStart
            let outEnd = outStart + count
            let n = vDSP_Length(count)
            output.withUnsafeMutableBufferPointer { outBuf in
                interleaved.withUnsafeBufferPointer { inBuf in
                    scaledWindow.withUnsafeBufferPointer { winBuf in
                        guard let o = outBuf.baseAddress, let i = inBuf.baseAddress, let w = winBuf.baseAddress else { return }
                        vDSP_vma(i.advanced(by: sampleStart), 1, w.advanced(by: sampleStart), 1, o.advanced(by: outStart), 1, o.advanced(by: outStart), 1, n)
                    }
                }
            }
            if outStart < leftBoundEnd {
                let bEnd = min(outEnd, leftBoundEnd)
                let bCount = bEnd - outStart
                leftWeights.withUnsafeMutableBufferPointer { wBuf in
                    windowSquared.withUnsafeBufferPointer { sqBuf in
                        guard let w = wBuf.baseAddress, let sq = sqBuf.baseAddress else { return }
                        vDSP_vadd(w.advanced(by: outStart), 1, sq.advanced(by: sampleStart), 1, w.advanced(by: outStart), 1, vDSP_Length(bCount))
                    }
                }
            }
            if outEnd > rightBoundStart {
                let bStart = max(outStart, rightBoundStart)
                let bCount = outEnd - bStart
                let sqOffset = sampleStart + (bStart - outStart)
                let wOffset = bStart - rightBoundStart
                rightWeights.withUnsafeMutableBufferPointer { wBuf in
                    windowSquared.withUnsafeBufferPointer { sqBuf in
                        guard let w = wBuf.baseAddress, let sq = sqBuf.baseAddress else { return }
                        vDSP_vadd(w.advanced(by: wOffset), 1, sq.advanced(by: sqOffset), 1, w.advanced(by: wOffset), 1, vDSP_Length(bCount))
                    }
                }
            }
        }
        var minWeight: Float = 1e-12
        var interiorScale: Float = 1.0 / 1.5
        output.withUnsafeMutableBufferPointer { oBuf in
            guard let o = oBuf.baseAddress else { return }
            if leftBoundEnd > 0 {
                leftWeights.withUnsafeMutableBufferPointer { wBuf in
                    guard let w = wBuf.baseAddress else { return }
                    let nLeft = vDSP_Length(leftBoundEnd)
                    vDSP_vthr(w, 1, &minWeight, w, 1, nLeft)
                    vDSP_vdiv(w, 1, o, 1, o, 1, nLeft)
                }
            }
            if rightBoundStart > leftBoundEnd {
                let nInterior = vDSP_Length(rightBoundStart - leftBoundEnd)
                vDSP_vsmul(o.advanced(by: leftBoundEnd), 1, &interiorScale, o.advanced(by: leftBoundEnd), 1, nInterior)
            }
            let rightCount = outputLength - rightBoundStart
            if rightCount > 0 {
                rightWeights.withUnsafeMutableBufferPointer { wBuf in
                    guard let w = wBuf.baseAddress else { return }
                    let nRight = vDSP_Length(rightCount)
                    vDSP_vthr(w, 1, &minWeight, w, 1, nRight)
                    vDSP_vdiv(w, 1, o.advanced(by: rightBoundStart), 1, o.advanced(by: rightBoundStart), 1, nRight)
                }
            }
        }
        return output
    }

    private func fft(real: inout [Float], imag: inout [Float], direction: Int) {
        real.withUnsafeMutableBufferPointer { real in
            imag.withUnsafeMutableBufferPointer { imag in
                guard let real = real.baseAddress, let imag = imag.baseAddress else { return }
                var split = DSPSplitComplex(realp: real, imagp: imag)
                vDSP_fft_zrip(setup, &split, 1, Self.log2FFT, FFTDirection(direction))
            }
        }
    }

    private static func reflect(_ index: Int, count: Int) -> Int {
        if (0..<count).contains(index) { return index }
        guard count > 1 else { return 0 }
        // Repeat reflection for excerpts shorter than the half-window.
        let period = 2 * (count - 1)
        let offset = abs(index) % period
        return min(offset, period - offset)
    }
}

final class SpectralVocalSeparator: VocalIsolating {
    private let model: VocalMaskPredicting
    private let stft = SpectralSTFT()

    init(model: VocalMaskPredicting) {
        self.model = model
    }

    func vocals(left: [Float], right: [Float]) throws -> (left: [Float], right: [Float]) {
        let (leftSpectrum, rightSpectrum, inverseGain) = try separateSpectra(left: left, right: right)
        try Task.checkCancellation()
        let leftStem = stft.istft(real: leftSpectrum.real, imag: leftSpectrum.imag, outputLength: left.count)
        let rightStem = stft.istft(real: rightSpectrum.real, imag: rightSpectrum.imag, outputLength: right.count)
        // The envelope and pitch contour still measure the stem at the original capture level.
        guard inverseGain != 1 else { return (leftStem, rightStem) }
        return (vDSP.multiply(inverseGain, leftStem), vDSP.multiply(inverseGain, rightStem))
    }

    func monoVocals(left: [Float], right: [Float]) throws -> [Float] {
        var (leftSpectrum, rightSpectrum, inverseGain) = try separateSpectra(left: left, right: right)
        try Task.checkCancellation()
        var scale = 0.5 * inverseGain
        let count = vDSP_Length(leftSpectrum.real.count)
        leftSpectrum.real.withUnsafeMutableBufferPointer { lr in
            rightSpectrum.real.withUnsafeBufferPointer { rr in
                guard let l = lr.baseAddress, let r = rr.baseAddress else { return }
                vDSP_vadd(l, 1, r, 1, l, 1, count)
                vDSP_vsmul(l, 1, &scale, l, 1, count)
            }
        }
        leftSpectrum.imag.withUnsafeMutableBufferPointer { li in
            rightSpectrum.imag.withUnsafeBufferPointer { ri in
                guard let l = li.baseAddress, let r = ri.baseAddress else { return }
                vDSP_vadd(l, 1, r, 1, l, 1, count)
                vDSP_vsmul(l, 1, &scale, l, 1, count)
            }
        }
        return stft.istft(real: leftSpectrum.real, imag: leftSpectrum.imag, outputLength: left.count)
    }

    func midSideVocals(left: [Float], right: [Float]) throws -> (mid: [Float], side: [Float]) {
        var (leftSpectrum, rightSpectrum, inverseGain) = try separateSpectra(left: left, right: right)
        try Task.checkCancellation()
        guard !leftSpectrum.real.isEmpty else { return ([], []) }
        var scale = 0.5 * inverseGain
        let count = vDSP_Length(leftSpectrum.real.count)
        var sideReal = [Float](repeating: 0, count: leftSpectrum.real.count)
        var sideImag = [Float](repeating: 0, count: leftSpectrum.imag.count)
        leftSpectrum.real.withUnsafeMutableBufferPointer { lr in
            rightSpectrum.real.withUnsafeBufferPointer { rr in
                sideReal.withUnsafeMutableBufferPointer { sr in
                    guard let l = lr.baseAddress, let r = rr.baseAddress, let s = sr.baseAddress else { return }
                    vDSP_vsub(r, 1, l, 1, s, 1, count)
                    vDSP_vsmul(s, 1, &scale, s, 1, count)
                    vDSP_vadd(l, 1, r, 1, l, 1, count)
                    vDSP_vsmul(l, 1, &scale, l, 1, count)
                }
            }
        }
        leftSpectrum.imag.withUnsafeMutableBufferPointer { li in
            rightSpectrum.imag.withUnsafeBufferPointer { ri in
                sideImag.withUnsafeMutableBufferPointer { si in
                    guard let l = li.baseAddress, let r = ri.baseAddress, let s = si.baseAddress else { return }
                    vDSP_vsub(r, 1, l, 1, s, 1, count)
                    vDSP_vsmul(s, 1, &scale, s, 1, count)
                    vDSP_vadd(l, 1, r, 1, l, 1, count)
                    vDSP_vsmul(l, 1, &scale, l, 1, count)
                }
            }
        }
        let midStem = stft.istft(real: leftSpectrum.real, imag: leftSpectrum.imag, outputLength: left.count)
        let sideStem = stft.istft(real: sideReal, imag: sideImag, outputLength: left.count)
        return (midStem, sideStem)
    }

    private func separateSpectra(
        left: [Float],
        right: [Float]
    ) throws -> (left: SpectralSTFT.Spectrum, right: SpectralSTFT.Spectrum, inverseGain: Float) {
        let window = model.windowFrameCount
        let bins = model.nbBins
        guard window > 0, (1...SpectralSTFT.nbBins).contains(bins), left.count == right.count else {
            throw VocalSeparationError.invalidWindow
        }
        guard !left.isEmpty else {
            return (SpectralSTFT.Spectrum(real: [], imag: []), SpectralSTFT.Spectrum(real: [], imag: []), 1)
        }
        try Task.checkCancellation()
        // Open-Unmix expects full-scale audio. One gain preserves the stereo balance it uses to separate sources.
        let peak = max(vDSP.maximumMagnitude(left), vDSP.maximumMagnitude(right))
        let gain = AudioLevel.normalizationGain(peak: peak)
        var leftSpectrum = stft.stft(samples: left, scale: gain)
        var rightSpectrum = stft.stft(samples: right, scale: gain)
        let leftMags = leftSpectrum.activeMagnitudes(nbBins: bins)
        let rightMags = rightSpectrum.activeMagnitudes(nbBins: bins)
        let frameCount = leftSpectrum.real.count / SpectralSTFT.spectrumBins
        let overlap = min(16, window / 4)
        let starts = Array(Swift.stride(from: 0, to: max(1, frameCount - overlap), by: window - overlap))
        let frameSize = bins * 2
        var mixture = [Float](repeating: 0, count: window * frameSize)
        var maskScratch = [Float](repeating: 0, count: bins * 2)
        var previousTail = [Float]()
        for (index, start) in starts.enumerated() {
            try Task.checkCancellation()
            let count = min(window, frameCount - start)
            mixture.withUnsafeMutableBufferPointer { mixBuf in
                leftMags.withUnsafeBufferPointer { lBuf in
                    rightMags.withUnsafeBufferPointer { rBuf in
                        guard let mix = mixBuf.baseAddress, let l = lBuf.baseAddress, let r = rBuf.baseAddress else { return }
                        for frame in 0..<count {
                            let source = (start + frame) * bins
                            let offset = frame * frameSize
                            mix.advanced(by: offset).update(from: l.advanced(by: source), count: bins)
                            mix.advanced(by: offset + bins).update(from: r.advanced(by: source), count: bins)
                        }
                        if count < window {
                            mix.advanced(by: count * frameSize).initialize(repeating: 0, count: (window - count) * frameSize)
                        }
                    }
                }
            }
            var prediction = try model.predictVocalMagnitude(mixMagnitude: mixture)
            guard prediction.count == mixture.count else {
                throw VocalSeparationError.invalidOutput
            }
            var mean: Float = 0
            if !prediction.isEmpty {
                vDSP_meanv(prediction, 1, &mean, vDSP_Length(prediction.count))
            }
            guard mean.isFinite else {
                throw VocalSeparationError.invalidOutput
            }
            if !previousTail.isEmpty {
                let tailFrames = previousTail.count / frameSize
                let nBins = vDSP_Length(frameSize)
                prediction.withUnsafeMutableBufferPointer { predBuf in
                    previousTail.withUnsafeBufferPointer { tailBuf in
                        guard let p = predBuf.baseAddress, let t = tailBuf.baseAddress else { return }
                        for frame in 0..<tailFrames {
                            var weight = Float(frame + 1) / Float(overlap + 1)
                            let offset = frame * frameSize
                            vDSP_vintb(t.advanced(by: offset), 1, p.advanced(by: offset), 1, &weight, p.advanced(by: offset), 1, nBins)
                        }
                    }
                }
            }
            // Leave the tail unmasked until the following window can read the mixture and blend its prediction.
            let ready = index < starts.count - 1 ? window - overlap : count
            previousTail = Array(prediction[(ready * frameSize)..<(count * frameSize)])
            maskScratch.withUnsafeMutableBufferPointer { scratchBuf in
                guard let scratch = scratchBuf.baseAddress else { return }
                for frame in 0..<ready {
                    let offset = frame * frameSize
                    let magOffset = (start + frame) * bins
                    leftSpectrum.applyMask(
                        prediction[offset..<(offset + bins)],
                        magnitudes: leftMags,
                        frame: start + frame,
                        magOffset: magOffset,
                        scratch: scratch
                    )
                    rightSpectrum.applyMask(
                        prediction[(offset + bins)..<(offset + frameSize)],
                        magnitudes: rightMags,
                        frame: start + frame,
                        magOffset: magOffset,
                        scratch: scratch
                    )
                }
            }
        }
        return (leftSpectrum, rightSpectrum, gain == 1 ? 1 : (1 / gain))
    }
}

@available(macOS 14, *)
final class CoreMLVocalMaskModel: VocalMaskPredicting, @unchecked Sendable {
    private let model: MLModel
    private let input: MLMultiArray
    private let inputFeatures: MLDictionaryFeatureProvider
    private let lock = NSLock()
    let windowFrameCount: Int
    let nbBins = SpectralSTFT.nbBins

    init?(compiledModelURL: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) {
        let configuration = MLModelConfiguration()
        // CPU + Neural Engine had the lowest peak RSS on the M3 12-second stereo benchmark.
        configuration.computeUnits = computeUnits
        guard let model = try? MLModel(contentsOf: compiledModelURL, configuration: configuration),
              let constraint = model.modelDescription.inputDescriptionsByName["mix_magnitude"]?.multiArrayConstraint,
              constraint.dataType == .float32,
              let output = model.modelDescription.outputDescriptionsByName["vocal_magnitude"]?.multiArrayConstraint,
              output.dataType == .float32, output.shape == constraint.shape,
              constraint.shape.count == 4, constraint.shape[0].intValue == 1, constraint.shape[1].intValue > 0,
              constraint.shape[2].intValue == 2, constraint.shape[3].intValue == SpectralSTFT.nbBins,
              let input = try? MLMultiArray(shape: constraint.shape, dataType: .float32),
              let features = try? MLDictionaryFeatureProvider(dictionary: ["mix_magnitude": MLFeatureValue(multiArray: input)])
        else { return nil }
        self.model = model
        self.input = input
        inputFeatures = features
        windowFrameCount = constraint.shape[1].intValue
    }

    func predictVocalMagnitude(mixMagnitude: [Float]) throws -> [Float] {
        guard mixMagnitude.count == input.count else { throw VocalSeparationError.invalidWindow }
        return try lock.withLock {
            try Task.checkCancellation()
            input.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
                _ = buffer.update(from: mixMagnitude)
            }
            let prediction = try model.prediction(from: inputFeatures)
            guard let output = prediction.featureValue(for: "vocal_magnitude")?.multiArrayValue,
                  output.shape == input.shape, output.dataType == .float32
            else { throw VocalSeparationError.invalidOutput }
            return output.withUnsafeBufferPointer(ofType: Float.self) { buffer in
                let frameStride = output.strides[1].intValue
                let channelStride = output.strides[2].intValue
                let binStride = output.strides[3].intValue
                if frameStride == nbBins * 2, channelStride == nbBins, binStride == 1 {
                    return Array(buffer.prefix(input.count))
                }
                var values = [Float](repeating: 0, count: input.count)
                if binStride == 1, let srcBase = buffer.baseAddress {
                    values.withUnsafeMutableBufferPointer { dstBuf in
                        guard let dstBase = dstBuf.baseAddress else { return }
                        for frame in 0..<windowFrameCount {
                            for channel in 0..<2 {
                                let start = frame * frameStride + channel * channelStride
                                let offset = (frame * 2 + channel) * nbBins
                                dstBase.advanced(by: offset).update(from: srcBase.advanced(by: start), count: nbBins)
                            }
                        }
                    }
                    return values
                }
                for frame in 0..<windowFrameCount {
                    for channel in 0..<2 {
                        let start = frame * frameStride + channel * channelStride
                        let offset = (frame * 2 + channel) * nbBins
                        for bin in 0..<nbBins {
                            values[offset + bin] = buffer[start + bin * binStride]
                        }
                    }
                }
                return values
            }
        }
    }
}

typealias VocalSeparatorModelCache = CompiledModelCache<VocalIsolating>

enum VocalSeparatorModel {
    static let packageName = "VocalSeparator.mlpackage"
    static let compiledName = "VocalSeparator.mlmodelc"
    private static let cache = VocalSeparatorModelCache()
    // A removal or install must not race with first-use compilation and move the compiled model back into place.
    private static let modelFilesLock = NSLock()

    static var directory: URL { LyricsAlignerModel.directory }

    /// The quantized SigSep UMX-HQ vocals model, pinned by checksum.
    static let downloadURLString =
        "https://github.com/TrigrD3/bartune/releases/download/vocal-separator-model-1/VocalSeparator.mlpackage.zip"
    static let downloadSHA256 = "36ca301d10ad709b75e916a1232157e6a147a790ad6908314b80c785f10ef7de"
    static let downloadSizeDescription = "5.96 MB"

    typealias InstallError = LyricsAlignerModel.InstallError

    static func download(into directory: URL = directory) async throws {
        guard let url = URL(string: downloadURLString) else { throw InstallError.invalidURL }
        let (archive, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: archive) }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw InstallError.httpStatus(http.statusCode)
        }
        try await Task.detached(priority: .utility) {
            try install(archive: archive, into: directory, compile: compileModel)
        }.value
    }

    static func install(
        archive: URL,
        expectedSHA256: String = downloadSHA256,
        into directory: URL,
        compile: ((URL, URL) throws -> Void)? = nil
    ) throws {
        try LyricsAlignerModel.install(
            archive: archive,
            expectedSHA256: expectedSHA256,
            into: directory,
            packageName: packageName,
            compiledName: compiledName,
            keepPackage: true,
            lock: modelFilesLock,
            onInstalled: releaseCachedModel,
            compile: compile
        )
    }

    static func isInstalled(in directory: URL = directory) -> Bool {
        hasPackage(in: directory)
            || FileManager.default.fileExists(atPath: directory.appendingPathComponent(compiledName).path)
    }

    static func hasPackage(in directory: URL = directory) -> Bool {
        // A compiled cache may belong to an older separator. Install always retains the source package.
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(packageName).path)
    }

    static func remove(from directory: URL = directory) throws {
        try LyricsAlignerModel.removeArtifacts(
            names: [packageName, compiledName],
            from: directory,
            lock: modelFilesLock,
            onRemoved: releaseCachedModel
        )
    }

    static func releaseCachedModel() {
        cache.invalidate()
    }

    /// Loads the installed separator, compiling on demand for existing packages without a compiled cache.
    static func launch(directory: URL = directory) async -> VocalIsolating? {
        guard #available(macOS 14, *) else { return nil }
        return await Task.detached(priority: .utility) {
            modelFilesLock.withLock { load(in: directory) }
        }.value
    }

    @available(macOS 14, *)
    private static func load(in directory: URL) -> VocalIsolating? {
        let compiled = directory.appendingPathComponent(compiledName)
        let package = directory.appendingPathComponent(packageName)
        let fileManager = FileManager.default
        guard hasPackage(in: directory) else { return nil }
        if !fileManager.fileExists(atPath: compiled.path), (try? compileModel(at: package, to: compiled)) == nil {
            return nil
        }
        let modDate = (try? fileManager.attributesOfItem(atPath: compiled.path))?[.modificationDate] as? Date
        return cache.load(compiledURL: compiled, modificationDate: modDate) {
            CoreMLVocalMaskModel(compiledModelURL: $0).map(SpectralVocalSeparator.init)
        }
    }

    private static func compileModel(at package: URL, to destination: URL) throws {
        let temporary = try MLModel.compileModel(at: package)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}
