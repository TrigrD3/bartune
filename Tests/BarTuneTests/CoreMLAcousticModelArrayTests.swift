@testable import BarTune
import CoreML
import XCTest

final class CoreMLAcousticModelArrayTests: XCTestCase {
    private let frames = 3
    private let vocab = 4
    private let padding: Float = -999

    /// Distinct at every (frame, token), and exact in Float16, so a wrong stride or index shows.
    private func value(frame: Int, token: Int) -> Float {
        Float(frame * 10 + token) + 0.5
    }

    private var rowMajor: [Float] {
        (0..<frames).flatMap { frame in (0..<vocab).map { value(frame: frame, token: $0) } }
    }

    /// A `[1, frames, vocab]` output laid out by `strides`; slots outside the elements hold `padding`.
    private func output<Scalar>(
        _ dataType: MLMultiArrayDataType, strides: [Int], storage: Int, _ convert: (Float) -> Scalar
    ) throws -> MLMultiArray {
        let buffer = UnsafeMutablePointer<Scalar>.allocate(capacity: storage)
        buffer.initialize(repeating: convert(padding), count: storage)
        for frame in 0..<frames {
            for token in 0..<vocab {
                buffer[frame * strides[1] + token * strides[2]] = convert(value(frame: frame, token: token))
            }
        }
        return try MLMultiArray(
            dataPointer: buffer,
            shape: [1, frames, vocab].map { NSNumber(value: $0) },
            dataType: dataType,
            strides: strides.map { NSNumber(value: $0) },
            deallocator: { $0.deallocate() }
        )
    }

    private func flattened(_ array: MLMultiArray, frameCount: Int? = nil) -> [Float] {
        CoreMLAcousticModel.flattenedLogProbabilities(array, frameCount: frameCount ?? frames, vocabSize: vocab)
    }

    func testFlattensContiguousFloat32Rows() throws {
        let array = try output(.float32, strides: [12, 4, 1], storage: 12) { $0 }
        XCTAssertEqual(flattened(array), rowMajor)
    }

    func testSkipsThePaddingAfterEachFloat32Row() throws {
        let array = try output(.float32, strides: [18, 6, 1], storage: 18) { $0 }
        XCTAssertEqual(flattened(array), rowMajor)
    }

    func testReadsFloat32StoredTokenMajor() throws {
        let array = try output(.float32, strides: [12, 1, 3], storage: 12) { $0 }
        XCTAssertEqual(flattened(array), rowMajor)
    }

    func testReadsPaddedFloat32StoredTokenMajor() throws {
        let array = try output(.float32, strides: [24, 1, 6], storage: 24) { $0 }
        XCTAssertEqual(flattened(array), rowMajor)
    }

    func testReadsOnlyTheRequestedLeadingFrames() throws {
        let array = try output(.float32, strides: [18, 6, 1], storage: 18) { $0 }
        XCTAssertEqual(flattened(array, frameCount: 2), Array(rowMajor.prefix(2 * vocab)))
    }

    func testReadsFloat64ThroughItsStrides() throws {
        let array = try output(.double, strides: [18, 6, 1], storage: 18) { Double($0) }
        XCTAssertEqual(flattened(array), rowMajor)
    }

    #if arch(arm64)
    func testConvertsPaddedFloat16Rows() throws {
        let array = try output(.float16, strides: [24, 8, 1], storage: 24) { Float16($0) }
        XCTAssertEqual(flattened(array), rowMajor)
    }

    func testReadsFloat16StoredTokenMajor() throws {
        let array = try output(.float16, strides: [12, 1, 3], storage: 12) { Float16($0) }
        XCTAssertEqual(flattened(array), rowMajor)
    }

    func testReadsPaddedFloat16StoredTokenMajor() throws {
        let array = try output(.float16, strides: [24, 1, 6], storage: 24) { Float16($0) }
        XCTAssertEqual(flattened(array), rowMajor)
    }
    #endif

    private func input(count: Int, filledWith fill: Float) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .float32)
        for index in 0..<count {
            array[[0, NSNumber(value: index)]] = NSNumber(value: fill)
        }
        return array
    }

    private func contents(of array: MLMultiArray) -> [Float] {
        (0..<array.count).map { array[[0, NSNumber(value: $0)]].floatValue }
    }

    func testWriteWindowZeroFillsWhatTheLastWindowLeft() throws {
        let array = try input(count: 5, filledWith: 7)
        CoreMLAcousticModel.writeWindow([1, 2], into: array)
        XCTAssertEqual(contents(of: array), [1, 2, 0, 0, 0])
    }

    /// Runs `writeWindow` on a `[1, 5]` input laid over `storage` slots (prefilled with 7) and returns all of them.
    /// The test owns the storage, so reading it afterwards is safe even if Core ML moved the array elsewhere.
    private func storage(afterWriting window: [Float], strides: [Int], storage count: Int) throws -> [Float] {
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: count)
        defer { buffer.deallocate() }
        buffer.initialize(repeating: 7, count: count)
        let array = try MLMultiArray(
            dataPointer: buffer, shape: [1, 5], dataType: .float32,
            strides: strides.map { NSNumber(value: $0) }, deallocator: nil
        )
        CoreMLAcousticModel.writeWindow(window, into: array)
        return withExtendedLifetime(array) { Array(UnsafeBufferPointer(start: buffer, count: count)) }
    }

    func testWriteWindowTruncatesAWindowLongerThanTheInput() throws {
        // Two guard slots after the input's 5 samples catch a write past its end.
        XCTAssertEqual(try storage(afterWriting: [1, 2, 3, 4, 5, 6, 7], strides: [5, 1], storage: 7), [1, 2, 3, 4, 5, 7, 7])
    }

    func testWriteWindowFollowsTheInputsStrides() throws {
        XCTAssertEqual(try storage(afterWriting: [1, 2], strides: [10, 2], storage: 10), [1, 7, 2, 7, 0, 7, 0, 7, 0, 7])
    }

    func testWriteWindowZeroFillsAnEmptyWindow() throws {
        let array = try input(count: 5, filledWith: 7)
        CoreMLAcousticModel.writeWindow([], into: array)
        XCTAssertEqual(contents(of: array), [0, 0, 0, 0, 0])
    }
}
