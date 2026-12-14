import XCTest

private let pollInterval = Duration.milliseconds(5)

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
