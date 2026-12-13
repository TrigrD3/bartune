import AppKit
import Combine
import Foundation
import ServiceManagement
import SwiftUI

enum HoverMode: String, CaseIterable, Identifiable {
    case spotlight
    case hideAll

    var id: String { rawValue }

    var title: String {
        switch self {
        case .spotlight: return "Cursor Spotlight"
        case .hideAll: return "Hide Entire Bar"
        }
    }

    var description: String {
        switch self {
        case .spotlight:
            return "Reveals only the menu item under your cursor while keeping the rest of the lyrics visible."
        case .hideAll:
            return "Fades out the entire lyrics strip on hover to reveal File, Edit, View, Window, and Help."
        }
    }
}

enum OverlayDisplayPreference: String, CaseIterable, Identifiable {
    case automatic
    case builtInNotched
    case primary

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "Automatic (Notched First)"
        case .builtInNotched: return "Built-in Notched Display"
        case .primary: return "Primary Display"
        }
    }
}

enum ThemeMode: String, CaseIterable, Identifiable {
    case system
    case albumAccent
    case albumTint

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "System"
        case .albumAccent: return "Album Accent"
        case .albumTint: return "Album Tint"
        }
    }

    var description: String {
        switch self {
        case .system:
            return "Matches your standard macOS menu bar appearance."
        case .albumAccent:
            return "Highlights sung lyrics and equalizer bars using the current album's vibrant color."
        case .albumTint:
            return "Tints the menu bar strip with the current album's color palette."
        }
    }
}

enum FontOption: String, CaseIterable, Identifiable {
    case sfPro
    case sfRounded
    case sfSerif
    case sfMono
    case avenirNext
    case helveticaNeue
    case futura
    case georgia

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sfPro: return "SF Pro (System)"
        case .sfRounded: return "SF Rounded"
        case .sfSerif: return "New York (Serif)"
        case .sfMono: return "SF Mono"
        case .avenirNext: return "Avenir Next"
        case .helveticaNeue: return "Helvetica Neue"
        case .futura: return "Futura"
        case .georgia: return "Georgia"
        }
    }

    private struct NSFontCacheKey: Hashable {
        let option: FontOption
        let size: Double
        let weight: FontWeightOption
    }

    private final class NSFontCache: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [NSFontCacheKey: NSFont] = [:]

        func font(for key: NSFontCacheKey, build: () -> NSFont) -> NSFont {
            lock.lock()
            if let cached = storage[key] {
                lock.unlock()
                return cached
            }
            lock.unlock()

            let resolved = build()
            lock.lock()
            storage[key] = resolved
            lock.unlock()
            return resolved
        }
    }

    private static let nsFontCache = NSFontCache()

    /// AppKit counterpart of `font(size:weight:)`, used to measure glyph positions with CoreText.
    func nsFont(size: Double, weight: FontWeightOption) -> NSFont {
        let key = NSFontCacheKey(option: self, size: size, weight: weight)
        return Self.nsFontCache.font(for: key) {
            let system = NSFont.systemFont(ofSize: size, weight: weight.nsWeight)
            let design: NSFontDescriptor.SystemDesign? = switch self {
            case .sfRounded: .rounded
            case .sfSerif: .serif
            case .sfMono: .monospaced
            default: nil
            }
            if let design, let descriptor = system.fontDescriptor.withDesign(design) {
                return NSFont(descriptor: descriptor, size: size) ?? system
            }
            let customName: String? = switch self {
            case .avenirNext: "Avenir Next"
            case .helveticaNeue: "Helvetica Neue"
            case .futura: "Futura"
            case .georgia: "Georgia"
            default: nil
            }
            if let customName {
                let descriptor = NSFontDescriptor(fontAttributes: [
                    .family: customName,
                    .traits: [NSFontDescriptor.TraitKey.weight: weight.nsWeight.rawValue],
                ])
                return NSFont(descriptor: descriptor, size: size) ?? system
            }
            return system
        }
    }

    func font(size: Double, weight: FontWeightOption) -> Font {
        switch self {
        case .sfPro:
            return .system(size: size, weight: weight.swiftUIWeight, design: .default)
        case .sfRounded:
            return .system(size: size, weight: weight.swiftUIWeight, design: .rounded)
        case .sfSerif:
            return .system(size: size, weight: weight.swiftUIWeight, design: .serif)
        case .sfMono:
            return .system(size: size, weight: weight.swiftUIWeight, design: .monospaced)
        case .avenirNext:
            return .custom("Avenir Next", size: size).weight(weight.swiftUIWeight)
        case .helveticaNeue:
            return .custom("Helvetica Neue", size: size).weight(weight.swiftUIWeight)
        case .futura:
            return .custom("Futura", size: size).weight(weight.swiftUIWeight)
        case .georgia:
            return .custom("Georgia", size: size).weight(weight.swiftUIWeight)
        }
    }
}

enum FontWeightOption: String, CaseIterable, Identifiable {
    case regular
    case medium
    case semibold
    case bold

    var id: String { rawValue }

    var title: String {
        rawValue.capitalized
    }

    var nsWeight: NSFont.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        }
    }

    var swiftUIWeight: Font.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        }
    }
}

enum LineTransitionStyle: String, CaseIterable, Identifiable {
    case subtle
    case slide
    case blurFade
    case pop
    case push
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .subtle: return "Subtle"
        case .slide: return "Slide"
        case .blurFade: return "Blur Fade"
        case .pop: return "Pop"
        case .push: return "Push"
        case .none: return "None"
        }
    }
}

enum SweepFrameRate: Int, CaseIterable, Identifiable {
    case fps30 = 30
    case fps60 = 60
    case fps120 = 120

    var id: Int { rawValue }

    var title: String { "\(rawValue) fps" }

    func title(displayMaxFPS: Int) -> String {
        "\(effectiveFPS(displayMaxFPS: displayMaxFPS)) fps"
    }

    static let unknownDisplayFallbackFPS = 60

    private static func resolvedDisplayMaxFPS(_ displayMaxFPS: Int) -> Int {
        displayMaxFPS > 0 ? displayMaxFPS : unknownDisplayFallbackFPS
    }

    /// Offered in Settings if `rawValue <= displayMaxFPS` or it is the smallest option above
    /// `displayMaxFPS` when no option matches exactly (keeping 30 fps offered on slower displays).
    func isSupported(displayMaxFPS: Int) -> Bool {
        let limit = Self.resolvedDisplayMaxFPS(displayMaxFPS)
        let ceiling = Self.allCases.first { $0.rawValue >= limit }?.rawValue ?? Int.max
        return rawValue <= max(ceiling, Self.fps30.rawValue)
    }

    /// The highest offered option up to this one that the screen can show.
    func clamped(toDisplayMaxFPS displayMaxFPS: Int) -> SweepFrameRate {
        Self.allCases.last { $0.rawValue <= rawValue && $0.isSupported(displayMaxFPS: displayMaxFPS) } ?? .fps30
    }

    /// Runtime sweep rate capped to `displayMaxFPS` (falling back to 60 fps when the display limit is unknown).
    func effectiveFPS(displayMaxFPS: Int) -> Int {
        min(rawValue, Self.resolvedDisplayMaxFPS(displayMaxFPS))
    }
}

enum VisualizerStyle: String, CaseIterable, Identifiable {
    case bars
    case wave
    case dots
    case vinyl
    case note

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bars: return "Bars"
        case .wave: return "Wave"
        case .dots: return "Dots"
        case .vinyl: return "Vinyl"
        case .note: return "Note"
        }
    }
}

/// How the visualizer moves: a fixed loop, or with the music player's audio.
enum VisualizerMotion: String, CaseIterable, Identifiable {
    case animated
    case reactsToMusic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .animated: return "Animated"
        case .reactsToMusic: return "Reacts to Music"
        }
    }
}

enum LyricsColorPreset: String, CaseIterable, Identifiable {
    case matchTheme
    case goldenHour
    case electricCyan
    case mintNeon
    case roseQuartz
    case pureWhite
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .matchTheme: return "Match Theme"
        case .goldenHour: return "Golden Hour"
        case .electricCyan: return "Electric Cyan"
        case .mintNeon: return "Mint Neon"
        case .roseQuartz: return "Rose Quartz"
        case .pureWhite: return "Pure White"
        case .custom: return "Custom Color"
        }
    }

    func resolvedColor(fallback: Color, customHex: String) -> Color {
        switch self {
        case .matchTheme: return fallback
        case .goldenHour: return Color(red: 1.0, green: 0.78, blue: 0.30)
        case .electricCyan: return Color(red: 0.20, green: 0.90, blue: 1.0)
        case .mintNeon: return Color(red: 0.30, green: 0.95, blue: 0.65)
        case .roseQuartz: return Color(red: 1.0, green: 0.48, blue: 0.68)
        case .pureWhite: return .white
        case .custom:
            return HexColorCoder.color(from: customHex) ?? fallback
        }
    }
}

enum HexColorCoder {
    static func color(from hex: String) -> Color? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    static func hex(from color: Color) -> String {
        let nsColor = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.white
        let r = Int(round(max(0, min(1, nsColor.redComponent)) * 255.0))
        let g = Int(round(max(0, min(1, nsColor.greenComponent)) * 255.0))
        let b = Int(round(max(0, min(1, nsColor.blueComponent)) * 255.0))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

enum VisualizerColorTheme: String, CaseIterable, Identifiable {
    case matchTheme
    case systemAccent
    case neonCyan
    case sunset
    case emerald
    case monochrome

    var id: String { rawValue }

    var title: String {
        switch self {
        case .matchTheme: return "Match Theme"
        case .systemAccent: return "System Accent"
        case .neonCyan: return "Neon Cyan"
        case .sunset: return "Sunset"
        case .emerald: return "Emerald"
        case .monochrome: return "Monochrome"
        }
    }

    func resolvedColor(fallback: Color) -> Color {
        switch self {
        case .matchTheme: return fallback
        case .systemAccent: return Color.accentColor
        case .neonCyan: return Color(red: 0.15, green: 0.85, blue: 0.98)
        case .sunset: return Color(red: 1.0, green: 0.48, blue: 0.32)
        case .emerald: return Color(red: 0.22, green: 0.86, blue: 0.56)
        case .monochrome: return Color.primary
        }
    }
}

enum VocalIsolationMode: String, CaseIterable, Identifiable {
    case off
    case automatic
    case on

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .automatic: return "Automatic"
        case .on: return "On"
        }
    }
}

enum LyricsCacheLimit: Int, CaseIterable, Identifiable {
    case songs100 = 100
    case songs250 = 250
    case songs500 = 500
    case songs1000 = 1000
    case songs2500 = 2500
    case unlimited = 0

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .songs100: return "100 songs"
        case .songs250: return "250 songs"
        case .songs500: return "500 songs"
        case .songs1000: return "1,000 songs"
        case .songs2500: return "2,500 songs"
        case .unlimited: return "Unlimited"
        }
    }
}

/// A lower cache limit waiting for the user to confirm the songs it would delete.
struct CacheLimitChange: Equatable {
    let limit: LyricsCacheLimit
    let removalCount: Int
}

@MainActor
final class OverlayHoverState: ObservableObject {
    @Published var cursorLocalX: CGFloat?
    @Published var isOverlayHidden: Bool = false
}

@MainActor
final class OverlayVisibilityState: ObservableObject {
    @Published var isOverlayHidden: Bool = false
}

@MainActor
final class LyricsState: ObservableObject {
    private enum Keys {
        static let hoverMode = "bartune.hoverMode"
        static let overlayDisplayPreference = "bartune.overlayDisplayPreference"
        static let hideInFullscreen = "bartune.hideInFullscreen"
        static let spotlightWidth = "bartune.spotlightWidth"
        static let karaokeEnabled = "bartune.karaokeEnabled"
        static let showEqualizer = "bartune.showEqualizer"
        static let animateVisualizer = "bartune.animateVisualizer"
        static let visualizerStyle = "bartune.visualizerStyle"
        static let visualizerMotion = "bartune.visualizerMotion"
        static let showMenuBarPet = "bartune.showMenuBarPet"
        static let menuBarPetCharacter = "bartune.menuBarPetCharacter"
        static let lineTransitionStyle = "bartune.lineTransitionStyle"
        static let lineTransitionDuration = "bartune.lineTransitionDuration"
        static let lineTransitionStartsEarly = "bartune.lineTransitionStartsEarly"
        static let wordPopEnabled = "bartune.wordPopEnabled"
        static let typingCaretEnabled = "bartune.typingCaretEnabled"
        static let visualizerColorTheme = "bartune.visualizerColorTheme"
        static let visualizerWidth = "bartune.visualizerWidth"
        static let fontSize = "bartune.fontSize"
        static let backgroundOpacity = "bartune.backgroundOpacity"
        static let themeMode = "bartune.themeMode"
        static let fontOption = "bartune.fontOption"
        static let fontWeight = "bartune.fontWeight"
        static let romanizeJapanese = "bartune.romanizeJapanese"
        static let romanizeKorean = "bartune.romanizeKorean"
        static let romanizeChinese = "bartune.romanizeChinese"
        static let translateLyrics = "bartune.translateLyrics"
        static let translationLanguage = "bartune.translationLanguage"
        static let lowCPUMode = "bartune.lowCPUMode"
        static let sweepFrameRate = "bartune.sweepFrameRate"
        static let browserMusicEnabled = "bartune.browserMusicEnabled"
        static let browserYouTubeVideosEnabled = "bartune.browserYouTubeVideosEnabled"
        static let trackOffsets = "bartune.trackOffsets"
        static let compensateOutputLatency = "bartune.compensateOutputLatency"
        static let trackLyricSources = "bartune.trackLyricSources"
        static let audioSyncEngine = "bartune.audioSyncEngine"
        static let vocalIsolationMode = "bartune.vocalIsolationMode"
        static let isolateVocals = "bartune.isolateVocals"
        static let syllableTiming = "bartune.syllableTiming"
        static let showSyncBadge = "bartune.showSyncBadge"
        static let lyricsColorPreset = "bartune.lyricsColorPreset"
        static let customLyricsColorHex = "bartune.customLyricsColorHex"
        static let karaokeGlowEnabled = "bartune.karaokeGlowEnabled"
        static let barCornerRadius = "bartune.barCornerRadius"
        static let showTrackTitle = "bartune.showTrackTitle"
        static let showElapsedTime = "bartune.showElapsedTime"
        static let separateBackingVocalSweep = "separateBackingVocalSweep"
    }

    private static let maxStoredOffsets = 500

    struct PlaybackClockSnapshot: Sendable {
        var anchorPosition: Double
        var anchorInstant: PlaybackClock.Instant
        var rate: Double
        var isPlaying: Bool

        func position(at now: PlaybackClock.Instant = PlaybackClock.now()) -> Double {
            let elapsed = isPlaying ? max(0.0, now.timeIntervalSince(anchorInstant)) : 0.0
            return anchorPosition + elapsed * rate
        }
    }

    private final class PlaybackClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var snapshot = PlaybackClockSnapshot(
            anchorPosition: 0.0,
            anchorInstant: PlaybackClock.now(),
            rate: 1.0,
            isPlaying: false
        )

        func get() -> PlaybackClockSnapshot {
            lock.lock()
            defer { lock.unlock() }
            return snapshot
        }

        func update(anchorPosition: Double, anchorInstant: PlaybackClock.Instant, rate: Double, isPlaying: Bool) {
            lock.lock()
            snapshot = PlaybackClockSnapshot(
                anchorPosition: anchorPosition,
                anchorInstant: anchorInstant,
                rate: rate,
                isPlaying: isPlaying
            )
            lock.unlock()
        }
    }

    let now: @Sendable () -> PlaybackClock.Instant
    private let playbackClockBox = PlaybackClockBox()

    nonisolated func currentPlaybackClock() -> PlaybackClockSnapshot {
        playbackClockBox.get()
    }

    /// Set while `updatePlayback` changes several clock fields, so the box is updated once with all of them.
    private var defersPlaybackClockSync = false

    private func syncPlaybackClockSnapshot() {
        guard !defersPlaybackClockSync else { return }
        playbackClockBox.update(
            anchorPosition: playbackAnchorPosition,
            anchorInstant: playbackAnchorInstant,
            rate: playbackRate,
            isPlaying: isPlaying
        )
    }

    @Published var currentText: String = ""
    @Published var currentLineId: Int = -1
    @Published var activeLine: LyricLine?
    @Published var activeLineNextTimestamp: Double = 0.0
    @Published private(set) var activeBackingLine: LyricLine?
    @Published private(set) var activeBackingText: String = ""
    @Published private(set) var activeBackingLineId: Int = -1
    @Published private(set) var activeBackingEndTimestamp: Double = 0.0
    var playbackAnchorPosition: Double = 0.0 {
        didSet { syncPlaybackClockSnapshot() }
    }
    var playbackAnchorInstant: PlaybackClock.Instant = PlaybackClock.now() {
        didSet { syncPlaybackClockSnapshot() }
    }
    /// Incremented only when the playback clock re-anchors (seek, pause/resume, drift beyond deadband).
    private(set) var playbackClockRevision: UInt64 = 0
    @Published var playbackRate: Double = 1.0 {
        didSet { syncPlaybackClockSnapshot() }
    }
    let hoverState = OverlayHoverState()
    let visibilityState = OverlayVisibilityState()
    var cursorLocalX: CGFloat? {
        get { hoverState.cursorLocalX }
        set {
            let current = hoverState.cursorLocalX
            switch (current, newValue) {
            case (nil, nil):
                return
            case let (lhs?, rhs?):
                guard abs(lhs - rhs) > 0.25 else { return }
            default:
                break
            }
            hoverState.cursorLocalX = newValue
        }
    }

    func setOverlayHidden(_ hidden: Bool) {
        if visibilityState.isOverlayHidden != hidden {
            visibilityState.isOverlayHidden = hidden
        }
        if hoverState.isOverlayHidden != hidden {
            hoverState.isOverlayHidden = hidden
        }
    }
    @Published var trackSummary: String = "Not Playing"
    @Published private(set) var currentTrack: TrackInfo?
    @Published var isPlaying: Bool = false {
        didSet { syncPlaybackClockSnapshot() }
    }
    @Published var isEnabled: Bool = true
    @Published var hasLyrics: Bool = false
    static func evictionVictim(in keys: some Sequence<String>, excluding trackId: String) -> String? {
        keys.first { $0 != trackId }
    }

    @Published var offsetSeconds: Double = 0.0 {
        didSet {
            guard !isRestoringOffset, let trackId = currentTrackId else { return }
            if abs(offsetSeconds) < 0.01 {
                trackOffsets.removeValue(forKey: trackId)
            } else {
                trackOffsets[trackId] = offsetSeconds
                if trackOffsets.count > Self.maxStoredOffsets,
                   let victim = Self.evictionVictim(in: trackOffsets.keys, excluding: trackId) {
                    trackOffsets.removeValue(forKey: victim)
                }
            }
            userDefaults.set(trackOffsets, forKey: Keys.trackOffsets)
        }
    }
    @Published private(set) var showsCustomLyrics: Bool = false
    /// Custom lines were timed by ear, so only fetched lyrics take the per-track offset.
    var activeOffsetSeconds: Double { showsCustomLyrics ? 0.0 : offsetSeconds }
    @Published var compensateOutputLatency: Bool {
        didSet {
            userDefaults.set(compensateOutputLatency, forKey: Keys.compensateOutputLatency)
            refreshActiveLineForCurrentPosition()
        }
    }

    @Published var outputLatencySeconds: Double = 0.0 {
        didSet {
            if compensateOutputLatency, outputLatencySeconds != oldValue {
                refreshActiveLineForCurrentPosition()
            }
        }
    }

    var activeOutputLatencyCompensation: Double { compensateOutputLatency ? outputLatencySeconds : 0.0 }

    @Published var albumColors: ExtractedAlbumColors?
    @Published var audioSyncStatus: AudioSyncStatus = .idle
    /// Whether the track's own lyrics (not only lines restored from saved audio sync) are loaded; re-sync aligns these.
    @Published private(set) var hasSourceLyrics: Bool = false
    var canResyncCurrentTrack: Bool {
        audioSyncEngine != .off && hasSourceLyrics && audioSyncStatus.allowsResync
    }
    /// The latest confirmed Process Tap permission result, independent of the current track.
    @Published var systemAudioCapturePermission: SystemAudioCapturePermission = .unknown {
        didSet {
            // A user who never picked a visualizer motion gets Reacts to Music once BarTune is seen hearing the player.
            if systemAudioCapturePermission == .granted, userDefaults.object(forKey: Keys.visualizerMotion) == nil {
                visualizerMotion = .reactsToMusic
            }
        }
    }

    /// Whether the visualizer is listening to the player, and why not when it can't.
    @Published var visualizerAudioStatus: VisualizerAudioStatus = .off
    /// The player's analyzed audio, filled off the main thread while the visualizer listens.
    let visualizerLevels = VisualizerLevelStore()

    /// Whether the visualizer draws the player's audio instead of its Animated loop. While it waits for the
    /// first sound it draws silence only when BarTune is known to hear the player, so a missing permission
    /// never leaves it flat.
    var visualizerDrawsLiveLevels: Bool {
        guard visualizerMotion == .reactsToMusic else { return false }
        switch visualizerAudioStatus {
        case .live:
            return true
        case .waiting:
            return systemAudioCapturePermission == .granted
        case .off, .noAudio, .denied, .unavailable:
            return false
        }
    }
    var onResyncCurrentTrack: (() -> Void)?

    // Persisted user settings
    @Published var hoverMode: HoverMode {
        didSet {
            userDefaults.set(hoverMode.rawValue, forKey: Keys.hoverMode)
            if hoverMode == .hideAll {
                cursorLocalX = nil
            }
        }
    }
    @Published var overlayDisplayPreference: OverlayDisplayPreference {
        didSet { userDefaults.set(overlayDisplayPreference.rawValue, forKey: Keys.overlayDisplayPreference) }
    }
    @Published var hideInFullscreen: Bool {
        didSet { userDefaults.set(hideInFullscreen, forKey: Keys.hideInFullscreen) }
    }

    @Published var spotlightWidth: Double {
        didSet { userDefaults.set(spotlightWidth, forKey: Keys.spotlightWidth) }
    }

    @Published var themeMode: ThemeMode {
        didSet { userDefaults.set(themeMode.rawValue, forKey: Keys.themeMode) }
    }

    @Published var fontOption: FontOption {
        didSet { userDefaults.set(fontOption.rawValue, forKey: Keys.fontOption) }
    }

    @Published var fontWeight: FontWeightOption {
        didSet { userDefaults.set(fontWeight.rawValue, forKey: Keys.fontWeight) }
    }

    @Published var karaokeAnimationEnabled: Bool {
        didSet { userDefaults.set(karaokeAnimationEnabled, forKey: Keys.karaokeEnabled) }
    }

    @Published var separateBackingVocalSweep: Bool {
        didSet {
            userDefaults.set(separateBackingVocalSweep, forKey: Keys.separateBackingVocalSweep)
            invalidatePartitionedTracks()
            if isPlaying {
                syncActiveLine(for: displayPosition(for: extrapolatedPlaybackPosition()), in: activeLines)
            } else {
                refreshCurrentLineText()
            }
        }
    }

    @Published var showEqualizer: Bool {
        didSet { userDefaults.set(showEqualizer, forKey: Keys.showEqualizer) }
    }

    @Published var animateVisualizer: Bool {
        didSet { userDefaults.set(animateVisualizer, forKey: Keys.animateVisualizer) }
    }

    @Published var visualizerStyle: VisualizerStyle {
        didSet { userDefaults.set(visualizerStyle.rawValue, forKey: Keys.visualizerStyle) }
    }

    @Published var visualizerMotion: VisualizerMotion {
        didSet { userDefaults.set(visualizerMotion.rawValue, forKey: Keys.visualizerMotion) }
    }

    @Published var showMenuBarPet: Bool {
        didSet { userDefaults.set(showMenuBarPet, forKey: Keys.showMenuBarPet) }
    }

    @Published var menuBarPetCharacter: MenuBarPetCharacter {
        didSet { userDefaults.set(menuBarPetCharacter.rawValue, forKey: Keys.menuBarPetCharacter) }
    }

    static let lineTransitionDurationRange: ClosedRange<Double> = 0.15...0.6

    @Published var lineTransitionStyle: LineTransitionStyle {
        didSet { userDefaults.set(lineTransitionStyle.rawValue, forKey: Keys.lineTransitionStyle) }
    }

    /// Seconds one line takes to replace the previous one.
    @Published var lineTransitionDuration: Double {
        didSet {
            let range = Self.lineTransitionDurationRange
            if !range.contains(lineTransitionDuration) {
                lineTransitionDuration = min(range.upperBound, max(range.lowerBound, lineTransitionDuration))
            }
            userDefaults.set(lineTransitionDuration, forKey: Keys.lineTransitionDuration)
        }
    }

    /// Changes line one transition early, so the new line is in place when its singing starts.
    @Published var lineTransitionStartsEarly: Bool {
        didSet { userDefaults.set(lineTransitionStartsEarly, forKey: Keys.lineTransitionStartsEarly) }
    }

    @Published var wordPopEnabled: Bool {
        didSet { userDefaults.set(wordPopEnabled, forKey: Keys.wordPopEnabled) }
    }

    @Published var typingCaretEnabled: Bool {
        didSet { userDefaults.set(typingCaretEnabled, forKey: Keys.typingCaretEnabled) }
    }

    private var lineTransitionLead: Double {
        lineTransitionStartsEarly && lineTransitionStyle != .none ? lineTransitionDuration : 0
    }

    @Published var visualizerColorTheme: VisualizerColorTheme {
        didSet { userDefaults.set(visualizerColorTheme.rawValue, forKey: Keys.visualizerColorTheme) }
    }

    @Published var visualizerWidth: Double {
        didSet { userDefaults.set(visualizerWidth, forKey: Keys.visualizerWidth) }
    }

    @Published var fontSize: Double {
        didSet { userDefaults.set(fontSize, forKey: Keys.fontSize) }
    }

    @Published var backgroundOpacity: Double {
        didSet { userDefaults.set(backgroundOpacity, forKey: Keys.backgroundOpacity) }
    }

    @Published var romanizeJapanese: Bool {
        didSet {
            userDefaults.set(romanizeJapanese, forKey: Keys.romanizeJapanese)
            ensureRomanizedLinesIfNeeded()
            invalidatePartitionedTracks()
            if isPlaying {
                syncActiveLine(for: displayPosition(for: extrapolatedPlaybackPosition()), in: activeLines)
            } else {
                refreshCurrentLineText()
            }
        }
    }

    @Published var romanizeKorean: Bool {
        didSet {
            userDefaults.set(romanizeKorean, forKey: Keys.romanizeKorean)
            ensureRomanizedLinesIfNeeded()
            invalidatePartitionedTracks()
            if isPlaying {
                syncActiveLine(for: displayPosition(for: extrapolatedPlaybackPosition()), in: activeLines)
            } else {
                refreshCurrentLineText()
            }
        }
    }

    @Published var romanizeChinese: Bool {
        didSet {
            userDefaults.set(romanizeChinese, forKey: Keys.romanizeChinese)
            ensureRomanizedLinesIfNeeded()
            invalidatePartitionedTracks()
            if isPlaying {
                syncActiveLine(for: displayPosition(for: extrapolatedPlaybackPosition()), in: activeLines)
            } else {
                refreshCurrentLineText()
            }
        }
    }

    @Published var translateLyrics: Bool {
        didSet {
            userDefaults.set(translateLyrics, forKey: Keys.translateLyrics)
            invalidatePartitionedTracks()
            if isPlaying {
                syncActiveLine(for: displayPosition(for: extrapolatedPlaybackPosition()), in: activeLines)
            } else {
                refreshCurrentLineText()
            }
        }
    }

    @Published var translationLanguage: TranslationLanguage {
        didSet {
            userDefaults.set(translationLanguage.rawValue, forKey: Keys.translationLanguage)
            translatedLines = []
            translationsById = [:]
            invalidatePartitionedTracks()
            if isPlaying {
                syncActiveLine(for: displayPosition(for: extrapolatedPlaybackPosition()), in: activeLines)
            } else {
                refreshCurrentLineText()
            }
        }
    }

    @Published var lowCPUMode: Bool {
        didSet { userDefaults.set(lowCPUMode, forKey: Keys.lowCPUMode) }
    }

    @Published var sweepFrameRate: SweepFrameRate {
        didSet { userDefaults.set(sweepFrameRate.rawValue, forKey: Keys.sweepFrameRate) }
    }

    @Published var browserMusicEnabled: Bool {
        didSet { userDefaults.set(browserMusicEnabled, forKey: Keys.browserMusicEnabled) }
    }

    @Published var browserYouTubeVideosEnabled: Bool {
        didSet { userDefaults.set(browserYouTubeVideosEnabled, forKey: Keys.browserYouTubeVideosEnabled) }
    }

    @Published var audioSyncEngine: AudioSyncEngine {
        didSet { userDefaults.set(audioSyncEngine.rawValue, forKey: Keys.audioSyncEngine) }
    }

    @Published var vocalIsolationMode: VocalIsolationMode {
        didSet { userDefaults.set(vocalIsolationMode.rawValue, forKey: Keys.vocalIsolationMode) }
    }

    /// Which downloaded alignment model audio sync prefers when both are installed.
    @Published var alignmentModel: AlignerModelVariant {
        didSet { userDefaults.set(alignmentModel.rawValue, forKey: AlignerModelVariant.preferenceKey) }
    }

    /// Lyrics Alignment times words of several syllables one syllable at a time.
    @Published var syllableTiming: Bool {
        didSet { userDefaults.set(syllableTiming, forKey: Keys.syllableTiming) }
    }

    @Published var showSyncBadge: Bool {
        didSet { userDefaults.set(showSyncBadge, forKey: Keys.showSyncBadge) }
    }

    @Published var lyricsColorPreset: LyricsColorPreset {
        didSet { userDefaults.set(lyricsColorPreset.rawValue, forKey: Keys.lyricsColorPreset) }
    }

    @Published var customLyricsColorHex: String {
        didSet { userDefaults.set(customLyricsColorHex, forKey: Keys.customLyricsColorHex) }
    }

    @Published var karaokeGlowEnabled: Bool {
        didSet { userDefaults.set(karaokeGlowEnabled, forKey: Keys.karaokeGlowEnabled) }
    }

    @Published var barCornerRadius: Double {
        didSet { userDefaults.set(barCornerRadius, forKey: Keys.barCornerRadius) }
    }

    @Published var showTrackTitle: Bool {
        didSet { userDefaults.set(showTrackTitle, forKey: Keys.showTrackTitle) }
    }

    @Published var showElapsedTime: Bool {
        didSet { userDefaults.set(showElapsedTime, forKey: Keys.showElapsedTime) }
    }

    @Published var lyricsCacheLimit: LyricsCacheLimit {
        didSet { userDefaults.set(lyricsCacheLimit.rawValue, forKey: LyricsDiskCache.limitDefaultsKey) }
    }

    @Published private(set) var pendingCacheLimit: CacheLimitChange?
    private var cacheLimitRequestID = 0

    /// Applies a limit that deletes nothing; a limit below the cached song count waits in `pendingCacheLimit`.
    func requestCacheLimit(
        _ limit: LyricsCacheLimit,
        cache: LyricsDiskCache = .default,
        countEntries: (@Sendable () async -> Int)? = nil
    ) async {
        // The latest selection wins over an earlier one still scanning the cache.
        cacheLimitRequestID += 1
        let requestID = cacheLimitRequestID
        pendingCacheLimit = nil
        guard limit != lyricsCacheLimit else { return }
        if limit != .unlimited {
            let count: Int = if let countEntries {
                await countEntries()
            } else {
                await Task.detached(priority: .utility) { cache.stats().count }.value
            }
            guard requestID == cacheLimitRequestID else { return }
            if count > limit.rawValue {
                pendingCacheLimit = CacheLimitChange(limit: limit, removalCount: count - limit.rawValue)
                return
            }
        }
        lyricsCacheLimit = limit
    }

    func cancelCacheLimitChange() {
        pendingCacheLimit = nil
    }

    func confirmCacheLimitChange(
        _ change: CacheLimitChange,
        cache: LyricsDiskCache = .default,
        countEntries: (@Sendable () async -> Int)? = nil
    ) async {
        pendingCacheLimit = nil
        let requestID = cacheLimitRequestID
        // A song saved while the alert was open changes how many the prune removes, so ask again.
        let count: Int = if let countEntries {
            await countEntries()
        } else {
            await Task.detached(priority: .utility) { cache.stats().count }.value
        }
        guard requestID == cacheLimitRequestID else { return }
        let removalCount = count - change.limit.rawValue
        if removalCount > 0, removalCount != change.removalCount {
            pendingCacheLimit = CacheLimitChange(limit: change.limit, removalCount: removalCount)
            return
        }
        lyricsCacheLimit = change.limit
        await Task.detached(priority: .utility) { cache.prune(to: change.limit.rawValue) }.value
    }

    @Published var launchAtLogin: Bool = false {
        didSet {
            guard !isSyncingLaunchAtLogin else { return }
            do {
                if launchAtLogin {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                isSyncingLaunchAtLogin = true
                launchAtLogin = (SMAppService.mainApp.status == .enabled)
                isSyncingLaunchAtLogin = false
            }
        }
    }

    var shouldShowOverlay: Bool {
        isEnabled && isPlaying && !currentText.isEmpty
    }

    private let userDefaults: UserDefaults
    private let pausedPositionSubject = PassthroughSubject<Double, Never>()
    var pausedPositionDidChange: AnyPublisher<Double, Never> { pausedPositionSubject.eraseToAnyPublisher() }
    private let rawLinesSubject = PassthroughSubject<Void, Never>()
    var rawLinesDidChange: AnyPublisher<Void, Never> { rawLinesSubject.eraseToAnyPublisher() }
    private let playbackClockSubject = PassthroughSubject<UInt64, Never>()
    var playbackClockDidChange: AnyPublisher<UInt64, Never> { playbackClockSubject.eraseToAnyPublisher() }
    private var rawLines: [LyricLine] = []
    private var rawLinesAreSortedByTimestamp: Bool = true
    private var romanizedLines: [LyricLine] = []
    private var koreanRomanizedLines: [LyricLine] = []
    private var chineseRomanizedLines: [LyricLine] = []
    private struct TranslationEntry {
        let sourceText: String
        let translatedText: String
    }

    private var translatedLines: [LyricLine] = []
    private var translationsById: [Int: TranslationEntry] = [:]
    private var isJapaneseSong: Bool = false
    private var isKoreanSong: Bool = false
    private var isChineseSong: Bool = false
    private var currentTrackId: String?
    private var trackOffsets: [String: Double] = [:]
    private var trackLyricSources: [String: String] = [:]
    private var isRestoringOffset: Bool = false
    private var isSyncingLaunchAtLogin: Bool = false
    private var cachedPartitionedTracks: (
        lead: [LyricLine],
        backing: [LyricLine],
        isLeadSorted: Bool,
        isBackingSorted: Bool
    )?

    var rawLyricLines: [LyricLine] { rawLines }

    private var activeLines: [LyricLine] {
        if translateLyrics && !translatedLines.isEmpty {
            return translatedLines
        }
        if romanizeJapanese && isJapaneseSong {
            return romanizedLines
        }
        if romanizeKorean && isKoreanSong {
            return koreanRomanizedLines
        }
        if romanizeChinese && isChineseSong {
            return chineseRomanizedLines
        }
        return rawLines
    }

    init(
        userDefaults: UserDefaults,
        now: @escaping @Sendable () -> PlaybackClock.Instant = { PlaybackClock.now() }
    ) {
        self.userDefaults = userDefaults
        self.now = now
        self.playbackAnchorInstant = now()
        let ud = userDefaults
        self.compensateOutputLatency = ud.object(forKey: Keys.compensateOutputLatency) as? Bool ?? true

        if let raw = ud.string(forKey: Keys.hoverMode), let parsed = HoverMode(rawValue: raw) {
            self.hoverMode = parsed
        } else {
            self.hoverMode = .spotlight
        }

        if let raw = ud.string(forKey: Keys.overlayDisplayPreference),
           let parsed = OverlayDisplayPreference(rawValue: raw) {
            self.overlayDisplayPreference = parsed
        } else {
            self.overlayDisplayPreference = .automatic
        }
        self.hideInFullscreen = ud.object(forKey: Keys.hideInFullscreen) as? Bool ?? true

        let storedWidth = ud.double(forKey: Keys.spotlightWidth)
        self.spotlightWidth = storedWidth > 0 ? storedWidth : 68.0

        if let raw = ud.string(forKey: Keys.themeMode), let parsed = ThemeMode(rawValue: raw) {
            self.themeMode = parsed
        } else {
            self.themeMode = .albumAccent
        }

        if let raw = ud.string(forKey: Keys.fontOption), let parsed = FontOption(rawValue: raw) {
            self.fontOption = parsed
        } else {
            self.fontOption = .sfPro
        }

        if let raw = ud.string(forKey: Keys.fontWeight), let parsed = FontWeightOption(rawValue: raw) {
            self.fontWeight = parsed
        } else {
            self.fontWeight = .medium
        }

        self.karaokeAnimationEnabled = ud.object(forKey: Keys.karaokeEnabled) as? Bool ?? true
        self.separateBackingVocalSweep = ud.object(forKey: Keys.separateBackingVocalSweep) as? Bool ?? true
        self.showEqualizer = ud.object(forKey: Keys.showEqualizer) as? Bool ?? true
        self.animateVisualizer = ud.object(forKey: Keys.animateVisualizer) as? Bool ?? true
        self.lineTransitionStyle = ud.string(forKey: Keys.lineTransitionStyle)
            .flatMap(LineTransitionStyle.init(rawValue:)) ?? .subtle
        let savedDuration = ud.object(forKey: Keys.lineTransitionDuration) as? Double ?? 0.28
        self.lineTransitionDuration = min(
            Self.lineTransitionDurationRange.upperBound,
            max(Self.lineTransitionDurationRange.lowerBound, savedDuration)
        )
        self.lineTransitionStartsEarly = ud.object(forKey: Keys.lineTransitionStartsEarly) as? Bool ?? false
        self.wordPopEnabled = ud.object(forKey: Keys.wordPopEnabled) as? Bool ?? false
        self.typingCaretEnabled = ud.object(forKey: Keys.typingCaretEnabled) as? Bool ?? false
        if let raw = ud.string(forKey: Keys.visualizerStyle), let parsed = VisualizerStyle(rawValue: raw) {
            self.visualizerStyle = parsed
        } else {
            self.visualizerStyle = .bars
        }
        self.visualizerMotion = ud.string(forKey: Keys.visualizerMotion).flatMap(VisualizerMotion.init(rawValue:)) ?? .animated
        self.showMenuBarPet = ud.object(forKey: Keys.showMenuBarPet) as? Bool ?? false
        self.menuBarPetCharacter = ud.string(forKey: Keys.menuBarPetCharacter)
            .flatMap(MenuBarPetCharacter.init(rawValue:)) ?? .cat

        if let raw = ud.string(forKey: Keys.visualizerColorTheme),
           let parsed = VisualizerColorTheme(rawValue: raw) {
            self.visualizerColorTheme = parsed
        } else {
            self.visualizerColorTheme = .matchTheme
        }

        let storedVisWidth = ud.double(forKey: Keys.visualizerWidth)
        self.visualizerWidth = storedVisWidth > 0 ? storedVisWidth : 20.0

        let storedFont = ud.double(forKey: Keys.fontSize)
        self.fontSize = storedFont > 0 ? storedFont : 13.0

        let storedOpacity = ud.double(forKey: Keys.backgroundOpacity)
        self.backgroundOpacity = storedOpacity > 0 ? storedOpacity : 0.96

        self.romanizeJapanese = ud.object(forKey: Keys.romanizeJapanese) as? Bool ?? true
        self.romanizeKorean = ud.object(forKey: Keys.romanizeKorean) as? Bool ?? true
        self.romanizeChinese = ud.object(forKey: Keys.romanizeChinese) as? Bool ?? true
        self.translateLyrics = ud.object(forKey: Keys.translateLyrics) as? Bool ?? false
        if let rawLang = ud.string(forKey: Keys.translationLanguage),
           let parsedLang = TranslationLanguage(rawValue: rawLang) {
            self.translationLanguage = parsedLang
        } else {
            self.translationLanguage = .english
        }
        self.lowCPUMode = ud.object(forKey: Keys.lowCPUMode) as? Bool ?? true
        self.sweepFrameRate = SweepFrameRate(rawValue: ud.integer(forKey: Keys.sweepFrameRate)) ?? .fps60
        self.browserMusicEnabled = ud.object(forKey: Keys.browserMusicEnabled) as? Bool ?? true
        self.browserYouTubeVideosEnabled = ud.object(forKey: Keys.browserYouTubeVideosEnabled) as? Bool ?? false
        if let rawEngine = ud.string(forKey: Keys.audioSyncEngine),
           let parsedEngine = AudioSyncEngine(rawValue: rawEngine) {
            self.audioSyncEngine = parsedEngine
        } else {
            self.audioSyncEngine = .off
        }
        if let rawMode = ud.string(forKey: Keys.vocalIsolationMode),
           let parsedMode = VocalIsolationMode(rawValue: rawMode) {
            self.vocalIsolationMode = parsedMode
        } else {
            self.vocalIsolationMode = ud.bool(forKey: Keys.isolateVocals) ? .on : .off
        }
        self.alignmentModel = AlignerModelVariant.preferred(in: ud)
        self.syllableTiming = ud.object(forKey: Keys.syllableTiming) as? Bool ?? false
        self.showSyncBadge = ud.object(forKey: Keys.showSyncBadge) as? Bool ?? true
        if let rawPreset = ud.string(forKey: Keys.lyricsColorPreset),
           let parsedPreset = LyricsColorPreset(rawValue: rawPreset) {
            self.lyricsColorPreset = parsedPreset
        } else {
            self.lyricsColorPreset = .matchTheme
        }
        self.customLyricsColorHex = ud.string(forKey: Keys.customLyricsColorHex) ?? "#FFD166"
        self.karaokeGlowEnabled = ud.object(forKey: Keys.karaokeGlowEnabled) as? Bool ?? false
        self.barCornerRadius = ud.object(forKey: Keys.barCornerRadius) as? Double ?? 6.0
        self.showTrackTitle = ud.object(forKey: Keys.showTrackTitle) as? Bool ?? true
        self.showElapsedTime = ud.object(forKey: Keys.showElapsedTime) as? Bool ?? true
        let storedLimit = LyricsDiskCache.configuredMaxEntries(from: ud)
        self.lyricsCacheLimit = LyricsCacheLimit(rawValue: storedLimit) ?? .songs1000
        self.trackOffsets = ud.dictionary(forKey: Keys.trackOffsets) as? [String: Double] ?? [:]
        self.trackLyricSources = ud.dictionary(forKey: Keys.trackLyricSources) as? [String: String] ?? [:]

        self.isSyncingLaunchAtLogin = true
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
        self.isSyncingLaunchAtLogin = false
        syncPlaybackClockSnapshot()
    }

    func lyricSourceChoice(for trackId: String) -> TrackLyricSource? {
        trackLyricSources[trackId].flatMap(TrackLyricSource.init(rawValue:))
    }

    func setLyricSourceChoice(_ choice: TrackLyricSource?, for trackId: String) {
        if let choice {
            trackLyricSources[trackId] = choice.rawValue
            if trackLyricSources.count > Self.maxStoredOffsets,
               let victim = trackLyricSources.keys.first(where: { $0 != trackId }) {
                trackLyricSources.removeValue(forKey: victim)
            }
        } else {
            trackLyricSources.removeValue(forKey: trackId)
        }
        userDefaults.set(trackLyricSources, forKey: Keys.trackLyricSources)
    }

    /// Current player position in track seconds; the timing editor stamps it less the output latency.
    func currentPlaybackPosition(at instant: PlaybackClock.Instant? = nil) -> Double {
        let current = instant ?? now()
        let elapsed = isPlaying ? max(0.0, current.timeIntervalSince(playbackAnchorInstant)) : 0.0
        return max(0.0, playbackAnchorPosition + elapsed * playbackRate)
    }

    func refreshActiveLineForCurrentPosition(at instant: PlaybackClock.Instant? = nil) {
        guard isPlaying, !activeLines.isEmpty else { return }
        syncActiveLine(for: displayPosition(for: currentPlaybackPosition(at: instant)), in: activeLines)
    }

    func displayPosition(for playbackPosition: Double) -> Double {
        playbackPosition + activeOffsetSeconds - activeOutputLatencyCompensation * playbackRate
    }

    static func displayPosition(
        clock: PlaybackClockSnapshot,
        offsetSeconds: Double,
        outputLatencyCompensation: Double,
        at instant: PlaybackClock.Instant = PlaybackClock.now()
    ) -> Double {
        clock.position(at: instant) + offsetSeconds - outputLatencyCompensation * clock.rate
    }

    func setTrack(_ track: TrackInfo?, lyrics: [LyricLine], isCustom: Bool = false) {
        let previousTrackId = currentTrackId
        currentTrack = track
        currentTrackId = track?.id
        if currentTrackId != previousTrackId {
            isRestoringOffset = true
            offsetSeconds = currentTrackId.flatMap { trackOffsets[$0] } ?? 0.0
            isRestoringOffset = false
        }
        showsCustomLyrics = isCustom

        rawLines = lyrics
        rawLinesAreSortedByTimestamp = Self.areTimestampsNonDecreasing(lyrics)
        translatedLines = []
        translationsById = [:]
        invalidatePartitionedTracks()
        clearActiveLineState()
        isJapaneseSong = JapaneseRomanizer.isJapaneseTrack(lyrics)
        isKoreanSong = KoreanRomanizer.isKoreanTrack(lyrics)
        isChineseSong = ChineseRomanizer.isChineseTrack(lyrics)
        romanizedLines = []
        koreanRomanizedLines = []
        chineseRomanizedLines = []
        ensureRomanizedLinesIfNeeded()

        hasLyrics = !lyrics.isEmpty
        hasSourceLyrics = !lyrics.isEmpty
        if let track {
            trackSummary = "\(track.artist) — \(track.title)"
        } else {
            trackSummary = "Not Playing"
            albumColors = nil
        }
        rawLinesSubject.send()
    }

    private func ensureRomanizedLinesIfNeeded() {
        guard !rawLines.isEmpty else { return }
        if romanizeJapanese, isJapaneseSong, romanizedLines.isEmpty {
            romanizedLines = Self.romanizeLines(
                rawLines,
                using: JapaneseRomanizer.romanizeLine,
                wordSpans: JapaneseRomanizer.romanizeWordSpans
            )
        }
        if romanizeKorean, isKoreanSong, koreanRomanizedLines.isEmpty {
            koreanRomanizedLines = Self.romanizeLines(rawLines, using: KoreanRomanizer.romanizeLine)
        }
        if romanizeChinese, isChineseSong, chineseRomanizedLines.isEmpty {
            chineseRomanizedLines = Self.romanizeLines(rawLines, using: ChineseRomanizer.romanizeLine)
        }
    }

    private func clearBackingLineState() {
        if activeBackingLine != nil { activeBackingLine = nil }
        if !activeBackingText.isEmpty { activeBackingText = "" }
        if activeBackingLineId != -1 { activeBackingLineId = -1 }
        if activeBackingEndTimestamp != 0.0 { activeBackingEndTimestamp = 0.0 }
    }

    private func clearActiveLineState() {
        if !currentText.isEmpty { currentText = "" }
        if currentLineId != -1 { currentLineId = -1 }
        if activeLine != nil { activeLine = nil }
        if activeLineNextTimestamp != 0.0 { activeLineNextTimestamp = 0.0 }
        clearBackingLineState()
    }

    /// `wordSpans` romanizes a timed line's words in context and reports the source word range merged
    /// into each output word; without it each word is romanized alone with its original timing.
    /// A romanized token is followed by a space when its source token ends a word, or is Han or kana, whose
    /// romanization spaces each character. A syllable inside a Latin or Hangul word (Syllable Timing) has no
    /// trailing space, so its romanization stays joined to the rest of the word.
    private static func romanizedSeparator(after source: String, isLast: Bool) -> String {
        let endsWord = isLast || source.last?.isWhitespace == true
        return endsWord || JapaneseRomanizer.containsJapaneseOrCJK(source) ? " " : ""
    }

    private static let romanizedWordSpansLock = NSLock()
    private static var romanizedWordSpansCache: [[String]: [JapaneseRomanizer.RomanizedWordSpan]] = [:]

    private static func cachedWordSpans(
        for wordTexts: [String],
        using wordSpans: ([String]) -> [JapaneseRomanizer.RomanizedWordSpan]
    ) -> [JapaneseRomanizer.RomanizedWordSpan] {
        romanizedWordSpansLock.lock()
        if let cached = romanizedWordSpansCache[wordTexts] {
            romanizedWordSpansLock.unlock()
            return cached
        }
        romanizedWordSpansLock.unlock()

        let computed = wordSpans(wordTexts)
        romanizedWordSpansLock.lock()
        if romanizedWordSpansCache.count >= 512 {
            romanizedWordSpansCache.removeAll(keepingCapacity: true)
        }
        romanizedWordSpansCache[wordTexts] = computed
        romanizedWordSpansLock.unlock()
        return computed
    }

    private static func buildRomanizedWords(
        from rawWords: [WordTimestamp],
        spans: [JapaneseRomanizer.RomanizedWordSpan]
    ) -> [WordTimestamp] {
        spans.compactMap { span in
            guard !span.text.isEmpty else { return nil }
            let first = rawWords[span.sourceRange.lowerBound]
            let duration: Double?
            if span.sourceRange.lowerBound == span.sourceRange.upperBound {
                duration = first.duration
            } else {
                let last = rawWords[span.sourceRange.upperBound]
                if let lastDuration = last.duration {
                    duration = max(0, last.timestamp + lastDuration - first.timestamp)
                } else if span.sourceRange.upperBound + 1 < rawWords.count {
                    duration = max(0, rawWords[span.sourceRange.upperBound + 1].timestamp - first.timestamp)
                } else {
                    duration = nil
                }
            }
            let source = rawWords[span.sourceRange.upperBound].text
            let isLast = span.sourceRange.upperBound == rawWords.count - 1
            return WordTimestamp(
                timestamp: first.timestamp,
                duration: duration,
                text: span.text.trimmingCharacters(in: .whitespaces) + romanizedSeparator(after: source, isLast: isLast),
                vocalRole: first.vocalRole
            )
        }
    }

    private static func romanizeLines(
        _ lyrics: [LyricLine],
        using transform: (String) -> String,
        wordSpans: (([String]) -> [JapaneseRomanizer.RomanizedWordSpan])? = nil
    ) -> [LyricLine] {
        lyrics.map { line in
            if !line.words.isEmpty {
                let romWords: [WordTimestamp] = if let wordSpans {
                    buildRomanizedWords(
                        from: line.words,
                        spans: cachedWordSpans(for: line.words.map(\.text), using: wordSpans)
                    )
                } else {
                    line.words.enumerated().map { index, w in
                        let text = transform(w.text).trimmingCharacters(in: .whitespaces)
                        let separator = romanizedSeparator(after: w.text, isLast: index == line.words.count - 1)
                        return WordTimestamp(
                            timestamp: w.timestamp,
                            duration: w.duration,
                            text: text.isEmpty ? "" : text + separator,
                            vocalRole: w.vocalRole
                        )
                    }
                }
                let joined = romWords.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                return LyricLine(
                    id: line.id,
                    timestamp: line.timestamp,
                    duration: line.duration,
                    text: joined,
                    words: romWords,
                    vocalRole: line.vocalRole,
                    parentLineId: line.parentLineId
                )
            }
            return LyricLine(
                id: line.id,
                timestamp: line.timestamp,
                duration: line.duration,
                text: transform(line.text),
                vocalRole: line.vocalRole,
                parentLineId: line.parentLineId
            )
        }
    }

    @discardableResult
    func setTranslatedLines(_ lines: [LyricLine], sourceLines: [LyricLine]? = nil) -> Bool {
        if let sourceLines, !Self.translationSourceMatches(sourceLines, rawLines) {
            return false
        }
        guard !lines.isEmpty else {
            translationsById = [:]
            translatedLines = []
            invalidatePartitionedTracks()
            if isPlaying {
                syncActiveLine(for: displayPosition(for: extrapolatedPlaybackPosition()), in: activeLines)
            } else {
                refreshCurrentLineText()
            }
            return true
        }
        guard !rawLines.isEmpty else {
            translationsById = [:]
            translatedLines = lines
            invalidatePartitionedTracks()
            if isPlaying {
                syncActiveLine(for: displayPosition(for: extrapolatedPlaybackPosition()), in: activeLines)
            } else {
                refreshCurrentLineText()
            }
            return true
        }

        let translatedById = Dictionary(
            lines.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        var entries: [Int: TranslationEntry] = [:]
        for source in rawLines {
            if let match = translatedById[source.id] {
                entries[source.id] = TranslationEntry(
                    sourceText: source.text,
                    translatedText: match.text
                )
            }
        }
        translationsById = entries
        translatedLines = Self.projectTranslatedLines(entries, onto: rawLines)
        invalidatePartitionedTracks()
        if isPlaying {
            syncActiveLine(for: displayPosition(for: extrapolatedPlaybackPosition()), in: activeLines)
        } else {
            refreshCurrentLineText()
        }
        return true
    }

    private static func updateRomanizedLines(
        _ newLines: [LyricLine],
        previousRaw: [LyricLine],
        existingRomanized: [LyricLine],
        using transform: (String) -> String,
        wordSpans: (([String]) -> [JapaneseRomanizer.RomanizedWordSpan])? = nil
    ) -> [LyricLine] {
        guard !existingRomanized.isEmpty, existingRomanized.count == previousRaw.count else {
            return romanizeLines(newLines, using: transform, wordSpans: wordSpans)
        }
        var priorById: [Int: (raw: LyricLine, rom: LyricLine)] = [:]
        priorById.reserveCapacity(previousRaw.count)
        for idx in previousRaw.indices {
            priorById[previousRaw[idx].id] = (previousRaw[idx], existingRomanized[idx])
        }
        return newLines.map { line in
            guard let prior = priorById[line.id],
                  prior.raw.text == line.text,
                  prior.raw.words.count == line.words.count
            else {
                return romanizeLines([line], using: transform, wordSpans: wordSpans)[0]
            }
            if line.words == prior.raw.words {
                return LyricLine(
                    id: line.id,
                    timestamp: line.timestamp,
                    duration: line.duration,
                    text: prior.rom.text,
                    words: prior.rom.words,
                    vocalRole: line.vocalRole,
                    parentLineId: line.parentLineId
                )
            }
            if line.words.isEmpty {
                return LyricLine(
                    id: line.id,
                    timestamp: line.timestamp,
                    duration: line.duration,
                    text: prior.rom.text,
                    vocalRole: line.vocalRole,
                    parentLineId: line.parentLineId
                )
            }
            if prior.rom.words.count == line.words.count,
               zip(prior.raw.words, line.words).allSatisfy({ $0.text == $1.text }) {
                let updatedWords = zip(line.words, prior.rom.words).map { rawWord, romWord in
                    WordTimestamp(
                        timestamp: rawWord.timestamp,
                        duration: rawWord.duration,
                        text: romWord.text,
                        vocalRole: rawWord.vocalRole
                    )
                }
                return LyricLine(
                    id: line.id,
                    timestamp: line.timestamp,
                    duration: line.duration,
                    text: prior.rom.text,
                    words: updatedWords,
                    vocalRole: line.vocalRole,
                    parentLineId: line.parentLineId
                )
            }
            return romanizeLines([line], using: transform, wordSpans: wordSpans)[0]
        }
    }

    func applyAudioSyncedLines(_ lines: [LyricLine]) {
        guard !lines.isEmpty else { return }
        let previousRaw = rawLines
        rawLines = lines
        rawLinesAreSortedByTimestamp = Self.areTimestampsNonDecreasing(lines)
        hasLyrics = true
        isJapaneseSong = JapaneseRomanizer.isJapaneseTrack(lines)
        isKoreanSong = KoreanRomanizer.isKoreanTrack(lines)
        isChineseSong = ChineseRomanizer.isChineseTrack(lines)
        romanizedLines = (romanizeJapanese && isJapaneseSong)
            ? Self.updateRomanizedLines(
                lines,
                previousRaw: previousRaw,
                existingRomanized: romanizedLines,
                using: JapaneseRomanizer.romanizeLine,
                wordSpans: JapaneseRomanizer.romanizeWordSpans
            )
            : []
        koreanRomanizedLines = (romanizeKorean && isKoreanSong)
            ? Self.updateRomanizedLines(
                lines,
                previousRaw: previousRaw,
                existingRomanized: koreanRomanizedLines,
                using: KoreanRomanizer.romanizeLine
            )
            : []
        chineseRomanizedLines = (romanizeChinese && isChineseSong)
            ? Self.updateRomanizedLines(
                lines,
                previousRaw: previousRaw,
                existingRomanized: chineseRomanizedLines,
                using: ChineseRomanizer.romanizeLine
            )
            : []
        if !translationsById.isEmpty {
            translatedLines = Self.projectTranslatedLines(
                translationsById,
                onto: lines
            )
        }
        invalidatePartitionedTracks()
        if isPlaying {
            syncActiveLine(for: displayPosition(for: extrapolatedPlaybackPosition()), in: activeLines)
        } else {
            refreshCurrentLineText()
        }
        rawLinesSubject.send()
    }

    private static func translationSourceMatches(_ lhs: [LyricLine], _ rhs: [LyricLine]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0.id == $1.id && $0.text == $1.text }
    }

    /// Re-projects genuine translated text onto the latest source timestamps/durations by line ID.
    /// Falls back to the source line for display without mutating stored translations when its source text changed.
    private static func projectTranslatedLines(
        _ entries: [Int: TranslationEntry],
        onto sourceLines: [LyricLine]
    ) -> [LyricLine] {
        guard !entries.isEmpty, !sourceLines.isEmpty else { return [] }

        var retainedTranslation = false
        let projected: [LyricLine] = sourceLines.map { source in
            guard let entry = entries[source.id], entry.sourceText == source.text else {
                return source
            }
            retainedTranslation = true
            // A line the translator left unchanged (e.g. its batch failed) keeps the source line and word timing.
            guard entry.translatedText != source.text else { return source }
            return LyricLine(
                id: source.id,
                timestamp: source.timestamp,
                duration: source.duration,
                text: entry.translatedText,
                words: [],
                vocalRole: source.vocalRole,
                parentLineId: source.parentLineId
            )
        }
        return retainedTranslation ? projected : []
    }

    private func invalidatePartitionedTracks() {
        cachedPartitionedTracks = nil
    }

    static func partitionVocalTracks(
        _ lines: [LyricLine],
        splitInlineBacking: Bool
    ) -> (lead: [LyricLine], backing: [LyricLine]) {
        guard splitInlineBacking else {
            return (lead: lines, backing: [])
        }
        var lead: [LyricLine] = []
        var backing: [LyricLine] = []
        lead.reserveCapacity(lines.count)

        for (idx, line) in lines.enumerated() {
            if line.isBackingVocal {
                backing.append(line)
                continue
            }
            let nextTs = lines[(idx + 1)...].first { !$0.isBackingVocal && $0.timestamp > line.timestamp }?.timestamp
                ?? (line.timestamp + 4.5)
            if let split = VocalRoleClassifier.splitInlineBacking(from: line, nextTimestamp: nextTs) {
                lead.append(split.lead)
                backing.append(contentsOf: split.backing)
            } else {
                lead.append(line)
            }
        }

        if backing.count > 1 {
            backing.sort { $0.timestamp < $1.timestamp }
        }
        return (lead: lead, backing: backing)
    }

    private func projectDisplayTracks(
        rawLead: [LyricLine],
        rawBacking: [LyricLine]
    ) -> (lead: [LyricLine], backing: [LyricLine]) {
        if translateLyrics, !translatedLines.isEmpty {
            let rawTextById = Dictionary(
                rawLines.map { ($0.id, $0.text) },
                uniquingKeysWith: { first, _ in first }
            )
            let parentIdsWithInlineChildren = Set(rawBacking.compactMap(\.parentLineId))
            var childTranslationsByParentId: [Int: [String]] = [:]
            let lead = rawLead.map { leadLine -> LyricLine in
                guard let entry = translationsById[leadLine.id],
                      entry.sourceText == rawTextById[leadLine.id],
                      entry.translatedText != entry.sourceText
                else { return leadLine }
                if parentIdsWithInlineChildren.contains(leadLine.id) {
                    let nextTs = leadLine.timestamp + (leadLine.duration ?? 4.5)
                    let translatedAsLine = LyricLine(
                        id: leadLine.id,
                        timestamp: leadLine.timestamp,
                        duration: leadLine.duration,
                        text: entry.translatedText,
                        vocalRole: leadLine.vocalRole,
                        parentLineId: leadLine.parentLineId
                    )
                    if let split = VocalRoleClassifier.splitInlineBacking(from: translatedAsLine, nextTimestamp: nextTs) {
                        childTranslationsByParentId[leadLine.id] = split.backing.map(\.text)
                        return LyricLine(
                            id: leadLine.id,
                            timestamp: leadLine.timestamp,
                            duration: leadLine.duration,
                            text: split.lead.text,
                            words: [],
                            vocalRole: leadLine.vocalRole,
                            parentLineId: leadLine.parentLineId
                        )
                    }
                }
                return LyricLine(
                    id: leadLine.id,
                    timestamp: leadLine.timestamp,
                    duration: leadLine.duration,
                    text: entry.translatedText,
                    words: [],
                    vocalRole: leadLine.vocalRole,
                    parentLineId: leadLine.parentLineId
                )
            }
            var childIndexByParentId: [Int: Int] = [:]
            let backing = rawBacking.map { backingLine -> LyricLine in
                if let entry = translationsById[backingLine.id],
                   entry.sourceText == rawTextById[backingLine.id],
                   entry.translatedText != entry.sourceText {
                    return LyricLine(
                        id: backingLine.id,
                        timestamp: backingLine.timestamp,
                        duration: backingLine.duration,
                        text: entry.translatedText,
                        words: [],
                        vocalRole: backingLine.vocalRole,
                        parentLineId: backingLine.parentLineId
                    )
                }
                if let parentId = backingLine.parentLineId,
                   let translatedChildren = childTranslationsByParentId[parentId] {
                    let childIdx = childIndexByParentId[parentId, default: 0]
                    childIndexByParentId[parentId] = childIdx + 1
                    if childIdx < translatedChildren.count {
                        return LyricLine(
                            id: backingLine.id,
                            timestamp: backingLine.timestamp,
                            duration: backingLine.duration,
                            text: translatedChildren[childIdx],
                            words: [],
                            vocalRole: backingLine.vocalRole,
                            parentLineId: backingLine.parentLineId
                        )
                    }
                }
                return backingLine
            }
            return (lead: lead, backing: backing)
        }
        if romanizeJapanese, isJapaneseSong {
            return (
                lead: Self.romanizeLines(rawLead, using: JapaneseRomanizer.romanizeLine, wordSpans: JapaneseRomanizer.romanizeWordSpans),
                backing: Self.romanizeLines(rawBacking, using: JapaneseRomanizer.romanizeLine, wordSpans: JapaneseRomanizer.romanizeWordSpans)
            )
        }
        if romanizeKorean, isKoreanSong {
            return (
                lead: Self.romanizeLines(rawLead, using: KoreanRomanizer.romanizeLine),
                backing: Self.romanizeLines(rawBacking, using: KoreanRomanizer.romanizeLine)
            )
        }
        if romanizeChinese, isChineseSong {
            return (
                lead: Self.romanizeLines(rawLead, using: ChineseRomanizer.romanizeLine),
                backing: Self.romanizeLines(rawBacking, using: ChineseRomanizer.romanizeLine)
            )
        }
        return (lead: rawLead, backing: rawBacking)
    }

    private func partitionedTracks(for lines: [LyricLine]) -> (
        lead: [LyricLine],
        backing: [LyricLine],
        isLeadSorted: Bool,
        isBackingSorted: Bool
    ) {
        if let cached = cachedPartitionedTracks {
            return cached
        }
        let partitioned: (lead: [LyricLine], backing: [LyricLine])
        if separateBackingVocalSweep, !rawLines.isEmpty {
            let sourcePartition = Self.partitionVocalTracks(rawLines, splitInlineBacking: true)
            partitioned = projectDisplayTracks(rawLead: sourcePartition.lead, rawBacking: sourcePartition.backing)
        } else {
            partitioned = Self.partitionVocalTracks(lines, splitInlineBacking: separateBackingVocalSweep)
        }
        let computed = (
            lead: partitioned.lead,
            backing: partitioned.backing,
            isLeadSorted: Self.areTimestampsNonDecreasing(partitioned.lead),
            isBackingSorted: Self.areTimestampsNonDecreasing(partitioned.backing)
        )
        cachedPartitionedTracks = computed
        return computed
    }

    private static func backingLineEnd(at index: Int, in backingTracks: [LyricLine]) -> Double {
        let backing = backingTracks[index]
        if let duration = backing.duration {
            return backing.timestamp + duration
        }
        if let lastWordEnd = backing.words.last.flatMap({ w in w.duration.map { w.timestamp + $0 } }) {
            return lastWordEnd
        }
        let nextBackingStart = (index + 1 < backingTracks.count)
            ? backingTracks[index + 1].timestamp
            : (backing.timestamp + 3.0)
        return min(nextBackingStart, backing.timestamp + 3.0)
    }

    private func refreshCurrentLineText() {
        guard currentLineId >= 0 else { return }
        let lines = activeLines
        let tracks = partitionedTracks(for: lines)
        let leadLines = (separateBackingVocalSweep && !tracks.backing.isEmpty) ? tracks.lead : lines
        if let idx = leadLines.firstIndex(where: { $0.id == currentLineId }) {
            let line = leadLines[idx]
            currentText = line.text.isEmpty ? "♪" : line.text
            activeLine = line
            activeLineNextTimestamp = (idx + 1 < leadLines.count)
                ? leadLines[idx + 1].timestamp
                : (line.timestamp + 4.5)
        }
        if separateBackingVocalSweep, activeBackingLineId != -1,
           let bIdx = tracks.backing.firstIndex(where: { $0.id == activeBackingLineId }) {
            let backing = tracks.backing[bIdx]
            activeBackingLine = backing
            activeBackingText = backing.text.isEmpty ? "♪" : backing.text
            activeBackingEndTimestamp = Self.backingLineEnd(at: bIdx, in: tracks.backing)
        } else {
            clearBackingLineState()
        }
    }

    /// Position reports closer than this to the running clock are poll jitter, not seeks.
    static let clockDeadband: Double = 0.075

    func extrapolatedPlaybackPosition(at instant: PlaybackClock.Instant? = nil) -> Double {
        let current = instant ?? now()
        let elapsed = isPlaying ? max(0.0, current.timeIntervalSince(playbackAnchorInstant)) : 0.0
        return playbackAnchorPosition + elapsed * playbackRate
    }

    /// How far ahead of the player the interpolated track clock was at the reported time. Nil while paused.
    func clockError(reportedPosition: Double, at instant: PlaybackClock.Instant) -> Double? {
        isPlaying ? extrapolatedPlaybackPosition(at: instant) - reportedPosition : nil
    }

    /// `sampledAt` is when the player reported `position`, if earlier than now (a poll's midpoint):
    /// anchoring at the time the update arrives instead would leave the clock that far behind.
    /// `syncAt`, when provided, picks the active lyric line at that instant instead of `sampledAt` so a
    /// poll midpoint in the past cannot step the overlay line backwards across a just-crossed boundary.
    func updatePlayback(
        isPlaying: Bool,
        position: Double,
        playbackRate: Double = 1.0,
        sampledAt: PlaybackClock.Instant? = nil,
        syncAt: PlaybackClock.Instant? = nil
    ) {
        let current = sampledAt ?? now()
        let predicted = extrapolatedPlaybackPosition(at: current)
        let keepsClock = isPlaying && self.isPlaying
            && playbackRate == self.playbackRate
            && abs(position - predicted) < Self.clockDeadband
        let clockChanged = isPlaying
            || self.isPlaying
            || abs(position - playbackAnchorPosition) > 1e-9
            || playbackRate != self.playbackRate
        defersPlaybackClockSync = true
        if self.isPlaying != isPlaying {
            self.isPlaying = isPlaying
        }
        if !keepsClock {
            playbackAnchorPosition = position
            playbackAnchorInstant = current
            if clockChanged {
                playbackClockRevision &+= 1
            }
            if !isPlaying, clockChanged {
                pausedPositionSubject.send(max(0.0, position))
            }
        }
        if self.playbackRate != playbackRate {
            self.playbackRate = playbackRate
        }
        defersPlaybackClockSync = false
        if !keepsClock || clockChanged {
            syncPlaybackClockSnapshot()
        }
        let lines = activeLines
        if isPlaying, !lines.isEmpty {
            syncActiveLine(for: displayPosition(for: extrapolatedPlaybackPosition(at: syncAt ?? current)), in: lines)
        } else {
            clearActiveLineState()
        }
        if !keepsClock, clockChanged {
            playbackClockSubject.send(playbackClockRevision)
        }
    }

    /// Monotonic seconds until the next lyric line boundary, or `nil` when no transition timer is needed.
    func nextLineTransitionInterval(at instant: PlaybackClock.Instant? = nil) -> TimeInterval? {
        guard isEnabled, hasLyrics, isPlaying else { return nil }
        let lines = activeLines
        guard !lines.isEmpty else { return nil }
        let displayPos = displayPosition(for: extrapolatedPlaybackPosition(at: instant))
        let selectionPos = displayPos + lineTransitionLead
        let tracks = partitionedTracks(for: lines)
        let usingSplit = separateBackingVocalSweep && !tracks.backing.isEmpty
        let leadLines = usingSplit ? tracks.lead : lines
        let isLeadSorted = usingSplit ? tracks.isLeadSorted : rawLinesAreSortedByTimestamp
        let rate = max(0.1, playbackRate)

        var deltas: [Double] = []

        let leadTarget: Double? = if let activeLine {
            if isLeadSorted {
                (activeLineNextTimestamp > activeLine.timestamp && activeLineNextTimestamp != activeLine.timestamp + 4.5)
                    ? activeLineNextTimestamp
                    : leadLines.first(where: { $0.timestamp > selectionPos })?.timestamp
            } else {
                leadLines.lazy.map(\.timestamp).filter { $0 > selectionPos }.min()
            }
        } else {
            isLeadSorted
                ? leadLines.first(where: { $0.timestamp > selectionPos })?.timestamp
                : leadLines.lazy.map(\.timestamp).filter { $0 > selectionPos }.min()
        }
        if let leadTarget {
            if leadTarget <= selectionPos {
                return 0.02
            }
            deltas.append((leadTarget - selectionPos) / rate)
        }

        if usingSplit {
            let nextBackingStart: Double? = if tracks.isBackingSorted {
                tracks.backing.first(where: { $0.timestamp > displayPos })?.timestamp
            } else {
                tracks.backing.lazy.map(\.timestamp).filter { $0 > displayPos }.min()
            }
            if let nextBackingStart, nextBackingStart > displayPos {
                deltas.append((nextBackingStart - displayPos) / rate)
            }
            if activeBackingLine != nil {
                if activeBackingEndTimestamp <= displayPos {
                    return 0.02
                }
                deltas.append((activeBackingEndTimestamp - displayPos) / rate)
            }
        }

        guard let delta = deltas.min() else { return nil }
        return max(0.02, delta)
    }

    private static func areTimestampsNonDecreasing(_ lines: [LyricLine]) -> Bool {
        guard lines.count > 1 else { return true }
        for idx in 1..<lines.count where lines[idx].timestamp < lines[idx - 1].timestamp {
            return false
        }
        return true
    }

    private func syncActiveLine(for effectivePos: Double, in lines: [LyricLine]) {
        guard !lines.isEmpty else {
            clearActiveLineState()
            return
        }

        let selectionPos = effectivePos + lineTransitionLead
        let tracks = partitionedTracks(for: lines)
        let usingSplit = separateBackingVocalSweep && !tracks.backing.isEmpty
        let leadLines = usingSplit ? tracks.lead : lines
        let isLeadSorted = usingSplit ? tracks.isLeadSorted : rawLinesAreSortedByTimestamp

        var matchedIndex: Int?
        if isLeadSorted {
            var lo = 0
            var hi = leadLines.count - 1
            while lo <= hi {
                let mid = (lo + hi) / 2
                if leadLines[mid].timestamp <= selectionPos {
                    matchedIndex = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
        } else {
            var bestTimestamp = -Double.infinity
            for (index, candidate) in leadLines.enumerated() where candidate.timestamp <= selectionPos {
                if candidate.timestamp >= bestTimestamp {
                    bestTimestamp = candidate.timestamp
                    matchedIndex = index
                }
            }
        }

        if let idx = matchedIndex {
            let line = leadLines[idx]
            let displayText = line.text.isEmpty ? "♪" : line.text
            let nextTimestamp: Double = if isLeadSorted {
                (idx + 1 < leadLines.count)
                    ? leadLines[idx + 1].timestamp
                    : (line.timestamp + 4.5)
            } else {
                leadLines
                    .map(\.timestamp)
                    .filter { $0 > line.timestamp }
                    .min() ?? (line.timestamp + 4.5)
            }

            if line.id != currentLineId
                || currentText != displayText
                || activeLine != line
                || activeLineNextTimestamp != nextTimestamp {
                if currentLineId != line.id { currentLineId = line.id }
                if currentText != displayText { currentText = displayText }
                if activeLine != line { activeLine = line }
                if activeLineNextTimestamp != nextTimestamp { activeLineNextTimestamp = nextTimestamp }
            }
        } else if currentLineId != -1 || currentText != "♪" {
            if currentLineId != -1 { currentLineId = -1 }
            if currentText != "♪" { currentText = "♪" }
            if activeLine != nil { activeLine = nil }
            if activeLineNextTimestamp != 0.0 { activeLineNextTimestamp = 0.0 }
        }

        if usingSplit {
            var matchedBackingIdx: Int?
            var matchedBackingEnd = 0.0
            for idx in tracks.backing.indices.reversed() {
                let candidate = tracks.backing[idx]
                guard candidate.timestamp <= effectivePos else { continue }
                let candidateEnd = Self.backingLineEnd(at: idx, in: tracks.backing)
                if candidateEnd > effectivePos {
                    matchedBackingIdx = idx
                    matchedBackingEnd = candidateEnd
                    break
                }
            }

            if let bIdx = matchedBackingIdx {
                let bLine = tracks.backing[bIdx]
                let bText = bLine.text
                if activeBackingLine != bLine
                    || activeBackingText != bText
                    || activeBackingLineId != bLine.id
                    || activeBackingEndTimestamp != matchedBackingEnd {
                    if activeBackingLine != bLine { activeBackingLine = bLine }
                    if activeBackingText != bText { activeBackingText = bText }
                    if activeBackingLineId != bLine.id { activeBackingLineId = bLine.id }
                    if activeBackingEndTimestamp != matchedBackingEnd { activeBackingEndTimestamp = matchedBackingEnd }
                }
            } else {
                clearBackingLineState()
            }
        } else {
            clearBackingLineState()
        }
    }

    struct WordPop: Equatable {
        /// The popping word's span, as shares of the rendered line width.
        let start: Double
        let end: Double
        /// 0...1: rises over `attack` seconds from the word's start, then fades over `release`.
        let strength: Double
    }

    /// The word sung most recently and how strongly it pops at `position`; nil before the first word
    /// or when `boundaries` (`words.count + 1` values) don't describe the words.
    static func wordPop(
        words: [WordTimestamp],
        boundaries: [Double],
        position: Double,
        attack: Double = 0.08,
        release: Double = 0.32
    ) -> WordPop? {
        guard boundaries.count == words.count + 1,
              let index = words.lastIndex(where: { $0.timestamp <= position })
        else { return nil }
        let elapsed = position - words[index].timestamp
        let strength = elapsed < attack ? elapsed / attack : max(0, 1 - (elapsed - attack) / release)
        return WordPop(start: boundaries[index], end: boundaries[index + 1], strength: strength)
    }

    /// True when no word is being sung at `position` (the typing caret blinks then).
    static func isWaitingForWord(line: LyricLine, nextTimestamp: Double, position: Double) -> Bool {
        guard !line.words.isEmpty else {
            return position < line.timestamp
                || computeLineProgress(line: line, nextTimestamp: nextTimestamp, position: position) >= 1
        }
        let lineEnd = line.duration.map { line.timestamp + $0 } ?? nextTimestamp
        for (i, word) in line.words.enumerated() {
            let fallbackEnd = (i + 1 < line.words.count) ? line.words[i + 1].timestamp : lineEnd
            let wordEnd = word.duration.map { word.timestamp + $0 } ?? fallbackEnd
            if position >= word.timestamp, position < wordEnd { return false }
        }
        return true
    }

    private struct BoundaryKey: Equatable {
        let line: LyricLine
        let fontName: String
        let fontSize: CGFloat
    }

    private var boundaryCache: (key: BoundaryKey, fractions: [Double]?)?

    /// `font` is the overlay's font; with it, the edge moves through measured glyph positions.
    func liveProgress(at instant: PlaybackClock.Instant, font: NSFont? = nil) -> Double {
        guard isPlaying, let line = activeLine else { return 0.0 }
        let effectivePos = displayPosition(for: extrapolatedPlaybackPosition(at: instant))
        let boundaries = font.flatMap { wordBoundaries(for: line, font: $0) }
        return Self.computeLineProgress(
            line: line,
            nextTimestamp: activeLineNextTimestamp,
            position: effectivePos,
            boundaries: boundaries
        )
    }

    func wordBoundaries(for line: LyricLine, font: NSFont, ctLine: CTLine? = nil) -> [Double]? {
        guard !line.words.isEmpty else { return nil }
        let key = BoundaryKey(line: line, fontName: font.fontName, fontSize: font.pointSize)
        if let cached = boundaryCache, cached.key == key {
            return cached.fractions
        }
        let fractions: [Double]? = if let ctLine {
            Self.wordBoundaryFractions(words: line.words, lineText: line.text, ctLine: ctLine)
        } else {
            Self.wordBoundaryFractions(words: line.words, lineText: line.text, font: font)
        }
        boundaryCache = (key, fractions)
        return fractions
    }

    /// Share of the rendered line width at each word boundary (`words.count + 1` values), measured with
    /// CoreText; nil when the words don't spell out the line text.
    static func wordBoundaryFractions(words: [WordTimestamp], lineText: String, font: NSFont) -> [Double]? {
        guard !words.isEmpty, !lineText.isEmpty else { return nil }
        let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: lineText, attributes: [.font: font]))
        return wordBoundaryFractions(words: words, lineText: lineText, ctLine: ctLine)
    }

    static func wordBoundaryFractions(words: [WordTimestamp], lineText: String, ctLine: CTLine) -> [Double]? {
        guard !words.isEmpty, !lineText.isEmpty else { return nil }
        let joined = words.map(\.text).joined()
        let leadingTrimLength: Int
        if joined == lineText {
            leadingTrimLength = 0
        } else if joined.trimmingCharacters(in: .whitespacesAndNewlines) == lineText {
            let trimmedRange = (joined as NSString).range(of: lineText)
            guard trimmedRange.location != NSNotFound else { return nil }
            leadingTrimLength = trimmedRange.location
        } else {
            return nil
        }
        let width = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
        guard width > 0 else { return nil }
        let length = (lineText as NSString).length
        var fractions: [Double] = [0]
        fractions.reserveCapacity(words.count + 1)
        var rawIndex = 0
        for word in words {
            rawIndex += (word.text as NSString).length
            let index = min(length, max(0, rawIndex - leadingTrimLength))
            let offset = Double(CTLineGetOffsetForStringIndex(ctLine, index, nil)) / width
            fractions.append(min(1, max(fractions[fractions.count - 1], offset)))
        }
        return fractions
    }

    nonisolated static func effectiveLineDuration(line: LyricLine, nextTimestamp: Double) -> Double {
        let rawDuration = max(0.4, nextTimestamp - line.timestamp)
        if let exactDur = line.duration {
            return max(0.4, exactDur)
        } else if rawDuration <= 10.0 {
            return max(0.5, rawDuration * 0.90)
        } else {
            let breakCap = max(4.5, Double(max(1, line.text.count)) * 0.16)
            return min(rawDuration * 0.85, breakCap)
        }
    }

    nonisolated static func computeLineProgress(
        line: LyricLine,
        nextTimestamp: Double,
        position: Double,
        boundaries: [Double]? = nil
    ) -> Double {
        if !line.words.isEmpty {
            return computeWordProgress(
                words: line.words,
                position: position,
                lineEnd: line.duration.map { line.timestamp + $0 } ?? nextTimestamp,
                boundaries: boundaries
            )
        }
        let effectiveDuration = effectiveLineDuration(line: line, nextTimestamp: nextTimestamp)
        let elapsed = max(0.0, position - line.timestamp)
        return min(1.0, max(0.0, elapsed / effectiveDuration))
    }

    nonisolated static func wordProgressKnots(
        words: [WordTimestamp],
        lineEnd: Double,
        boundaries: [Double]?
    ) -> (times: [Double], shares: [Double]) {
        let totalChars = max(1, words.reduce(0) { $0 + $1.text.count })
        let measured = boundaries.flatMap { $0.count == words.count + 1 ? $0 : nil }
        var charsBefore = 0

        func edge(word index: Int, fraction: Double) -> Double {
            if let measured {
                return measured[index] + (measured[index + 1] - measured[index]) * fraction
            }
            return (Double(charsBefore) + Double(words[index].text.count) * fraction) / Double(totalChars)
        }

        var collapsedFrom = words.count
        while collapsedFrom > 0, let dur = words[collapsedFrom - 1].duration, dur <= 0 {
            collapsedFrom -= 1
        }
        let redistributeFrom: Int? = if collapsedFrom < words.count, collapsedFrom > 0 {
            collapsedFrom - 1
        } else {
            nil
        }

        var times: [Double] = []
        var shares: [Double] = []
        times.reserveCapacity(words.count * 2)
        shares.reserveCapacity(words.count * 2)
        func addKnot(_ time: Double, _ share: Double) {
            if let lastTime = times.last, let lastShare = shares.last, time <= lastTime + 0.001, share <= lastShare { return }
            times.append(max(time, (times.last ?? -.infinity) + 0.001))
            shares.append(max(share, shares.last ?? 0))
        }
        let loopEnd = redistributeFrom ?? words.count
        for i in 0..<loopEnd {
            let word = words[i]
            let nextStart = (i + 1 < words.count) ? words[i + 1].timestamp : lineEnd
            let wordEnd = word.duration.map { word.timestamp + $0 } ?? nextStart
            addKnot(word.timestamp, edge(word: i, fraction: 0))
            addKnot(max(word.timestamp + 0.04, min(wordEnd, nextStart)), edge(word: i, fraction: 1))
            charsBefore += word.text.count
        }
        if let startIdx = redistributeFrom {
            let tailStart = words[startIdx].timestamp
            let tailEnd = max(tailStart + 0.04, lineEnd, words[startIdx].timestamp + (words[startIdx].duration ?? 0))
            let tailSpan = tailEnd - tailStart
            let tailStartShare = edge(word: startIdx, fraction: 0)
            let tailTotalShare = max(1e-6, 1.0 - tailStartShare)
            addKnot(tailStart, tailStartShare)
            for i in startIdx..<words.count {
                let endShare = edge(word: i, fraction: 1)
                let frac = (endShare - tailStartShare) / tailTotalShare
                addKnot(tailStart + tailSpan * frac, endShare)
                charsBefore += words[i].text.count
            }
        }
        return (times, shares)
    }

    nonisolated static func evaluateWordProgress(
        times: [Double],
        shares: [Double],
        position: Double
    ) -> Double {
        guard let lastTime = times.last, position < lastTime else { return 1.0 }
        guard position > times[0] else { return shares[0] }
        // Binary search for the rightmost knot index k with times[k] <= position.
        var low = 0
        var high = times.count - 1
        while low < high {
            let mid = (low + high + 1) >> 1
            if times[mid] <= position {
                low = mid
            } else {
                high = mid - 1
            }
        }
        let k = low
        let h = times[k + 1] - times[k]
        let delta = shares[k + 1] - shares[k]
        guard delta > 0 else { return shares[k] }
        let (m0, m1) = segmentTangents(at: k, times: times, values: shares)
        let s = (position - times[k]) / h
        let s2 = s * s
        let s3 = s2 * s
        let h00 = 2 * s3 - 3 * s2 + 1
        let h10 = s3 - 2 * s2 + s
        let h01 = -2 * s3 + 3 * s2
        let h11 = s3 - s2
        return h00 * shares[k] + h10 * h * m0 + h01 * shares[k + 1] + h11 * h * m1
    }

    nonisolated private static func computeWordProgress(
        words: [WordTimestamp],
        position: Double,
        lineEnd: Double,
        boundaries: [Double]?
    ) -> Double {
        let (times, shares) = wordProgressKnots(words: words, lineEnd: lineEnd, boundaries: boundaries)
        return evaluateWordProgress(times: times, shares: shares, position: position)
    }

    nonisolated private static func segmentTangents(at k: Int, times: [Double], values: [Double]) -> (Double, Double) {
        func secant(_ index: Int) -> Double {
            (values[index + 1] - values[index]) / (times[index + 1] - times[index])
        }
        let sec = secant(k)
        guard sec > 0 else { return (0, 0) }
        var m0 = (k > 0 && secant(k - 1) > 0) ? (secant(k - 1) + sec) / 2 : sec
        var m1 = (k + 2 < times.count && secant(k + 1) > 0) ? (sec + secant(k + 1)) / 2 : sec
        let a = m0 / sec
        let b = m1 / sec
        let length = (a * a + b * b).squareRoot()
        if length > 3 {
            let scale = 3 / length
            m0 = scale * a * sec
            m1 = scale * b * sec
        }
        return (m0, m1)
    }
}
