import AppKit
@testable import BarTune
import SwiftUI
import XCTest

final class OverlayContrastTests: XCTestCase {
    private func resolved(_ color: NSColor, in name: NSAppearance.Name) throws -> NSColor {
        let appearance = try XCTUnwrap(NSAppearance(named: name))
        var out = color
        appearance.performAsCurrentDrawingAppearance {
            out = color.usingColorSpace(.sRGB) ?? color
        }
        return out
    }

    private func composited(_ foreground: NSColor, over backdrop: NSColor) -> NSColor {
        let a = foreground.alphaComponent
        return NSColor(
            srgbRed: foreground.redComponent * a + backdrop.redComponent * (1 - a),
            green: foreground.greenComponent * a + backdrop.greenComponent * (1 - a),
            blue: foreground.blueComponent * a + backdrop.blueComponent * (1 - a),
            alpha: 1
        )
    }

    func testContrastRatioMatchesWCAGReferencePoints() {
        XCTAssertEqual(ContrastRatio.ratio(.black, .white), 21, accuracy: 0.01)
        XCTAssertEqual(ContrastRatio.ratio(.white, .black), 21, accuracy: 0.01)
        XCTAssertEqual(ContrastRatio.ratio(.white, .white), 1, accuracy: 0.0001)
        let gray = NSColor(srgbRed: 118.0 / 255, green: 118.0 / 255, blue: 118.0 / 255, alpha: 1)
        XCTAssertEqual(ContrastRatio.ratio(gray, .white), 4.54, accuracy: 0.01)
    }

    func testReadableDarkensOnLightBackdropsAndLightensOnDarkOnes() {
        let white = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        let darkGray = NSColor(srgbRed: 0.118, green: 0.118, blue: 0.118, alpha: 1)

        let mustard = NSColor(srgbRed: 0.55, green: 0.55, blue: 0.19, alpha: 1)
        XCTAssertLessThan(ContrastRatio.ratio(mustard, white), 4.5)
        let darkened = ContrastRatio.readable(mustard, on: white)
        XCTAssertGreaterThanOrEqual(ContrastRatio.ratio(darkened, white), 4.5)
        XCTAssertLessThan(ContrastRatio.luminance(darkened), ContrastRatio.luminance(mustard))
        XCTAssertLessThan(ContrastRatio.ratio(darkened, white), 5.0, "stops at the first step that passes")

        let blue = NSColor(srgbRed: 0.2, green: 0.3, blue: 1.0, alpha: 1)
        XCTAssertLessThan(ContrastRatio.ratio(blue, darkGray), 4.5)
        let lightened = ContrastRatio.readable(blue, on: darkGray)
        XCTAssertGreaterThanOrEqual(ContrastRatio.ratio(lightened, darkGray), 4.5)
        XCTAssertGreaterThan(ContrastRatio.luminance(lightened), ContrastRatio.luminance(blue))

        let navy = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.4, alpha: 1)
        XCTAssertIdentical(ContrastRatio.readable(navy, on: white), navy, "an already readable color is left alone")
    }

    func testAlbumAccentReachesTextContrastOnlyWithIncreaseContrast() throws {
        let colors = ExtractedAlbumColors(
            accentR: 0.92, accentG: 0.85, accentB: 0.2,
            backdropR: 0.2, backdropG: 0.18, backdropB: 0.05
        )
        for name in [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
            let backdrop = try resolved(.windowBackgroundColor, in: name)
            let adjusted = try resolved(colors.accentNSColor(increaseContrast: true), in: name)
            XCTAssertGreaterThanOrEqual(ContrastRatio.ratio(adjusted, backdrop), 4.5, "\(name.rawValue)")
        }

        let lightBackdrop = try resolved(.windowBackgroundColor, in: .aqua)
        let calm = try resolved(colors.accentNSColor, in: .aqua)
        XCTAssertLessThan(ContrastRatio.ratio(calm, lightBackdrop), 4.5, "without Increase Contrast the accent is unchanged")
        let calmExplicit = try resolved(colors.accentNSColor(increaseContrast: false), in: .aqua)
        XCTAssertEqual(calmExplicit.redComponent, calm.redComponent, accuracy: 0.0001)
        XCTAssertEqual(calmExplicit.greenComponent, calm.greenComponent, accuracy: 0.0001)
        XCTAssertEqual(calmExplicit.blueComponent, calm.blueComponent, accuracy: 0.0001)
    }

    func testUnsungLyricsReachTextContrastOnTheDefaultBar() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let backdrop = try resolved(.windowBackgroundColor, in: name)
            let opacity = OverlayContrast.unsungOpacity(themeMode: .system, increaseContrast: false)
            let unsung = try resolved(NSColor(Color.primary.opacity(opacity)), in: name)
            XCTAssertGreaterThanOrEqual(
                ContrastRatio.ratio(composited(unsung, over: backdrop), backdrop),
                4.5,
                "\(name.rawValue)"
            )
        }
    }

    func testSyncBadgeForegroundUsesTheReadableGreenAndKeepsAlbumTintWhite() throws {
        let lightSuccess = try resolved(StatusTextColors.lightSuccess, in: .aqua)
        for mode in [ThemeMode.system, .albumAccent] {
            let synced = try resolved(
                NSColor(OverlayContrast.syncBadgeForeground(themeMode: mode, isSynced: true)),
                in: .aqua
            )
            XCTAssertEqual(synced.redComponent, lightSuccess.redComponent, accuracy: 0.0001, "\(mode)")
            XCTAssertEqual(synced.greenComponent, lightSuccess.greenComponent, accuracy: 0.0001, "\(mode)")
            XCTAssertEqual(synced.blueComponent, lightSuccess.blueComponent, accuracy: 0.0001, "\(mode)")
        }

        let tinted = try resolved(
            NSColor(OverlayContrast.syncBadgeForeground(themeMode: .albumTint, isSynced: true)),
            in: .aqua
        )
        XCTAssertEqual(tinted.redComponent, 1, accuracy: 0.0001, "album tint keeps white")
        XCTAssertEqual(tinted.greenComponent, 1, accuracy: 0.0001, "album tint keeps white")
        XCTAssertEqual(tinted.blueComponent, 1, accuracy: 0.0001, "album tint keeps white")
        XCTAssertEqual(tinted.alphaComponent, 1, accuracy: 0.0001, "album tint stays opaque, not 85% white")
    }

    func testIncreaseContrastRaisesUnsungLyricsAndOnlyAlbumTintKeepsItsLook() {
        XCTAssertEqual(OverlayContrast.unsungOpacity(themeMode: .albumTint, increaseContrast: false), 0.55)
        XCTAssertEqual(OverlayContrast.unsungOpacity(themeMode: .albumAccent, increaseContrast: false), 0.65)
        for mode in ThemeMode.allCases {
            XCTAssertEqual(OverlayContrast.unsungOpacity(themeMode: mode, increaseContrast: true), 0.75, "\(mode)")
        }
    }

    func testIncreaseContrastAndReduceTransparencyMakeTheBarOpaque() {
        XCTAssertEqual(OverlayContrast.barOpacity(0.8, increaseContrast: false, reduceTransparency: false), 0.8)
        XCTAssertEqual(OverlayContrast.barOpacity(0.8, increaseContrast: true, reduceTransparency: false), 1.0)
        XCTAssertEqual(OverlayContrast.barOpacity(0.8, increaseContrast: false, reduceTransparency: true), 1.0)
    }
}
