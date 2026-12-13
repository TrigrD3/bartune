import AppKit
import Combine
import Foundation

/// Whether the visualizer is listening to the player, and why not when it can't.
enum VisualizerAudioStatus: Equatable, Sendable {
    /// Animated, paused, or nothing to listen to.
    case off
    /// Listening, no sound heard yet.
    case waiting
    case live
    /// Listened for a while during playback and heard only silence: muted, or System Audio Recording is off.
    case noAudio
    /// macOS refused System Audio Recording.
    case denied
    case unavailable(String)

    /// A problem Settings keeps showing after listening stops, until the user changes something.
    var needsAttention: Bool {
        switch self {
        case .noAudio, .denied, .unavailable: return true
        case .off, .waiting, .live: return false
        }
    }
}

/// The callbacks a visualizer capture reports through; all run off the main thread.
struct VisualizerCaptureHandlers: Sendable {
    let onFrames: @Sendable ([VisualizerFrame]) -> Void
    /// Called once a pipeline first hears sound.
    let onFirstAudible: @Sendable () -> Void
    let onFailure: @Sendable (Error) -> Void
}

/// A source of analyzed player audio for the visualizer.
protocol VisualizerCapturing: AnyObject {
    @MainActor func start(targetBundleIds: Set<String>, handlers: VisualizerCaptureHandlers) async throws
    @MainActor func stop()
}

/// Listens to the player through the shared process tap and analyzes it on the tap's IO queue.
final class ProcessTapVisualizerCapture: VisualizerCapturing {
    private let hub: ProcessTapHub
    private let clientID = ProcessTapHub.makeClientID()

    init(hub: ProcessTapHub = .shared) {
        self.hub = hub
    }

    deinit {
        hub.detach(client: clientID)
    }

    @MainActor
    func start(targetBundleIds: Set<String>, handlers: VisualizerCaptureHandlers) async throws {
        try await hub.attach(
            client: clientID,
            targetBundleIds: targetBundleIds,
            makeSink: { format in VisualizerMeterSink(sampleRate: format.mSampleRate, handlers: handlers) },
            onFailure: handlers.onFailure
        )
    }

    @MainActor
    func stop() {
        hub.detach(client: clientID)
    }
}

/// The visualizer's consumer of one tap pipeline: mixes to mono at the tap's own rate and analyzes it.
final class VisualizerMeterSink: ProcessTapBufferSink, @unchecked Sendable {
    private let analyzer: VisualizerLevelAnalyzer
    private let handlers: VisualizerCaptureHandlers
    private var isRetired = false
    private var hasHeardAudio = false

    init?(sampleRate: Double, handlers: VisualizerCaptureHandlers) {
        guard let analyzer = VisualizerLevelAnalyzer(sampleRate: sampleRate) else { return nil }
        self.analyzer = analyzer
        self.handlers = handlers
    }

    func retire() {
        isRetired = true
    }

    func receive(_ buffer: ProcessTapAudioBuffer) {
        guard !isRetired, !buffer.channels.isEmpty else { return }
        let firstSampleUptime = ProcessInfo.processInfo.systemUptime - (buffer.captureDelay() ?? 0)
        let frames = analyzer.process(VisualizerLevelAnalyzer.monoMix(buffer.channels), firstSampleUptime: firstSampleUptime)
        guard !frames.isEmpty else { return }
        handlers.onFrames(frames)
        if !hasHeardAudio, frames.contains(where: \.isAudible) {
            hasHeardAudio = true
            handlers.onFirstAudible()
        }
    }
}

/// What decides whether the visualizer or menu bar pet listens to the player.
struct VisualizerCaptureConditions: Equatable {
    var motion: VisualizerMotion
    var showsVisualizer: Bool
    var animates: Bool
    var showsPet: Bool = false
    var lyricsShown: Bool
    var isPlaying: Bool
    var reduceMotion: Bool
    /// The current track's player, as Audio Sync taps it.
    var playerTargets: Set<String>

    /// The players to listen to; empty when neither the visualizer nor the pet has use for the audio.
    var captureTargets: Set<String> {
        let visualizerNeedsAudio = showsVisualizer && animates && lyricsShown
        guard motion == .reactsToMusic, visualizerNeedsAudio || showsPet, isPlaying, !reduceMotion else { return [] }
        return playerTargets
    }
}

/// Starts and stops the visualizer's listening as playback and settings change, and keeps
/// `LyricsState.visualizerAudioStatus` current. Captures run one at a time: a start finishes before the next
/// stop, so a late start can never outlive the capture that replaced it.
@MainActor
final class VisualizerAudioFeed {
    private let state: LyricsState
    private let capture: VisualizerCapturing
    private let reduceMotion: () -> Bool
    private let workspaceNotificationCenter: NotificationCenter
    private let noAudioTimeout: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var cancellables = Set<AnyCancellable>()

    private var desiredTargets: Set<String> = []
    private var appliedTargets: Set<String> = []
    /// Targets whose last start failed; not retried until the targets change.
    private var failedTargets: Set<String>?
    private var reconcileTask: Task<Void, Never>?
    /// Bumped on every start and stop, so callbacks and the silence check from an earlier capture do nothing.
    private var generation: UInt64 = 0

    init(
        state: LyricsState,
        capture: VisualizerCapturing,
        reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        noAudioTimeout: Duration = .seconds(4),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.state = state
        self.capture = capture
        self.reduceMotion = reduceMotion
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.noAudioTimeout = noAudioTimeout
        self.sleep = sleep
    }

    var conditions: VisualizerCaptureConditions {
        VisualizerCaptureConditions(
            motion: state.visualizerMotion,
            showsVisualizer: state.showEqualizer,
            animates: state.animateVisualizer,
            showsPet: state.showMenuBarPet,
            lyricsShown: state.isEnabled,
            isPlaying: state.isPlaying,
            reduceMotion: reduceMotion(),
            playerTargets: state.currentTrack.map(AudioSyncManager.targetBundleIdentifiers(for:)) ?? []
        )
    }

    func start() {
        cancellables.removeAll()
        let changes: [AnyPublisher<Void, Never>] = [
            state.$visualizerMotion.map { _ in () }.eraseToAnyPublisher(),
            state.$showEqualizer.map { _ in () }.eraseToAnyPublisher(),
            state.$animateVisualizer.map { _ in () }.eraseToAnyPublisher(),
            state.$showMenuBarPet.map { _ in () }.eraseToAnyPublisher(),
            state.$isEnabled.map { _ in () }.eraseToAnyPublisher(),
            state.$isPlaying.map { _ in () }.eraseToAnyPublisher(),
            state.$currentTrack.map { _ in () }.eraseToAnyPublisher(),
            workspaceNotificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
                .map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes)
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] in self?.evaluate() }
            .store(in: &cancellables)
        evaluate()
    }

    /// Re-reads the conditions and starts, moves or stops listening to match.
    func evaluate() {
        let targets = conditions.captureTargets
        if targets != desiredTargets {
            desiredTargets = targets
            failedTargets = nil
        }
        if targets.isEmpty, state.visualizerMotion == .animated || !state.visualizerAudioStatus.needsAttention {
            setStatus(.off)
        }
        reconcileWhenIdle()
    }

    /// Stops listening and stops following playback and settings.
    func stop() {
        cancellables.removeAll()
        desiredTargets = []
        failedTargets = nil
        reconcileWhenIdle()
    }

    private func reconcileWhenIdle() {
        guard reconcileTask == nil else { return }
        reconcileTask = Task {
            await reconcile()
            reconcileTask = nil
        }
    }

    /// Returns once listening matches the latest conditions, so tests need not poll.
    func settled() async {
        await reconcileTask?.value
    }

    /// Every write to a published property redraws the overlay, so writes that change nothing are skipped.
    private func setStatus(_ status: VisualizerAudioStatus) {
        guard state.visualizerAudioStatus != status else { return }
        state.visualizerAudioStatus = status
    }

    /// Every pass either returns or records the started or failed targets, so the loop never spins in place.
    private func reconcile() async {
        while desiredTargets != appliedTargets, desiredTargets != failedTargets {
            stopCapture()
            let targets = desiredTargets
            guard !targets.isEmpty else { return }
            if await startCapture(targets) {
                appliedTargets = targets
            } else {
                failedTargets = targets
            }
        }
    }

    /// Starts listening to `targets`; false when the capture could not start.
    private func startCapture(_ targets: Set<String>) async -> Bool {
        generation &+= 1
        let current = generation
        setStatus(.waiting)
        do {
            try await capture.start(targetBundleIds: targets, handlers: makeHandlers(generation: current))
            armNoAudioWatchdog(generation: current)
            return true
        } catch {
            report(error)
            return false
        }
    }

    private func stopCapture() {
        guard !appliedTargets.isEmpty else { return }
        generation &+= 1
        capture.stop()
        appliedTargets = []
        state.visualizerLevels.reset()
    }

    private func makeHandlers(generation current: UInt64) -> VisualizerCaptureHandlers {
        let store = state.visualizerLevels
        return VisualizerCaptureHandlers(
            onFrames: { frames in store.append(frames) },
            onFirstAudible: { [weak self] in
                Task { @MainActor in self?.heardAudio(generation: current) }
            },
            onFailure: { [weak self] error in
                Task { @MainActor in self?.captureFailed(error, generation: current) }
            }
        )
    }

    private func heardAudio(generation current: UInt64) {
        guard generation == current else { return }
        setStatus(.live)
        if state.systemAudioCapturePermission != .granted {
            state.systemAudioCapturePermission = .granted
        }
    }

    private func captureFailed(_ error: Error, generation current: UInt64) {
        guard generation == current else { return }
        generation &+= 1
        appliedTargets = []
        failedTargets = desiredTargets
        report(error)
    }

    private func report(_ error: Error) {
        if let tapError = error as? ProcessTapCaptureError, tapError.isPermissionError {
            state.systemAudioCapturePermission = .denied
            setStatus(.denied)
        } else {
            setStatus(.unavailable(error.localizedDescription))
        }
    }

    /// Falls back to the Animated loop when a capture hears nothing for `noAudioTimeout`.
    private func armNoAudioWatchdog(generation current: UInt64) {
        let timeout = noAudioTimeout
        let sleep = sleep
        Task { [weak self] in
            do {
                try await sleep(timeout)
            } catch {
                return
            }
            guard let self, self.generation == current, self.state.visualizerAudioStatus == .waiting else { return }
            self.setStatus(.noAudio)
        }
    }
}
