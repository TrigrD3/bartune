import AppKit
import Foundation

enum AppInstallError: LocalizedError, Equatable {
    case notInAppBundle
    case managedByHomebrew
    case folderNotWritable(String)
    case mountFailed(String)
    case appNotFoundInImage
    case bundleIdentifierMismatch(expected: String, found: String?)
    case versionMismatch(expected: String, found: String?)
    case requiresNewerSystem(required: String)
    case codeSignatureInvalid(String)
    case replaceFailed(String)

    var errorDescription: String? {
        switch self {
        case .notInAppBundle:
            return "BarTune isn't running from an app bundle, so it can't replace itself."
        case .managedByHomebrew:
            return "BarTune was installed with Homebrew. Run `brew upgrade --cask bartune` to update it."
        case let .folderNotWritable(path):
            return "BarTune can't write to \(path), so it can't replace itself."
        case let .mountFailed(detail):
            return "Couldn't open the downloaded disk image: \(detail)"
        case .appNotFoundInImage:
            return "The downloaded disk image doesn't contain BarTune.app."
        case let .bundleIdentifierMismatch(expected, found):
            return "The app in the disk image is \(found ?? "unidentified"), not \(expected)."
        case let .versionMismatch(expected, found):
            return "The app in the disk image is version \(found ?? "unknown"), not \(expected), so it wasn't installed."
        case let .requiresNewerSystem(required):
            return "This update needs macOS \(required) or later."
        case let .codeSignatureInvalid(detail):
            return "The downloaded app failed code signature verification: \(detail)"
        case let .replaceFailed(detail):
            return "Couldn't replace BarTune: \(detail)"
        }
    }
}

struct AppInstaller: Sendable {
    typealias CommandRunner = @Sendable (_ executable: String, _ arguments: [String]) throws -> Void

    static let caskroomDirectories = [
        URL(fileURLWithPath: "/opt/homebrew/Caskroom/bartune", isDirectory: true),
        URL(fileURLWithPath: "/usr/local/Caskroom/bartune", isDirectory: true),
    ]

    let installedAppURL: URL
    let bundleIdentifier: String
    let caskroomDirectories: [URL]
    let verifyCodeSignature: Bool
    /// The system the new app must run on; injectable so tests can stub a Mac that is too old.
    let runningOSVersion: OperatingSystemVersion
    let runCommand: CommandRunner

    init(
        installedAppURL: URL,
        bundleIdentifier: String,
        caskroomDirectories: [URL] = AppInstaller.caskroomDirectories,
        verifyCodeSignature: Bool = false,
        runningOSVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        runCommand: @escaping CommandRunner = AppInstaller.run
    ) {
        self.installedAppURL = installedAppURL
        self.bundleIdentifier = bundleIdentifier
        self.caskroomDirectories = caskroomDirectories
        self.verifyCodeSignature = verifyCodeSignature
        self.runningOSVersion = runningOSVersion
        self.runCommand = runCommand
    }

    static func current() -> AppInstaller {
        AppInstaller(
            installedAppURL: Bundle.main.bundleURL,
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "",
            verifyCodeSignature: true
        )
    }

    /// Why this copy of BarTune can't replace itself, or nil when it can.
    func installBlocker() -> AppInstallError? {
        let fileManager = FileManager.default
        guard installedAppURL.pathExtension == "app", !bundleIdentifier.isEmpty else {
            return .notInAppBundle
        }
        if caskroomDirectories.contains(where: { fileManager.fileExists(atPath: $0.path) }) {
            return .managedByHomebrew
        }
        let folder = installedAppURL.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: folder.path) else {
            return .folderNotWritable(folder.path)
        }
        return nil
    }

    /// Mounts a verified DMG, then swaps its BarTune.app in for the installed one.
    /// `expectedVersion` is the release offered: the signature covers only the DMG, not the tag it was posted under.
    func install(dmgURL: URL, expectedVersion: AppVersion) throws {
        if let blocker = installBlocker() {
            throw blocker
        }

        let fileManager = FileManager.default
        let mountPoint = fileManager.temporaryDirectory
            .appendingPathComponent("BarTune-update-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        do {
            try runCommand("/usr/bin/hdiutil", [
                "attach", dmgURL.path, "-mountpoint", mountPoint.path,
                "-readonly", "-nobrowse", "-noautoopen",
            ])
        } catch {
            try? fileManager.removeItem(at: mountPoint)
            throw AppInstallError.mountFailed(error.localizedDescription)
        }
        defer {
            try? runCommand("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force"])
            try? fileManager.removeItem(at: mountPoint)
        }

        let newAppURL = mountPoint.appendingPathComponent("BarTune.app", isDirectory: true)
        guard fileManager.fileExists(atPath: newAppURL.path) else {
            throw AppInstallError.appNotFoundInImage
        }
        // Read Info.plist directly: Bundle(url:) caches by path and the mount path is fresh anyway.
        let info = NSDictionary(contentsOf: newAppURL.appendingPathComponent("Contents/Info.plist"))
        let foundIdentifier = info?["CFBundleIdentifier"] as? String
        guard foundIdentifier == bundleIdentifier else {
            throw AppInstallError.bundleIdentifierMismatch(expected: bundleIdentifier, found: foundIdentifier)
        }
        let foundVersion = info?["CFBundleShortVersionString"] as? String
        guard foundVersion.flatMap(AppVersion.init) == expectedVersion else {
            throw AppInstallError.versionMismatch(expected: expectedVersion.formatted, found: foundVersion)
        }
        if let minimumSystem = (info?["LSMinimumSystemVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let required = AppVersion(minimumSystem),
           let running = Self.appVersion(of: runningOSVersion),
           required > running {
            throw AppInstallError.requiresNewerSystem(required: minimumSystem)
        }
        if verifyCodeSignature {
            do {
                try runCommand("/usr/bin/codesign", ["--verify", "--deep", "--strict", newAppURL.path])
            } catch {
                throw AppInstallError.codeSignatureInvalid(error.localizedDescription)
            }
        }

        try replaceInstalledApp(with: newAppURL)
    }

    /// The running system as a comparable version, e.g. 14.2 -> "14.2.0"; nil only when it can't be formed.
    static func appVersion(of osVersion: OperatingSystemVersion) -> AppVersion? {
        AppVersion("\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)")
    }

    /// Copies next to the installed app first, then atomically swaps it into place.
    func replaceInstalledApp(with sourceAppURL: URL) throws {
        let fileManager = FileManager.default
        let folder = installedAppURL.deletingLastPathComponent()
        let stagedURL = folder.appendingPathComponent(".BarTune-update-\(UUID().uuidString).app", isDirectory: true)

        do {
            try runCommand("/usr/bin/ditto", [sourceAppURL.path, stagedURL.path])
        } catch {
            try? fileManager.removeItem(at: stagedURL)
            throw AppInstallError.replaceFailed(error.localizedDescription)
        }

        do {
            _ = try fileManager.replaceItemAt(installedAppURL, withItemAt: stagedURL)
        } catch {
            try? fileManager.removeItem(at: stagedURL)
            throw AppInstallError.replaceFailed(error.localizedDescription)
        }
    }

    static func run(_ executable: String, _ arguments: [String]) throws {
        try run(executable, arguments, timeoutSeconds: 60)
    }

    static func run(_ executable: String, _ arguments: [String], timeoutSeconds: TimeInterval) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stderrURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTune-stderr-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: stderrURL) }
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)
        defer { try? stderrHandle.close() }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrHandle
        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }
        try process.run()
        if exitSemaphore.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            process.terminate()
            if exitSemaphore.wait(timeout: .now() + 2) == .timedOut {
                Darwin.kill(process.processIdentifier, SIGKILL)
                _ = exitSemaphore.wait(timeout: .now() + 2)
            }
            throw NSError(
                domain: "BarTune.AppInstaller",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "\((executable as NSString).lastPathComponent) timed out after \(Int(timeoutSeconds))s"]
            )
        }
        let errorData = (try? Data(contentsOf: stderrURL)) ?? Data()
        guard process.terminationStatus == 0 else {
            let message = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(
                domain: "BarTune.AppInstaller",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: message.isEmpty
                    ? "\((executable as NSString).lastPathComponent) exited with status \(process.terminationStatus)"
                    : message
                ]
            )
        }
    }

    /// Opens the app again once this process has exited, then quits.
    @MainActor
    static func relaunch(appURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.arguments = [
            "-c",
            "i=0; while /bin/kill -0 \"$1\" 2>/dev/null && [ \"$i\" -lt 100 ]; do /bin/sleep 0.2; i=$((i+1)); done; /usr/bin/open \"$2\"",
            "sh", String(ProcessInfo.processInfo.processIdentifier), appURL.path,
        ]
        try process.run()
        NSApp.terminate(nil)
    }
}
