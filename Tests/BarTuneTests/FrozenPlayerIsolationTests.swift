@testable import BarTune
import XCTest

private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&value) }
    }
}

final class FrozenPlayerIsolationTests: XCTestCase {
    private let sep = "\u{1F}"

    private func spotifyPlaying(_ trackId: String = "spotify:track:1") -> String {
        ["SPOTIFY", "playing", trackId, "Track", "Artist", "Album", "180000", "12.0", ""].joined(separator: sep)
    }

    private func musicPlaying(_ trackId: String = "music:ABC") -> String {
        ["MUSIC", "playing", trackId, "Song", "Artist", "Album", "200", "10.0", ""].joined(separator: sep)
    }

    @MainActor
    func testBlockedConsentOnOnePlayerDoesNotBlockAnotherPlayingPlayer() async {
        let musicConsentEntered = expectation(description: "Music consent request started")
        let releaseMusicConsent = DispatchSemaphore(value: 0)
        defer { releaseMusicConsent.signal() }

        let poller = NativePlayerPoller(
            playerBlocks: [
                (bundleId: "com.apple.Music", block: #"return "MUSIC""#),
                (bundleId: "com.spotify.client", block: #"return "SPOTIFY""#),
            ],
            ensureConsent: { bundleId in
                if bundleId == "com.apple.Music" {
                    musicConsentEntered.fulfill()
                    releaseMusicConsent.wait()
                }
                return true
            },
            scriptRunner: { [self] source in
                if source.contains("SPOTIFY") { return spotifyPlaying() }
                if source.contains("MUSIC") { return musicPlaying() }
                return "IDLE"
            },
            waitTimeout: 0.15
        )

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.apple.Music", "com.spotify.client"] },
            executeNativeScript: { poller.poll(runningBundleIds: ["com.apple.Music", "com.spotify.client"]) },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.poll()
        await fulfillment(of: [musicConsentEntered], timeout: 2.0)

        let spotifyPublished = await waitUntil(timeout: .seconds(1)) {
            updates.last?.track?.id == "spotify:track:1" && !monitor.isPolling
        }
        XCTAssertTrue(spotifyPublished, "A frozen consent request on one player must not block another playing player")
    }

    @MainActor
    func testBlockedPlayerDoesNotDelayLaterPollsTransportCommandsOrBrowserFallback() async {
        let spotifyConsentCalls = LockedValue(0)
        let spotifyConsentEntered = expectation(description: "Spotify consent request started")
        let releaseSpotifyConsent = DispatchSemaphore(value: 0)
        defer { releaseSpotifyConsent.signal() }

        let browserTrack = TrackInfo(
            id: "browser:music.youtube.com:Fallback|Artist|v:fb",
            title: "Fallback",
            artist: "Artist",
            album: "",
            duration: 200,
            artworkURL: nil,
            sourceBundleId: "com.google.Chrome"
        )
        let browserEnabled = LockedValue(false)
        let musicPlayingFlag = LockedValue(true)
        let transportCommands = LockedValue<[String]>([])

        let poller = NativePlayerPoller(
            playerBlocks: [
                (bundleId: "com.spotify.client", block: #"return "SPOTIFY""#),
                (bundleId: "com.apple.Music", block: #"return "MUSIC""#),
            ],
            ensureConsent: { bundleId in
                if bundleId == "com.spotify.client" {
                    let count = spotifyConsentCalls.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    if count == 1 {
                        spotifyConsentEntered.fulfill()
                        releaseSpotifyConsent.wait()
                    }
                }
                return true
            },
            scriptRunner: { [self] source in
                if source.contains("SPOTIFY") { return spotifyPlaying() }
                if source.contains("MUSIC") {
                    return musicPlayingFlag.withLock { $0 } ? musicPlaying() : "IDLE"
                }
                return "IDLE"
            },
            waitTimeout: 0.15
        )

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client", "com.apple.Music", "com.google.Chrome"] },
            executeNativeScript: { poller.poll(runningBundleIds: ["com.spotify.client", "com.apple.Music"]) },
            pollBrowser: { _, _ in
                browserEnabled.withLock { $0 }
                    ? PlaybackSnapshot(isRunning: true, isPlaying: true, track: browserTrack, position: 5)
                    : nil
            },
            executeTransportScript: { source in
                transportCommands.withLock { $0.append(source) }
            },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.poll()
        await fulfillment(of: [spotifyConsentEntered], timeout: 2.0)

        let musicPublished = await waitUntil(timeout: .seconds(1)) {
            updates.last?.track?.id == "music:ABC" && !monitor.isPolling
        }
        XCTAssertTrue(musicPublished)

        let secondPollStart = PlaybackClock.now()
        let beforeSecond = updates.count
        monitor.poll()
        let secondPollDone = await waitUntil(timeout: .seconds(1)) {
            updates.count > beforeSecond && !monitor.isPolling
        }
        XCTAssertTrue(secondPollDone)
        XCTAssertLessThan(
            PlaybackClock.now().timeIntervalSince(secondPollStart),
            0.12,
            "Subsequent polls must skip an already in-flight player without waiting"
        )

        XCTAssertEqual(spotifyConsentCalls.withLock { $0 }, 1, "Blocked consent must never pile up extra requests")

        for command in [PlaybackCommand.playPause, .nextTrack, .seek(42)] {
            monitor.sendCommand(command)
        }
        let commandsRan = await waitUntil(timeout: .seconds(1)) {
            transportCommands.withLock { $0.count == 3 }
        }
        XCTAssertTrue(commandsRan, "Transport commands must not be blocked by a frozen consent request")

        let earlyIdleSawBrowser = LockedValue(false)
        updates.removeAll()
        musicPlayingFlag.withLock { $0 = false }
        browserEnabled.withLock { $0 = true }
        monitor.onUpdate = { snap in
            updates.append(snap)
            if snap.track?.id == browserTrack.id {
                earlyIdleSawBrowser.withLock { $0 = true }
            }
        }
        monitor.poll()
        let browserFallback = await waitUntil(timeout: .seconds(1)) {
            earlyIdleSawBrowser.withLock { $0 } && !monitor.isPolling
        }
        XCTAssertTrue(browserFallback, "Browser players must still be polled while a native player is frozen")
        XCTAssertEqual(updates.first?.isPlaying, false, "Early native idle notice must still fire before browser fallback")
    }

    @MainActor
    func testFrozenPlayerIsReadAgainWhenItAnswersLater() async {
        let consentCount = LockedValue(0)
        let consentEntered = expectation(description: "Initial Music consent blocked")
        let releaseConsent = DispatchSemaphore(value: 0)
        defer { releaseConsent.signal() }

        let poller = NativePlayerPoller(
            playerBlocks: [(bundleId: "com.apple.Music", block: #"return "MUSIC""#)],
            ensureConsent: { bundleId in
                guard bundleId == "com.apple.Music" else { return true }
                let count = consentCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    consentEntered.fulfill()
                    releaseConsent.wait()
                }
                return true
            },
            scriptRunner: { [self] _ in musicPlaying("music:recovered") },
            waitTimeout: 0.15
        )

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.apple.Music"] },
            executeNativeScript: { poller.poll(runningBundleIds: ["com.apple.Music"]) },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            resetNativePlayer: { poller.reset(bundleId: $0) },
            setNativePlayerRecoveryHandler: { poller.setRecoveryHandler($0) },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.start(browserMusicEnabled: false)
        defer { monitor.stop() }
        await fulfillment(of: [consentEntered], timeout: 2.0)

        let initialIdle = await waitUntil(timeout: .seconds(1)) {
            !updates.isEmpty && updates.last?.isPlaying == false && !monitor.isPolling
        }
        XCTAssertTrue(initialIdle)

        releaseConsent.signal()
        let recovered = await waitUntil(timeout: .seconds(1)) {
            updates.last?.track?.id == "music:recovered"
        }
        XCTAssertTrue(recovered, "A player that answers after blocking must be read again without reopening BarTune")
    }

    @MainActor
    func testQuitAndRelaunchReadsPlayerAgainEvenIfOldConsentNeverReturns() async {
        let running = LockedValue<Set<String>>(["com.apple.Music"])
        let consentCount = LockedValue(0)
        let firstConsentEntered = expectation(description: "First Music consent hung")
        let releaseHungConsent = DispatchSemaphore(value: 0)
        defer { releaseHungConsent.signal() }

        let poller = NativePlayerPoller(
            playerBlocks: [(bundleId: "com.apple.Music", block: #"return "MUSIC""#)],
            ensureConsent: { bundleId in
                guard bundleId == "com.apple.Music" else { return true }
                let count = consentCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    firstConsentEntered.fulfill()
                    releaseHungConsent.wait()
                }
                return true
            },
            scriptRunner: { [self] _ in musicPlaying("music:relaunched") },
            waitTimeout: 0.15
        )

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { running.withLock { $0 } },
            executeNativeScript: { poller.poll(runningBundleIds: running.withLock { $0 }) },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            resetNativePlayer: { poller.reset(bundleId: $0) },
            setNativePlayerRecoveryHandler: { poller.setRecoveryHandler($0) },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.start(browserMusicEnabled: false)
        defer { monitor.stop() }
        await fulfillment(of: [firstConsentEntered], timeout: 2.0)

        let initialIdle = await waitUntil(timeout: .seconds(1)) {
            !updates.isEmpty && !monitor.isPolling
        }
        XCTAssertTrue(initialIdle)

        running.withLock { _ = $0.remove("com.apple.Music") }
        monitor.handleApplicationDidTerminate(bundleId: "com.apple.Music")

        running.withLock { _ = $0.insert("com.apple.Music") }
        monitor.poll()

        let relaunchedRead = await waitUntil(timeout: .seconds(1)) {
            updates.last?.track?.id == "music:relaunched" && !monitor.isPolling
        }
        XCTAssertTrue(relaunchedRead, "A relaunched app must be read again even when the previous consent call never returned")
        XCTAssertEqual(consentCount.withLock { $0 }, 2)
    }

    @MainActor
    func testSpotifyKeepsPriorityWhenBothPlayersPlay() {
        let calledPlayers = LockedValue<[String]>([])
        let poller = NativePlayerPoller(
            playerBlocks: [
                (bundleId: "com.spotify.client", block: #"return "SPOTIFY""#),
                (bundleId: "com.apple.Music", block: #"return "MUSIC""#),
            ],
            ensureConsent: { bundleId in
                calledPlayers.withLock { $0.append(bundleId) }
                return true
            },
            scriptRunner: { [self] source in
                if source.contains("MUSIC") { return musicPlaying() }
                if source.contains("SPOTIFY") { return spotifyPlaying() }
                return "IDLE"
            },
            waitTimeout: 1.0
        )

        XCTAssertEqual(poller.poll(runningBundleIds: ["com.spotify.client", "com.apple.Music"]), spotifyPlaying())
        XCTAssertEqual(calledPlayers.withLock { $0 }, ["com.spotify.client"])
    }

    @MainActor
    func testBlockedTransportCommandOnOnePlayerDoesNotBlockAnother() async {
        let musicCommandEntered = expectation(description: "Music transport blocked")
        let releaseMusicCommand = DispatchSemaphore(value: 0)
        defer { releaseMusicCommand.signal() }
        let spotifyCommandRan = LockedValue(false)

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.apple.Music", "com.spotify.client"] },
            executeNativeScript: { "IDLE" },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { source in
                if source.contains("Music") {
                    musicCommandEntered.fulfill()
                    releaseMusicCommand.wait()
                } else if source.contains("Spotify") {
                    spotifyCommandRan.withLock { $0 = true }
                }
            },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)

        monitor.sendCommand(.playPause, expectedTrackId: "music:ABC")
        await fulfillment(of: [musicCommandEntered], timeout: 2.0)

        monitor.sendCommand(.nextTrack, expectedTrackId: "spotify:track:1")
        let ran = await waitUntil(timeout: .seconds(1)) { spotifyCommandRan.withLock { $0 } }
        XCTAssertTrue(ran, "A stuck transport command to one player must not block commands to another player")
    }

    @MainActor
    func testLiveDependenciesWirePerPlayerIsolationAndRecovery() async {
        let consentCount = LockedValue(0)
        let consentEntered = expectation(description: "Live Spotify consent blocked")
        let releaseConsent = DispatchSemaphore(value: 0)
        defer { releaseConsent.signal() }
        let running = LockedValue<Set<String>>(["com.spotify.client", "com.apple.Music"])

        let gate = AutomationConsentGate { bundleId in
            if bundleId == "com.spotify.client" {
                let count = consentCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    consentEntered.fulfill()
                    releaseConsent.wait()
                }
            }
            return true
        }
        let deps = SpotifyMonitor.Dependencies.live(
            automationConsent: gate,
            runningBundleIds: { running.withLock { $0 } },
            scriptRunner: { [self] source in
                if source.contains("SPOTIFY") { return spotifyPlaying() }
                if source.contains("MUSIC") { return musicPlaying() }
                return "IDLE"
            },
            nativePollTimeout: 0.15
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.start(browserMusicEnabled: false)
        defer { monitor.stop() }
        await fulfillment(of: [consentEntered], timeout: 2.0)

        let musicPublished = await waitUntil(timeout: .seconds(1)) {
            updates.last?.track?.id == "music:ABC" && !monitor.isPolling
        }
        XCTAssertTrue(musicPublished)

        running.withLock { _ = $0.remove("com.spotify.client") }
        monitor.handleApplicationDidTerminate(bundleId: "com.spotify.client")
        running.withLock { _ = $0.insert("com.spotify.client") }
        monitor.poll()

        let spotifyRecovered = await waitUntil(timeout: .seconds(1)) {
            updates.last?.track?.id == "spotify:track:1" && !monitor.isPolling
        }
        XCTAssertTrue(spotifyRecovered, "Live Dependencies must wire resetNativePlayer so relaunched app is read even if old consent never returned")
    }

    @MainActor
    func testHungConsentProbeStillReadsSamePlayerAndOnlyProbesOncePerLaunch() async {
        let probeCount = LockedValue(0)
        let probeEntered = expectation(description: "Spotify consent probe hung")
        let releaseProbe = DispatchSemaphore(value: 0)
        defer { releaseProbe.signal() }
        let scriptCount = LockedValue(0)

        let gate = AutomationConsentGate(
            probeTimeout: 0.1,
            probeConsent: { bundleId, _ in
                guard bundleId == "com.spotify.client" else { return .granted }
                let count = probeCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    probeEntered.fulfill()
                    releaseProbe.wait()
                }
                return .denied
            },
            promptConsent: { _, _ in
                XCTFail("Hung probe must skip prompting and fall back to the timed script")
                return false
            }
        )
        let deps = SpotifyMonitor.Dependencies.live(
            automationConsent: gate,
            runningBundleIds: { ["com.spotify.client"] },
            scriptRunner: { [self] _ in
                scriptCount.withLock { $0 += 1 }
                return spotifyPlaying("spotify:track:same-player")
            },
            nativePollTimeout: 1.0
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.poll()
        await fulfillment(of: [probeEntered], timeout: 2.0)

        let firstRead = await waitUntil(timeout: .seconds(1)) {
            updates.last?.track?.id == "spotify:track:same-player" && !monitor.isPolling
        }
        XCTAssertTrue(firstRead, "A hung consent check must not stop BarTune from reading that same player")

        let secondStart = PlaybackClock.now()
        let beforeSecond = updates.count
        monitor.poll()
        let secondRead = await waitUntil(timeout: .seconds(1)) {
            updates.count > beforeSecond && !monitor.isPolling
        }
        XCTAssertTrue(secondRead)
        XCTAssertLessThan(PlaybackClock.now().timeIntervalSince(secondStart), 0.08)
        XCTAssertEqual(probeCount.withLock { $0 }, 1, "A hung probe must not be started again on later polls")
        XCTAssertEqual(scriptCount.withLock { $0 }, 2)
    }

    @MainActor
    func testHungConsentProbeWithFailingScriptStaysIdleWithoutReprobing() async {
        let probeCount = LockedValue(0)
        let probeEntered = expectation(description: "Consent probe hung")
        let releaseProbe = DispatchSemaphore(value: 0)
        defer { releaseProbe.signal() }
        let scriptCount = LockedValue(0)

        let gate = AutomationConsentGate(
            probeTimeout: 0.1,
            probeConsent: { _, _ in
                let count = probeCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    probeEntered.fulfill()
                    releaseProbe.wait()
                }
                return .denied
            },
            promptConsent: { _, _ in false }
        )
        let deps = SpotifyMonitor.Dependencies.live(
            automationConsent: gate,
            runningBundleIds: { ["com.spotify.client"] },
            scriptRunner: { _ in
                scriptCount.withLock { $0 += 1 }
                return nil
            },
            nativePollTimeout: 1.0
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.poll()
        await fulfillment(of: [probeEntered], timeout: 2.0)

        let firstIdle = await waitUntil(timeout: .seconds(1)) {
            updates.last?.isPlaying == false && !monitor.isPolling
        }
        XCTAssertTrue(firstIdle)

        let beforeSecond = updates.count
        monitor.poll()
        let secondIdle = await waitUntil(timeout: .seconds(1)) {
            updates.count > beforeSecond && !monitor.isPolling
        }
        XCTAssertTrue(secondIdle)
        XCTAssertEqual(probeCount.withLock { $0 }, 1)
        XCTAssertEqual(scriptCount.withLock { $0 }, 2)
    }

    func testConsentGateHandlesGrantedDeniedAskAndProcessIdChanges() {
        let askCalls = LockedValue(0)
        let grantedProbeCalls = LockedValue(0)
        let currentPid = LockedValue<pid_t?>(1001)
        let grantedGate = AutomationConsentGate(
            probeTimeout: 0.5,
            processIdentifier: { _ in currentPid.withLock { $0 } },
            probeConsent: { _, _ in
                grantedProbeCalls.withLock { $0 += 1 }
                return .granted
            },
            promptConsent: { _, _ in
                askCalls.withLock { $0 += 1 }
                return true
            }
        )
        XCTAssertTrue(grantedGate.ensureConsent(bundleId: "com.spotify.client"))
        XCTAssertTrue(grantedGate.ensureConsent(bundleId: "com.spotify.client"))
        XCTAssertEqual(grantedProbeCalls.withLock { $0 }, 1)
        currentPid.withLock { $0 = 1002 }
        XCTAssertTrue(grantedGate.ensureConsent(bundleId: "com.spotify.client"))
        XCTAssertEqual(grantedProbeCalls.withLock { $0 }, 2, "A grant belongs to the running process ID, so a relaunched process must be checked again")
        XCTAssertEqual(askCalls.withLock { $0 }, 0)

        let deniedPromptCalls = LockedValue(0)
        let deniedGate = AutomationConsentGate(
            probeTimeout: 0.5,
            probeConsent: { _, _ in .denied },
            promptConsent: { _, _ in
                deniedPromptCalls.withLock { $0 += 1 }
                return true
            }
        )
        XCTAssertFalse(deniedGate.ensureConsent(bundleId: "com.spotify.client"))
        XCTAssertEqual(deniedPromptCalls.withLock { $0 }, 0)

        let promptCalls = LockedValue(0)
        let promptResult = LockedValue(false)
        let askGate = AutomationConsentGate(
            probeTimeout: 0.5,
            probeConsent: { _, _ in .wouldRequireUserConsent },
            promptConsent: { _, _ in
                promptCalls.withLock { $0 += 1 }
                return promptResult.withLock { $0 }
            }
        )
        XCTAssertFalse(askGate.ensureConsent(bundleId: "com.spotify.client"))
        XCTAssertEqual(promptCalls.withLock { $0 }, 1)
        promptResult.withLock { $0 = true }
        XCTAssertTrue(askGate.ensureConsent(bundleId: "com.spotify.client"))
        XCTAssertEqual(promptCalls.withLock { $0 }, 2)
        XCTAssertTrue(askGate.ensureConsent(bundleId: "com.spotify.client"))
        XCTAssertEqual(promptCalls.withLock { $0 }, 2)

        XCTAssertEqual(AutomationConsentGate.consentDecision(for: noErr), .granted)
        XCTAssertEqual(AutomationConsentGate.consentDecision(for: OSStatus(errAEEventWouldRequireUserConsent)), .wouldRequireUserConsent)
        XCTAssertEqual(AutomationConsentGate.consentDecision(for: OSStatus(errAEEventNotPermitted)), .denied)

        var seenAskFlags: [Bool] = []
        var descriptorTypes: [DescType] = []
        let decision = AutomationConsentGate.determineLiveConsent(
            bundleId: "com.bartune.missingtarget",
            asksUserIfNeeded: false,
            processIdentifier: { _ in 4242 },
            determineStatus: { descriptor, asksUser in
                seenAskFlags.append(asksUser)
                descriptorTypes.append(descriptor.pointee.descriptorType)
                return OSStatus(errAEEventWouldRequireUserConsent)
            }
        )
        XCTAssertEqual(decision, .wouldRequireUserConsent)
        XCTAssertEqual(seenAskFlags, [false])
        XCTAssertEqual(descriptorTypes, [DescType(typeKernelProcessID)])
    }

    @MainActor
    func testDeniedConsentSkipsScriptAndStaysIdle() async {
        let scriptRan = LockedValue(false)
        let gate = AutomationConsentGate(
            probeTimeout: 0.5,
            probeConsent: { _, _ in .denied },
            promptConsent: { _, _ in false }
        )
        let deps = SpotifyMonitor.Dependencies.live(
            automationConsent: gate,
            runningBundleIds: { ["com.spotify.client"] },
            scriptRunner: { [self] _ in
                scriptRan.withLock { $0 = true }
                return spotifyPlaying()
            },
            nativePollTimeout: 1.0
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.poll()
        let settled = await waitUntil(timeout: .seconds(1)) {
            !updates.isEmpty && !monitor.isPolling
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(updates.last?.isPlaying, false)
        XCTAssertFalse(scriptRan.withLock { $0 }, "A denied player must stay idle without running its script")
    }

    @MainActor
    func testReopeningAppResetsHungProbeAndReadsFreshResult() async {
        let probeCount = LockedValue(0)
        let firstProbeEntered = expectation(description: "First probe hung")
        let releaseFirstProbe = DispatchSemaphore(value: 0)
        defer { releaseFirstProbe.signal() }
        let running = LockedValue<Set<String>>(["com.spotify.client"])

        let gate = AutomationConsentGate(
            probeTimeout: 0.1,
            probeConsent: { _, _ in
                let count = probeCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    firstProbeEntered.fulfill()
                    releaseFirstProbe.wait()
                    return .denied
                }
                return .granted
            },
            promptConsent: { _, _ in false }
        )
        let deps = SpotifyMonitor.Dependencies.live(
            automationConsent: gate,
            runningBundleIds: { running.withLock { $0 } },
            scriptRunner: { [self] _ in spotifyPlaying("spotify:track:reopened") },
            nativePollTimeout: 1.0
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.poll()
        await fulfillment(of: [firstProbeEntered], timeout: 2.0)
        let firstDone = await waitUntil(timeout: .seconds(1)) {
            updates.last?.track?.id == "spotify:track:reopened" && !monitor.isPolling
        }
        XCTAssertTrue(firstDone)
        XCTAssertEqual(probeCount.withLock { $0 }, 1)

        running.withLock { _ = $0.remove("com.spotify.client") }
        monitor.handleApplicationDidTerminate(bundleId: "com.spotify.client")
        running.withLock { _ = $0.insert("com.spotify.client") }

        let beforeReopen = updates.count
        monitor.poll()
        let secondDone = await waitUntil(timeout: .seconds(1)) {
            updates.count > beforeReopen && updates.last?.track?.id == "spotify:track:reopened" && !monitor.isPolling
        }
        XCTAssertTrue(secondDone)
        XCTAssertEqual(probeCount.withLock { $0 }, 2, "Reopening the app must allow a fresh consent probe once")
    }

    @MainActor
    func testSlowScriptLongerThanConsentLimitKeepsPlayingWithoutIdleFlicker() async {
        let scriptCall = LockedValue(0)
        let slowScriptEntered = expectation(description: "Slow script started")
        let releaseSlowScript = DispatchSemaphore(value: 0)
        defer { releaseSlowScript.signal() }

        let poller = NativePlayerPoller(
            playerBlocks: [(bundleId: "com.spotify.client", block: #"return "SPOTIFY""#)],
            ensureConsent: { _ in true },
            scriptRunner: { [self] _ in
                let call = scriptCall.withLock { value -> Int in
                    value += 1
                    return value
                }
                if call == 2 {
                    slowScriptEntered.fulfill()
                    releaseSlowScript.wait()
                }
                return spotifyPlaying("spotify:track:slow")
            },
            waitTimeout: 0.05
        )
        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: { poller.poll(runningBundleIds: ["com.spotify.client"]) },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.poll()
        let firstPlaying = await waitUntil(timeout: .seconds(1)) {
            updates.last?.track?.id == "spotify:track:slow" && !monitor.isPolling
        }
        XCTAssertTrue(firstPlaying)

        monitor.poll()
        await fulfillment(of: [slowScriptEntered], timeout: 2.0)

        await assertStaysTrue(
            for: .milliseconds(120),
            "Wait for a running script must not expire at the consent timeout or emit an idle snapshot"
        ) {
            monitor.isPolling && updates.allSatisfy(\.isPlaying)
        }

        releaseSlowScript.signal()
        let secondPlaying = await waitUntil(timeout: .seconds(1)) {
            updates.count == 2 && !monitor.isPolling
        }
        XCTAssertTrue(secondPlaying)
        XCTAssertTrue(updates.allSatisfy { $0.isPlaying && $0.track?.id == "spotify:track:slow" })
    }

    @MainActor
    func testLateWouldRequireUserConsentAnswerResetsToIdleSoNextPollPrompts() async {
        let probeCount = LockedValue(0)
        let promptCount = LockedValue(0)
        let firstProbeEntered = expectation(description: "First probe entered")
        let releaseFirstProbe = DispatchSemaphore(value: 0)
        defer { releaseFirstProbe.signal() }

        let gate = AutomationConsentGate(
            probeTimeout: 0.05,
            probeConsent: { _, _ in
                let count = probeCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    firstProbeEntered.fulfill()
                    releaseFirstProbe.wait()
                }
                return .wouldRequireUserConsent
            },
            promptConsent: { _, _ in
                promptCount.withLock { $0 += 1 }
                return true
            }
        )

        XCTAssertTrue(gate.ensureConsent(bundleId: "com.spotify.client"))
        await fulfillment(of: [firstProbeEntered], timeout: 2.0)
        XCTAssertEqual(promptCount.withLock { $0 }, 0)

        releaseFirstProbe.signal()
        let prompted = await waitUntil(timeout: .seconds(1)) {
            _ = gate.ensureConsent(bundleId: "com.spotify.client")
            return promptCount.withLock { $0 } == 1
        }
        XCTAssertTrue(prompted, "A late must-ask answer must reset to idle so the next poll opens the lasting prompt")
    }

    func testStaleProbeReturningAskAfterResetDoesNotOpenPrompt() {
        let probeEntered = expectation(description: "Probe started before reset")
        let releaseProbe = DispatchSemaphore(value: 0)
        defer { releaseProbe.signal() }
        let promptCalls = LockedValue(0)

        let gate = AutomationConsentGate(
            probeTimeout: 1.0,
            probeConsent: { _, _ in
                probeEntered.fulfill()
                releaseProbe.wait()
                return .wouldRequireUserConsent
            },
            promptConsent: { _, _ in
                promptCalls.withLock { $0 += 1 }
                return true
            }
        )

        let done = expectation(description: "First ensureConsent returned")
        DispatchQueue.global().async {
            XCTAssertFalse(gate.ensureConsent(bundleId: "com.spotify.client"))
            done.fulfill()
        }

        wait(for: [probeEntered], timeout: 2.0)
        gate.reset(bundleId: "com.spotify.client")
        releaseProbe.signal()
        wait(for: [done], timeout: 2.0)

        XCTAssertEqual(promptCalls.withLock { $0 }, 0, "A stale check finishing after reset must not open a prompt")
    }

    @MainActor
    func testTransportCommandsToSamePlayerStayOrderedOnSharedQueue() async {
        let firstEntered = expectation(description: "First command started")
        let releaseFirst = DispatchSemaphore(value: 0)
        defer { releaseFirst.signal() }
        let secondStartedEarly = LockedValue(false)
        let order = LockedValue<[String]>([])
        let callCount = LockedValue(0)

        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: { "IDLE" },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { source in
                let call = callCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if call == 1 {
                    order.withLock { $0.append("first") }
                    firstEntered.fulfill()
                    releaseFirst.wait()
                } else {
                    if order.withLock({ $0.isEmpty }) {
                        secondStartedEarly.withLock { $0 = true }
                    }
                    order.withLock { $0.append("second") }
                }
                _ = source
            },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)

        monitor.sendCommand(.playPause, expectedTrackId: "spotify:track:1")
        await fulfillment(of: [firstEntered], timeout: 2.0)

        monitor.sendCommand(.nextTrack, expectedTrackId: "spotify:track:1")
        await assertStaysTrue(
            for: .milliseconds(80),
            "Second command to the same player must wait on the shared queue"
        ) {
            order.withLock { $0 == ["first"] }
        }

        releaseFirst.signal()
        let bothFinished = await waitUntil(timeout: .seconds(1)) {
            order.withLock { $0 == ["first", "second"] }
        }
        XCTAssertTrue(bothFinished)
        XCTAssertFalse(secondStartedEarly.withLock { $0 })
    }

    @MainActor
    func testNeverReturningScriptDoesNotBlockAnotherPlayerAndRecoversOnAnswer() async {
        let scriptCall = LockedValue(0)
        let spotifyScriptEntered = expectation(description: "Spotify script hung")
        let releaseSpotifyScript = DispatchSemaphore(value: 0)
        defer { releaseSpotifyScript.signal() }

        let poller = NativePlayerPoller(
            playerBlocks: [
                (bundleId: "com.spotify.client", block: #"return "SPOTIFY""#),
                (bundleId: "com.apple.Music", block: #"return "MUSIC""#),
            ],
            ensureConsent: { _ in true },
            scriptRunner: { [self] source in
                if source.contains("SPOTIFY") {
                    let call = scriptCall.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    if call == 1 {
                        spotifyScriptEntered.fulfill()
                        releaseSpotifyScript.wait()
                    }
                    return spotifyPlaying("spotify:track:script-recovered")
                }
                return musicPlaying("music:fallback")
            },
            waitTimeout: 0.05,
            scriptTimeout: 0.1
        )
        let deps = SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client", "com.apple.Music"] },
            executeNativeScript: { poller.poll(runningBundleIds: ["com.spotify.client", "com.apple.Music"]) },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            resetNativePlayer: { poller.reset(bundleId: $0) },
            setNativePlayerRecoveryHandler: { poller.setRecoveryHandler($0) },
            observeSystemNotifications: false
        )
        let monitor = SpotifyMonitor(dependencies: deps)
        var updates: [PlaybackSnapshot] = []
        monitor.onUpdate = { updates.append($0) }

        monitor.start(browserMusicEnabled: false)
        defer { monitor.stop() }
        await fulfillment(of: [spotifyScriptEntered], timeout: 2.0)

        let musicPlayed = await waitUntil(timeout: .seconds(1)) {
            updates.last?.track?.id == "music:fallback" && !monitor.isPolling
        }
        XCTAssertTrue(musicPlayed, "A script that never returns must not block another playing player")

        releaseSpotifyScript.signal()
        let recovered = await waitUntil(timeout: .seconds(1)) {
            updates.last?.track?.id == "spotify:track:script-recovered" && !monitor.isPolling
        }
        XCTAssertTrue(recovered, "A player whose script answers late must be read again without reopening BarTune")
    }
}
