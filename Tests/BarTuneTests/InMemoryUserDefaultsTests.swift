import Foundation
import XCTest

final class InMemoryUserDefaultsTests: XCTestCase {
    func testTypedRoundTripsAndRemoval() {
        let ud = InMemoryUserDefaults()

        ud.set(true, forKey: "bool")
        ud.set(42, forKey: "int")
        ud.set(3.25, forKey: "double")
        ud.set(Float(1.5), forKey: "float")
        ud.set("hello", forKey: "string")
        ud.set(Data([1, 2, 3]), forKey: "data")
        ud.set(["track": 0.75], forKey: "dict")
        let url = URL(string: "https://example.com/bartune")
        ud.set(url, forKey: "url")

        XCTAssertTrue(ud.bool(forKey: "bool"))
        XCTAssertEqual(ud.integer(forKey: "int"), 42)
        XCTAssertEqual(ud.double(forKey: "double"), 3.25, accuracy: 0.0001)
        XCTAssertEqual(ud.float(forKey: "float"), 1.5, accuracy: 0.0001)
        XCTAssertEqual(ud.string(forKey: "string"), "hello")
        XCTAssertEqual(ud.data(forKey: "data"), Data([1, 2, 3]))
        XCTAssertEqual(ud.dictionary(forKey: "dict")?["track"] as? Double, 0.75)
        XCTAssertEqual(ud.url(forKey: "url"), url)

        ud.removeObject(forKey: "string")
        XCTAssertNil(ud.string(forKey: "string"))
        XCTAssertNil(ud.object(forKey: "missing"))
        XCTAssertFalse(ud.bool(forKey: "missing"))
        XCTAssertEqual(ud.integer(forKey: "missing"), 0)
        XCTAssertEqual(ud.double(forKey: "missing"), 0.0)
    }

    func testInstancesAreIsolatedFromEachOtherAndRegisteredDefaultsFallback() {
        let first = InMemoryUserDefaults()
        let second = InMemoryUserDefaults()

        first.register(defaults: ["key": "default", "fallback": 7])
        XCTAssertEqual(first.string(forKey: "key"), "default")
        XCTAssertEqual(first.integer(forKey: "fallback"), 7)
        XCTAssertNil(second.string(forKey: "key"))

        first.set("override", forKey: "key")
        XCTAssertEqual(first.string(forKey: "key"), "override")
        XCTAssertNil(second.string(forKey: "key"))
        XCTAssertEqual(first.dictionaryRepresentation()["key"] as? String, "override")
        XCTAssertEqual(first.dictionaryRepresentation()["fallback"] as? Int, 7)
    }

    func testDoesNotCreatePlistFilesOrWriteToStandardDefaults() throws {
        let suiteName = "com.bartune.inmemory.test.\(UUID().uuidString)"
        let uniqueKey = "bartune.inmemory.isolation.\(UUID().uuidString)"
        let ud = try XCTUnwrap(InMemoryUserDefaults(suiteName: suiteName))

        ud.set("value", forKey: uniqueKey)
        ud.set(42, forKey: "n")
        _ = ud.synchronize()
        XCTAssertNil(
            UserDefaults.standard.object(forKey: uniqueKey),
            "InMemoryUserDefaults must not write to UserDefaults.standard"
        )

        ud.removePersistentDomain(forName: suiteName)
        XCTAssertNil(ud.object(forKey: uniqueKey))

        let plistURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName).plist")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: plistURL.path),
            "InMemoryUserDefaults must not create a plist file at \(plistURL.lastPathComponent)"
        )
    }

    func testNoTestFileCreatesPersistentUserDefaultsSuites() throws {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(
            at: testsDir,
            includingPropertiesForKeys: nil
        )
        let forbidden = "UserDefaults(" + "suiteName:"
        let allowedFiles: Set<String> = [
            "InMemoryUserDefaults.swift",
            "InMemoryUserDefaultsTests.swift",
        ]
        var offenders: [String] = []

        for file in files where file.pathExtension == "swift" && !allowedFiles.contains(file.lastPathComponent) {
            let content = try String(contentsOf: file, encoding: .utf8)
            if content.contains(forbidden) {
                offenders.append(file.lastPathComponent)
            }
        }

        XCTAssertTrue(
            offenders.isEmpty,
            "Use InMemoryUserDefaults() instead of UserDefaults(suiteName:) to avoid leaking plist files in ~/Library/Preferences: \(offenders.sorted())"
        )
    }
}
