import XCTest

// The only wait helpers in the tests; `tests_shared_wait` in .swiftlint.yml bans copies and Thread.sleep.
// Prefer an injected gate, clock or hook: wait only for something the code under test does on its own schedule.

private let pollInterval = Duration.milliseconds(5)

/// Polls `condition` until it holds, sleeping between checks so the main run loop and background work keep running.
/// Fails the calling test after `timeout`.
@MainActor
@discardableResult
func waitUntil(
    timeout: Duration = .seconds(2),
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !condition() {
        guard clock.now < deadline else {
            XCTFail("waitUntil timed out after \(timeout)", file: file, line: line)
            return false
        }
        try? await Task.sleep(for: pollInterval)
    }
    return true
}

/// Checks `condition` for the whole of `duration` and fails the calling test the first time it is false:
/// the one fixed-length wait, for asserting that something does not happen.
@MainActor
func assertStaysTrue(
    for duration: Duration,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () -> Bool
) async {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: duration)
    while true {
        guard condition() else {
            XCTFail("condition became false within \(duration). \(message())", file: file, line: line)
            return
        }
        guard clock.now < deadline else { return }
        try? await Task.sleep(for: pollInterval)
    }
}
