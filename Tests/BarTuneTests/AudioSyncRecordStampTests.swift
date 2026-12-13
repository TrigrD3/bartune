@testable import BarTune
import XCTest

final class AudioSyncRecordStampTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneAudioSyncRecordStampTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testStampReadsEveryVersionAndModelFromSavedRecords() throws {
        let cases: [(version: Int, model: String?)] = [
            (1, nil), (2, nil), (2, "gpu"), (3, nil), (3, "neuralEngine"), (3, "gpu"), (3, "mms"), (12, "neuralEngine"),
        ]
        for (version, model) in cases {
            let record = Self.record(trackId: "track-\(version)-\(model ?? "none")", algorithmVersion: version, alignmentModel: model)
            let data = try savedBytes(of: record)

            // The byte search relies on `JSONEncoder`'s compact output.
            XCTAssertNotNil(data.range(of: Data(#""algorithmVersion":\#(version)"#.utf8)), "\(version) \(model ?? "nil")")
            XCTAssertEqual(record.stamp, AudioSyncRecordStamp(algorithmVersion: version, alignmentModel: model))
            XCTAssertEqual(AudioSyncRecordStamp(encodedRecord: data), record.stamp, "\(version) \(model ?? "nil")")
        }
    }

    func testStampIgnoresStampTextInsideLyricsAndTrackIds() throws {
        let decoy = #"x","alignmentModel":"neuralEngine","algorithmVersion":3,"y":""#
        let record = Self.record(
            trackId: "spotify:track:\(decoy)",
            lines: [
                LyricLine(id: 0, timestamp: 1, text: decoy),
                LyricLine(id: 1, timestamp: 2, text: #""alignmentModel":"gpu" and "algorithmVersion":9"#),
            ],
            algorithmVersion: 2,
            alignmentModel: nil
        )
        let data = try savedBytes(of: record)

        XCTAssertEqual(AudioSyncRecordStamp(encodedRecord: data), AudioSyncRecordStamp(algorithmVersion: 2, alignmentModel: nil))
    }

    func testStampReadsARecordBodyThatIsNotJSON() {
        // JSONDecoder rejects this body, so the test fails if the byte search is swapped for decoding (#401).
        let body = Data(#"not json {{ "alignmentModel":"gpu" ]] "algorithmVersion":3 trailing"#.utf8)

        XCTAssertEqual(AudioSyncRecordStamp(encodedRecord: body), AudioSyncRecordStamp(algorithmVersion: 3, alignmentModel: "gpu"))
    }

    func testStampOfARecordWithoutStampFieldsIsLegacy() {
        let legacy = Data(#"{"engine":"lyricsAlignment","lines":[]}"#.utf8)

        XCTAssertEqual(AudioSyncRecordStamp(encodedRecord: legacy), AudioSyncRecordStamp(algorithmVersion: 1, alignmentModel: nil))
    }

    func testNeedsRefreshComparesTheAlgorithmVersionAndTheModelInUse() {
        let cases: [(version: Int, model: String?, active: String?, expected: Bool)] = [
            (3, "gpu", "gpu", false),
            (3, "gpu", "neuralEngine", true),
            (3, nil, "neuralEngine", true),
            (3, "mms", "mms", false),
            (3, nil, nil, false),
            (3, "gpu", nil, false),
            (4, "neuralEngine", "neuralEngine", false),
            (2, "gpu", "gpu", true),
            (2, nil, nil, true),
            (1, nil, "neuralEngine", true),
        ]
        for testCase in cases {
            let stamp = AudioSyncRecordStamp(algorithmVersion: testCase.version, alignmentModel: testCase.model)
            let record = Self.record(algorithmVersion: testCase.version, alignmentModel: testCase.model)

            XCTAssertEqual(stamp.needsRefresh(activeModel: testCase.active), testCase.expected, "\(testCase)")
            XCTAssertEqual(record.needsRefresh(activeModel: testCase.active), testCase.expected, "record \(testCase)")
        }
    }

    func testSyncStatesClassifiesEachRecordAgainstTheModelInUse() throws {
        let cache = AudioSyncedLyricsCache(directory: tempDir)
        cache.save(Self.record(trackId: "gpu", alignmentModel: "gpu"))
        cache.save(Self.record(trackId: "neural", alignmentModel: "neuralEngine"))
        cache.save(Self.record(trackId: "older", algorithmVersion: 2, alignmentModel: "gpu"))
        let unreadableURL = cache.fileURL(forCacheKey: Self.key("unreadable"))
        try Data(#"{"algorithmVersion":3,"alignmentModel":"gpu"}"#.utf8).write(to: unreadableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadableURL.path)
        XCTAssertNil(try? Data(contentsOf: unreadableURL), "the record must be unreadable for this test to mean anything")

        XCTAssertEqual(cache.syncStates(activeModel: "gpu"), [
            Self.key("gpu"): .upToDate,
            Self.key("neural"): .outdated,
            Self.key("older"): .outdated,
            Self.key("unreadable"): .unreadable,
        ])
        XCTAssertEqual(cache.syncStates(activeModel: "neuralEngine"), [
            Self.key("gpu"): .outdated,
            Self.key("neural"): .upToDate,
            Self.key("older"): .outdated,
            Self.key("unreadable"): .unreadable,
        ])
    }

    func testSyncStatesStopsOnceItsTaskIsCancelled() async {
        let cache = AudioSyncedLyricsCache(directory: tempDir)
        for index in 0 ..< 20 {
            cache.save(Self.record(trackId: "track-\(index)"))
        }

        let cancelled = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return cache.syncStates(activeModel: nil).count
        }.value
        let finished = await Task.detached {
            cache.syncStates(activeModel: nil).count
        }.value

        XCTAssertEqual(cancelled, 0)
        XCTAssertEqual(finished, 20)
    }

    private static func key(_ trackId: String) -> String {
        AudioSyncedLyricsCache.cacheKey(forTrackId: trackId)
    }

    private static func record(
        trackId: String = "spotify:track:stamp",
        lines: [LyricLine] = [LyricLine(id: 0, timestamp: 1, text: "Line")],
        algorithmVersion: Int = AudioSyncedLyricsRecord.currentAlgorithmVersion,
        alignmentModel: String? = nil
    ) -> AudioSyncedLyricsRecord {
        AudioSyncedLyricsRecord(
            trackId: trackId,
            engine: .lyricsAlignment,
            syncedAt: Date(timeIntervalSince1970: 1),
            medianOffset: 0.1,
            alignedLineCount: 1,
            lines: lines,
            lockedLineIDs: [0],
            algorithmVersion: algorithmVersion,
            alignmentModel: alignmentModel
        )
    }

    /// Saves through the cache, so the bytes are the ones the app writes.
    private func savedBytes(of record: AudioSyncedLyricsRecord) throws -> Data {
        let cache = AudioSyncedLyricsCache(directory: tempDir)
        cache.save(record)
        return try Data(contentsOf: cache.fileURL(forCacheKey: Self.key(record.trackId)))
    }
}
