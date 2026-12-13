@testable import BarTune
import CoreAudio
import Foundation
import XCTest

final class ProcessTapHubTests: XCTestCase {
    private let spotify = AudioProcessSnapshot(objectID: 42, pid: 1000, bundleIdentifier: "com.spotify.client")
    private let music = AudioProcessSnapshot(objectID: 43, pid: 1001, bundleIdentifier: "com.apple.Music")

    private func makeBackend(
        processes: [AudioProcessSnapshot]? = nil,
        running: Set<String> = ["com.spotify.client", "com.apple.Music"]
    ) -> MockProcessTapBackend {
        MockProcessTapBackend(processes: processes ?? [spotify, music], runningBundles: running)
    }

    private func makeHub(_ backend: MockProcessTapBackend) -> ProcessTapHub {
        ProcessTapHub(backend: backend, rebuildDebounceSeconds: 0, excludedPID: 99999)
    }

    private func buffer(_ value: Float = 0.3) -> ProcessTapAudioBuffer {
        let samples = [Float](repeating: value, count: 480)
        return ProcessTapAudioBuffer(channels: [samples, samples], hostTimeNanos: nil)
    }

    @MainActor
    func testConsumersOfOnePlayerShareOneTapAndBothReceiveItsBuffers() async throws {
        let backend = makeBackend()
        let hub = makeHub(backend)
        let first = RecordingSinkFactory()
        let second = RecordingSinkFactory()

        try await hub.attach(client: 1, targetBundleIds: ["com.spotify.client"], makeSink: first.make, onFailure: nil)
        try await hub.attach(client: 2, targetBundleIds: ["com.spotify.client"], makeSink: second.make, onFailure: nil)

        XCTAssertEqual(backend.snapshot.createdTapProcessIDs, [[42]])
        XCTAssertEqual(backend.snapshot.createdAggregateCount, 1)
        XCTAssertEqual(backend.snapshot.startedIOProcCount, 1)
        XCTAssertEqual(second.formats.map(\.mSampleRate), [48000])

        backend.emitBuffer(buffer())
        await waitUntil { first.latest?.receivedCount == 1 && second.latest?.receivedCount == 1 }
    }

    @MainActor
    func testDetachingOneConsumerKeepsTheTapForTheOtherUntilTheLastLeaves() async throws {
        let backend = makeBackend()
        let hub = makeHub(backend)
        let first = RecordingSinkFactory()
        let second = RecordingSinkFactory()
        try await hub.attach(client: 1, targetBundleIds: ["com.spotify.client"], makeSink: first.make, onFailure: nil)
        try await hub.attach(client: 2, targetBundleIds: ["com.spotify.client"], makeSink: second.make, onFailure: nil)

        hub.detach(client: 1)
        await waitUntil { first.latest?.isRetired == true }
        XCTAssertEqual(backend.snapshot.activeTapIDs.count, 1)
        XCTAssertEqual(backend.snapshot.activeIOProcCount, 1)

        backend.emitBuffer(buffer())
        await waitUntil { second.latest?.receivedCount == 1 }
        XCTAssertEqual(first.latest?.receivedCount, 0)

        let teardown = expectation(description: "The last consumer's departure destroys the tap")
        backend.fulfill(teardown, on: .tapDestroyed)
        hub.detach(client: 2)
        await fulfillment(of: [teardown], timeout: 2)
        XCTAssertTrue(backend.snapshot.activeAggregateIDs.isEmpty)
        XCTAssertEqual(backend.snapshot.activeIOProcCount, 0)
        XCTAssertEqual(second.latest?.isRetired, true)
    }

    @MainActor
    func testAttachingWithNoTargetsThrowsUnresolvedPlayerAndKeepsTheClientsTap() async throws {
        let backend = makeBackend()
        let hub = makeHub(backend)
        let first = RecordingSinkFactory()
        try await hub.attach(client: 1, targetBundleIds: ["com.spotify.client"], makeSink: first.make, onFailure: nil)
        do {
            try await hub.attach(client: 1, targetBundleIds: [], makeSink: RecordingSinkFactory().make, onFailure: nil)
            XCTFail("Expected unresolvedPlayer")
        } catch {
            XCTAssertEqual(error as? SystemAudioCaptureError, .unresolvedPlayer)
        }
        XCTAssertEqual(backend.snapshot.activeTapIDs.count, 1)
        backend.emitBuffer(buffer())
        await waitUntil { first.latest?.receivedCount == 1 }
    }

    @MainActor
    func testJoiningATapWaitingForTheStreamChecksThatThePlayerStillRuns() async throws {
        let backend = makeBackend(processes: [], running: ["com.spotify.client"])
        let hub = makeHub(backend)
        let first = RecordingSinkFactory()
        try await hub.attach(client: 1, targetBundleIds: ["com.spotify.client"], makeSink: first.make, onFailure: nil)

        backend.setRunningBundles([])
        do {
            try await hub.attach(client: 2, targetBundleIds: ["com.spotify.client"], makeSink: RecordingSinkFactory().make, onFailure: nil)
            XCTFail("Expected unresolvedPlayer once the player quit")
        } catch {
            XCTAssertEqual(error as? SystemAudioCaptureError, .unresolvedPlayer)
        }

        // The first consumer stays armed and gets the stream once the player opens one.
        let started = expectation(description: "Pipeline starts for the armed consumer")
        backend.fulfill(started, on: .ioProcStarted)
        backend.setProcesses([spotify])
        backend.fireProcessListChanged()
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(first.formats.count, 1)
    }

    @MainActor
    func testJoiningATapWaitingForTheStreamSucceedsWhileThePlayerRuns() async throws {
        let backend = makeBackend(processes: [], running: ["com.spotify.client"])
        let hub = makeHub(backend)
        let first = RecordingSinkFactory()
        let second = RecordingSinkFactory()
        try await hub.attach(client: 1, targetBundleIds: ["com.spotify.client"], makeSink: first.make, onFailure: nil)
        try await hub.attach(client: 2, targetBundleIds: ["com.spotify.client"], makeSink: second.make, onFailure: nil)
        XCTAssertTrue(second.formats.isEmpty)

        let started = expectation(description: "Pipeline starts for both consumers")
        backend.fulfill(started, on: .ioProcStarted)
        backend.setProcesses([spotify])
        backend.fireProcessListChanged()
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(first.formats.count, 1)
        XCTAssertEqual(second.formats.count, 1)
    }

    @MainActor
    func testAJoinerWhoseSinkCannotHandleTheFormatFailsAloneLeavingTheTapRunning() async throws {
        let backend = makeBackend()
        let hub = makeHub(backend)
        let first = RecordingSinkFactory()
        try await hub.attach(client: 1, targetBundleIds: ["com.spotify.client"], makeSink: first.make, onFailure: nil)

        do {
            try await hub.attach(client: 2, targetBundleIds: ["com.spotify.client"], makeSink: { _ in nil }, onFailure: nil)
            XCTFail("Expected invalidStreamFormat")
        } catch {
            XCTAssertEqual(error as? ProcessTapCaptureError, .invalidStreamFormat)
        }

        backend.emitBuffer(buffer())
        await waitUntil { first.latest?.receivedCount == 1 }
        XCTAssertEqual(backend.snapshot.activeTapIDs.count, 1)
    }

    @MainActor
    func testRebuildGivesEveryConsumerAFreshSinkAndRetiresTheOldOnes() async throws {
        let backend = makeBackend()
        let hub = makeHub(backend)
        let first = RecordingSinkFactory()
        let second = RecordingSinkFactory()
        try await hub.attach(client: 1, targetBundleIds: ["com.spotify.client"], makeSink: first.make, onFailure: nil)
        try await hub.attach(client: 2, targetBundleIds: ["com.spotify.client"], makeSink: second.make, onFailure: nil)

        let rebuilt = expectation(description: "Route change rebuilds the shared pipeline")
        backend.fulfill(rebuilt, on: .ioProcStarted)
        backend.fireDefaultOutputChanged()
        await fulfillment(of: [rebuilt], timeout: 2)

        await waitUntil { first.sinks.first?.isRetired == true && second.sinks.first?.isRetired == true }
        XCTAssertEqual(first.sinks.count, 2)
        XCTAssertEqual(second.sinks.count, 2)
        XCTAssertEqual(backend.snapshot.createdTapProcessIDs.count, 2)

        backend.emitBuffer(buffer())
        await waitUntil { first.latest?.receivedCount == 1 && second.latest?.receivedCount == 1 }
    }

    @MainActor
    func testRebuildFailureNotifiesEveryConsumerAndALaterAttachStartsAFreshTap() async throws {
        let backend = makeBackend()
        let hub = makeHub(backend)
        let failures = FailureCounter()
        let failure = ProcessTapCaptureError.aggregateDeviceCreationFailed(-1)
        try await hub.attach(
            client: 1,
            targetBundleIds: ["com.spotify.client"],
            makeSink: RecordingSinkFactory().make,
            onFailure: { _ in failures.record(1) }
        )
        try await hub.attach(
            client: 2,
            targetBundleIds: ["com.spotify.client"],
            makeSink: RecordingSinkFactory().make,
            onFailure: { _ in failures.record(2) }
        )

        backend.configure { $0.failAggregateWith = failure }
        backend.fireDefaultOutputChanged()
        await waitUntil { failures.clients == [1, 2] }
        XCTAssertTrue(backend.snapshot.activeTapIDs.isEmpty)
        XCTAssertEqual(backend.snapshot.activeIOProcCount, 0)

        backend.configure { $0.failAggregateWith = nil }
        let fresh = RecordingSinkFactory()
        try await hub.attach(client: 2, targetBundleIds: ["com.spotify.client"], makeSink: fresh.make, onFailure: nil)
        XCTAssertEqual(fresh.formats.count, 1)
        XCTAssertEqual(backend.snapshot.activeTapIDs.count, 1)
    }

    @MainActor
    func testDifferentPlayersGetSeparateTapsAndMovingAClientLeavesTheOldPlayer() async throws {
        let backend = makeBackend()
        let hub = makeHub(backend)
        try await hub.attach(client: 1, targetBundleIds: ["com.spotify.client"], makeSink: RecordingSinkFactory().make, onFailure: nil)
        try await hub.attach(client: 2, targetBundleIds: ["com.apple.Music"], makeSink: RecordingSinkFactory().make, onFailure: nil)
        XCTAssertEqual(backend.snapshot.createdTapProcessIDs, [[42], [43]])
        XCTAssertEqual(backend.snapshot.activeTapIDs.count, 2)

        let teardown = expectation(description: "Moving the last Spotify consumer destroys the Spotify tap")
        backend.fulfill(teardown, on: .tapDestroyed)
        try await hub.attach(client: 1, targetBundleIds: ["com.apple.Music"], makeSink: RecordingSinkFactory().make, onFailure: nil)
        await fulfillment(of: [teardown], timeout: 2)
        XCTAssertEqual(backend.snapshot.activeTapIDs.count, 1)
        XCTAssertEqual(backend.snapshot.createdTapProcessIDs.count, 2)
    }

    @MainActor
    func testAudioSyncJoiningARunningTapStartsANewSpanAndItsStopKeepsTheTap() async throws {
        let backend = makeBackend()
        let hub = makeHub(backend)
        let meter = RecordingSinkFactory()
        let meterClient = ProcessTapHub.makeClientID()
        try await hub.attach(client: meterClient, targetBundleIds: ["com.spotify.client"], makeSink: meter.make, onFailure: nil)

        let capture = ProcessTapAudioCapture(hub: hub)
        let batches = CapturedBatches()
        capture.onAudioSamples = { batches.append($0) }
        try await capture.start(targetBundleIds: ["com.spotify.client"], sampleRate: 16000)
        XCTAssertEqual(backend.snapshot.createdTapProcessIDs.count, 1)

        let samples = [Float](repeating: 0.4, count: 12000)
        backend.emitBuffer(ProcessTapAudioBuffer(channels: [samples, samples], hostTimeNanos: nil))
        await waitUntil { batches.first != nil }
        XCTAssertEqual(batches.first?.startsNewSpan, true)

        capture.stop()
        // Attaching runs after the queued detach on the hub's serial queues, so the next buffer cannot reach Audio Sync.
        try await hub.attach(
            client: ProcessTapHub.makeClientID(),
            targetBundleIds: ["com.spotify.client"],
            makeSink: RecordingSinkFactory().make,
            onFailure: nil
        )
        backend.emitBuffer(ProcessTapAudioBuffer(channels: [samples, samples], hostTimeNanos: nil))
        await waitUntil { meter.latest?.receivedCount == 2 }
        XCTAssertEqual(backend.snapshot.activeTapIDs.count, 1)
        XCTAssertEqual(batches.count, 1)
    }
}

private final class RecordingTapSink: ProcessTapBufferSink, @unchecked Sendable {
    private let lock = NSLock()
    private var received = 0
    private var retired = false

    var receivedCount: Int { lock.withLock { received } }
    var isRetired: Bool { lock.withLock { retired } }

    func receive(_: ProcessTapAudioBuffer) {
        lock.withLock { received += 1 }
    }

    func retire() {
        lock.withLock { retired = true }
    }
}

private final class RecordingSinkFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [(format: AudioStreamBasicDescription, sink: RecordingTapSink)] = []

    var formats: [AudioStreamBasicDescription] { lock.withLock { made.map(\.format) } }
    var sinks: [RecordingTapSink] { lock.withLock { made.map(\.sink) } }
    var latest: RecordingTapSink? { lock.withLock { made.last?.sink } }

    var make: ProcessTapHub.SinkFactory {
        { [self] format in
            let sink = RecordingTapSink()
            lock.withLock { made.append((format, sink)) }
            return sink
        }
    }
}

private final class FailureCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var failed: [Int] = []

    var clients: [Int] { lock.withLock { failed.sorted() } }

    func record(_ client: Int) {
        lock.withLock { failed.append(client) }
    }
}

private final class CapturedBatches: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [CapturedAudio] = []

    var first: CapturedAudio? { lock.withLock { batches.first } }
    var count: Int { lock.withLock { batches.count } }

    func append(_ batch: CapturedAudio) {
        lock.withLock { batches.append(batch) }
    }
}
