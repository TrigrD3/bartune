import AppKit
import CoreGraphics

enum FullscreenSpaceDetection {
    static let fullscreenSpaceType = 4

    typealias ConnectionIDFunc = @convention(c) () -> Int32
    typealias CopySpacesFunc = @convention(c) (Int32) -> Unmanaged<CFArray>?

    private static let defaultConnectionID = resolve("CGSMainConnectionID", as: ConnectionIDFunc.self)
    private static let defaultCopySpaces = resolve("CGSCopyManagedDisplaySpaces", as: CopySpacesFunc.self)

    static func isActive(on screen: NSScreen) -> Bool {
        isActive(displayIdentifier: displayIdentifier(of: screen), managedSpaces: managedSpaceList())
    }

    static func isActive(displayIdentifier: String?, managedSpaces: [[String: Any]]) -> Bool {
        guard let currentSpace = matchedDisplay(displayIdentifier: displayIdentifier, in: managedSpaces)?["Current Space"] as? [String: Any],
              let spaceType = currentSpace["type"] as? Int
        else { return false }
        return spaceType == fullscreenSpaceType
    }

    private static func matchedDisplay(displayIdentifier: String?, in managedSpaces: [[String: Any]]) -> [String: Any]? {
        if let displayIdentifier,
           let match = managedSpaces.first(where: { $0["Display Identifier"] as? String == displayIdentifier }) {
            return match
        }
        return managedSpaces.count == 1 ? managedSpaces.first : nil
    }

    static func displayIdentifier(of screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        let uuid = CGDisplayCreateUUIDFromDisplayID(CGDirectDisplayID(number.uint32Value)).takeRetainedValue()
        return CFUUIDCreateString(nil, uuid) as String?
    }

    static func managedSpaceList() -> [[String: Any]] {
        managedSpaceList(connectionID: defaultConnectionID, copySpaces: defaultCopySpaces)
    }

    static func managedSpaceList(connectionIDSymbol: String, copySpacesSymbol: String) -> [[String: Any]] {
        managedSpaceList(
            connectionID: resolve(connectionIDSymbol, as: ConnectionIDFunc.self),
            copySpaces: resolve(copySpacesSymbol, as: CopySpacesFunc.self)
        )
    }

    private static func managedSpaceList(connectionID: ConnectionIDFunc?, copySpaces: CopySpacesFunc?) -> [[String: Any]] {
        guard let connectionID, let copySpaces,
              let displays = copySpaces(connectionID())?.takeRetainedValue() as? [[String: Any]]
        else { return [] }
        return displays
    }

    private static func resolve<T>(_ symbolName: String, as type: T.Type) -> T? {
        guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), symbolName) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }
}
