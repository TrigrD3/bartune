import Foundation
import AppKit

private final class CompiledScriptBox: @unchecked Sendable {
    let source: String
    private var script: NSAppleScript?

    init(source: String) {
        self.source = source
    }

    func execute() -> String? {
        if script == nil {
            script = NSAppleScript(source: source)
        }
        var error: NSDictionary?
        let result = script?.executeAndReturnError(&error)
        return (error == nil) ? result?.stringValue : nil
    }
}

struct RunningAppSnapshot: Sendable, Equatable {
    let processIdentifier: pid_t
    let isTerminated: Bool
}

final class RunningBundleIdsCache: @unchecked Sendable {
    private let lock = NSLock()
    private var bundleIds: Set<String>
    private var observers: [NSObjectProtocol] = []
    private let remainingInstancesForBundleId: @Sendable (String) -> [RunningAppSnapshot]

    init(
        initialBundleIds: Set<String>? = nil,
        observeWorkspace: Bool = true,
        remainingInstancesForBundleId: @escaping @Sendable (String) -> [RunningAppSnapshot] = { bundleId in
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).map {
                RunningAppSnapshot(processIdentifier: $0.processIdentifier, isTerminated: $0.isTerminated)
            }
        }
    ) {
        self.remainingInstancesForBundleId = remainingInstancesForBundleId
        self.bundleIds = initialBundleIds ?? []
        if observeWorkspace {
            let nc = NSWorkspace.shared.notificationCenter
            observers.append(nc.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let self,
                      let bundleId = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier else {
                    return
                }
                self.handleDidLaunch(bundleId: bundleId)
            })
            observers.append(nc.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let self,
                      let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bundleId = app.bundleIdentifier else {
                    return
                }
                self.handleDidTerminate(bundleId: bundleId, processIdentifier: app.processIdentifier)
            })
        }
        if initialBundleIds == nil {
            let snapshot = Set(
                NSWorkspace.shared.runningApplications
                    .filter { !$0.isTerminated }
                    .compactMap(\.bundleIdentifier)
            )
            lock.withLock {
                bundleIds.formUnion(snapshot)
            }
        }
    }

    deinit {
        let nc = NSWorkspace.shared.notificationCenter
        for observer in observers {
            nc.removeObserver(observer)
        }
    }

    func handleDidLaunch(bundleId: String) {
        lock.withLock {
            _ = bundleIds.insert(bundleId)
        }
    }

    func handleDidTerminate(bundleId: String, processIdentifier: pid_t) {
        let remaining = remainingInstancesForBundleId(bundleId)
        let hasOtherLiveInstance = remaining.contains {
            !$0.isTerminated && $0.processIdentifier != processIdentifier
        }
        lock.withLock {
            if !hasOtherLiveInstance {
                _ = bundleIds.remove(bundleId)
            }
        }
    }

    func current() -> Set<String> {
        lock.withLock { bundleIds }
    }
}

enum PlaybackCommand: Sendable, Equatable {
    case playPause
    case nextTrack
    case previousTrack
    case seek(Double)
}

struct PlaybackSnapshot {
    let isRunning: Bool
    let isPlaying: Bool
    let track: TrackInfo?
    let position: Double
    var playbackRate: Double = 1.0
    var sampledAt: PlaybackClock.Instant?
    var roundTrip: TimeInterval?

    func position(after elapsed: TimeInterval) -> Double {
        guard isPlaying else { return position }
        let clampedElapsed = min(max(0, elapsed), SpotifyMonitor.maxInterpolationStaleness)
        let advanced = position + clampedElapsed * playbackRate
        if let duration = track?.duration, duration.isFinite, duration > 0 {
            return min(advanced, max(position, duration))
        }
        return advanced
    }
}

final class NativePlayerPoller: @unchecked Sendable {
    private final class WorkerSlot {
        let bundleId: String
        let generation: UInt64
        let queue: DispatchQueue
        var inFlight = false

        init(bundleId: String, generation: UInt64) {
            self.bundleId = bundleId
            self.generation = generation
            self.queue = DispatchQueue(label: "com.arya.bartune.applescript.\(bundleId).\(generation)", qos: .utility)
        }
    }

    private final class PollAttempt: @unchecked Sendable {
        let bundleId: String
        let generation: UInt64
        let script: CompiledScriptBox
        let queue: DispatchQueue
        let consentDone = DispatchSemaphore(value: 0)
        let scriptDone = DispatchSemaphore(value: 0)
        let consent = AttemptConsent()
        let scriptState = AttemptConsent()
        var raw: String?

        init(bundleId: String, generation: UInt64, script: CompiledScriptBox, queue: DispatchQueue) {
            self.bundleId = bundleId
            self.generation = generation
            self.script = script
            self.queue = queue
        }
    }

    private final class AttemptConsent: @unchecked Sendable {
        private enum Outcome {
            case allowed
            case denied
        }

        private let lock = NSLock()
        private var outcome: Outcome?
        private var timedOut = false

        func store(allowed: Bool) -> Bool {
            lock.withLock {
                outcome = allowed ? .allowed : .denied
                return timedOut
            }
        }

        func takeOrMarkTimedOut() -> Bool {
            lock.withLock {
                if let outcome {
                    return outcome == .allowed
                }
                timedOut = true
                return false
            }
        }

        func isAllowed() -> Bool {
            lock.withLock { outcome == .allowed }
        }
    }

    nonisolated static let maxNativeScriptQuestions = 9
    nonisolated static let defaultScriptTimeout: TimeInterval = TimeInterval(
        (maxNativeScriptQuestions + 1) * SpotifyMonitor.appleScriptTimeoutSeconds
    )

    private let players: [(bundleId: String, script: CompiledScriptBox)]
    private let ensureConsent: @Sendable (String) -> Bool
    private let scriptRunner: (@Sendable (String) -> String?)?
    private let waitTimeout: TimeInterval
    private let scriptTimeout: TimeInterval
    private let lock = NSLock()
    private var slots: [String: WorkerSlot] = [:]
    private var nextGeneration: UInt64 = 0
    private var recoveryHandler: (@Sendable (String) -> Void)?

    init(
        playerBlocks: [(bundleId: String, block: String)],
        ensureConsent: @escaping @Sendable (String) -> Bool = { _ in true },
        scriptRunner: (@Sendable (String) -> String?)? = nil,
        waitTimeout: TimeInterval = TimeInterval(SpotifyMonitor.appleScriptTimeoutSeconds) + 0.5,
        scriptTimeout: TimeInterval = defaultScriptTimeout
    ) {
        self.players = playerBlocks.map {
            (bundleId: $0.bundleId, script: CompiledScriptBox(source: SpotifyMonitor.nativePlayerScriptSource(playerBlocks: [$0.block])))
        }
        self.ensureConsent = ensureConsent
        self.scriptRunner = scriptRunner
        self.waitTimeout = max(0, waitTimeout)
        self.scriptTimeout = max(0, scriptTimeout)
    }

    func setRecoveryHandler(_ handler: @escaping @Sendable (String) -> Void) {
        lock.withLock {
            recoveryHandler = handler
        }
    }

    func reset(bundleId: String) {
        lock.withLock {
            _ = slots.removeValue(forKey: bundleId)
        }
    }

    func poll(runningBundleIds: Set<String>) -> String {
        let ensureConsent = self.ensureConsent
        let scriptRunner = self.scriptRunner

        for player in players where runningBundleIds.contains(player.bundleId) {
            let attempt: PollAttempt? = lock.withLock {
                let slot: WorkerSlot
                if let existing = slots[player.bundleId] {
                    slot = existing
                } else {
                    nextGeneration &+= 1
                    slot = WorkerSlot(bundleId: player.bundleId, generation: nextGeneration)
                    slots[player.bundleId] = slot
                }
                guard !slot.inFlight else { return nil }
                slot.inFlight = true
                return PollAttempt(
                    bundleId: player.bundleId,
                    generation: slot.generation,
                    script: player.script,
                    queue: slot.queue
                )
            }
            guard let attempt else { continue }

            attempt.queue.async { [weak self] in
                let allowed = ensureConsent(attempt.bundleId)
                let consentTimedOut = attempt.consent.store(allowed: allowed)
                attempt.consentDone.signal()
                let raw: String? = if allowed {
                    if let scriptRunner {
                        scriptRunner(attempt.script.source)
                    } else {
                        attempt.script.execute()
                    }
                } else {
                    "IDLE"
                }
                attempt.raw = raw
                let scriptTimedOut = attempt.scriptState.store(allowed: true)
                attempt.scriptDone.signal()
                guard let self else { return }
                let handler = self.complete(
                    attempt: attempt,
                    shouldNotifyRecovery: consentTimedOut || scriptTimedOut
                )
                handler?(attempt.bundleId)
            }

            let deadline = DispatchTime.now() + waitTimeout
            let allowed: Bool = if attempt.consentDone.wait(timeout: deadline) == .success {
                attempt.consent.isAllowed()
            } else {
                attempt.consent.takeOrMarkTimedOut()
            }
            guard allowed else { continue }

            let scriptDeadline = DispatchTime.now() + scriptTimeout
            let scriptFinished: Bool = if attempt.scriptDone.wait(timeout: scriptDeadline) == .success {
                attempt.scriptState.isAllowed()
            } else {
                attempt.scriptState.takeOrMarkTimedOut()
            }
            guard scriptFinished else { continue }

            if let raw = attempt.raw, raw != "IDLE" {
                return raw
            }
        }
        return "IDLE"
    }

    private func complete(attempt: PollAttempt, shouldNotifyRecovery: Bool) -> (@Sendable (String) -> Void)? {
        lock.withLock {
            guard let slot = slots[attempt.bundleId], slot.generation == attempt.generation else {
                return nil
            }
            slot.inFlight = false
            return shouldNotifyRecovery ? recoveryHandler : nil
        }
    }
}

@MainActor
final class SpotifyMonitor {
    nonisolated static let appleScriptTimeoutSeconds: Int = 2
    nonisolated static let maxInterpolationStaleness: TimeInterval = 10.0
    nonisolated static let stalledPositionTolerance: Double = 0.05
    nonisolated static let stalledPositionMinDuration: TimeInterval = 5.0
    nonisolated static let stalledPositionMinPolls: Int = 2

    private struct StalledPositionTracker {
        let trackId: String
        let position: Double
        let firstObservedAt: PlaybackClock.Instant
        var unchangedPollCount: Int
    }

    private struct PollResult {
        let raw: String?
        let nativeSampledAt: PlaybackClock.Instant
        let nativeRoundTrip: TimeInterval
        let browserSnapshot: PlaybackSnapshot?
        let browserSampledAt: PlaybackClock.Instant
        let browserRoundTrip: TimeInterval?
        let browserPollGeneration: UInt64
        let requestPlayerGenerations: [String: UInt64]
        let earlyNativeIdlePublished: Bool
        let didProbeBrowser: Bool
    }

    private enum BrowserPollOutcome {
        case accepted(PlaybackSnapshot, sampledAt: PlaybackClock.Instant)
        case expired
        case none
    }

    struct Dependencies: Sendable {
        var runningBundleIds: @Sendable () -> Set<String>
        var executeNativeScript: @Sendable () -> String?
        var pollBrowser: @Sendable (Set<String>, Bool) -> PlaybackSnapshot?
        var executeTransportScript: @Sendable (String) -> Void
        var executeBrowserCommand: @Sendable (PlaybackCommand, Set<String>, String?) -> Void = { _, _, _ in }
        var resetNativePlayer: @Sendable (String) -> Void = { _ in }
        var setNativePlayerRecoveryHandler: (@Sendable (@escaping @Sendable (String) -> Void) -> Void)?
        var now: @Sendable () -> PlaybackClock.Instant = { PlaybackClock.now() }
        var observeSystemNotifications: Bool = true

        static func live(
            automationConsent: AutomationConsentGate = AutomationConsentGate(),
            runningBundleIds: (@Sendable () -> Set<String>)? = nil,
            scriptRunner: (@Sendable (String) -> String?)? = nil,
            nativePollTimeout: TimeInterval = TimeInterval(SpotifyMonitor.appleScriptTimeoutSeconds) + 0.5
        ) -> Dependencies {
            let consentGate = automationConsent
            let poller = NativePlayerPoller(
                playerBlocks: SpotifyMonitor.nativePlayerBlocks,
                ensureConsent: { bundleId in consentGate.ensureConsent(bundleId: bundleId) },
                scriptRunner: scriptRunner,
                waitTimeout: nativePollTimeout
            )
            let browserMonitor = BrowserMediaMonitor(automationConsent: consentGate)
            let bundleIdsCache = RunningBundleIdsCache()
            let currentRunningBundleIds: @Sendable () -> Set<String> = {
                runningBundleIds?() ?? bundleIdsCache.current()
            }
            return Dependencies(
                runningBundleIds: {
                    currentRunningBundleIds()
                },
                executeNativeScript: {
                    poller.poll(runningBundleIds: currentRunningBundleIds())
                },
                pollBrowser: { runningBundleIds, includeYouTubeVideos in
                    browserMonitor.poll(runningBundleIds: runningBundleIds, includeYouTubeVideos: includeYouTubeVideos)
                },
                executeTransportScript: { source in
                    let timedSource = "with timeout of \(SpotifyMonitor.appleScriptTimeoutSeconds) seconds\n\(source)\nend timeout"
                    if let script = NSAppleScript(source: timedSource) {
                        var error: NSDictionary?
                        script.executeAndReturnError(&error)
                    }
                },
                executeBrowserCommand: { command, runningBundleIds, expectedTrackId in
                    browserMonitor.sendCommand(command, runningBundleIds: runningBundleIds, expectedTrackId: expectedTrackId)
                },
                resetNativePlayer: { bundleId in
                    consentGate.reset(bundleId: bundleId)
                    poller.reset(bundleId: bundleId)
                },
                setNativePlayerRecoveryHandler: { handler in
                    poller.setRecoveryHandler(handler)
                }
            )
        }
    }

    var onUpdate: ((PlaybackSnapshot) -> Void)?
    var nextLineBoundaryInterval: (() -> TimeInterval?)?

    private let dependencies: Dependencies
    private var pollTimer: Timer?
    private(set) var interpolationTimer: Timer?
    private var lastSnapshot: PlaybackSnapshot?
    private var lastPollInstant: PlaybackClock.Instant
    private var lowCPUMode: Bool = true
    private var browserMusicEnabled: Bool = true
    private var browserYouTubeVideosEnabled: Bool = false
    private var isStarted: Bool = false
    private var browserPollGeneration: UInt64 = 0
    private var playerGenerations: [String: UInt64] = [:]
    private var pollSequence: UInt64 = 0
    private var activePollToken: UInt64?
    private var publishedEarlyIdleForToken: UInt64?
    private var needsFollowUpPoll: Bool = false
    private var lastNativeTrackId: String?
    private var lastTrackWasBrowser: Bool = false
    private var lastBrowserTrackId: String?
    private var consecutiveIdlePolls: Int = 0
    private var stalledPositionTracker: StalledPositionTracker?
    private let scriptQueue = DispatchQueue(label: "com.arya.bartune.applescript", qos: .utility)
    private var transportQueues: [String: DispatchQueue] = [:]

    var isPolling: Bool { activePollToken != nil }

    private var spotifyObserver: NSObjectProtocol?
    private var musicObserver: NSObjectProtocol?
    private var workspaceTerminateObserver: NSObjectProtocol?

    private nonisolated static let spotifyBlock = """
    if application "Spotify" is running then
        tell application "Spotify"
            set pState to player state as string
            if pState is "playing" then
                set tId to "spotify:" & (id of current track as string)
                set tName to name of current track as string
                set tArtist to artist of current track as string
                set tAlbum to album of current track as string
                set tDur to duration of current track as string
                set tPos to player position as string
                set tArt to ""
                try
                    set tArt to artwork url of current track as string
                end try
                return "SPOTIFY" & sep & pState & sep & tId & sep & tName & sep & tArtist & sep & tAlbum & sep & tDur & sep & tPos & sep & tArt
            end if
        end tell
    end if
    """

    private nonisolated static let musicBlock = """
    if application "Music" is running then
        tell application "Music"
            set pState to player state as string
            if pState is "playing" then
                set tId to "music:" & (persistent ID of current track as string)
                set tName to name of current track as string
                set tArtist to artist of current track as string
                set tAlbum to album of current track as string
                set tDur to duration of current track as string
                set tPos to player position as string
                return "MUSIC" & sep & pState & sep & tId & sep & tName & sep & tArtist & sep & tAlbum & sep & tDur & sep & tPos & sep & ""
            end if
        end tell
    end if
    """

    nonisolated static func nativePlayerScriptSource(playerBlocks: [String]) -> String {
        let blocks = playerBlocks.map {
            "try\nwith timeout of \(appleScriptTimeoutSeconds) seconds\n\($0)\nend timeout\nend try"
        }
        return (["set sep to character id 31"] + blocks + ["return \"IDLE\""]).joined(separator: "\n")
    }

    nonisolated static func nativePlayerPoller(
        playerBlocks: [(bundleId: String, block: String)],
        ensureConsent: @escaping @Sendable (String) -> Bool = { _ in true },
        scriptRunner: (@Sendable (String) -> String?)? = nil,
        waitTimeout: TimeInterval = TimeInterval(appleScriptTimeoutSeconds) + 0.5
    ) -> @Sendable (Set<String>) -> String {
        let poller = NativePlayerPoller(
            playerBlocks: playerBlocks,
            ensureConsent: ensureConsent,
            scriptRunner: scriptRunner,
            waitTimeout: waitTimeout
        )
        return { runningBundleIds in
            poller.poll(runningBundleIds: runningBundleIds)
        }
    }

    private nonisolated static let nativePlayerBlocks = [
        (bundleId: "com.spotify.client", block: spotifyBlock),
        (bundleId: "com.apple.Music", block: musicBlock),
    ]

    init(dependencies: Dependencies = .live()) {
        self.dependencies = dependencies
        self.lastPollInstant = dependencies.now()
        dependencies.setNativePlayerRecoveryHandler? { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                self.poll()
            }
        }
    }

    func setLowCPUMode(_ enabled: Bool) {
        guard lowCPUMode != enabled else { return }
        lowCPUMode = enabled
        if isStarted {
            scheduleTimers()
        }
    }

    func setBrowserMusicEnabled(_ enabled: Bool) {
        guard browserMusicEnabled != enabled else { return }
        browserMusicEnabled = enabled
        if !enabled {
            browserPollGeneration &+= 1
            if lastSnapshot?.track?.id.hasPrefix("browser:") == true {
                let idleSnapshot = PlaybackSnapshot(isRunning: false, isPlaying: false, track: nil, position: 0)
                lastSnapshot = idleSnapshot
                lastPollInstant = dependencies.now()
                if isStarted {
                    updatePollTimer(isPlaying: false)
                }
                updateInterpolationTimer(isPlaying: false)
                onUpdate?(idleSnapshot)
            }
        }
        if isStarted {
            poll()
        }
    }

    func setBrowserYouTubeVideosEnabled(_ enabled: Bool) {
        guard browserYouTubeVideosEnabled != enabled else { return }
        browserYouTubeVideosEnabled = enabled
        if !enabled, let trackId = lastSnapshot?.track?.id, BrowserMediaParser.isStandardYouTubeTrackId(trackId) {
            browserPollGeneration &+= 1
            let idle = PlaybackSnapshot(isRunning: false, isPlaying: false, track: nil, position: 0)
            lastSnapshot = idle
            lastPollInstant = dependencies.now()
            if isStarted {
                updatePollTimer(isPlaying: false)
            }
            updateInterpolationTimer(isPlaying: false)
            onUpdate?(idle)
        }
        if isStarted {
            poll()
        }
    }

    func sendCommand(_ command: PlaybackCommand, expectedTrackId: String? = nil) {
        let runningBundleIds = dependencies.runningBundleIds()
        let activeTrackId = lastSnapshot?.track?.id ?? ""
        let routeToBrowser: Bool
        if let expectedTrackId {
            if expectedTrackId.hasPrefix("browser:") {
                let matchesBrowser = activeTrackId == expectedTrackId
                    || (activeTrackId.isEmpty && lastBrowserTrackId == expectedTrackId)
                routeToBrowser = matchesBrowser
            } else {
                routeToBrowser = false
            }
        } else {
            routeToBrowser = activeTrackId.hasPrefix("browser:") || (activeTrackId.isEmpty && lastTrackWasBrowser)
        }

        let scriptSource = routeToBrowser
            ? nil
            : Self.transportScriptSource(
                for: command,
                activeTrackId: activeTrackId,
                lastNativeTrackId: lastNativeTrackId,
                runningBundleIds: runningBundleIds,
                expectedTrackId: expectedTrackId
            )
        let executeTransportScript = dependencies.executeTransportScript
        let executeBrowserCommand = dependencies.executeBrowserCommand
        let commandQueue = routeToBrowser
            ? scriptQueue
            : nativeTransportQueue(
                activeTrackId: activeTrackId,
                expectedTrackId: expectedTrackId,
                runningBundleIds: runningBundleIds
            )

        commandQueue.async { [weak self] in
            if routeToBrowser {
                executeBrowserCommand(command, runningBundleIds, expectedTrackId)
            } else if let source = scriptSource {
                executeTransportScript(source)
            }

            Task { @MainActor [weak self] in
                self?.poll()
            }
        }
    }

    private func nativeTransportQueue(
        activeTrackId: String,
        expectedTrackId: String?,
        runningBundleIds: Set<String>
    ) -> DispatchQueue {
        let targetBundleId: String = if let explicit = expectedTrackId.flatMap({ Self.bundleId(forTrackId: $0) }) {
            explicit
        } else if let active = Self.bundleId(forTrackId: activeTrackId), runningBundleIds.contains(active) {
            active
        } else if let last = lastNativeTrackId.flatMap({ Self.bundleId(forTrackId: $0) }), runningBundleIds.contains(last) {
            last
        } else if runningBundleIds.contains("com.spotify.client") {
            "com.spotify.client"
        } else if runningBundleIds.contains("com.apple.Music") {
            "com.apple.Music"
        } else {
            "default"
        }
        if let existing = transportQueues[targetBundleId] {
            return existing
        }
        let queue = DispatchQueue(label: "com.arya.bartune.applescript.transport.\(targetBundleId)", qos: .utility)
        transportQueues[targetBundleId] = queue
        return queue
    }

    private nonisolated static func escapeAppleScriptString(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    nonisolated static func transportScriptSource(
        for command: PlaybackCommand,
        activeTrackId: String,
        lastNativeTrackId: String? = nil,
        runningBundleIds: Set<String>,
        expectedTrackId: String? = nil
    ) -> String? {
        let verb: String
        switch command {
        case .playPause: verb = "playpause"
        case .nextTrack: verb = "next track"
        case .previousTrack: verb = "previous track"
        case let .seek(seconds):
            let clamped = (seconds.isFinite && seconds > 0) ? seconds : 0.0
            let formatted = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), clamped)
            verb = "set player position to \(formatted)"
        }

        if let expectedTrackId {
            guard !expectedTrackId.hasPrefix("browser:") else { return nil }
            if !activeTrackId.isEmpty, activeTrackId != expectedTrackId {
                return nil
            }
            if expectedTrackId.hasPrefix("music:") {
                guard runningBundleIds.contains("com.apple.Music") else { return nil }
                let persistentId = escapeAppleScriptString(String(expectedTrackId.dropFirst("music:".count)))
                return """
                tell application "Music"
                    if (persistent ID of current track as string) is "\(persistentId)" then \(verb)
                end tell
                """
            }
            if expectedTrackId.hasPrefix("spotify:") {
                guard runningBundleIds.contains("com.spotify.client") else { return nil }
                let spotifyId = escapeAppleScriptString(String(expectedTrackId.dropFirst("spotify:".count)))
                return """
                tell application "Spotify"
                    if (id of current track as string) is "\(spotifyId)" then \(verb)
                end tell
                """
            }
            return nil
        }

        guard !activeTrackId.hasPrefix("browser:") else { return nil }
        if activeTrackId.hasPrefix("music:"), runningBundleIds.contains("com.apple.Music") {
            return "tell application \"Music\" to \(verb)"
        }
        if activeTrackId.hasPrefix("spotify:"), runningBundleIds.contains("com.spotify.client") {
            return "tell application \"Spotify\" to \(verb)"
        }
        if let lastNativeTrackId {
            if lastNativeTrackId.hasPrefix("music:"), runningBundleIds.contains("com.apple.Music") {
                return "tell application \"Music\" to \(verb)"
            }
            if lastNativeTrackId.hasPrefix("spotify:"), runningBundleIds.contains("com.spotify.client") {
                return "tell application \"Spotify\" to \(verb)"
            }
        }
        if !runningBundleIds.contains("com.spotify.client") && runningBundleIds.contains("com.apple.Music") {
            return "tell application \"Music\" to \(verb)"
        }
        if runningBundleIds.contains("com.spotify.client") {
            return "tell application \"Spotify\" to \(verb)"
        }
        return nil
    }

    func start(lowCPUMode: Bool = true, browserMusicEnabled: Bool = true, browserYouTubeVideosEnabled: Bool = false) {
        stop()
        self.lowCPUMode = lowCPUMode
        self.browserMusicEnabled = browserMusicEnabled
        self.browserYouTubeVideosEnabled = browserYouTubeVideosEnabled
        self.isStarted = true

        if dependencies.observeSystemNotifications {
            let dnc = DistributedNotificationCenter.default()
            spotifyObserver = dnc.addObserver(
                forName: NSNotification.Name("com.spotify.client.PlaybackStateChanged"),
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let playerState = notification.userInfo?["Player State"] as? String
                Task { @MainActor in
                    self?.handlePlayerStateNotification(bundleId: "com.spotify.client", playerState: playerState)
                }
            }
            musicObserver = dnc.addObserver(
                forName: NSNotification.Name("com.apple.Music.playerInfo"),
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let playerState = notification.userInfo?["Player State"] as? String
                Task { @MainActor in
                    self?.handlePlayerStateNotification(bundleId: "com.apple.Music", playerState: playerState)
                }
            }
            workspaceTerminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let bundleId = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier else {
                    return
                }
                Task { @MainActor in
                    self?.handleApplicationDidTerminate(bundleId: bundleId)
                }
            }
        }

        poll()
        scheduleTimers()
    }

    func stop() {
        isStarted = false
        activePollToken = nil
        publishedEarlyIdleForToken = nil
        needsFollowUpPoll = false
        browserPollGeneration &+= 1
        for bundleId in Self.nativePlayerBundleIds {
            playerGenerations[bundleId, default: 0] &+= 1
        }
        lastSnapshot = nil
        lastNativeTrackId = nil
        lastTrackWasBrowser = false
        lastBrowserTrackId = nil
        consecutiveIdlePolls = 0
        stalledPositionTracker = nil
        pollTimer?.invalidate()
        pollTimer = nil
        interpolationTimer?.invalidate()
        interpolationTimer = nil

        let dnc = DistributedNotificationCenter.default()
        if let obs = spotifyObserver { dnc.removeObserver(obs); spotifyObserver = nil }
        if let obs = musicObserver { dnc.removeObserver(obs); musicObserver = nil }
        if let obs = workspaceTerminateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceTerminateObserver = nil
        }
    }

    private static let nativePlayerBundleIds: Set<String> = [
        "com.spotify.client",
        "com.apple.Music",
    ]

    private nonisolated static func bundleId(forNativeSource source: String) -> String? {
        switch source {
        case "SPOTIFY": return "com.spotify.client"
        case "MUSIC": return "com.apple.Music"
        default: return nil
        }
    }

    private nonisolated static func bundleId(forTrackId trackId: String) -> String? {
        if trackId.hasPrefix("spotify:") { return "com.spotify.client" }
        if trackId.hasPrefix("music:") { return "com.apple.Music" }
        return nil
    }

    private nonisolated static func bundleId(for track: TrackInfo?) -> String? {
        guard let track else { return nil }
        return bundleId(forTrackId: track.id) ?? track.sourceBundleId
    }

    private nonisolated static func isNativeTrack(_ track: TrackInfo?) -> Bool {
        guard let id = track?.id else { return false }
        return id.hasPrefix("spotify:") || id.hasPrefix("music:")
    }

    private func clearStalledTracker(forBundleId bundleId: String) {
        if let tracker = stalledPositionTracker, Self.bundleId(forTrackId: tracker.trackId) == bundleId {
            stalledPositionTracker = nil
        }
    }

    func handleApplicationDidTerminate(bundleId: String) {
        let isNative = Self.nativePlayerBundleIds.contains(bundleId)
        let activeTrack = lastSnapshot?.track
        let matchesActive = Self.bundleId(for: activeTrack) == bundleId
        guard isNative || matchesActive else { return }

        if isNative {
            playerGenerations[bundleId, default: 0] &+= 1
            clearStalledTracker(forBundleId: bundleId)
            dependencies.resetNativePlayer(bundleId)
        }
        if matchesActive {
            if activeTrack?.id.hasPrefix("browser:") == true {
                browserPollGeneration &+= 1
            }
            stalledPositionTracker = nil
            let idle = PlaybackSnapshot(isRunning: false, isPlaying: false, track: nil, position: 0)
            publishPollSnapshot(idle, sampledAt: dependencies.now())
            if isStarted {
                poll()
            }
        }
    }

    func handlePlayerStateNotification(bundleId: String, playerState: String?) {
        let normalized = playerState?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "paused" || normalized == "stopped" {
            playerGenerations[bundleId, default: 0] &+= 1
            clearStalledTracker(forBundleId: bundleId)
            if Self.bundleId(for: lastSnapshot?.track) == bundleId, lastSnapshot?.isPlaying == true {
                let idle = PlaybackSnapshot(isRunning: false, isPlaying: false, track: nil, position: 0)
                publishPollSnapshot(idle, sampledAt: dependencies.now())
            }
        }
        if isStarted {
            poll()
        }
    }

    private func scheduleTimers() {
        updatePollTimer(isPlaying: lastSnapshot?.isPlaying ?? false)
        updateInterpolationTimer(isPlaying: lastSnapshot?.isPlaying ?? false)
    }

    func refreshInterpolationTimer() {
        guard isStarted else { return }
        updateInterpolationTimer(isPlaying: lastSnapshot?.isPlaying ?? false)
    }

    private func updatePollTimer(isPlaying: Bool) {
        let desiredInterval: TimeInterval
        if isPlaying {
            consecutiveIdlePolls = 0
            desiredInterval = 3.0
        } else {
            consecutiveIdlePolls += 1
            if consecutiveIdlePolls >= 6 {
                desiredInterval = 15.0
            } else if consecutiveIdlePolls >= 3 {
                desiredInterval = 8.0
            } else {
                desiredInterval = 5.0
            }
        }
        if let existing = pollTimer, abs(existing.timeInterval - desiredInterval) < 0.05 {
            return
        }
        pollTimer?.invalidate()
        pollTimer = MainModeScheduling.scheduledTimer(
            timeInterval: desiredInterval,
            repeats: true,
            tolerance: desiredInterval * 0.15
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.poll()
            }
        }
    }

    private func updateInterpolationTimer(isPlaying: Bool) {
        if !isPlaying {
            interpolationTimer?.invalidate()
            interpolationTimer = nil
            return
        }

        if let nextLineBoundaryInterval {
            interpolationTimer?.invalidate()
            interpolationTimer = nil
            let minStep: TimeInterval = lowCPUMode ? 0.10 : 0.03
            let remainingStaleness = max(
                minStep,
                Self.maxInterpolationStaleness - max(0, dependencies.now().timeIntervalSince(lastPollInstant))
            )
            let delay: TimeInterval = if let nextDelta = nextLineBoundaryInterval() {
                min(max(minStep, nextDelta), remainingStaleness)
            } else {
                remainingStaleness
            }
            interpolationTimer = MainModeScheduling.scheduledTimer(
                timeInterval: delay,
                repeats: false,
                tolerance: min(0.05, delay * 0.1)
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.emitInterpolated()
                }
            }
            return
        }

        let desiredInterval: TimeInterval = lowCPUMode ? 0.25 : 0.08
        if let existing = interpolationTimer, abs(existing.timeInterval - desiredInterval) < 0.005 {
            return
        }

        interpolationTimer?.invalidate()
        interpolationTimer = MainModeScheduling.scheduledTimer(
            timeInterval: desiredInterval,
            repeats: true,
            tolerance: desiredInterval * 0.2
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.emitInterpolated()
            }
        }
    }

    func poll() {
        guard activePollToken == nil else {
            if isStarted {
                needsFollowUpPoll = true
            }
            return
        }
        pollSequence &+= 1
        let token = pollSequence
        activePollToken = token
        publishedEarlyIdleForToken = nil
        let allowBrowser = browserMusicEnabled
        let includeYouTubeVideos = browserYouTubeVideosEnabled
        let requestBrowserGeneration = browserPollGeneration
        let requestPlayerGenerations = playerGenerations
        let wasPlayingNative = (lastSnapshot?.isPlaying == true) && Self.isNativeTrack(lastSnapshot?.track)
        let runningBundleIds = dependencies.runningBundleIds()
        let hasNativePlayer = !runningBundleIds.isDisjoint(with: Self.nativePlayerBundleIds)
        let executeNativeScript = dependencies.executeNativeScript
        let pollBrowser = dependencies.pollBrowser
        let nowProvider = dependencies.now
        let currentNow = nowProvider()
        let stalledNativeHint: (trackId: String, position: Double)? = if let tracker = stalledPositionTracker,
                                                                         tracker.unchangedPollCount >= Self.stalledPositionMinPolls,
                                                                         currentNow.timeIntervalSince(tracker.firstObservedAt) >= Self
                                                                         .stalledPositionMinDuration {
            (tracker.trackId, tracker.position)
        } else {
            nil
        }

        scriptQueue.async { [weak self] in
            let pollStart = nowProvider()
            let raw: String? = hasNativePlayer ? executeNativeScript() : "IDLE"
            let pollEnd = nowProvider()
            let now = PlaybackClock.Instant.midpoint(pollStart, pollEnd)

            let nativeIsIdle = (raw == nil || raw == "IDLE")
            if nativeIsIdle && allowBrowser && wasPlayingNative {
                Task { @MainActor [weak self] in
                    self?.publishEarlyNativeIdle(forToken: token, sampledAt: now)
                }
            }

            let nativeMatchesKnownStall: Bool = if let hint = stalledNativeHint, let raw, raw != "IDLE" {
                Self.matchesStalledNativeHint(raw: raw, hintTrackId: hint.trackId, hintPosition: hint.position)
            } else {
                false
            }

            var browserSnap: PlaybackSnapshot?
            var browserNow = now
            var browserRoundTrip: TimeInterval?
            let shouldProbeBrowser = (nativeIsIdle || nativeMatchesKnownStall) && allowBrowser
            if shouldProbeBrowser {
                let bStart = nowProvider()
                browserSnap = pollBrowser(runningBundleIds, includeYouTubeVideos)
                let bEnd = nowProvider()
                browserNow = browserSnap?.sampledAt
                    ?? PlaybackClock.Instant.midpoint(bStart, bEnd)
                browserRoundTrip = browserSnap?.roundTrip ?? bEnd.timeIntervalSince(bStart)
            }

            Task { @MainActor [weak self] in
                guard let self, self.activePollToken == token else { return }
                let earlyIdlePublished = (self.publishedEarlyIdleForToken == token)
                self.activePollToken = nil
                self.publishedEarlyIdleForToken = nil
                let shouldRepoll = self.needsFollowUpPoll
                self.needsFollowUpPoll = false
                let filteredBrowserSnap = Self.acceptedBrowserSnapshot(
                    browserSnap,
                    browserMusicEnabled: self.browserMusicEnabled,
                    includeYouTubeVideos: self.browserYouTubeVideosEnabled
                )
                self.handlePollResult(PollResult(
                    raw: raw,
                    nativeSampledAt: now,
                    nativeRoundTrip: pollEnd.timeIntervalSince(pollStart),
                    browserSnapshot: filteredBrowserSnap,
                    browserSampledAt: browserNow,
                    browserRoundTrip: browserRoundTrip,
                    browserPollGeneration: requestBrowserGeneration,
                    requestPlayerGenerations: requestPlayerGenerations,
                    earlyNativeIdlePublished: earlyIdlePublished,
                    didProbeBrowser: shouldProbeBrowser
                ))
                if shouldRepoll || self.needsFollowUpPoll, self.isStarted {
                    self.needsFollowUpPoll = false
                    self.poll()
                }
            }
        }
    }

    private func publishEarlyNativeIdle(forToken token: UInt64, sampledAt: PlaybackClock.Instant) {
        guard activePollToken == token,
              lastSnapshot?.isPlaying == true,
              Self.isNativeTrack(lastSnapshot?.track)
        else { return }
        publishedEarlyIdleForToken = token
        stalledPositionTracker = nil
        let idle = PlaybackSnapshot(isRunning: false, isPlaying: false, track: nil, position: 0)
        publishPollSnapshot(idle, sampledAt: sampledAt)
    }

    nonisolated static func acceptedBrowserSnapshot(
        _ snapshot: PlaybackSnapshot?,
        browserMusicEnabled: Bool,
        includeYouTubeVideos: Bool
    ) -> PlaybackSnapshot? {
        guard browserMusicEnabled, let snapshot else { return nil }
        if !includeYouTubeVideos,
           let trackId = snapshot.track?.id,
           BrowserMediaParser.isStandardYouTubeTrackId(trackId) {
            return nil
        }
        return snapshot
    }

    private nonisolated static func matchesStalledNativeHint(
        raw: String,
        hintTrackId: String,
        hintPosition: Double
    ) -> Bool {
        let parts = raw.components(separatedBy: "\u{1F}")
        guard parts.count >= 8,
              parts[1].lowercased() == "playing",
              parts[2] == hintTrackId,
              let position = parseLocaleDouble(parts[7]),
              position.isFinite,
              position >= 0
        else { return false }
        return abs(position - hintPosition) <= stalledPositionTolerance
    }

    private func evaluateBrowserSnapshot(from result: PollResult) -> BrowserPollOutcome {
        guard browserMusicEnabled,
              result.browserPollGeneration == self.browserPollGeneration,
              var snap = result.browserSnapshot
        else { return .none }
        let resolvedSampledAt = snap.sampledAt ?? result.browserSampledAt
        if snap.isPlaying, dependencies.now().timeIntervalSince(resolvedSampledAt) >= Self.maxInterpolationStaleness {
            return .expired
        }
        snap.sampledAt = resolvedSampledAt
        snap.roundTrip = snap.roundTrip ?? result.browserRoundTrip
        return .accepted(snap, sampledAt: resolvedSampledAt)
    }

    private func handlePollResult(_ result: PollResult) {
        let now = result.nativeSampledAt
        let currentNow = dependencies.now()
        guard let raw = result.raw, raw != "IDLE" else {
            stalledPositionTracker = nil
            switch evaluateBrowserSnapshot(from: result) {
            case let .accepted(validBrowserSnap, resolvedSampledAt):
                lastTrackWasBrowser = true
                lastBrowserTrackId = validBrowserSnap.track?.id
                publishPollSnapshot(validBrowserSnap, sampledAt: resolvedSampledAt)
                return
            case .expired:
                if isStarted {
                    needsFollowUpPoll = true
                }
                if !result.earlyNativeIdlePublished, lastSnapshot?.isPlaying == true {
                    let snapshot = PlaybackSnapshot(isRunning: false, isPlaying: false, track: nil, position: 0)
                    publishPollSnapshot(snapshot, sampledAt: currentNow)
                }
                return
            case .none:
                break
            }
            if !result.earlyNativeIdlePublished {
                let snapshot = PlaybackSnapshot(isRunning: false, isPlaying: false, track: nil, position: 0)
                publishPollSnapshot(snapshot, sampledAt: now)
            }
            return
        }

        let parts = raw.components(separatedBy: "\u{1F}")
        guard parts.count >= 8,
              let sourceBundleId = Self.bundleId(forNativeSource: parts[0]),
              !parts[2].isEmpty
        else {
            stalledPositionTracker = nil
            let snapshot = PlaybackSnapshot(isRunning: false, isPlaying: false, track: nil, position: 0)
            publishPollSnapshot(snapshot, sampledAt: now)
            return
        }

        let source = parts[0]
        let isPlaying = parts[1].lowercased() == "playing"
        let trackId = parts[2]
        if isPlaying {
            let requestedGeneration = result.requestPlayerGenerations[sourceBundleId, default: 0]
            let currentGeneration = playerGenerations[sourceBundleId, default: 0]
            let isExpiredSample = currentNow.timeIntervalSince(now) >= Self.maxInterpolationStaleness
            let isStale = requestedGeneration != currentGeneration
                || !dependencies.runningBundleIds().contains(sourceBundleId)
                || isExpiredSample
            if isStale {
                if lastSnapshot?.isPlaying == true, Self.bundleId(for: lastSnapshot?.track) == sourceBundleId {
                    stalledPositionTracker = nil
                    let idle = PlaybackSnapshot(isRunning: false, isPlaying: false, track: nil, position: 0)
                    publishPollSnapshot(idle, sampledAt: currentNow)
                    if isStarted {
                        needsFollowUpPoll = true
                    }
                } else if isExpiredSample, isStarted {
                    needsFollowUpPoll = true
                }
                return
            }
        }

        let title = parts[3]
        let artist = parts[4]
        let album = parts[5]

        let parsedDuration = Self.parseLocaleDouble(parts[6]) ?? 0
        let rawDuration = parsedDuration.isFinite ? parsedDuration : 0
        let durationSec = (source == "SPOTIFY") ? (rawDuration / 1000.0) : rawDuration
        let parsedPosition = Self.parseLocaleDouble(parts[7])
        if isPlaying {
            guard let validPosition = parsedPosition, validPosition.isFinite, validPosition >= 0 else {
                stalledPositionTracker = nil
                let snapshot = PlaybackSnapshot(isRunning: false, isPlaying: false, track: nil, position: 0)
                publishPollSnapshot(snapshot, sampledAt: now)
                return
            }
        }
        let positionSec: Double = if let validPosition = parsedPosition, validPosition.isFinite, validPosition >= 0 {
            validPosition
        } else {
            0
        }
        let artworkURL = parts.count >= 9 && !parts[8].isEmpty ? parts[8] : nil

        if isPlaying {
            if isStalledNativePosition(trackId: trackId, position: positionSec, at: now) {
                switch evaluateBrowserSnapshot(from: result) {
                case let .accepted(validBrowserSnap, resolvedSampledAt):
                    lastTrackWasBrowser = true
                    lastBrowserTrackId = validBrowserSnap.track?.id
                    publishPollSnapshot(validBrowserSnap, sampledAt: resolvedSampledAt)
                    return
                case .expired:
                    if isStarted {
                        needsFollowUpPoll = true
                    }
                case .none:
                    if browserMusicEnabled, !result.didProbeBrowser, isStarted {
                        needsFollowUpPoll = true
                    }
                }
                let idle = PlaybackSnapshot(isRunning: false, isPlaying: false, track: nil, position: 0)
                publishPollSnapshot(idle, sampledAt: now)
                return
            }
        } else {
            stalledPositionTracker = nil
        }

        let track = TrackInfo(
            id: trackId,
            title: title,
            artist: artist,
            album: album,
            duration: durationSec,
            artworkURL: artworkURL
        )
        if trackId.hasPrefix("music:") || trackId.hasPrefix("spotify:") {
            lastNativeTrackId = trackId
            lastTrackWasBrowser = false
        }

        let snapshot = PlaybackSnapshot(
            isRunning: true,
            isPlaying: isPlaying,
            track: track,
            position: positionSec,
            sampledAt: now,
            roundTrip: result.nativeRoundTrip
        )
        publishPollSnapshot(snapshot, sampledAt: now)
    }

    private func isStalledNativePosition(trackId: String, position: Double, at now: PlaybackClock.Instant) -> Bool {
        guard var tracker = stalledPositionTracker,
              tracker.trackId == trackId,
              abs(position - tracker.position) <= Self.stalledPositionTolerance
        else {
            stalledPositionTracker = StalledPositionTracker(
                trackId: trackId,
                position: position,
                firstObservedAt: now,
                unchangedPollCount: 0
            )
            return false
        }
        tracker.unchangedPollCount += 1
        stalledPositionTracker = tracker
        let elapsed = now.timeIntervalSince(tracker.firstObservedAt)
        return tracker.unchangedPollCount >= Self.stalledPositionMinPolls
            && elapsed >= Self.stalledPositionMinDuration
    }

    private func publishPollSnapshot(_ snapshot: PlaybackSnapshot, sampledAt: PlaybackClock.Instant) {
        lastSnapshot = snapshot
        lastPollInstant = sampledAt
        onUpdate?(snapshot)
        if isStarted {
            updatePollTimer(isPlaying: snapshot.isPlaying)
            updateInterpolationTimer(isPlaying: snapshot.isPlaying)
        }
    }

    func emitInterpolated() {
        guard let snap = lastSnapshot, snap.isPlaying, let track = snap.track else { return }
        if track.id.hasPrefix("browser:") && !browserMusicEnabled {
            return
        }
        let now = dependencies.now()
        let elapsed = now.timeIntervalSince(lastPollInstant)
        if elapsed >= Self.maxInterpolationStaleness {
            if let bundleId = Self.bundleId(for: track), Self.nativePlayerBundleIds.contains(bundleId) {
                playerGenerations[bundleId, default: 0] &+= 1
            } else if track.id.hasPrefix("browser:") {
                browserPollGeneration &+= 1
            }
            stalledPositionTracker = nil
            let idle = PlaybackSnapshot(isRunning: false, isPlaying: false, track: nil, position: 0)
            publishPollSnapshot(idle, sampledAt: now)
            if isStarted {
                poll()
            }
            return
        }
        let interpolated = PlaybackSnapshot(
            isRunning: snap.isRunning,
            isPlaying: snap.isPlaying,
            track: track,
            position: snap.position(after: elapsed),
            playbackRate: snap.playbackRate
        )
        onUpdate?(interpolated)
        if isStarted, nextLineBoundaryInterval != nil {
            updateInterpolationTimer(isPlaying: snap.isPlaying)
        }
    }

    nonisolated static func parseLocaleDouble(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.replacingOccurrences(of: ",", with: ".")
        return Double(normalized)
    }
}
