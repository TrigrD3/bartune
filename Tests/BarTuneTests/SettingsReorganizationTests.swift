@testable import BarTune
import Foundation
import CoreML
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

    func testSelectedSettingsPanePersistsAndRestoresNonDefaultTab() {
        let ud = InMemoryUserDefaults()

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
        XCTAssertTrue(LyricsAlignerModel.isLegacyInstalled(in: directory))

        try LyricsAlignerModel.removeLegacy(from: directory)

        XCTAssertFalse(LyricsAlignerModel.isLegacyInstalled(in: directory))
        XCTAssertEqual(
            try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)),
            Set(separatorArtifacts)
        )
        XCTAssertNoThrow(try LyricsAlignerModel.removeLegacy(from: directory))
    }

    func testEachAlignmentModelInstallsAndRemovesOnItsOwn() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bartune-aligner-variants-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        func install(_ name: String) throws {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: false)
        }

        try install(LyricsAlignerModel.compiledName)
        XCTAssertNil(LyricsAlignerModel.activeVariant(preferring: .neuralEngine, in: directory), "only the older model")

        try install(AlignerModelVariant.gpu.compiledName)
        XCTAssertEqual(LyricsAlignerModel.activeVariant(preferring: .neuralEngine, in: directory), .gpu, "falls back to the other")

        try install(AlignerModelVariant.neuralEngine.compiledName)
        XCTAssertEqual(LyricsAlignerModel.activeVariant(preferring: .neuralEngine, in: directory), .neuralEngine)
        XCTAssertEqual(LyricsAlignerModel.activeVariant(preferring: .gpu, in: directory), .gpu)

        try LyricsAlignerModel.writeMusicAlignerNotice(in: directory)
        let notice = directory.appendingPathComponent(AlignerModelVariant.noticeFileName)
        try LyricsAlignerModel.remove(.gpu, from: directory)

        XCTAssertTrue(FileManager.default.fileExists(atPath: notice.path), "kept while a music model remains")
        XCTAssertFalse(LyricsAlignerModel.isInstalled(.gpu, in: directory))
        XCTAssertTrue(LyricsAlignerModel.isInstalled(.neuralEngine, in: directory))
        XCTAssertTrue(LyricsAlignerModel.isLegacyInstalled(in: directory))
        XCTAssertEqual(LyricsAlignerModel.activeVariant(preferring: .gpu, in: directory), .neuralEngine)

        try LyricsAlignerModel.remove(.neuralEngine, from: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: notice.path), "removed with the last music model")
        XCTAssertTrue(LyricsAlignerModel.isLegacyInstalled(in: directory))
    }

    func testMusicAlignerNoticeCreditsTheOriginalModelsAndCarriesTheirLicense() {
        let notice = AlignerModelVariant.notice
        XCTAssertTrue(notice.contains("mrfakename/w2v-bert-2.0-music-lyrics-ctc"))
        XCTAssertTrue(notice.contains("facebook/w2v-bert-2.0"))
        XCTAssertTrue(notice.contains("MIT License"))
        XCTAssertTrue(notice.contains("Permission is hereby granted"))
        XCTAssertTrue(AlignerModelVariant.credit.contains("mrfakename"))
        XCTAssertTrue(AlignerModelVariant.credit.contains("Meta"))
    }

    func testAlignmentModelDownloadsAreDistinctPreReleaseAssets() {
        let names = AlignerModelVariant.allCases.map(\.compiledName) + [LyricsAlignerModel.compiledName]
        XCTAssertEqual(Set(names).count, names.count)
        for variant in AlignerModelVariant.allCases {
            XCTAssertTrue(variant.downloadURLString.contains("/releases/download/lyrics-aligner-model-2/"))
            XCTAssertTrue(variant.downloadURLString.hasSuffix(variant.packageName + ".zip"))
            XCTAssertEqual(variant.downloadSHA256.count, 64)
            XCTAssertTrue(variant.downloadSHA256.allSatisfy(\.isHexDigit))
        }
        XCTAssertEqual(AlignerModelVariant.neuralEngine.computeUnits, .cpuAndNeuralEngine)
        XCTAssertEqual(AlignerModelVariant.gpu.computeUnits, .cpuAndGPU)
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
