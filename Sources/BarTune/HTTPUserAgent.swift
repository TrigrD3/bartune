import Foundation

extension URLRequest {
    /// Sets BarTune's one User-Agent, `BarTune/<version> (macOS)`. Every request sets it here
    /// (SwiftLint `user_agent_owner`), because hand-written copies kept reporting a stale version.
    mutating func setBarTuneUserAgent(version: String = AppVersionInfo.fromBundle().userAgentVersion) {
        setValue("BarTune/\(version) (macOS)", forHTTPHeaderField: "User-Agent")
    }
}
