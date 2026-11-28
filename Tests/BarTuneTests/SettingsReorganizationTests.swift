@testable import BarTune
import Foundation
import XCTest

final class SettingsReorganizationTests: XCTestCase {
    func testAllSevenSettingsTabsExistInOrderWithMatchingWindowTitles() {
        XCTAssertEqual(
            SettingsTab.allCases,
            [.general, .appearance, .animation, .lyrics, .audioSync, .storage, .about]
        )
        XCTAssertEqual(
            SettingsTab.allCases.map(\.title),
            ["General", "Appearance", "Animation", "Lyrics", "Audio Sync", "Storage", "About"]
        )
        for tab in SettingsTab.allCases {
            XCTAssertEqual(tab.windowTitle, tab.title)
        }
    }

    func testSelectedSettingsPanePersistsAndRestoresNonDefaultTab() throws {
        let suiteName = "bartune.test.settings-tab.\(UUID().uuidString)"
        let ud = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { ud.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(SettingsTab.load(from: ud), .general)

        SettingsTab.save(.audioSync, to: ud)
        XCTAssertEqual(SettingsTab.load(from: ud), .audioSync)

        SettingsTab.save(.storage, to: ud)
        XCTAssertEqual(SettingsTab.load(from: ud), .storage)
    }

    func testIsolateVocalsCannotBeTurnedOnWithoutAnIdleInstalledModel() {
        for mode in [VocalIsolationMode.automatic, .on] {
            XCTAssertFalse(SettingsControlsPolicy.canSelectVocalIsolationMode(mode, vocalModelInstalled: false))
            XCTAssertFalse(
                SettingsControlsPolicy.canSelectVocalIsolationMode(mode, vocalModelInstalled: true, isBusy: true)
            )
            XCTAssertTrue(SettingsControlsPolicy.canSelectVocalIsolationMode(mode, vocalModelInstalled: true))
        }
    }

    func testIsolateVocalsCanAlwaysBeTurnedOffEvenWithoutTheModel() {
        XCTAssertTrue(SettingsControlsPolicy.canSelectVocalIsolationMode(.off, vocalModelInstalled: false))
        XCTAssertTrue(
            SettingsControlsPolicy.canSelectVocalIsolationMode(.off, vocalModelInstalled: false, isBusy: true)
        )
    }

    func testLyricsAlignerModelRemoveDeletesCompiledAndPackageArtifactsAndKeepsVocalSeparator() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bartune-aligner-remove-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let alignerArtifacts = [LyricsAlignerModel.packageName, LyricsAlignerModel.compiledName]
        let separatorArtifacts = [VocalSeparatorModel.packageName, VocalSeparatorModel.compiledName]
        for artifact in alignerArtifacts + separatorArtifacts {
            try FileManager.default.createDirectory(
                at: directory.appendingPathComponent(artifact),
                withIntermediateDirectories: false
            )
        }
        XCTAssertTrue(LyricsAlignerModel.isInstalled(in: directory))

        try LyricsAlignerModel.remove(from: directory)

        XCTAssertFalse(LyricsAlignerModel.isInstalled(in: directory))
        XCTAssertEqual(
            try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)),
            Set(separatorArtifacts)
        )
        XCTAssertNoThrow(try LyricsAlignerModel.remove(from: directory))
    }

    func testAutomationTargetsIncludeSpotifyAppleMusicAndAllSupportedBrowsers() {
        let bundleIds = Set(AppPermissionsChecker.defaultTargets.map(\.bundleId))
        XCTAssertTrue(bundleIds.contains("com.spotify.client"))
        XCTAssertTrue(bundleIds.contains("com.apple.Music"))
        for browser in BrowserMediaMonitor.browsers {
            XCTAssertTrue(bundleIds.contains(browser.bundleId))
        }
        XCTAssertFalse(PermissionAuthorizationState.notInstalled.isGranted)
        XCTAssertFalse(PermissionAuthorizationState.notInstalled.showsOpenSettingsButton)
    }
}
