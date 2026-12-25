@testable import BarTune
import XCTest

final class ConsentCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var grantsConsent = true

    func record(_ bundleId: String) -> Bool {
        lock.withLock { entries.append(bundleId) }
        return grantsConsent
    }

    var recorded: [String] {
        lock.withLock { entries }
    }
}

final class ScriptRunRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var result: String?

    func record(_ source: String) -> String? {
        lock.withLock { entries.append(source) }
        return result
    }

    var recorded: [String] {
        lock.withLock { entries }
    }
}

final class AutomationConsentGateTests: XCTestCase {
    func testAsksForConsentOncePerTargetOnceGranted() {
        let recorder = ConsentCallRecorder()
        let gate = AutomationConsentGate(requestConsent: recorder.record)
        XCTAssertTrue(gate.ensureConsent(bundleId: "com.apple.Safari"))
        XCTAssertTrue(gate.ensureConsent(bundleId: "com.apple.Safari"))
        gate.ensureConsent(bundleId: "com.google.Chrome")
        XCTAssertEqual(recorder.recorded, ["com.apple.Safari", "com.google.Chrome"])
        XCTAssertTrue(AutomationConsentGate.alwaysGranted.ensureConsent(bundleId: "com.apple.Safari"))
    }

    func testAsksAgainWhileConsentIsNotGranted() {
        let recorder = ConsentCallRecorder()
        recorder.grantsConsent = false
        let gate = AutomationConsentGate(requestConsent: recorder.record)
        XCTAssertFalse(gate.ensureConsent(bundleId: "com.apple.Safari"))
        XCTAssertFalse(gate.ensureConsent(bundleId: "com.apple.Safari"))
        XCTAssertEqual(recorder.recorded.count, 2, "an unanswered or denied target is asked again")
    }

    func testLiveConsentRequestResolvesForAMissingTarget() {
        XCTAssertFalse(AutomationConsentGate.requestLiveConsent(bundleId: "com.bartune.missingtarget"))
    }

    func testLiveConsentAsksTheUserSoThePromptStaysOpenUntilAnswered() {
        var askedUserFlags: [Bool] = []
        var descriptorTypes: [DescType] = []
        let granted = AutomationConsentGate.requestLiveConsent(
            bundleId: "com.bartune.missingtarget",
            processIdentifier: { _ in 12345 },
            determinePermission: { descriptor, asksUserIfNeeded in
                askedUserFlags.append(asksUserIfNeeded)
                descriptorTypes.append(descriptor.pointee.descriptorType)
                return true
            }
        )
        XCTAssertTrue(granted)
        XCTAssertEqual(askedUserFlags, [true], "the permission request must ask, so the prompt stays open until answered")
        XCTAssertEqual(descriptorTypes, [DescType(typeKernelProcessID)], "the permission request must address the target by process ID, not bundle ID")
    }

    func testLiveDependenciesAskRunningPlayersForConsent() {
        let recorder = ConsentCallRecorder()
        let scriptRecorder = ScriptRunRecorder()
        scriptRecorder.result = "IDLE"
        let dependencies = SpotifyMonitor.Dependencies.live(
            automationConsent: AutomationConsentGate(requestConsent: recorder.record),
            runningBundleIds: { ["com.apple.Music"] },
            scriptRunner: { scriptRecorder.record($0) }
        )
        XCTAssertEqual(dependencies.executeNativeScript(), "IDLE")
        XCTAssertEqual(recorder.recorded, ["com.apple.Music"], "the live wiring must ask each running player for consent before its Apple Event")
        XCTAssertEqual(scriptRecorder.recorded.count, 1, "the injected runner stands in for the real Apple Event")
    }

    func testPollAsksRunningBrowsersForConsentBeforeScripting() {
        let recorder = ConsentCallRecorder()
        let monitor = BrowserMediaMonitor(
            listTabs: { _ in [] },
            automationConsent: AutomationConsentGate(requestConsent: recorder.record)
        )
        XCTAssertNil(monitor.poll(runningBundleIds: ["com.apple.Safari"]))
        XCTAssertEqual(recorder.recorded, ["com.apple.Safari"])
    }

    func testSendCommandAsksTheActiveBrowserForConsent() throws {
        let recorder = ConsentCallRecorder()
        let tab = BrowserTabDescriptor(windowIndex: 1, tabIndex: 1, url: "https://open.spotify.com/track/1")
        let payload = [
            "BROWSER", "playing", "browser:open.spotify.com:Song|Artist", "Song", "Artist",
            "", "90", "0", "", "", "1", tab.url,
        ].joined(separator: "\u{1F}")
        let chrome = try XCTUnwrap(BrowserMediaMonitor.browsers.first { $0.bundleId == "com.google.Chrome" })
        let monitor = BrowserMediaMonitor(
            listTabs: { _ in [tab] },
            probeTab: { _, _ in payload },
            automationConsent: AutomationConsentGate(requestConsent: recorder.record)
        )
        monitor.pollBrowser(chrome)
        var executedScripts: [String] = []
        monitor.sendCommand(.playPause, runningBundleIds: ["com.google.Chrome"], scriptRunner: { executedScripts.append($0) })
        XCTAssertEqual(recorder.recorded, ["com.google.Chrome"])
        XCTAssertEqual(executedScripts.count, 1, "the command script still runs after consent")
    }

    func testNativePlayerPollerAsksRunningPlayersForConsent() {
        let recorder = ConsentCallRecorder()
        let poll = SpotifyMonitor.nativePlayerPoller(
            playerBlocks: [(bundleId: "com.spotify.client", block: "set unused to 0")],
            ensureConsent: recorder.record
        )
        XCTAssertEqual(poll(["com.spotify.client"]), "IDLE")
        XCTAssertEqual(recorder.recorded, ["com.spotify.client"])

        let scriptedRecorder = ConsentCallRecorder()
        let scriptedRunner = ScriptRunRecorder()
        scriptedRunner.result = "SPOTIFY\u{1F}playing"
        let scripted = SpotifyMonitor.nativePlayerPoller(
            playerBlocks: [(bundleId: "com.spotify.client", block: "set unused to 0")],
            ensureConsent: scriptedRecorder.record,
            scriptRunner: { scriptedRunner.record($0) }
        )
        XCTAssertEqual(scripted(["com.spotify.client"]), "SPOTIFY\u{1F}playing", "the injected runner replaces the real Apple Event")
        XCTAssertEqual(scriptedRecorder.recorded, ["com.spotify.client"], "consent still precedes the script")
    }
}
