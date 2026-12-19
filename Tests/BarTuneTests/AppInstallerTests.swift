@testable import BarTune
import Foundation
import os
import XCTest

final class AppInstallerTests: XCTestCase {
    private let bundleID = "com.bartune.tests.app"

    func testInstallReplacesInstalledAppFromDiskImage() throws {
        let root = makeInstallerTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = try makeTestAppBundle(in: applications, identifier: bundleID, version: "0.5.2")
        let dmg = try makeTestDiskImage(in: root, identifier: bundleID, version: "0.5.15")

        let installer = AppInstaller(installedAppURL: installed, bundleIdentifier: bundleID, caskroomDirectories: [])
        XCTAssertNil(installer.installBlocker())
        try installer.install(dmgURL: dmg, expectedVersion: XCTUnwrap(AppVersion("0.5.15")))

        XCTAssertEqual(installedTestAppVersion(at: installed), "0.5.15")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: applications.path),
            ["BarTune.app"],
            "The staged copy and the backup of the old app must not be left behind"
        )
    }

    func testInstallRejectsDiskImageWithAnotherBundleIdentifier() throws {
        let root = makeInstallerTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = try makeTestAppBundle(in: applications, identifier: bundleID, version: "0.5.2")
        let dmg = try makeTestDiskImage(in: root, identifier: "com.example.Other", version: "9.0.0")

        let installer = AppInstaller(installedAppURL: installed, bundleIdentifier: bundleID, caskroomDirectories: [])
        XCTAssertThrowsError(try installer.install(dmgURL: dmg, expectedVersion: XCTUnwrap(AppVersion("9.0.0")))) { error in
            XCTAssertEqual(
                error as? AppInstallError,
                .bundleIdentifierMismatch(expected: bundleID, found: "com.example.Other")
            )
        }
        XCTAssertEqual(installedTestAppVersion(at: installed), "0.5.2")
    }

    func testInstallRejectsDiskImageWhoseAppIsNotTheOfferedVersion() throws {
        let root = makeInstallerTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = try makeTestAppBundle(in: applications, identifier: bundleID, version: "0.5.2")
        let dmg = try makeTestDiskImage(in: root, identifier: bundleID, version: "0.4.0")

        let installer = AppInstaller(installedAppURL: installed, bundleIdentifier: bundleID, caskroomDirectories: [])
        XCTAssertThrowsError(try installer.install(dmgURL: dmg, expectedVersion: XCTUnwrap(AppVersion("9.0.0")))) { error in
            XCTAssertEqual(error as? AppInstallError, .versionMismatch(expected: "9.0.0", found: "0.4.0"))
        }
        XCTAssertEqual(installedTestAppVersion(at: installed), "0.5.2")
    }

    func testFailedCopyLeavesInstalledAppUntouched() throws {
        let root = makeInstallerTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = try makeTestAppBundle(in: applications, identifier: bundleID, version: "0.5.2")
        let source = try makeTestAppBundle(in: root.appendingPathComponent("new"), identifier: bundleID, version: "0.5.15")

        let installer = AppInstaller(
            installedAppURL: installed,
            bundleIdentifier: bundleID,
            caskroomDirectories: [],
            runCommand: { _, arguments in
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: arguments[1]),
                    withIntermediateDirectories: true
                )
                throw CocoaError(.fileWriteOutOfSpace)
            }
        )
        XCTAssertThrowsError(try installer.replaceInstalledApp(with: source))
        XCTAssertEqual(installedTestAppVersion(at: installed), "0.5.2")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: applications.path), ["BarTune.app"])
    }

    func testInstallBlockers() throws {
        let root = makeInstallerTestDirectory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("Locked").path)
            try? FileManager.default.removeItem(at: root)
        }

        let notBundle = AppInstaller(
            installedAppURL: root.appendingPathComponent("debug", isDirectory: true),
            bundleIdentifier: bundleID,
            caskroomDirectories: []
        )
        XCTAssertEqual(notBundle.installBlocker(), .notInAppBundle)

        let caskroom = root.appendingPathComponent("Caskroom/bartune", isDirectory: true)
        try FileManager.default.createDirectory(at: caskroom, withIntermediateDirectories: true)
        let installed = try makeTestAppBundle(in: root.appendingPathComponent("Applications"), identifier: bundleID, version: "0.5.2")
        let homebrew = AppInstaller(installedAppURL: installed, bundleIdentifier: bundleID, caskroomDirectories: [caskroom])
        XCTAssertEqual(homebrew.installBlocker(), .managedByHomebrew)

        let locked = root.appendingPathComponent("Locked", isDirectory: true)
        let lockedApp = try makeTestAppBundle(in: locked, identifier: bundleID, version: "0.5.2")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        let readOnly = AppInstaller(installedAppURL: lockedApp, bundleIdentifier: bundleID, caskroomDirectories: [])
        XCTAssertEqual(readOnly.installBlocker(), .folderNotWritable(locked.path))
    }

    func testInstallVerifiesCodeSignatureWhenEnabled() throws {
        let root = makeInstallerTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = try makeTestAppBundle(in: applications, identifier: bundleID, version: "0.5.2")
        let dmg = try makeTestDiskImage(in: root, identifier: bundleID, version: "0.5.15")

        let invokedCommands = OSAllocatedUnfairLock(initialState: [(String, [String])]())
        let failingInstaller = AppInstaller(
            installedAppURL: installed,
            bundleIdentifier: bundleID,
            caskroomDirectories: [],
            verifyCodeSignature: true,
            runCommand: { exe, args in
                invokedCommands.withLock { $0.append((exe, args)) }
                if exe == "/usr/bin/codesign" {
                    throw NSError(domain: "codesign", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid signature"])
                }
                try AppInstaller.run(exe, args)
            }
        )

        XCTAssertThrowsError(try failingInstaller.install(dmgURL: dmg, expectedVersion: XCTUnwrap(AppVersion("0.5.15")))) { error in
            XCTAssertEqual(error as? AppInstallError, .codeSignatureInvalid("invalid signature"))
        }
        XCTAssertTrue(invokedCommands.withLock { $0.contains { $0.0 == "/usr/bin/codesign" && $0.1.contains("--verify") } })
        XCTAssertEqual(installedTestAppVersion(at: installed), "0.5.2")
    }

    func testInstallRejectsDiskImageNeedingNewerSystem() throws {
        let root = makeInstallerTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = try makeTestAppBundle(in: applications, identifier: bundleID, version: "0.5.2")
        let dmg = try makeTestDiskImage(in: root, identifier: bundleID, version: "0.5.15", minimumSystem: "14.2")

        let installer = AppInstaller(
            installedAppURL: installed,
            bundleIdentifier: bundleID,
            caskroomDirectories: [],
            runningOSVersion: OperatingSystemVersion(majorVersion: 13, minorVersion: 7, patchVersion: 4)
        )
        XCTAssertThrowsError(try installer.install(dmgURL: dmg, expectedVersion: XCTUnwrap(AppVersion("0.5.15")))) { error in
            XCTAssertEqual(error as? AppInstallError, .requiresNewerSystem(required: "14.2"))
        }
        XCTAssertEqual(installedTestAppVersion(at: installed), "0.5.2", "The old app must survive a refused update")
    }

    func testInstallAcceptsDiskImageWithMinimumSystemEqualToRunningOne() throws {
        let root = makeInstallerTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = try makeTestAppBundle(in: applications, identifier: bundleID, version: "0.5.2")
        let dmg = try makeTestDiskImage(in: root, identifier: bundleID, version: "0.5.15", minimumSystem: "13.7.4")

        let installer = AppInstaller(
            installedAppURL: installed,
            bundleIdentifier: bundleID,
            caskroomDirectories: [],
            runningOSVersion: OperatingSystemVersion(majorVersion: 13, minorVersion: 7, patchVersion: 4)
        )
        try installer.install(dmgURL: dmg, expectedVersion: XCTUnwrap(AppVersion("0.5.15")))
        XCTAssertEqual(installedTestAppVersion(at: installed), "0.5.15")
    }

    func testInstallAcceptsDiskImageWithOlderMinimumSystem() throws {
        let root = makeInstallerTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = try makeTestAppBundle(in: applications, identifier: bundleID, version: "0.5.2")
        let dmg = try makeTestDiskImage(in: root, identifier: bundleID, version: "0.5.15", minimumSystem: "13.0")

        let installer = AppInstaller(
            installedAppURL: installed,
            bundleIdentifier: bundleID,
            caskroomDirectories: [],
            runningOSVersion: OperatingSystemVersion(majorVersion: 13, minorVersion: 7, patchVersion: 4)
        )
        try installer.install(dmgURL: dmg, expectedVersion: XCTUnwrap(AppVersion("0.5.15")))
        XCTAssertEqual(installedTestAppVersion(at: installed), "0.5.15")
    }

    func testInstallAcceptsDiskImageWithoutMinimumSystemKey() throws {
        let root = makeInstallerTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = try makeTestAppBundle(in: applications, identifier: bundleID, version: "0.5.2")
        let dmg = try makeTestDiskImage(in: root, identifier: bundleID, version: "0.5.15")

        let installer = AppInstaller(
            installedAppURL: installed,
            bundleIdentifier: bundleID,
            caskroomDirectories: [],
            runningOSVersion: OperatingSystemVersion(majorVersion: 12, minorVersion: 0, patchVersion: 0)
        )
        try installer.install(dmgURL: dmg, expectedVersion: XCTUnwrap(AppVersion("0.5.15")))
        XCTAssertEqual(installedTestAppVersion(at: installed), "0.5.15")
    }

    func testInstallRetriesTransientMountFailureAndSucceeds() throws {
        let root = makeInstallerTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = try makeTestAppBundle(in: applications, identifier: bundleID, version: "0.5.2")
        let fakeDmg = root.appendingPathComponent("BarTune-0.5.15.dmg")
        try Data().write(to: fakeDmg)

        let attach = FakeDiskImageAttach(
            bundleIdentifier: bundleID,
            failCount: 1,
            errorDetail: "hdiutil: attach failed - Resource temporarily unavailable"
        )
        let sleeps = OSAllocatedUnfairLock(initialState: [TimeInterval]())
        let installer = AppInstaller(
            installedAppURL: installed,
            bundleIdentifier: bundleID,
            caskroomDirectories: [],
            runCommand: attach.run,
            sleep: { seconds in sleeps.withLock { $0.append(seconds) } }
        )

        try installer.install(dmgURL: fakeDmg, expectedVersion: XCTUnwrap(AppVersion("0.5.15")))

        XCTAssertEqual(attach.attemptCount, 2)
        XCTAssertEqual(sleeps.withLock { $0 }, [0.5])
        XCTAssertEqual(installedTestAppVersion(at: installed), "0.5.15")
        XCTAssertTrue(attach.didDetach)
    }

    func testInstallStopsRetryingTransientMountFailureAfterMaxAttempts() throws {
        let root = makeInstallerTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications", isDirectory: true)
        let installed = try makeTestAppBundle(in: applications, identifier: bundleID, version: "0.5.2")
        let fakeDmg = root.appendingPathComponent("BarTune-0.5.15.dmg")
        try Data().write(to: fakeDmg)

        let detail = "hdiutil: attach failed - Resource temporarily unavailable"
        let attach = FakeDiskImageAttach(bundleIdentifier: bundleID, failCount: 3, errorDetail: detail)
        let sleeps = OSAllocatedUnfairLock(initialState: [TimeInterval]())
        let installer = AppInstaller(
            installedAppURL: installed,
            bundleIdentifier: bundleID,
            caskroomDirectories: [],
            runCommand: attach.run,
            sleep: { seconds in sleeps.withLock { $0.append(seconds) } }
        )

        XCTAssertThrowsError(try installer.install(dmgURL: fakeDmg, expectedVersion: XCTUnwrap(AppVersion("0.5.15")))) { error in
            XCTAssertEqual(error as? AppInstallError, .mountFailed(detail))
        }
        XCTAssertEqual(attach.attemptCount, 3)
        XCTAssertEqual(sleeps.withLock { $0 }, [0.5, 1.0])
        let recordedMountPoint = try XCTUnwrap(attach.lastMountPointPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordedMountPoint))
        XCTAssertEqual(installedTestAppVersion(at: installed), "0.5.2")
    }

    func testInstallDoesNotRetryNonTransientMountFailures() throws {
        let nonTransientDetails = [
            "hdiutil: attach failed - no mountable file systems",
            "hdiutil: attach failed - Permission denied",
            "hdiutil timed out after 60s",
            "hdiutil: attach failed - checksum failed",
        ]
        for detail in nonTransientDetails {
            let root = makeInstallerTestDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let applications = root.appendingPathComponent("Applications", isDirectory: true)
            let installed = try makeTestAppBundle(in: applications, identifier: bundleID, version: "0.5.2")
            let fakeDmg = root.appendingPathComponent("BarTune-0.5.15.dmg")
            try Data().write(to: fakeDmg)

            let attach = FakeDiskImageAttach(bundleIdentifier: bundleID, failCount: 3, errorDetail: detail)
            let sleeps = OSAllocatedUnfairLock(initialState: [TimeInterval]())
            let installer = AppInstaller(
                installedAppURL: installed,
                bundleIdentifier: bundleID,
                caskroomDirectories: [],
                runCommand: attach.run,
                sleep: { seconds in sleeps.withLock { $0.append(seconds) } }
            )

            XCTAssertThrowsError(try installer.install(dmgURL: fakeDmg, expectedVersion: XCTUnwrap(AppVersion("0.5.15")))) { error in
                XCTAssertEqual(error as? AppInstallError, .mountFailed(detail))
            }
            XCTAssertEqual(attach.attemptCount, 1, "Should not retry: \(detail)")
            XCTAssertEqual(sleeps.withLock { $0 }, [], "Should not sleep: \(detail)")
            let recordedMountPoint = try XCTUnwrap(attach.lastMountPointPath)
            XCTAssertFalse(FileManager.default.fileExists(atPath: recordedMountPoint))
        }
    }
}

private final class FakeDiskImageAttach: Sendable {
    private let bundleIdentifier: String
    private let failCount: Int
    private let errorDetail: String
    private let attempts = OSAllocatedUnfairLock(initialState: 0)
    private let mountPoint = OSAllocatedUnfairLock<String?>(initialState: nil)
    private let detached = OSAllocatedUnfairLock(initialState: false)

    init(bundleIdentifier: String, failCount: Int, errorDetail: String) {
        self.bundleIdentifier = bundleIdentifier
        self.failCount = failCount
        self.errorDetail = errorDetail
    }

    var attemptCount: Int {
        attempts.withLock { $0 }
    }

    var lastMountPointPath: String? {
        mountPoint.withLock { $0 }
    }

    var didDetach: Bool {
        detached.withLock { $0 }
    }

    func run(_ executable: String, _ arguments: [String]) throws {
        if executable == "/usr/bin/hdiutil", arguments.first == "attach" {
            let index = try XCTUnwrap(arguments.firstIndex(of: "-mountpoint")) + 1
            let path = arguments[index]
            mountPoint.withLock { $0 = path }
            let attempt = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt <= failCount {
                throw NSError(
                    domain: "BarTune.AppInstaller",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: errorDetail]
                )
            }
            try makeTestAppBundle(in: URL(fileURLWithPath: path, isDirectory: true), identifier: bundleIdentifier, version: "0.5.15")
        } else if executable == "/usr/bin/hdiutil", arguments.first == "detach" {
            detached.withLock { $0 = true }
        } else if executable == "/usr/bin/ditto" {
            try FileManager.default.copyItem(
                at: URL(fileURLWithPath: arguments[0]),
                to: URL(fileURLWithPath: arguments[1])
            )
        }
    }
}

func makeInstallerTestDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("BarTuneInstallerTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@discardableResult
func makeTestAppBundle(in folder: URL, identifier: String, version: String, minimumSystem: String? = nil) throws -> URL {
    let app = folder.appendingPathComponent("BarTune.app", isDirectory: true)
    let contents = app.appendingPathComponent("Contents", isDirectory: true)
    try FileManager.default.createDirectory(
        at: contents.appendingPathComponent("MacOS", isDirectory: true),
        withIntermediateDirectories: true
    )
    var info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": version]
    if let minimumSystem {
        info["LSMinimumSystemVersion"] = minimumSystem
    }
    try (info as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))
    try Data("#!/bin/sh\n".utf8).write(to: contents.appendingPathComponent("MacOS/BarTune"))
    return app
}

func makeTestDiskImage(in root: URL, identifier: String, version: String, minimumSystem: String? = nil) throws -> URL {
    let staging = root.appendingPathComponent("dmg-staging-\(UUID().uuidString)", isDirectory: true)
    try makeTestAppBundle(in: staging, identifier: identifier, version: version, minimumSystem: minimumSystem)
    try FileManager.default.createSymbolicLink(
        at: staging.appendingPathComponent("Applications"),
        withDestinationURL: URL(fileURLWithPath: "/Applications")
    )
    let dmg = root.appendingPathComponent("BarTune-\(version).dmg")
    try AppInstaller.run("/usr/bin/hdiutil", [
        "create", "-quiet", "-volname", "BarTune", "-srcfolder", staging.path, "-ov", "-format", "UDZO", dmg.path,
    ])
    try FileManager.default.removeItem(at: staging)
    return dmg
}

func installedTestAppVersion(at app: URL) -> String? {
    NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
}
