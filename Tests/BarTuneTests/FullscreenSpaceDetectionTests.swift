import AppKit
@testable import BarTune
import XCTest

final class FullscreenSpaceDetectionTests: XCTestCase {
    private func display(_ identifier: String, currentSpaceType: Any?) -> [String: Any] {
        var entry: [String: Any] = ["Display Identifier": identifier]
        if let currentSpaceType {
            entry["Current Space"] = ["ManagedSpaceID": 7, "type": currentSpaceType]
        }
        return entry
    }

    func testFullscreenSpaceTypeHidesOnlyTheMatchingDisplay() {
        let spaces = [
            display("other", currentSpaceType: FullscreenSpaceDetection.fullscreenSpaceType),
            display("main", currentSpaceType: FullscreenSpaceDetection.fullscreenSpaceType),
        ]
        XCTAssertTrue(FullscreenSpaceDetection.isActive(displayIdentifier: "main", managedSpaces: spaces))
    }

    func testUserSpaceMissingSpaceOrBadTypeIsNotFullscreen() {
        let spaces = [
            display("user", currentSpaceType: 0),
            display("noCurrentSpace", currentSpaceType: nil),
            display("badType", currentSpaceType: "4"),
        ]
        XCTAssertFalse(FullscreenSpaceDetection.isActive(displayIdentifier: "user", managedSpaces: spaces))
        XCTAssertFalse(FullscreenSpaceDetection.isActive(displayIdentifier: "noCurrentSpace", managedSpaces: spaces))
        XCTAssertFalse(FullscreenSpaceDetection.isActive(displayIdentifier: "badType", managedSpaces: spaces))
        XCTAssertFalse(FullscreenSpaceDetection.isActive(displayIdentifier: "unknown", managedSpaces: spaces))
        XCTAssertFalse(FullscreenSpaceDetection.isActive(displayIdentifier: nil, managedSpaces: spaces))
        XCTAssertFalse(FullscreenSpaceDetection.isActive(displayIdentifier: "main", managedSpaces: []))
    }

    func testMissingPrivateSymbolsYieldAnEmptySpaceList() {
        XCTAssertTrue(
            FullscreenSpaceDetection.managedSpaceList(
                connectionIDSymbol: "CGSMainConnectionID",
                copySpacesSymbol: "CGSNoSuchCopySpacesSymbol"
            ).isEmpty
        )
        XCTAssertTrue(
            FullscreenSpaceDetection.managedSpaceList(
                connectionIDSymbol: "CGSNoSuchConnectionIDSymbol",
                copySpacesSymbol: "CGSCopyManagedDisplaySpaces"
            ).isEmpty
        )
        XCTAssertFalse(
            FullscreenSpaceDetection.isActive(
                displayIdentifier: "main",
                managedSpaces: FullscreenSpaceDetection.managedSpaceList(
                    connectionIDSymbol: "CGSNoSuchConnectionIDSymbol",
                    copySpacesSymbol: "CGSCopyManagedDisplaySpaces"
                )
            )
        )
    }

    func testRealSpaceListResolvesThePrivateSymbols() {
        XCTAssertFalse(FullscreenSpaceDetection.managedSpaceList().isEmpty)
    }

    func testSingleMainEntryStandsInWhenSeparateSpacesAreOff() {
        let mainSpaces: [[String: Any]] = [
            ["Display Identifier": "Main", "Current Space": ["ManagedSpaceID": 7, "type": FullscreenSpaceDetection.fullscreenSpaceType]],
        ]
        XCTAssertTrue(FullscreenSpaceDetection.isActive(displayIdentifier: "any-display-uuid", managedSpaces: mainSpaces))
        let userMain: [[String: Any]] = [
            ["Display Identifier": "Main", "Current Space": ["ManagedSpaceID": 7, "type": 0]],
        ]
        XCTAssertFalse(FullscreenSpaceDetection.isActive(displayIdentifier: "any-display-uuid", managedSpaces: userMain))
        let twoEntries: [[String: Any]] = [
            ["Display Identifier": "Main", "Current Space": ["ManagedSpaceID": 7, "type": FullscreenSpaceDetection.fullscreenSpaceType]],
            display("other-uuid", currentSpaceType: 0),
        ]
        XCTAssertFalse(FullscreenSpaceDetection.isActive(displayIdentifier: "unknown-uuid", managedSpaces: twoEntries))
    }

    func testRealScreenIdentifierAppearsInTheWindowManagerSpaceList() throws {
        guard let screen = NSScreen.main else { throw XCTSkip("no screen on this runner") }
        let identifier = try XCTUnwrap(FullscreenSpaceDetection.displayIdentifier(of: screen))
        let list = FullscreenSpaceDetection.managedSpaceList()
        if list.count == 1, list[0]["Display Identifier"] as? String == "Main" { return }
        XCTAssertTrue(
            list.contains { $0["Display Identifier"] as? String == identifier },
            "\(identifier) missing from \(list)"
        )
    }
}
