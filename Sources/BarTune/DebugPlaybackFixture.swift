#if DEBUG
import Foundation

/// Debug builds only: `BARTUNE_DEBUG_FIXTURE=<path to JSON>` replaces every player with one fixture track and
/// seeds its lyrics into the lyrics cache, so the verify-bartune skill can drive the overlay and timing editor
/// without sending AppleScript to the Spotify or Music the Mac's owner is listening to.
struct DebugPlaybackFixture: Decodable, Sendable {
    static let environmentKey = "BARTUNE_DEBUG_FIXTURE"
    static let trackId = "spotify:track:bartune-debug-fixture"

    let title: String
    let artist: String
    let album: String?
    let duration: Double
    /// Seconds into the track at launch; playback advances in real time and loops at `duration`.
    let position: Double?
    /// LRC, enhanced (`<mm:ss.xx>` word stamps) or plain.
    let lrc: String

    static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Self? {
        guard let path = environment[environmentKey] else { return nil }
        do {
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        } catch {
            fatalError("\(environmentKey)=\(path) is not a readable fixture: \(error)")
        }
    }

    /// The fixture always plays in "Spotify"; transport commands do nothing.
    func monitorDependencies(
        now: @escaping @Sendable () -> PlaybackClock.Instant = { PlaybackClock.now() }
    ) -> SpotifyMonitor.Dependencies {
        let start = now()
        return SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: { [self] in pollResult(elapsed: now().timeIntervalSince(start)) },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { _ in },
            now: now,
            observeSystemNotifications: false
        )
    }

    /// What Spotify's AppleScript block returns, duration in milliseconds.
    func pollResult(elapsed: TimeInterval) -> String {
        let seconds = ((position ?? 0) + elapsed).truncatingRemainder(dividingBy: duration)
        return ["SPOTIFY", "playing", Self.trackId, title, artist, album ?? "", String(duration * 1000), String(seconds), ""]
            .joined(separator: "\u{1F}")
    }

    func seedLyrics(into cache: LyricsDiskCache = .default) {
        cache.save(trackId: Self.trackId, lines: LRCParser.parse(lrc), title: title, artist: artist)
    }
}
#endif
