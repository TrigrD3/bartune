#if DEBUG
import Foundation

struct DebugPlaybackFixture: Decodable, Sendable {
    static let environmentKey = "BARTUNE_DEBUG_FIXTURE"
    static let trackId = "spotify:track:bartune-debug-fixture"

    let title: String
    let artist: String
    let album: String?
    let duration: Double
    let position: Double?
    let lrc: String

    static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Self? {
        guard let path = environment[environmentKey] else { return nil }
        do {
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        } catch {
            fatalError("\(environmentKey)=\(path) is not a readable fixture: \(error)")
        }
    }

    func monitorDependencies(
        now: @escaping @Sendable () -> PlaybackClock.Instant = { PlaybackClock.now() }
    ) -> SpotifyMonitor.Dependencies {
        let start = now()
        let transport = FixtureTransport()
        return SpotifyMonitor.Dependencies(
            runningBundleIds: { ["com.spotify.client"] },
            executeNativeScript: { [self] in
                let played = transport.played(at: now().timeIntervalSince(start))
                return pollResult(elapsed: played.seconds, isPlaying: played.isPlaying)
            },
            pollBrowser: { _, _ in nil },
            executeTransportScript: { source in
                if source.contains("playpause") {
                    transport.togglePlayPause(at: now().timeIntervalSince(start))
                }
            },
            now: now,
            observeSystemNotifications: false
        )
    }

    func pollResult(elapsed: TimeInterval, isPlaying: Bool = true) -> String {
        let seconds = ((position ?? 0) + elapsed).truncatingRemainder(dividingBy: duration)
        return ["SPOTIFY", isPlaying ? "playing" : "paused", Self.trackId, title, artist, album ?? "", String(duration * 1000), String(seconds), ""]
            .joined(separator: "\u{1F}")
    }

    func seedLyrics(into cache: LyricsDiskCache = .default) {
        cache.save(trackId: Self.trackId, lines: LRCParser.parse(lrc), title: title, artist: artist)
    }

    static func visualizerLevels(at seconds: Double) -> VisualizerLevels {
        let bands = (0..<VisualizerLevels.bandCount).map { band -> Float in
            let offset = Double(band)
            let rate: Double = 1.7 + offset * 0.9
            let wave: Double = sin(seconds * rate + offset)
            return Float(0.5 + 0.45 * wave)
        }
        let loudness: Double = 0.6 + 0.3 * sin(seconds)
        let beat = max(0, seconds) * 2
        let beatCount = UInt32(beat.rounded(.down))
        let sinceBeat: Double = beat - Double(beatCount)
        let pulse = Float(exp(-sinceBeat * 4))
        return VisualizerLevels(
            bands: bands,
            loudness: Float(loudness),
            pulse: pulse,
            beatPulse: pulse,
            beatCount: beatCount
        )
    }
}

final class FixtureTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var pausedAt: Double?
    private var pausedTotal = 0.0

    func togglePlayPause(at elapsed: Double) {
        lock.withLock {
            if let pausedAt {
                pausedTotal += elapsed - pausedAt
                self.pausedAt = nil
            } else {
                pausedAt = elapsed
            }
        }
    }

    func played(at elapsed: Double) -> (seconds: Double, isPlaying: Bool) {
        lock.withLock {
            ((pausedAt ?? elapsed) - pausedTotal, pausedAt == nil)
        }
    }
}

final class FixtureVisualizerCapture: VisualizerCapturing {
    static let frameInterval = 1.0 / 30
    private var timer: Timer?

    @MainActor
    func start(targetBundleIds _: Set<String>, handlers: VisualizerCaptureHandlers) async {
        let started = ProcessInfo.processInfo.systemUptime
        timer = MainModeScheduling.scheduledTimer(timeInterval: Self.frameInterval, repeats: true) { _ in
            let now = ProcessInfo.processInfo.systemUptime
            let levels = DebugPlaybackFixture.visualizerLevels(at: now - started)
            handlers.onFrames([VisualizerFrame(uptime: now, levels: levels, isAudible: true)])
        }
        await Task.yield()
        handlers.onFirstAudible()
    }

    @MainActor
    func stop() {
        timer?.invalidate()
        timer = nil
    }
}
#endif
