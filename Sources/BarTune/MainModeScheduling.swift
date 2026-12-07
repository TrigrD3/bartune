import AppKit
import Foundation

/// Scheduling that survives an open `NSMenu`.
///
/// While a menu is open, AppKit runs the main run loop in
/// `RunLoop.Mode.eventTracking`. `Timer.scheduledTimer` registers only in
/// `.default`, and `.receive(on: RunLoop.main)` delivers only there too, so
/// both pause until the menu closes — freezing playback tracking, lyric
/// updates, and overlay rendering. Registering timers for `.common` modes and
/// delivering Combine events through the main queue, which drains in every
/// run loop mode, keeps those flows alive while the menu is open.
enum MainModeScheduling {
    /// A timer that fires in every run loop mode, not just `.default`.
    static func scheduledTimer(
        timeInterval: TimeInterval,
        repeats: Bool,
        tolerance: TimeInterval? = nil,
        block: @escaping (Timer) -> Void
    ) -> Timer {
        let timer = Timer(timeInterval: timeInterval, repeats: repeats, block: block)
        if let tolerance {
            timer.tolerance = tolerance
        }
        RunLoop.main.add(timer, forMode: .common)
        // Some environments (e.g. the XCTest runner) never register the tracking
        // mode in the common set, so add it explicitly to stay menu-safe there.
        RunLoop.main.add(timer, forMode: .eventTracking)
        return timer
    }

    /// A mode-safe `receive(on:)` scheduler: like `RunLoop.main` it delivers on
    /// the main thread, but in every run loop mode instead of `.default` only.
    static let scheduler: DispatchQueue = .main
}
