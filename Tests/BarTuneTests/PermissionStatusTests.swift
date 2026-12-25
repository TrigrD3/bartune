import ApplicationServices
@testable import BarTune
import XCTest

final class PermissionStatusTests: XCTestCase {
    func testMapsAutomationStatuses() {
        XCTAssertEqual(PermissionAuthorizationState.fromAutomationStatus(noErr), .granted)
        XCTAssertEqual(PermissionAuthorizationState.fromAutomationStatus(OSStatus(errAEEventNotPermitted)), .denied)
        XCTAssertEqual(PermissionAuthorizationState.fromAutomationStatus(OSStatus(procNotFound)), .targetNotRunning)
        XCTAssertEqual(
            PermissionAuthorizationState.fromAutomationStatus(OSStatus(errAEEventWouldRequireUserConsent)),
            .notRequested
        )
    }

    func testAudioCapturePermissionInfoReportsSystemAudioRecording() {
        let idle = AudioCapturePermissionInfo.resolve(
            processTapPermission: .unknown,
            audioSyncStatus: .idle
        )
        XCTAssertEqual(idle.title, "System Audio Recording")
        XCTAssertEqual(idle.settingsURL, "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")
        XCTAssertEqual(idle.state, .requestedOnUse)
        XCTAssertFalse(idle.state.isGranted)

        let granted = AudioCapturePermissionInfo.resolve(
            processTapPermission: .granted,
            audioSyncStatus: .syncing(engine: .lyricsAlignment, alignedLines: 2, totalLines: 10)
        )
        XCTAssertEqual(granted.state, .granted)
        XCTAssertTrue(granted.state.isGranted)

        let denied = AudioCapturePermissionInfo.resolve(
            processTapPermission: .denied,
            audioSyncStatus: .permissionRequired("Could not create audio process tap")
        )
        XCTAssertEqual(denied.state, .denied)
    }

    func testAudioCapturePermissionInfoTreatsSilenceAsUnverified() {
        let info = AudioCapturePermissionInfo.resolve(
            processTapPermission: .granted,
            audioSyncStatus: .processTapNoAudioWarning
        )

        XCTAssertEqual(info.state, .unverified)
    }

    func testAudioCapturePermissionInfoKeepsConfirmedDenialAcrossTrackStatuses() {
        let info = AudioCapturePermissionInfo.resolve(
            processTapPermission: .denied,
            audioSyncStatus: .cached(.lyricsAlignment)
        )

        XCTAssertEqual(info.state, .denied)
        XCTAssertFalse(info.state.isGranted)
    }

    func testCheckAutomationUsesProcessIdentifierAndSkipsNonRunningApps() {
        var called = false
        var descriptorTypes: [DescType] = []

        let notInstalled = AppPermissionsChecker.checkAutomation(
            bundleIdentifier: "com.spotify.client",
            isInstalled: { _ in false },
            processIdentifier: { _ in
                called = true
                return 4321
            },
            determineStatus: { _, _ in
                called = true
                return noErr
            }
        )
        XCTAssertEqual(notInstalled, .notInstalled)
        XCTAssertFalse(called, "An uninstalled app must not be queried")

        let notRunning = AppPermissionsChecker.checkAutomation(
            bundleIdentifier: "com.spotify.client",
            isInstalled: { _ in true },
            processIdentifier: { _ in nil },
            determineStatus: { _, _ in
                called = true
                return noErr
            }
        )
        XCTAssertEqual(notRunning, .targetNotRunning)
        XCTAssertFalse(called, "A non-running app must not be queried with a bundle ID descriptor")

        let granted = AppPermissionsChecker.checkAutomation(
            bundleIdentifier: "com.spotify.client",
            isInstalled: { _ in true },
            processIdentifier: { _ in 4321 },
            determineStatus: { target, asksUser in
                descriptorTypes.append(target.pointee.descriptorType)
                XCTAssertFalse(asksUser)
                return noErr
            }
        )
        XCTAssertEqual(granted, .granted)
        XCTAssertEqual(descriptorTypes, [DescType(typeKernelProcessID)])
    }
}
