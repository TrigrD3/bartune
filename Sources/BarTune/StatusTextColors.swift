import AppKit
import SwiftUI

enum StatusTextColors {
    static let lightWarning = NSColor(srgbRed: 158.0 / 255, green: 66.0 / 255, blue: 0, alpha: 1)
    static let lightSuccess = NSColor(srgbRed: 0, green: 110.0 / 255, blue: 27.0 / 255, alpha: 1)

    static let warning = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.systemOrange
            : StatusTextColors.lightWarning
    }

    static let success = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.systemGreen
            : StatusTextColors.lightSuccess
    }
}

extension Color {
    static var statusWarning: Color { Color(nsColor: StatusTextColors.warning) }
    static var statusSuccess: Color { Color(nsColor: StatusTextColors.success) }
}
