import AppKit
@testable import BarTune
import SwiftUI
import XCTest

final class StatusTextColorsTests: XCTestCase {
    private static let lightSurfaces: [(name: String, color: NSColor)] = [
        ("white window (#FFFFFF)", srgb(255, 255, 255)),
        ("bright .bar (#FBFCFC)", srgb(251, 252, 252)),
        ("pre-26 window (#ECECEC)", srgb(236, 236, 236)),
        ("grouped Form card (#E4E6E7)", srgb(228, 230, 231)),
        ("grouped Form card (#E3E5E7)", srgb(227, 229, 231)),
        ("darker .bar (#DCDCDC)", srgb(220, 220, 220)),
    ]

    private static let darkSurfaces: [(name: String, color: NSColor)] = [
        ("dark window (#1E1E1E)", srgb(30, 30, 30)),
        ("dark Form card (#282828)", srgb(40, 40, 40)),
        ("elevated dark row (#363636)", srgb(54, 54, 54)),
    ]

    private static func srgb(_ red: Int, _ green: Int, _ blue: Int) -> NSColor {
        NSColor(
            srgbRed: CGFloat(red) / 255,
            green: CGFloat(green) / 255,
            blue: CGFloat(blue) / 255,
            alpha: 1
        )
    }

    private func resolved(_ color: NSColor, in name: NSAppearance.Name) throws -> NSColor {
        let appearance = try XCTUnwrap(NSAppearance(named: name))
        var out = color
        appearance.performAsCurrentDrawingAppearance {
            out = color.usingColorSpace(.sRGB) ?? color
        }
        return out
    }

    private func assertColorsEqual(
        _ lhs: NSColor,
        _ rhs: NSColor,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(lhs.redComponent, rhs.redComponent, accuracy: 0.0001, message, file: file, line: line)
        XCTAssertEqual(lhs.greenComponent, rhs.greenComponent, accuracy: 0.0001, message, file: file, line: line)
        XCTAssertEqual(lhs.blueComponent, rhs.blueComponent, accuracy: 0.0001, message, file: file, line: line)
    }

    func testWarningTextClearsFourAndAHalfAcrossAppearances() throws {
        let appearances: [NSAppearance.Name] = [
            .aqua,
            .darkAqua,
            .accessibilityHighContrastAqua,
            .accessibilityHighContrastDarkAqua,
            .vibrantLight,
            .vibrantDark,
        ]
        for name in appearances {
            let backdrop = try resolved(.windowBackgroundColor, in: name)
            let warning = try resolved(StatusTextColors.warning, in: name)
            XCTAssertGreaterThanOrEqual(
                ContrastRatio.ratio(warning, backdrop),
                ContrastRatio.minimumForText,
                name.rawValue
            )
        }
    }

    func testLightWarningClearsFourAndAHalfOnGroupedFormAndBarSurfaces() throws {
        for appearanceName in [
            NSAppearance.Name.aqua,
            .accessibilityHighContrastAqua,
            .vibrantLight,
        ] {
            let warning = try resolved(StatusTextColors.warning, in: appearanceName)
            for surface in Self.lightSurfaces {
                XCTAssertGreaterThanOrEqual(
                    ContrastRatio.ratio(warning, surface.color),
                    ContrastRatio.minimumForText,
                    "\(appearanceName.rawValue) on \(surface.name)"
                )
            }
        }
    }

    func testLightModeDarkensSystemOrangeWhileDarkModeKeepsIt() throws {
        let light = try resolved(StatusTextColors.warning, in: .aqua)
        let systemLight = try resolved(.systemOrange, in: .aqua)
        XCTAssertLessThan(ContrastRatio.luminance(light), ContrastRatio.luminance(systemLight))

        for darkName in [NSAppearance.Name.darkAqua, .accessibilityHighContrastDarkAqua] {
            let dark = try resolved(StatusTextColors.warning, in: darkName)
            let systemDark = try resolved(.systemOrange, in: darkName)
            assertColorsEqual(dark, systemDark, darkName.rawValue)
            for surface in Self.darkSurfaces {
                XCTAssertGreaterThanOrEqual(
                    ContrastRatio.ratio(dark, surface.color),
                    ContrastRatio.minimumForText,
                    "\(darkName.rawValue) on \(surface.name)"
                )
            }
        }
    }

    func testWarningTextStaysVividOrangeInBothAppearances() throws {
        for name in [
            NSAppearance.Name.aqua,
            .darkAqua,
            .accessibilityHighContrastAqua,
            .accessibilityHighContrastDarkAqua,
        ] {
            let warning = try resolved(StatusTextColors.warning, in: name)
            XCTAssertGreaterThan(warning.redComponent, warning.greenComponent, name.rawValue)
            XCTAssertGreaterThan(warning.greenComponent, warning.blueComponent, name.rawValue)
        }

        let light = try resolved(StatusTextColors.warning, in: .aqua)
        let hueDegrees = light.hueComponent * 360
        XCTAssertGreaterThanOrEqual(hueDegrees, 15, "hue should stay orange, not red")
        XCTAssertLessThanOrEqual(hueDegrees, 35, "hue should stay orange, not yellow/brown")
        XCTAssertGreaterThanOrEqual(light.saturationComponent, 0.9, "keep high saturation so it reads orange, not muddy brown")
    }

    func testSuccessTextClearsFourAndAHalfAcrossAppearances() throws {
        let appearances: [NSAppearance.Name] = [
            .aqua,
            .darkAqua,
            .accessibilityHighContrastAqua,
            .accessibilityHighContrastDarkAqua,
            .vibrantLight,
            .vibrantDark,
        ]
        for name in appearances {
            let backdrop = try resolved(.windowBackgroundColor, in: name)
            let success = try resolved(StatusTextColors.success, in: name)
            XCTAssertGreaterThanOrEqual(
                ContrastRatio.ratio(success, backdrop),
                ContrastRatio.minimumForText,
                name.rawValue
            )
        }
    }

    func testLightSuccessClearsFourAndAHalfOnGroupedFormAndBarSurfaces() throws {
        for appearanceName in [
            NSAppearance.Name.aqua,
            .accessibilityHighContrastAqua,
            .vibrantLight,
        ] {
            let success = try resolved(StatusTextColors.success, in: appearanceName)
            for surface in Self.lightSurfaces {
                XCTAssertGreaterThanOrEqual(
                    ContrastRatio.ratio(success, surface.color),
                    ContrastRatio.minimumForText,
                    "\(appearanceName.rawValue) on \(surface.name)"
                )
            }
        }
    }

    func testLightModeDarkensSystemGreenWhileDarkModeKeepsIt() throws {
        let light = try resolved(StatusTextColors.success, in: .aqua)
        let systemLight = try resolved(.systemGreen, in: .aqua)
        XCTAssertLessThan(ContrastRatio.luminance(light), ContrastRatio.luminance(systemLight))

        for darkName in [NSAppearance.Name.darkAqua, .accessibilityHighContrastDarkAqua] {
            let dark = try resolved(StatusTextColors.success, in: darkName)
            let systemDark = try resolved(.systemGreen, in: darkName)
            assertColorsEqual(dark, systemDark, darkName.rawValue)
            for surface in Self.darkSurfaces {
                XCTAssertGreaterThanOrEqual(
                    ContrastRatio.ratio(dark, surface.color),
                    ContrastRatio.minimumForText,
                    "\(darkName.rawValue) on \(surface.name)"
                )
            }
        }
    }

    func testSuccessTextStaysVividGreenInBothAppearances() throws {
        for name in [
            NSAppearance.Name.aqua,
            .darkAqua,
            .accessibilityHighContrastAqua,
            .accessibilityHighContrastDarkAqua,
        ] {
            let success = try resolved(StatusTextColors.success, in: name)
            XCTAssertGreaterThan(success.greenComponent, success.redComponent, name.rawValue)
            XCTAssertGreaterThan(success.greenComponent, success.blueComponent, name.rawValue)
        }

        let light = try resolved(StatusTextColors.success, in: .aqua)
        let hueDegrees = light.hueComponent * 360
        XCTAssertGreaterThanOrEqual(hueDegrees, 110, "hue should stay green, not teal")
        XCTAssertLessThanOrEqual(hueDegrees, 160, "hue should stay green, not yellow")
        XCTAssertGreaterThanOrEqual(light.saturationComponent, 0.9, "keep high saturation so it reads green, not grey")
    }

    func testPermissionAuthorizationTintColors() throws {
        let warningLight = try resolved(StatusTextColors.warning, in: .aqua)
        let warningDark = try resolved(StatusTextColors.warning, in: .darkAqua)
        let groupedCard = Self.srgb(227, 229, 231)
        let darkerBar = Self.srgb(220, 220, 220)

        for state in [
            PermissionAuthorizationState.notRequested,
            .unverified,
            .targetNotRunning,
            .denied,
        ] {
            let lightTint = try resolved(NSColor(state.tintColor), in: .aqua)
            let darkTint = try resolved(NSColor(state.tintColor), in: .darkAqua)
            assertColorsEqual(lightTint, warningLight, "\(state) light")
            assertColorsEqual(darkTint, warningDark, "\(state) dark")
            XCTAssertGreaterThanOrEqual(
                ContrastRatio.ratio(lightTint, groupedCard),
                ContrastRatio.minimumForText,
                "\(state) on #E3E5E7"
            )
            XCTAssertGreaterThanOrEqual(
                ContrastRatio.ratio(lightTint, darkerBar),
                ContrastRatio.minimumForText,
                "\(state) on #DCDCDC"
            )
        }

        let successLight = try resolved(StatusTextColors.success, in: .aqua)
        let grantedLight = try resolved(NSColor(PermissionAuthorizationState.granted.tintColor), in: .aqua)
        assertColorsEqual(grantedLight, successLight, "granted")
        XCTAssertNotEqual(grantedLight.redComponent, warningLight.redComponent, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(
            ContrastRatio.ratio(grantedLight, groupedCard),
            ContrastRatio.minimumForText,
            "granted on #E3E5E7"
        )
        XCTAssertGreaterThanOrEqual(
            ContrastRatio.ratio(grantedLight, darkerBar),
            ContrastRatio.minimumForText,
            "granted on #DCDCDC"
        )
        let systemDark = try resolved(.systemGreen, in: .darkAqua)
        let grantedDark = try resolved(NSColor(PermissionAuthorizationState.granted.tintColor), in: .darkAqua)
        assertColorsEqual(grantedDark, systemDark, "granted dark")

        let secondaryLight = try resolved(NSColor(Color.secondary), in: .aqua)
        for state in [PermissionAuthorizationState.requestedOnUse, .notInstalled] {
            let tint = try resolved(NSColor(state.tintColor), in: .aqua)
            assertColorsEqual(tint, secondaryLight, "\(state)")
            XCTAssertNotEqual(tint.redComponent, warningLight.redComponent, accuracy: 0.01)
        }
    }
}
