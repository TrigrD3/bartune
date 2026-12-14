import Foundation

extension URLRequest {
    mutating func setBarTuneUserAgent(version: String = AppVersionInfo.fromBundle().userAgentVersion) {
        setValue("BarTune/\(version) (macOS)", forHTTPHeaderField: "User-Agent")
    }
}
