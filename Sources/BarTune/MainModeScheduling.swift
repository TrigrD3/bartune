import AppKit
import Foundation

enum MainModeScheduling {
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
        RunLoop.main.add(timer, forMode: .eventTracking)
        return timer
    }

    static let scheduler: DispatchQueue = .main
}
