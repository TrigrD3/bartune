import AppKit

@MainActor
extension NSWindow {
    func keepBehindOtherAppsWindows() {
        level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
        orderBack(nil)
    }
}
