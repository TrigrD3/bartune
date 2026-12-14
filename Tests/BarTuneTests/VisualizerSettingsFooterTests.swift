import AppKit
@testable import BarTune
import SwiftUI
import XCTest

final class VisualizerSettingsFooterTests: XCTestCase {
    func testFooterHidesWhenShowVisualizerIsOff() {
        for motion in VisualizerMotion.allCases {
            XCTAssertNil(
                VisualizerSettingsCopy.footer(showVisualizer: false, motion: motion),
                "Show Visualizer off must hide the footer for \(motion)"
            )
        }
    }

    func testFooterNamesTheMotionWhenShowVisualizerIsOn() {
        XCTAssertEqual(
            VisualizerSettingsCopy.footer(showVisualizer: true, motion: .animated),
            "Loops on its own, without audio capture."
        )
        XCTAssertEqual(
            VisualizerSettingsCopy.footer(showVisualizer: true, motion: .reactsToMusic),
            "Needs System Audio Recording. Hears only the music player, never the mic."
        )
    }

    @MainActor
    func testRenderedFooterHidesWithShowVisualizerOff() {
        for motion in VisualizerMotion.allCases {
            let view = makeSettingsView(showEqualizer: false, motion: motion)
            XCTAssertFalse(
                Self.renderedTexts(in: view).contains(motion.footer),
                "The Visualizer footer must hide with its rows for \(motion)"
            )
        }
    }

    @MainActor
    func testRenderedFooterShowsTheMotionCopyWhenShowVisualizerIsOn() {
        for motion in VisualizerMotion.allCases {
            let view = makeSettingsView(showEqualizer: true, motion: motion)
            XCTAssertTrue(
                Self.renderedTexts(in: view).contains(motion.footer),
                "Show Visualizer on must render the footer for \(motion)"
            )
        }
    }

    @MainActor
    private func makeSettingsView(showEqualizer: Bool, motion: VisualizerMotion) -> SettingsView {
        let userDefaults = InMemoryUserDefaults()
        userDefaults.set(SettingsTab.appearance.rawValue, forKey: SettingsTab.userDefaultsKey)
        let state = LyricsState(userDefaults: userDefaults)
        state.showEqualizer = showEqualizer
        state.visualizerMotion = motion
        return SettingsView(
            state: state,
            cacheRemover: OfflineCacheRemover(
                fetcher: LyricsFetcher(),
                translator: LyricsTranslator()
            ),
            updater: AppUpdaterModel(defaults: userDefaults),
            diagnostics: AudioSyncDiagnosticsModel(),
            userDefaults: userDefaults
        )
    }

    private static func renderedTexts(in view: some View) -> [String] {
        var texts: [String] = []
        func walk(_ value: Any, depth: Int) {
            guard depth <= 60 else { return }
            let mirror = Mirror(reflecting: value)
            if value is Text {
                for child in mirror.children where child.label == "storage" {
                    texts.append(contentsOf: stringLeaves(of: child.value))
                }
            }
            for child in mirror.children {
                walk(child.value, depth: depth + 1)
            }
        }
        walk(view.body, depth: 0)
        return texts
    }

    private static func stringLeaves(of value: Any, depth: Int = 0) -> [String] {
        guard depth <= 6 else { return [] }
        var strings: [String] = []
        for child in Mirror(reflecting: value).children {
            if let string = child.value as? String {
                strings.append(string)
            } else {
                strings.append(contentsOf: stringLeaves(of: child.value, depth: depth + 1))
            }
        }
        return strings
    }
}
