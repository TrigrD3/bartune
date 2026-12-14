@testable import BarTune
import XCTest

final class DebugPlaybackFixtureTests: XCTestCase {
    private var tempDir: URL!

    private let fixture = DebugPlaybackFixture(
        title: "Fixture Title",
        artist: "Fixture Artist",
        album: "Fixture Album",
        duration: 90,
        position: 30,
        lrc: "[00:01.00]First fixture line\n[00:04.50]Second fixture line"
    )

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneFixtureTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testDecodesFixtureFileFromEnvironment() throws {
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let url = tempDir.appendingPathComponent("fixture.json")
        try Data(#"{"title":"Decoded","artist":"Someone","duration":200,"lrc":"[00:02.00]Hi"}"#.utf8).write(to: url)

        let decoded = try XCTUnwrap(DebugPlaybackFixture.fromEnvironment([DebugPlaybackFixture.environmentKey: url.path]))

        XCTAssertEqual(decoded.title, "Decoded")
        XCTAssertEqual(decoded.duration, 200)
        XCTAssertNil(decoded.position)
        XCTAssertNil(DebugPlaybackFixture.fromEnvironment([:]))
    }

    func testPositionAdvancesAndLoopsAtDuration() {
        let parts = fixture.pollResult(elapsed: 70).components(separatedBy: "\u{1F}")

        XCTAssertEqual(Double(parts[7]) ?? -1, 10, accuracy: 0.001)
    }

    @MainActor
    func testMonitorReportsFixtureTrackPlayingInSpotify() async {
        let monitor = SpotifyMonitor(dependencies: fixture.monitorDependencies())
        let published = expectation(description: "fixture snapshot")
        var snapshot: PlaybackSnapshot?
        monitor.onUpdate = { update in
            guard snapshot == nil, update.track != nil else { return }
            snapshot = update
            published.fulfill()
        }

        monitor.start()
        await fulfillment(of: [published], timeout: 2.0)
        monitor.stop()

        XCTAssertEqual(snapshot?.isPlaying, true)
        XCTAssertEqual(snapshot?.track?.id, DebugPlaybackFixture.trackId)
        XCTAssertEqual(snapshot?.track?.title, "Fixture Title")
        XCTAssertEqual(snapshot?.track?.artist, "Fixture Artist")
        XCTAssertEqual(snapshot?.track?.duration ?? 0, 90, accuracy: 0.001)
        XCTAssertEqual(snapshot?.position ?? 0, 30, accuracy: 1)
    }

    func testPlayPauseFreezesPositionAndResumesWhereItStopped() {
        let transport = FixtureTransport()
        XCTAssertEqual(transport.played(at: 4).seconds, 4)
        XCTAssertTrue(transport.played(at: 4).isPlaying)

        transport.togglePlayPause(at: 5)
        XCTAssertEqual(transport.played(at: 9).seconds, 5)
        XCTAssertFalse(transport.played(at: 9).isPlaying)
        XCTAssertEqual(fixture.pollResult(elapsed: 5, isPlaying: false).components(separatedBy: "\u{1F}")[1], "paused")

        transport.togglePlayPause(at: 10)
        XCTAssertEqual(transport.played(at: 12).seconds, 7)
        XCTAssertTrue(transport.played(at: 12).isPlaying)
    }

    @MainActor
    func testMonitorPausesTheFixtureOnPlayPause() async {
        let monitor = SpotifyMonitor(dependencies: fixture.monitorDependencies())
        var latest: PlaybackSnapshot?
        monitor.onUpdate = { latest = $0 }
        monitor.start()
        await waitUntil { latest?.isPlaying == true }

        monitor.sendCommand(.playPause, expectedTrackId: DebugPlaybackFixture.trackId)
        await waitUntil { latest?.isPlaying == false }
        monitor.sendCommand(.playPause, expectedTrackId: DebugPlaybackFixture.trackId)
        await waitUntil { latest?.isPlaying == true }
        monitor.stop()
    }

    func testSeededLyricsLoadWithoutNetwork() async {
        let cache = LyricsDiskCache(directory: tempDir, maxEntries: 10)
        fixture.seedLyrics(into: cache)
        let fetcher = LyricsFetcher(diskCache: cache) { request in
            XCTFail("fixture lyrics must not hit the network: \(request.url?.absoluteString ?? "")")
            throw URLError(.notConnectedToInternet)
        }
        let track = TrackInfo(
            id: DebugPlaybackFixture.trackId,
            title: "Fixture Title",
            artist: "Fixture Artist",
            album: "Fixture Album",
            duration: 90,
            artworkURL: nil
        )

        let lines = await fetcher.lookupLyrics(for: track)

        XCTAssertEqual(lines?.map(\.text), ["First fixture line", "Second fixture line"])
    }
}
