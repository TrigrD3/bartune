import Foundation

/// Monotonic playback clock backed by `ContinuousClock`, which is unaffected by system wall-clock
/// changes (manual adjustments or NTP steps) and keeps counting across sleep (unlike `systemUptime`).
enum PlaybackClock {
    typealias Instant = ContinuousClock.Instant

    static func now() -> Instant {
        ContinuousClock.now
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) * 1e-18
    }
}

extension ContinuousClock.Instant {
    func timeIntervalSince(_ other: ContinuousClock.Instant) -> TimeInterval {
        other.duration(to: self).timeInterval
    }

    func addingTimeInterval(_ seconds: TimeInterval) -> ContinuousClock.Instant {
        advanced(by: .seconds(seconds))
    }

    static func midpoint(
        _ start: ContinuousClock.Instant,
        _ end: ContinuousClock.Instant
    ) -> ContinuousClock.Instant {
        start.advanced(by: start.duration(to: end) / 2)
    }
}
