import AppKit
import ApplicationServices
import Combine
import Darwin
import SwiftUI

enum SettingsWindowLayout {
    static let size = CGSize(width: 680, height: 520)
}

enum SettingsTab: String, CaseIterable, Identifiable, Hashable {
    case general
    case appearance
    case animation
    case lyrics
    case audioSync
    case storage
    case about

    static let userDefaultsKey = "bartune.selectedSettingsTab"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .appearance: return "Appearance"
        case .animation: return "Animation"
        case .lyrics: return "Lyrics"
        case .audioSync: return "Audio Sync"
        case .storage: return "Storage"
        case .about: return "About"
        }
    }

    var windowTitle: String { title }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintbrush"
        case .animation: return "sparkles"
        case .lyrics: return "music.note.list"
        case .audioSync: return "waveform"
        case .storage: return "internaldrive"
        case .about: return "info.circle"
        }
    }

    static func load(from userDefaults: UserDefaults = .standard) -> SettingsTab {
        guard let raw = userDefaults.string(forKey: userDefaultsKey),
              let tab = SettingsTab(rawValue: raw)
        else { return .general }
        return tab
    }

    static func save(_ tab: SettingsTab, to userDefaults: UserDefaults = .standard) {
        userDefaults.set(tab.rawValue, forKey: userDefaultsKey)
    }
}

enum SettingsControlsPolicy {
    /// Switching Isolate Vocals to Off is always allowed; Automatic or On needs an installed, idle model.
    static func canSelectVocalIsolationMode(
        _ mode: VocalIsolationMode,
        vocalModelInstalled: Bool,
        isBusy: Bool = false
    ) -> Bool {
        mode == .off || (vocalModelInstalled && !isBusy)
    }
}

struct OfflineCacheSnapshot: Equatable, Sendable {
    var cachedSongCount = 0
    var cachedBytes: Int64 = 0
    var syncedSongCount = 0
    var syncedBytes: Int64 = 0
    var songs: [CachedSongSummary] = []

    /// Reads the model at each load, so changing Preferred Model and coming back to Storage updates the badges.
    static func load(
        lyricsCache: LyricsDiskCache = .default,
        syncCache: AudioSyncedLyricsCache = .default,
        activeAlignmentModel: String? = LyricsAlignerModel.activeModelID()
    ) -> OfflineCacheSnapshot {
        let lyricsSnapshot = lyricsCache.snapshot(audioSyncCache: syncCache, activeAlignmentModel: activeAlignmentModel)
        let syncStats = syncCache.stats()
        return OfflineCacheSnapshot(
            cachedSongCount: lyricsSnapshot.count,
            cachedBytes: lyricsSnapshot.bytes,
            syncedSongCount: syncStats.count,
            syncedBytes: syncStats.bytes,
            songs: lyricsSnapshot.entries
        )
    }
}

/// Scans and decodes the Offline Cache off the main thread, publishing only the newest refresh and cancelling older scans.
@MainActor
final class OfflineCacheStatsModel: ObservableObject {
    @Published private(set) var snapshot = OfflineCacheSnapshot()
    private let load: @Sendable () -> OfflineCacheSnapshot
    private var latestRefresh = 0
    private var scan: Task<OfflineCacheSnapshot, Never>?

    init(load: @escaping @Sendable () -> OfflineCacheSnapshot = { OfflineCacheSnapshot.load() }) {
        self.load = load
    }

    @discardableResult
    func refresh() -> Task<Void, Never> {
        latestRefresh += 1
        let refreshID = latestRefresh
        let load = load
        scan?.cancel()
        let scan = Task.detached(priority: .utility) { load() }
        self.scan = scan
        return Task {
            let snapshot = await scan.value
            guard refreshID == latestRefresh else { return }
            self.snapshot = snapshot
        }
    }
}

@MainActor
final class VocalSeparatorStatusModel: ObservableObject {
    enum Status: Equatable, Sendable {
        case missing
        case compiledOnly
        case installed
    }

    @Published private(set) var status: Status = .missing
    @Published private(set) var isRefreshing = false
    private let check: @Sendable () -> Status
    private var latestRefresh = 0

    init(check: @escaping @Sendable () -> Status = {
        if VocalSeparatorModel.hasPackage() { return .installed }
        return VocalSeparatorModel.isInstalled() ? .compiledOnly : .missing
    }) {
        self.check = check
    }

    func invalidate() {
        latestRefresh += 1
    }

    @discardableResult
    func refresh() -> Task<Void, Never> {
        invalidate()
        let refreshID = latestRefresh
        let check = check
        isRefreshing = true
        return Task {
            let result = await Task.detached(priority: .utility) { check() }.value
            guard refreshID == latestRefresh else { return }
            status = result
            isRefreshing = false
        }
    }
}

struct SettingsView: View {
    static let privacyDisclosureTitle = "What leaves your Mac"

    static let browserMediaDisclosure =
        "Reads browser playback on your Mac via \"Allow JavaScript from Apple Events\" when Spotify and "
            + "Apple Music are idle. youtube.com/watch pages stay off unless Include YouTube Videos is on. "
            + "For uncached lyrics, BarTune sends title and artist to NetEase (music.163.com), and title, "
            + "artist, album, and duration to LRCLIB (lrclib.net)."

    static let translationDisclosure =
        "On macOS 26 or later, lyric passages in a downloaded language other than your target language "
            + "are translated on your Mac (System Settings → General → Language & Region → Translation "
            + "Languages). Other passages go to Google Translate (translate.googleapis.com). "
            + "Results are cached locally."

    /// Tooltip for the Translate Lyrics toggle; on-device wording only where it can happen.
    static let translationToggleHelp: String = {
        if #available(macOS 26.0, *) {
            return "Translates on your Mac when the languages are downloaded, otherwise via Google Translate."
        }
        return "Translates lyric lines via Google Translate."
    }()

    /// Footer of the Translation section; on-device wording only where it can happen.
    static let translationFooter: String = {
        if #available(macOS 26.0, *) {
            return "Translates on your Mac for downloaded languages, otherwise via Google Translate. Caches results locally."
        }
        return "Translates via Google Translate. Caches results locally."
    }()

    static let removeVocalSeparatorMessage =
        "Permanently deletes the downloaded vocal isolation model from disk."

    /// `fallbackName` is the model audio sync uses once this one is gone, nil when none is left.
    static func removeAlignmentModelMessage(modelName: String, sizeDescription: String, fallbackName: String?) -> String {
        "Permanently deletes the downloaded \(modelName) alignment model "
            + "(\(sizeDescription)) from disk. "
            + (fallbackName.map { "Audio sync will use the \($0) model." }
                ?? "Audio sync will stop working until you download a model again.")
    }

    static func clearOfflineCacheMessage(cachedSongCount: Int, syncedSongCount: Int) -> String {
        "Permanently deletes all \(cachedSongCount) cached "
            + "\(cachedSongCount == 1 ? "song" : "songs") and \(syncedSongCount) audio-synced "
            + "\(syncedSongCount == 1 ? "track" : "tracks") from disk. Custom lyrics and downloaded models are kept."
    }

    static func resyncAudioConfirmationMessage(title: String, artist: String) -> String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let subject: String = if !trimmedTitle.isEmpty, !trimmedArtist.isEmpty {
            "\"\(trimmedTitle) — \(trimmedArtist)\""
        } else if !trimmedTitle.isEmpty {
            "\"\(trimmedTitle)\""
        } else if !trimmedArtist.isEmpty {
            "\"\(trimmedArtist)\""
        } else {
            "the current song"
        }
        return "Deletes the saved audio sync for \(subject) "
            + "and aligns it again as it plays. Fetched and custom lyrics are kept."
    }

    static func resyncAudioIfTrackMatches(pendingTrackId: String, in state: LyricsState) {
        guard state.currentTrack?.id == pendingTrackId else { return }
        state.onResyncCurrentTrack?()
    }

    static func clearAudioSyncCacheMessage(syncedSongCount: Int) -> String {
        "Permanently deletes \(syncedSongCount) audio-synced "
            + "\(syncedSongCount == 1 ? "track" : "tracks") from disk. "
            + "Fetched lyrics, translations, and custom lyrics are kept."
    }

    static func lowerCacheLimitMessage(limitTitle: String, removalCount: Int) -> String {
        "Lowering the limit to \(limitTitle) permanently deletes the \(removalCount) "
            + "oldest cached \(removalCount == 1 ? "song" : "songs") from disk."
    }

    /// Line under a downloaded update; Homebrew only updates official releases, never main builds or disk images.
    static func downloadedUpdateNote(
        folderName: String,
        installBlocker: AppInstallError?,
        channel: UpdateChannel
    ) -> String {
        guard let installBlocker else { return "Saved to \(folderName). Ready to install." }
        if installBlocker == .managedByHomebrew {
            if channel == .main {
                return "Saved to \(folderName). Homebrew only updates official releases. "
                    + "Open the disk image and drag BarTune to Applications."
            }
            return "Saved to \(folderName). \(installBlocker.localizedDescription) "
                + "Open DMG is still available as a fallback."
        }
        return "Saved to \(folderName). \(installBlocker.localizedDescription) "
            + "Open the disk image and drag BarTune to Applications."
    }

    static func removeCachedSongMessage(title: String, artist: String) -> String {
        let label = artist.isEmpty ? title : "\(title) — \(artist)"
        return "Permanently deletes the cached lyrics and audio sync data for \"\(label)\"."
    }

    @ObservedObject var state: LyricsState
    let cacheRemover: OfflineCacheRemover
    @ObservedObject var updater: AppUpdaterModel
    let diagnostics: AudioSyncDiagnosticsModel
    private let userDefaults: UserDefaults
    var onOpenLyricTimingEditor: () -> Void = {}
    var onSelectTab: (SettingsTab) -> Void = { _ in }

    @State private var selectedTab: SettingsTab
    /// Held unobserved so a new snapshot re-renders only `StorageSettingsView`; it survives tab switches.
    @State private var cacheStats = OfflineCacheStatsModel()
    @State private var resyncPendingTrack: TrackInfo?
    @State private var installedAlignerVariants: Set<AlignerModelVariant> = []
    @State private var legacyAlignerInstalled: Bool = false
    @State private var downloadingAligner: AlignerModelVariant?
    @State private var isRemovingAligner: Bool = false
    @State private var alignerError: String?
    @State private var alignerPendingRemoval: AlignerRemovalTarget?
    @StateObject private var vocalSeparatorStatus = VocalSeparatorStatusModel()
    @State private var isDownloadingVocalSeparator: Bool = false
    @State private var isRemovingVocalSeparator: Bool = false
    @State private var vocalSeparatorError: String?
    @State private var showRemoveVocalSeparatorConfirmation: Bool = false
    @State private var isMediaPrivacyExpanded: Bool = false
    @State private var isTranslationPrivacyExpanded: Bool = false
    @State private var isAudioSyncAdvancedExpanded: Bool = false
    @State private var isAboutDiagnosticsExpanded: Bool = false
    /// Held unobserved so samples re-render only `AppPerformanceContent`; averages survive tab switches.
    @State private var resourceMetrics = ResourceMetricsModel()
    @State private var permissions = AppPermissionsSnapshot.empty
    @State private var showInstallConfirmation: Bool = false
    @State private var overlayDisplayMaxFPS: Int = OverlayWindowController.overlayDisplayMaxFPS()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        state: LyricsState,
        cacheRemover: OfflineCacheRemover,
        updater: AppUpdaterModel,
        diagnostics: AudioSyncDiagnosticsModel,
        userDefaults: UserDefaults = .standard,
        onOpenLyricTimingEditor: @escaping () -> Void = {},
        onSelectTab: @escaping (SettingsTab) -> Void = { _ in }
    ) {
        self.state = state
        self.cacheRemover = cacheRemover
        self.updater = updater
        self.diagnostics = diagnostics
        self.userDefaults = userDefaults
        self.onOpenLyricTimingEditor = onOpenLyricTimingEditor
        self.onSelectTab = onSelectTab
        _selectedTab = State(initialValue: SettingsTab.load(from: userDefaults))
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(SettingsTab.allCases, selection: $selectedTab) { tab in
                    Label(tab.title, systemImage: tab.systemImage)
                        .tag(tab)
                }
                .listStyle(.sidebar)

                Divider()

                Button {
                    selectedTab = .about
                } label: {
                    HStack(spacing: 6) {
                        Text(updater.currentVersion.sidebarLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if updater.hasAvailableUpdate {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 7, height: 7)
                                .help("Update available")
                                .accessibilityLabel("Update available")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    SettingsAccessibility.sidebarVersionLabel(
                        version: updater.currentVersion.sidebarLabel,
                        hasAvailableUpdate: updater.hasAvailableUpdate
                    )
                )
            }
            .frame(width: 172)

            Divider()

            Group {
                switch selectedTab {
                case .general:
                    generalTab
                case .appearance:
                    appearanceTab
                case .animation:
                    animationTab
                case .lyrics:
                    lyricsTab
                case .audioSync:
                    audioSyncTab
                case .storage:
                    StorageSettingsView(
                        cacheStats: cacheStats,
                        cacheRemover: cacheRemover,
                        state: state,
                        cacheLimit: state.lyricsCacheLimit
                    )
                case .about:
                    aboutTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: SettingsWindowLayout.size.width, height: SettingsWindowLayout.size.height)
        .onAppear {
            overlayDisplayMaxFPS = OverlayWindowController.overlayDisplayMaxFPS()
            onSelectTab(selectedTab)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            overlayDisplayMaxFPS = OverlayWindowController.overlayDisplayMaxFPS()
        }
        .onChange(of: selectedTab) { newTab in
            SettingsTab.save(newTab, to: userDefaults)
            onSelectTab(newTab)
        }
    }

    private var generalTab: some View {
        Form {
            Section {
                Toggle("Launch BarTune at Login", isOn: $state.launchAtLogin)
            } header: {
                Text("Startup")
            } footer: {
                Text("Open BarTune again from Spotlight or Finder to show Settings.")
            }

            Section {
                // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                Toggle("Browser Music", isOn: $state.browserMusicEnabled)
                    .help(
                        "Reads YouTube Music, Spotify Web, SoundCloud, and Apple Music Web from supported browsers "
                            + "when Spotify and Apple Music are idle. Requires \"Allow JavaScript from Apple Events\"."
                    )
                // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                Toggle("Include YouTube Videos", isOn: $state.browserYouTubeVideosEnabled)
                    .disabled(!state.browserMusicEnabled)
                    .help("Includes youtube.com/watch pages, even non-music videos.")

                HStack {
                    Text("Automation Permissions")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Button("Refresh") {
                        refreshPermissions()
                    }
                    .controlSize(.small)
                    .accessibilityLabel("Refresh Automation permissions")
                }

                ForEach(permissions.automationPermissions) { target in
                    permissionRow(
                        title: target.name,
                        status: target.status,
                        settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
                    )
                }

                DisclosureGroup(isExpanded: $isMediaPrivacyExpanded) {
                    Text(Self.browserMediaDisclosure)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } label: {
                    Button(Self.privacyDisclosureTitle) { isMediaPrivacyExpanded.toggle() }
                        .buttonStyle(.plain)
                }
            } header: {
                Text("Media Sources")
            } footer: {
                Text("Browser playback stays local; uncached lyrics fetch online.")
            }

            Section {
                Picker("Display", selection: $state.overlayDisplayPreference) {
                    ForEach(OverlayDisplayPreference.allCases) { pref in
                        Text(pref.title).tag(pref)
                    }
                }
                // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                Toggle("Hide in Fullscreen", isOn: $state.hideInFullscreen)
                    .help("Also hides when the menu bar auto-hides.")

                // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                Picker("On Hover", selection: $state.hoverMode) {
                    ForEach(HoverMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .help(HoverMode.allCases.map { "\($0.title): \($0.description)" }.joined(separator: "\n"))

                if state.hoverMode == .spotlight {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Spotlight Width")
                            Spacer()
                            Text(SettingsAccessibility.pointsValue(state.spotlightWidth))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $state.spotlightWidth, in: 36...180, step: 4)
                            .accessibilityLabel(SettingsAccessibility.spotlightWidthLabel)
                            .accessibilityValue(SettingsAccessibility.pointsValue(state.spotlightWidth))
                            .help("Width of the clear area revealed around your cursor.")
                    }
                }
            } header: {
                Text("Display & Hover")
            } footer: {
                Text(
                    state.hoverMode == .spotlight
                        ? "Peeks only the menu item under your cursor."
                        : "Fades out the lyrics bar to show app menus."
                )
            }
        }
        .formStyle(.grouped)
        .onAppear {
            refreshPermissions()
        }
    }

    var appearanceTab: some View {
        Form {
            Section("Preview") {
                VisualizerPreviewStrip(
                    state: state,
                    isAnimating: selectedTab == .appearance && state.animateVisualizer && state.isPlaying
                )
                .padding(.vertical, 4)
            }

            Section("Theme") {
                Picker("Theme", selection: $state.themeMode) {
                    ForEach(ThemeMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .help(ThemeMode.allCases.map { "\($0.title): \($0.description)" }.joined(separator: "\n"))

                if let colors = state.albumColors {
                    HStack {
                        Text("Current Album Colors")
                            .foregroundStyle(.secondary)
                        Spacer()
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color(nsColor: colors.accentNSColor))
                                .frame(width: 12, height: 12)
                            Circle()
                                .fill(Color(nsColor: colors.backdropNSColor))
                                .frame(width: 12, height: 12)
                        }
                        .accessibilityLabel("Current album accent and backdrop colors")
                    }
                }

                Picker("Sung Text Color", selection: $state.lyricsColorPreset) {
                    ForEach(LyricsColorPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }

                if state.lyricsColorPreset == .custom {
                    ColorPicker(
                        "Custom Sung Color",
                        selection: Binding(
                            get: { HexColorCoder.color(from: state.customLyricsColorHex) ?? .yellow },
                            set: { state.customLyricsColorHex = HexColorCoder.hex(from: $0) }
                        ),
                        supportsOpacity: false
                    )
                }
            }

            Section("Bar") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Background Opacity")
                        Spacer()
                        Text(SettingsAccessibility.percentageValue(state.backgroundOpacity))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $state.backgroundOpacity, in: 0.70...1.0, step: 0.02)
                        .accessibilityLabel(SettingsAccessibility.backgroundOpacityLabel)
                        .accessibilityValue(SettingsAccessibility.percentageValue(state.backgroundOpacity))
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                        Text("Corner Radius")
                        Spacer()
                        Text(SettingsAccessibility.pointsValue(state.barCornerRadius))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $state.barCornerRadius, in: 0...12, step: 1)
                        .accessibilityLabel(SettingsAccessibility.barCornerRadiusLabel)
                        .accessibilityValue(SettingsAccessibility.pointsValue(state.barCornerRadius))
                }

                Toggle("Show Track Title in Bar", isOn: $state.showTrackTitle)

                Toggle("Show Elapsed Time", isOn: $state.showElapsedTime)
                    .disabled(!state.showTrackTitle)
            }

            Section("Text") {
                Picker("Font", selection: $state.fontOption) {
                    ForEach(FontOption.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }

                Picker("Weight", selection: $state.fontWeight) {
                    ForEach(FontWeightOption.allCases) { weight in
                        Text(weight.title).tag(weight)
                    }
                }
                .pickerStyle(.segmented)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Font Size")
                        Spacer()
                        Text(SettingsAccessibility.decimalPointsValue(state.fontSize))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $state.fontSize, in: 11...15, step: 0.5)
                        .accessibilityLabel(SettingsAccessibility.fontSizeLabel)
                        .accessibilityValue(SettingsAccessibility.decimalPointsValue(state.fontSize))
                }
            }

            Section {
                Toggle("Show Visualizer", isOn: $state.showEqualizer)
                    .help("Small visualizer left of the lyrics.")

                if state.showEqualizer {
                    Toggle("Animate Visualizer", isOn: $state.animateVisualizer)

                    Picker("Motion", selection: $state.visualizerMotion) {
                        ForEach(VisualizerMotion.allCases) { motion in
                            Text(motion.title).tag(motion)
                        }
                    }
                    .pickerStyle(.segmented)
                    .help("Animated loops on its own. Reacts to Music follows the player's audio.")

                    VisualizerStatusRow(status: state.visualizerMotion == .reactsToMusic ? state.visualizerAudioStatus : nil)

                    Picker("Style", selection: $state.visualizerStyle) {
                        ForEach(VisualizerStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("Color", selection: $state.visualizerColorTheme) {
                        ForEach(VisualizerColorTheme.allCases) { theme in
                            Text(theme.title).tag(theme)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                            Text("Width")
                            Spacer()
                            Text(SettingsAccessibility.pointsValue(state.visualizerWidth))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $state.visualizerWidth, in: 12...44, step: 2)
                            .accessibilityLabel(SettingsAccessibility.visualizerWidthLabel)
                            .accessibilityValue(SettingsAccessibility.pointsValue(state.visualizerWidth))
                    }
                }
            } header: {
                Text("Visualizer")
            } footer: {
                Text(state.visualizerMotion.footer)
            }

            MenuBarPetSettingsSection(
                state: state,
                isAppearanceSelected: selectedTab == .appearance
            )
        }
        .formStyle(.grouped)
    }

    private var animationTab: some View {
        Form {
            Section {
                Toggle("Karaoke Sweep Highlight", isOn: $state.karaokeAnimationEnabled)
                    .help("Required for Sung Text Glow, Word Pop, and Typing Caret.")

                Group {
                    Toggle("Sung Text Glow", isOn: $state.karaokeGlowEnabled)
                        .help("Adds a soft glow behind sung lyric text.")
                    Toggle("Word Pop", isOn: $state.wordPopEnabled)
                        .help("Each word lifts and brightens as the sweep reaches it (word-timed lyrics only).")
                    Toggle("Typing Caret", isOn: $state.typingCaretEnabled)
                        .help("A caret rides the sweep edge: solid while a word is sung, blinking while waiting for the next.")
                }
                .padding(.leading, 20)
                .disabled(!state.karaokeAnimationEnabled)

                // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                Toggle("Separate Backing Vocal Sweep", isOn: $state.separateBackingVocalSweep)
                // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                Text("Shows overlapping or parenthetical backing vocals without replacing the lead line.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Karaoke Sweep")
            }

            Section("Line Transition") {
                Picker("Style", selection: $state.lineTransitionStyle) {
                    ForEach(LineTransitionStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .help("Controls how each lyric line enters and leaves the menu bar.")
                if state.lineTransitionStyle != .none {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Speed")
                            Spacer()
                            Text(SettingsAccessibility.secondsValue(state.lineTransitionDuration))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $state.lineTransitionDuration, in: LyricsState.lineTransitionDurationRange, step: 0.05)
                            .accessibilityLabel(SettingsAccessibility.lineTransitionSpeedLabel)
                            .accessibilityValue(SettingsAccessibility.secondsValue(state.lineTransitionDuration))
                    }
                    Toggle("Start Early", isOn: $state.lineTransitionStartsEarly)
                        .help("Show the next line one transition early, so it is in place when the singing starts.")
                }
                if reduceMotion {
                    Text("Reduce Motion is on: lines fade and Word Pop only brightens.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Picker("Smoothness", selection: $state.lowCPUMode) {
                    // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                    Text("Low CPU (15 fps)").tag(true)
                    Text("High Precision").tag(false)
                }
                .pickerStyle(.segmented)
                .help(
                    "Low CPU uses a 15 fps sweep. "
                        + "High Precision lets you choose up to 120 fps."
                )

                if !state.lowCPUMode {
                    Picker("Sweep Frame Rate", selection: supportedSweepFrameRate) {
                        ForEach(SweepFrameRate.allCases.filter { $0.isSupported(displayMaxFPS: overlayDisplayMaxFPS) }) { rate in
                            Text(rate.title(displayMaxFPS: overlayDisplayMaxFPS)).tag(rate)
                        }
                    }
                    .pickerStyle(.segmented)
                    .help(
                        "Higher frame rates look smoother but use more CPU. "
                            + "Rates above your display's refresh rate are hidden."
                    )
                }
            } header: {
                Text("Smoothness")
            } footer: {
                Text(smoothnessFooter)
            }
        }
        .formStyle(.grouped)
    }

    /// Shows the rate the overlay actually runs at when the saved one is above this display's refresh rate.
    private var supportedSweepFrameRate: Binding<SweepFrameRate> {
        Binding(
            get: { state.sweepFrameRate.clamped(toDisplayMaxFPS: overlayDisplayMaxFPS) },
            set: { state.sweepFrameRate = $0 }
        )
    }

    private var smoothnessFooter: String {
        Self.smoothnessFooter(lowCPUMode: state.lowCPUMode, displayMaxFPS: overlayDisplayMaxFPS)
    }

    static func smoothnessFooter(lowCPUMode: Bool, displayMaxFPS: Int) -> String {
        if lowCPUMode {
            return "Uses a 15 fps sweep to save CPU."
        }
        var text = "Higher frame rates look smoother but use more CPU."
        if !SweepFrameRate.fps120.isSupported(displayMaxFPS: displayMaxFPS) {
            text += " Limited to \(displayMaxFPS) Hz on this display."
        }
        return text
    }

    private var lyricsTab: some View {
        Form {
            Section {
                Toggle("Translate Lyrics", isOn: $state.translateLyrics)
                    .help(Self.translationToggleHelp)

                if state.translateLyrics {
                    Picker("Target Language", selection: $state.translationLanguage) {
                        ForEach(TranslationLanguage.allCases) { lang in
                            Text(lang.title).tag(lang)
                        }
                    }
                }

                DisclosureGroup(isExpanded: $isTranslationPrivacyExpanded) {
                    Text(Self.translationDisclosure)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } label: {
                    Button(Self.privacyDisclosureTitle) { isTranslationPrivacyExpanded.toggle() }
                        .buttonStyle(.plain)
                }
            } header: {
                Text("Translation")
            } footer: {
                Text(Self.translationFooter)
            }

            Section("Romanization") {
                Toggle("Japanese → Romaji", isOn: $state.romanizeJapanese)
                Toggle("Korean → Romanized", isOn: $state.romanizeKorean)
                Toggle("Chinese → Pinyin", isOn: $state.romanizeChinese)
            }

            Section {
                HStack {
                    // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                    Text("Lyrics Offset")
                    Spacer()
                    Text(SettingsAccessibility.timingOffsetValue(state.offsetSeconds))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Stepper("", value: $state.offsetSeconds, in: -5.0...5.0, step: 0.05)
                        .labelsHidden()
                        .accessibilityLabel("\(SettingsAccessibility.lyricsOffsetLabel) for this track")
                        .accessibilityValue(SettingsAccessibility.timingOffsetValue(state.offsetSeconds))
                        .help("Shifts lyric timing for this track and saves automatically.")
                    Button("Reset") {
                        state.offsetSeconds = 0.0
                    }
                    .disabled(abs(state.offsetSeconds) < 0.01)
                    .accessibilityLabel("Reset Lyrics Offset for this track")
                }
                .disabled(state.showsCustomLyrics)

                if state.showsCustomLyrics {
                    // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                    Text("Offset is disabled for Custom lyrics.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Toggle("Compensate Output Latency", isOn: $state.compensateOutputLatency)
                        .help(
                            "Delays the karaoke display by the latency macOS reports for outputs like "
                                + "Bluetooth or AirPlay, without changing saved lyric timestamps."
                        )
                    Spacer()
                    Text("\(Int((state.outputLatencySeconds * 1000).rounded())) ms")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Timing")
            } footer: {
                Text("Offsets save per track. Latency compensation adjusts the bar and Timing Editor.")
            }

            Section {
                HStack {
                    Text("Lyric Timing Editor")
                    Spacer()
                    // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                    Button("Open Editor…") {
                        onOpenLyricTimingEditor()
                    }
                }
            } header: {
                Text("Custom Timing")
            } footer: {
                Text("Tap to time lines and words for any song.")
            }
        }
        .formStyle(.grouped)
    }

    private var audioSyncEnabledBinding: Binding<Bool> {
        Binding(
            get: { state.audioSyncEngine != .off },
            set: { state.audioSyncEngine = $0 ? .lyricsAlignment : .off }
        )
    }

    private func vocalIsolationModeBinding(installed: Bool, isBusy: Bool) -> Binding<VocalIsolationMode> {
        Binding(
            get: { state.vocalIsolationMode },
            set: { mode in
                guard SettingsControlsPolicy.canSelectVocalIsolationMode(
                    mode,
                    vocalModelInstalled: installed,
                    isBusy: isBusy
                ) else { return }
                state.vocalIsolationMode = mode
            }
        )
    }

    private var audioSyncTab: some View {
        let audioPermission = AudioCapturePermissionInfo.resolve(
            processTapPermission: state.systemAudioCapturePermission,
            audioSyncStatus: state.audioSyncStatus
        )
        return Form {
            Section {
                // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                Toggle("Sync Lyrics to Audio", isOn: audioSyncEnabledBinding)
                    .help(
                        "Listens to playback audio to keep lyrics locked in time with the song. "
                            + "Requires audio capture permission and the Alignment Model below."
                    )

                HStack(spacing: 8) {
                    Text(audioPermission.title)
                    Spacer()
                    Label(audioPermission.state.title, systemImage: audioPermission.state.symbolName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(audioPermission.state.tintColor)
                    if !audioPermission.state.isGranted {
                        Button("Open") {
                            if let url = URL(string: audioPermission.settingsURL) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                        .accessibilityLabel("Open Privacy Settings for \(audioPermission.title)")
                    }
                    Button("Refresh") {
                        refreshPermissions()
                    }
                    .controlSize(.small)
                    .accessibilityLabel("Refresh audio capture permission")
                }

                if state.audioSyncEngine != .off {
                    HStack {
                        Text("Status")
                        Spacer()
                        Text(state.audioSyncStatus.label)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    HStack {
                        if case .permissionRequired = state.audioSyncStatus {
                            Button("Open Privacy Settings") {
                                if let url = URL(string: audioPermission.settingsURL) {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                        Spacer()
                        // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                        Button("Re-sync Audio…") {
                            resyncPendingTrack = state.currentTrack
                        }
                        .disabled(!state.canResyncCurrentTrack || state.currentTrack == nil)
                        .help("Clears cached audio sync for this track and re-aligns it.")
                    }
                }
            } header: {
                Text("Audio Sync")
            } footer: {
                Text("Aligns lyrics to playback audio using the model below.")
            }

            if state.audioSyncEngine != .off {
                Section {
                    // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                    Toggle("Per-Syllable Highlighting", isOn: $state.syllableTiming)
                        .help(
                            "Sweeps each syllable on its own note instead of whole words (Korean, Chinese, and "
                                + "Latin-script lyrics; Japanese stays word by word). "
                                + "Applies to songs synced from now on; re-sync a song to update it."
                        )
                    Toggle("Show Sync Badge in Lyrics Bar", isOn: $state.showSyncBadge)
                        .help("Shows a sync indicator badge in the menu bar when audio sync is active.")
                } header: {
                    Text("Display & Highlighting")
                } footer: {
                    Text("Syllable timing applies to new syncs; re-sync a song to update it.")
                }
            }

            Section {
                alignmentModelControls
                vocalIsolationControls
            } header: {
                Text("Models")
            } footer: {
                Text("Alignment model is required; vocal isolation is optional.")
            }

            Section {
                DisclosureGroup(isExpanded: $isAudioSyncAdvancedExpanded) {
                    AudioSyncDiagnosticsContent(model: diagnostics, statusLabel: state.audioSyncStatus.label)

                    Divider()

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Model Licenses")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text("Alignment model: \(AlignerModelVariant.displayName). \(AlignerModelVariant.credit)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("Older alignment model: MMS forced-aligner by Meta, CC BY-NC 4.0 (non-commercial use).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("Vocal isolation model: Open-Unmix (UMX-HQ vocals) by SigSep, MIT license.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } label: {
                    // A button label, because the bare disclosure triangle exposes no accessibility action.
                    Button("Advanced") { isAudioSyncAdvancedExpanded.toggle() }
                        .buttonStyle(.plain)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            refreshPermissions()
            refreshLyricsAlignerStatus()
            if !isRemovingVocalSeparator, !isDownloadingVocalSeparator {
                refreshVocalSeparatorStatus()
            }
        }
        .alert(
            "Re-sync Audio?",
            isPresented: Binding(
                get: { resyncPendingTrack != nil },
                set: { if !$0 { resyncPendingTrack = nil } }
            ),
            presenting: resyncPendingTrack
        ) { track in
            Button("Re-sync", role: .destructive) {
                Self.resyncAudioIfTrackMatches(pendingTrackId: track.id, in: state)
                resyncPendingTrack = nil
            }
            Button("Cancel", role: .cancel) {
                resyncPendingTrack = nil
            }
        } message: { track in
            Text(Self.resyncAudioConfirmationMessage(title: track.title, artist: track.artist))
        }
    }

    private enum AlignerRemovalTarget: Identifiable {
        case variant(AlignerModelVariant)
        case legacy

        var id: String {
            switch self {
            case let .variant(variant): variant.rawValue
            case .legacy: "legacy"
            }
        }
    }

    private var isAlignerBusy: Bool { downloadingAligner != nil || isRemovingAligner }

    /// The model audio sync runs now, by name, or nil when none is installed.
    private var activeAlignerName: String? {
        let active = [state.alignmentModel] + AlignerModelVariant.allCases.filter { $0 != state.alignmentModel }
        if let variant = active.first(where: installedAlignerVariants.contains) {
            return "\(AlignerModelVariant.displayName) (\(variant.title))"
        }
        return legacyAlignerInstalled ? "older" : nil
    }

    @ViewBuilder
    private var alignmentModelControls: some View {
        HStack {
            Text("Alignment Model (Required)")
            Spacer()
            Text(activeAlignerName.map { "Using \($0 == "older" ? "older model" : $0)" } ?? "Not installed")
                .font(.caption)
                .foregroundStyle(activeAlignerName == nil ? Color.orange : Color.secondary)
        }
        .help("On-device model required for audio sync.")
        .alert(
            "Remove Alignment Model?",
            isPresented: Binding(
                get: { alignerPendingRemoval != nil },
                set: { if !$0 { alignerPendingRemoval = nil } }
            ),
            presenting: alignerPendingRemoval
        ) { target in
            Button("Cancel", role: .cancel) { alignerPendingRemoval = nil }
            Button("Remove Model", role: .destructive) {
                removeLyricsAligner(target)
            }
        } message: { target in
            Text(removalMessage(for: target))
        }

        Picker("Preferred Model", selection: $state.alignmentModel) {
            ForEach(AlignerModelVariant.allCases) { variant in
                Text(variant.title).tag(variant)
            }
        }
        .pickerStyle(.segmented)
        .help("Used when both models are downloaded; applies from the next song that syncs.")

        ForEach(AlignerModelVariant.allCases) { variant in
            alignerVariantRow(variant)
        }

        if legacyAlignerInstalled {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Older Model")
                    Text(
                        installedAlignerVariants.isEmpty
                        ? "Newer model available. This one still works until you download it."
                        : "No longer used; you can remove it."
                    )
                        .font(.caption)
                        .foregroundStyle(installedAlignerVariants.isEmpty ? Color.orange : Color.secondary)
                }
                Spacer()
                Button("Remove", role: .destructive) {
                    alignerPendingRemoval = .legacy
                }
                .disabled(isAlignerBusy)
                .accessibilityLabel("Remove Older Alignment Model")
            }
        }

        if let alignerError {
            Text(alignerError)
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private func alignerVariantRow(_ variant: AlignerModelVariant) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(variant.title)
                Text(variant.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if downloadingAligner == variant {
                ProgressView()
                    .controlSize(.small)
                Text("Downloading…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if installedAlignerVariants.contains(variant) {
                Text("Installed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Remove", role: .destructive) {
                    alignerPendingRemoval = .variant(variant)
                }
                .disabled(isAlignerBusy)
                .accessibilityLabel("Remove \(variant.title) Alignment Model")
            } else {
                Button("Download (\(variant.downloadSizeDescription))") {
                    downloadLyricsAligner(variant)
                }
                .disabled(isAlignerBusy)
            }
        }
    }

    private func removalMessage(for target: AlignerRemovalTarget) -> String {
        let remaining: (variants: Set<AlignerModelVariant>, legacy: Bool)
        let name: String
        let size: String
        switch target {
        case let .variant(variant):
            remaining = (installedAlignerVariants.subtracting([variant]), legacyAlignerInstalled)
            name = variant.title
            size = variant.downloadSizeDescription
        case .legacy:
            remaining = (installedAlignerVariants, false)
            name = "older"
            size = LyricsAlignerModel.legacySizeDescription
        }
        let fallback = ([state.alignmentModel] + AlignerModelVariant.allCases).first(where: remaining.variants.contains)?.title
            ?? (remaining.legacy ? "older" : nil)
        return Self.removeAlignmentModelMessage(modelName: name, sizeDescription: size, fallbackName: fallback)
    }

    @ViewBuilder
    private var vocalIsolationControls: some View {
        let installed = vocalSeparatorStatus.status == .installed
        let isBusy = isRemovingVocalSeparator || isDownloadingVocalSeparator || vocalSeparatorStatus.isRefreshing
        Picker("Isolate Vocals", selection: vocalIsolationModeBinding(installed: installed, isBusy: isBusy)) {
            ForEach(VocalIsolationMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .disabled(
            state.vocalIsolationMode == .off
                && !SettingsControlsPolicy.canSelectVocalIsolationMode(.on, vocalModelInstalled: installed, isBusy: isBusy)
        )
        .help(
            "Off uses the full mix. Automatic isolates vocals on hard-to-sync tracks. "
                + "On always isolates vocals. Requires the optional model."
        )

        Text(vocalIsolationDescription)
            .font(.caption)
            .foregroundStyle(.secondary)

        HStack {
            Text("Vocal Isolation Model (Optional)")
            Spacer()
            Text(installed ? "Installed" : "Not installed")
                .font(.caption)
                .foregroundStyle(installed ? Color.secondary : Color.orange)
        }
        .help("Optional model. Download it first to choose Automatic or On for Isolate Vocals.")

        if vocalSeparatorStatus.status != .missing {
            // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
            Button("Remove", role: .destructive) {
                showRemoveVocalSeparatorConfirmation = true
            }
            .disabled(isRemovingVocalSeparator || isDownloadingVocalSeparator || vocalSeparatorStatus.isRefreshing)
            .accessibilityLabel("Remove Vocal Isolation Model")
            .alert("Remove Vocal Isolation Model?", isPresented: $showRemoveVocalSeparatorConfirmation) {
                Button("Cancel", role: .cancel) {}
                Button("Remove Model", role: .destructive) {
                    removeVocalSeparator()
                }
            } message: {
                Text(Self.removeVocalSeparatorMessage)
            }
        }
        if !installed {
            HStack {
                if isDownloadingVocalSeparator {
                    ProgressView()
                        .controlSize(.small)
                    Text("Downloading…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                    Button("Download (\(VocalSeparatorModel.downloadSizeDescription))") {
                        downloadVocalSeparator()
                    }
                    .disabled(isRemovingVocalSeparator || vocalSeparatorStatus.isRefreshing)
                }
            }
        }

        if let vocalSeparatorError {
            Text(vocalSeparatorError)
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private var aboutTab: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    if let icon = NSApp?.applicationIconImage {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 44, height: 44)
                    } else {
                        Image(systemName: "music.note")
                            .font(.title)
                            .frame(width: 44, height: 44)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("BarTune")
                            .font(.headline)
                        Text(updater.currentVersion.displayVersion)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text("Real-time karaoke lyrics in your macOS menu bar.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section("Software Update") {
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Update Channel", selection: $updater.channel) {
                        ForEach(UpdateChannel.allCases) { channel in
                            Text(channel.title).tag(channel)
                        }
                    }
                    .disabled(updater.isBusy)
                    Text(updater.channel.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("Installed Version")
                    Spacer()
                    Text(updater.currentVersion.displayVersion)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                if let release = updater.latestRelease {
                    let sizeLabel = release.dmgAsset.map {
                        " (\(ByteCountFormatter.string(fromByteCount: $0.sizeBytes, countStyle: .file)))"
                    } ?? ""
                    HStack {
                        Text(updater.channel == .stable ? "Latest Release" : "Latest Build")
                        Spacer()
                        Text("\(release.version.tagFormatted)\(sizeLabel)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                updateStatusView

                HStack(spacing: 8) {
                    Button("Check for Updates") {
                        updater.checkForUpdates()
                    }
                    .disabled(updater.isBusy)

                    Spacer()

                    updateActionButtons
                }
            }

            Section("Links") {
                HStack {
                    Text("GitHub")
                    Spacer()
                    Button("Repository") {
                        if let url = URL(string: AppUpdateService.repositoryURLString) {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Button("Releases Page") {
                        let url = updater.latestRelease?.htmlURL ?? URL(string: AppUpdateService.releasesPageURLString)
                        if let url {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }

            Section {
                DisclosureGroup(isExpanded: $isAboutDiagnosticsExpanded) {
                    AppPerformanceContent(metrics: resourceMetrics)
                } label: {
                    Button("Diagnostics") { isAboutDiagnosticsExpanded.toggle() }
                        .buttonStyle(.plain)
                }
            }
        }
        .formStyle(.grouped)
        .alert(
            "Install \(updater.latestRelease?.version.tagFormatted ?? "Update") and Relaunch?",
            isPresented: $showInstallConfirmation
        ) {
            Button("Install & Relaunch") {
                updater.installDownloadedUpdate()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Replaces BarTune at \(updater.installedAppURL.path) and restarts it. "
                    + "macOS may ask for System Audio Recording and Automation permissions again."
            )
        }
    }

    @ViewBuilder
    private var updateStatusView: some View {
        switch updater.state {
        case .idle:
            Text("Not checked yet.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking for updates…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .upToDate(release):
            Label("You're up to date (\(release.version.tagFormatted)).", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case let .updateAvailable(release, isDevBuild):
            Label(
                isDevBuild
                    ? "Latest release: \(release.version.tagFormatted)"
                    : "Update available: \(release.version.tagFormatted)",
                systemImage: "arrow.down.circle.fill"
            )
            .font(.caption.weight(.medium))
            .foregroundStyle(Color.accentColor)
        case let .downloading(release):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Downloading \(release.dmgAsset?.name ?? release.version.tagFormatted)…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .downloaded(_, fileURL):
            VStack(alignment: .leading, spacing: 4) {
                Label("Downloaded & verified: \(fileURL.lastPathComponent)", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)

                // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                Text(Self.downloadedUpdateNote(
                    folderName: fileURL.deletingLastPathComponent().lastPathComponent,
                    installBlocker: updater.installBlocker,
                    channel: updater.channel
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        case let .installing(release):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Installing \(release.version.tagFormatted)…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .failed(message, _):
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private var updateActionButtons: some View {
        switch updater.state {
        case let .updateAvailable(release, _), let .failed(_, release?):
            if release.canDownload {
                Button("Download Update") {
                    updater.downloadLatestUpdate()
                }
            } else {
                Button("Open Release") {
                    NSWorkspace.shared.open(release.htmlURL)
                }
                .help(
                    release.dmgAsset == nil
                    ? "This release has no BarTune installer for this version."
                    : "This release has no checksum, so BarTune can't verify a download."
                )
            }
        case let .downloaded(_, fileURL):
            if updater.installBlocker == nil {
                Button("Install & Relaunch") {
                    showInstallConfirmation = true
                }
                .keyboardShortcut(.defaultAction)
            } else {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }
                Button("Open DMG") {
                    NSWorkspace.shared.open(fileURL)
                }
            }
        case .idle, .checking, .upToDate, .downloading, .installing, .failed(_, nil):
            EmptyView()
        }
    }

    static func revealCachedSongInFinder(_ song: CachedSongSummary) {
        let lyricsURL = LyricsDiskCache.default.fileURL(forCacheKey: song.cacheKey)
        let syncURL = AudioSyncedLyricsCache.default.fileURL(forCacheKey: song.cacheKey)
        var urls: [URL] = []
        if FileManager.default.fileExists(atPath: lyricsURL.path) {
            urls.append(lyricsURL)
        }
        if FileManager.default.fileExists(atPath: syncURL.path) {
            urls.append(syncURL)
        }
        if !urls.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    private func refreshLyricsAlignerStatus() {
        installedAlignerVariants = Set(AlignerModelVariant.allCases.filter { LyricsAlignerModel.isInstalled($0) })
        legacyAlignerInstalled = LyricsAlignerModel.isLegacyInstalled()
    }

    private func downloadLyricsAligner(_ variant: AlignerModelVariant) {
        downloadingAligner = variant
        alignerError = nil
        Task {
            do {
                try await LyricsAlignerModel.download(variant)
                await MainActor.run {
                    downloadingAligner = nil
                    refreshLyricsAlignerStatus()
                    state.onResyncCurrentTrack?()
                }
            } catch {
                await MainActor.run {
                    downloadingAligner = nil
                    alignerError = "Download failed. \(error.localizedDescription)"
                }
            }
        }
    }

    private var vocalIsolationDescription: String {
        switch state.vocalIsolationMode {
        case .off:
            return "Aligns against the full audio mix."
        case .automatic:
            return "Isolates vocals only on hard-to-sync tracks."
        case .on:
            return "Always isolates vocals before alignment."
        }
    }

    private func removeLyricsAligner(_ target: AlignerRemovalTarget) {
        alignerPendingRemoval = nil
        isRemovingAligner = true
        alignerError = nil
        Task { @MainActor in
            defer {
                refreshLyricsAlignerStatus()
                isRemovingAligner = false
            }
            do {
                try await Task.detached(priority: .utility) {
                    switch target {
                    case let .variant(variant): try LyricsAlignerModel.remove(variant)
                    case .legacy: try LyricsAlignerModel.removeLegacy()
                    }
                }.value
            } catch {
                alignerError = "Removal failed. \(error.localizedDescription)"
            }
        }
    }

    private func refreshVocalSeparatorStatus() {
        vocalSeparatorStatus.refresh()
    }

    private func downloadVocalSeparator() {
        isDownloadingVocalSeparator = true
        vocalSeparatorStatus.invalidate()
        vocalSeparatorError = nil
        Task { @MainActor in
            defer {
                refreshVocalSeparatorStatus()
                isDownloadingVocalSeparator = false
            }
            do {
                try await VocalSeparatorModel.download()
                if state.vocalIsolationMode == .on {
                    state.onResyncCurrentTrack?()
                }
            } catch {
                vocalSeparatorError = "Download failed. \(error.localizedDescription)"
            }
        }
    }

    private func removeVocalSeparator() {
        isRemovingVocalSeparator = true
        vocalSeparatorStatus.invalidate()
        vocalSeparatorError = nil
        Task { @MainActor in
            defer {
                refreshVocalSeparatorStatus()
                isRemovingVocalSeparator = false
            }
            do {
                try await Task.detached(priority: .utility) {
                    try VocalSeparatorModel.remove()
                }.value
                state.vocalIsolationMode = .off
            } catch {
                vocalSeparatorError = "Removal failed. \(error.localizedDescription)"
            }
        }
    }

    private func refreshPermissions() {
        Task {
            let snapshot = await Task.detached(priority: .userInitiated) {
                AppPermissionsChecker.current()
            }.value
            permissions = snapshot
        }
    }

    private func permissionRow(title: String, status: PermissionAuthorizationState, settingsURL: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer()
            Label(status.title, systemImage: status.symbolName)
                .font(.caption.weight(.medium))
                .foregroundStyle(status.tintColor)
            if status.showsOpenSettingsButton {
                Button("Open") {
                    if let url = URL(string: settingsURL) {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
                .accessibilityLabel("Open Privacy Settings for \(title)")
            }
        }
    }
}

enum PermissionAuthorizationState: Equatable, Sendable {
    case granted
    case notRequested
    case requestedOnUse
    case unverified
    case denied
    case targetNotRunning
    case notInstalled

    var isGranted: Bool { self == .granted }

    var showsOpenSettingsButton: Bool {
        self != .granted && self != .notInstalled
    }

    var title: String {
        switch self {
        case .granted: return "Granted"
        case .notRequested: return "Not Granted"
        case .requestedOnUse: return "Requested on Use"
        case .unverified: return "Unverified"
        case .denied: return "Denied"
        case .targetNotRunning: return "App Idle"
        case .notInstalled: return "Not Installed"
        }
    }

    var symbolName: String {
        switch self {
        case .granted: return "checkmark.circle.fill"
        case .requestedOnUse: return "info.circle"
        case .notRequested, .unverified, .targetNotRunning: return "exclamationmark.circle"
        case .denied: return "xmark.circle.fill"
        case .notInstalled: return "minus.circle"
        }
    }

    var tintColor: Color {
        switch self {
        case .granted: return .green
        case .requestedOnUse, .notInstalled: return .secondary
        case .notRequested, .unverified, .targetNotRunning, .denied: return .orange
        }
    }

    static func fromAutomationStatus(_ status: OSStatus) -> PermissionAuthorizationState {
        switch status {
        case noErr:
            return .granted
        case OSStatus(errAEEventNotPermitted):
            return .denied
        case OSStatus(procNotFound):
            return .targetNotRunning
        default:
            return .notRequested
        }
    }
}

struct AudioCapturePermissionInfo: Equatable, Sendable {
    let title: String
    let settingsURL: String
    let state: PermissionAuthorizationState

    static func resolve(
        processTapPermission: SystemAudioCapturePermission,
        audioSyncStatus: AudioSyncStatus
    ) -> AudioCapturePermissionInfo {
        let state: PermissionAuthorizationState = switch processTapPermission {
        case .denied:
            .denied
        case .granted, .unknown:
            if audioSyncStatus == .processTapNoAudioWarning {
                .unverified
            } else {
                processTapPermission == .granted ? .granted : .requestedOnUse
            }
        }
        return AudioCapturePermissionInfo(
            title: "System Audio Recording",
            settingsURL: privacySettingsURL,
            state: state
        )
    }

    static let privacySettingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"
}

/// Copy and visibility rules for Settings → Appearance → Menu Bar Pet.
enum MenuBarPetSettingsCopy {
    static let previewLabel = "Sample preview · 2× size (24 pt menu bar)"

    /// Returns nil while the pet toggle is off so no stale recording or motion copy lingers.
    static func footer(
        showPet: Bool,
        showVisualizer: Bool,
        motion: VisualizerMotion,
        reduceMotion: Bool,
        lowCPUMode: Bool
    ) -> String? {
        guard showPet else { return nil }
        if reduceMotion {
            return "Reduce Motion is on: the pet stays asleep even while music plays."
        }
        let behavior: String = switch motion {
        case .reactsToMusic:
            "Follows the song and sleeps on silence; needs System Audio Recording, never the mic."
        case .animated:
            showVisualizer
                ? "Walks and jams on a built-in loop; uses Visualizer's Motion setting."
                : "Walks and jams on a built-in loop; needs no recording permission."
        }
        return lowCPUMode ? "\(behavior) Runs at 15 fps in Low CPU mode." : behavior
    }
}

/// Settings → Appearance → Menu Bar Pet section; lives alongside Visualizer so both can run together or independently.
struct MenuBarPetSettingsSection: View {
    @ObservedObject var state: LyricsState
    let isAppearanceSelected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var footerText: String? {
        MenuBarPetSettingsCopy.footer(
            showPet: state.showMenuBarPet,
            showVisualizer: state.showEqualizer,
            motion: state.visualizerMotion,
            reduceMotion: reduceMotion,
            lowCPUMode: state.lowCPUMode
        )
    }

    var body: some View {
        Section {
            Toggle("Show Menu Bar Pet", isOn: $state.showMenuBarPet)
                .help("Pixel-art pet that walks the menu bar and jams to the beat.")

            if state.showMenuBarPet {
                MenuBarPetPreviewStrip(
                    state: state,
                    isAnimating: isAppearanceSelected && state.showMenuBarPet,
                    reduceMotion: reduceMotion
                )

                Picker("Pet", selection: $state.menuBarPetCharacter) {
                    ForEach(MenuBarPetCharacter.allCases) { pet in
                        Text(pet.title).tag(pet)
                    }
                }
                .pickerStyle(.segmented)

                if !state.showEqualizer {
                    Picker("Motion", selection: $state.visualizerMotion) {
                        ForEach(VisualizerMotion.allCases) { motion in
                            Text(motion.title).tag(motion)
                        }
                    }
                    .pickerStyle(.segmented)
                    .help("Animated loops on its own. Reacts to Music follows the player's audio.")

                    VisualizerStatusRow(
                        status: state.visualizerMotion == .reactsToMusic ? state.visualizerAudioStatus : nil
                    )
                }
            }
        } header: {
            Text("Menu Bar Pet")
        } footer: {
            if let footerText {
                Text(footerText)
            }
        }
    }
}

struct MenuBarPetPreviewStrip: View {
    @ObservedObject var state: LyricsState
    let isAnimating: Bool
    let reduceMotion: Bool

    private var backdropColor: Color {
        if state.themeMode == .albumTint, let colors = state.albumColors {
            return Color(nsColor: colors.backdropNSColor).opacity(state.backgroundOpacity)
        }
        return Color(nsColor: .windowBackgroundColor).opacity(state.backgroundOpacity)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(MenuBarPetSettingsCopy.previewLabel)
                .font(.caption)
                .foregroundStyle(.secondary)

            ZStack {
                backdropColor
                MenuBarPetPreviewView(
                    character: state.menuBarPetCharacter,
                    isAnimating: isAnimating,
                    usesLiveAudio: state.visualizerDrawsLiveLevels,
                    liveLevels: state.visualizerLevels,
                    outputLatency: state.outputLatencySeconds,
                    reduceMotion: reduceMotion,
                    lowCPUMode: state.lowCPUMode
                )
            }
            .frame(maxWidth: .infinity)
            .frame(height: MenuBarPetPreviewHostView.stripHeight)
            .clipShape(RoundedRectangle(cornerRadius: state.barCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: state.barCornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(SettingsAccessibility.menuBarPetPreviewLabel(character: state.menuBarPetCharacter))
        }
    }
}

/// The Reacts to Music status line in Settings → Appearance → Visualizer.
struct VisualizerStatusRow: View {
    /// Nil hides the row, as Animated has nothing to report.
    let status: VisualizerAudioStatus?

    var body: some View {
        if let status {
            HStack(spacing: 8) {
                Text("Status")
                Spacer()
                Text(status.label)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if status.suggestsPrivacySettings {
                    Button("Open Privacy Settings") {
                        if let url = URL(string: AudioCapturePermissionInfo.privacySettingsURL) {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
    }
}

extension VisualizerMotion {
    var footer: String {
        switch self {
        case .animated: return "Loops on its own, without audio capture."
        case .reactsToMusic: return "Needs System Audio Recording. Hears only the music player, never the mic."
        }
    }
}

extension VisualizerAudioStatus {
    var label: String {
        switch self {
        case .off: return "Starts when music plays"
        case .waiting: return "Waiting for sound"
        case .live: return "Following the music"
        case .noAudio: return "No sound from the player"
        case .denied: return "System Audio Recording is off"
        case let .unavailable(detail): return "Can't listen: \(detail)"
        }
    }

    /// Silence or a refusal can both mean BarTune lacks System Audio Recording.
    var suggestsPrivacySettings: Bool {
        self == .noAudio || self == .denied
    }
}

struct AutomationTargetPermission: Equatable, Identifiable, Sendable {
    let bundleId: String
    let name: String
    let status: PermissionAuthorizationState

    var id: String { bundleId }
}

struct AppPermissionsSnapshot: Equatable, Sendable {
    let automationPermissions: [AutomationTargetPermission]

    static let empty = AppPermissionsSnapshot(
        automationPermissions: AppPermissionsChecker.defaultTargets.map {
            AutomationTargetPermission(bundleId: $0.bundleId, name: $0.name, status: .targetNotRunning)
        }
    )
}

enum AppPermissionsChecker {
    static let defaultTargets: [(bundleId: String, name: String)] = [
        ("com.spotify.client", "Spotify"),
        ("com.apple.Music", "Apple Music"),
    ] + BrowserMediaMonitor.browsers.map { ($0.bundleId, $0.appName) }

    static func current() -> AppPermissionsSnapshot {
        let automationPermissions = defaultTargets.map { target in
            AutomationTargetPermission(
                bundleId: target.bundleId,
                name: target.name,
                status: checkAutomation(bundleIdentifier: target.bundleId)
            )
        }
        return AppPermissionsSnapshot(
            automationPermissions: automationPermissions
        )
    }

    private static func checkAutomation(bundleIdentifier: String) -> PermissionAuthorizationState {
        guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil else {
            return .notInstalled
        }
        guard let target = NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier).aeDesc else {
            return .notRequested
        }
        let status = AEDeterminePermissionToAutomateTarget(
            target,
            AEEventClass(typeWildCard),
            AEEventID(typeWildCard),
            false
        )
        return PermissionAuthorizationState.fromAutomationStatus(status)
    }
}

/// Live view of the current audio sync session; observes only the diagnostics model so updates don't redraw the rest of Settings.
struct AudioSyncDiagnosticsContent: View {
    @ObservedObject var model: AudioSyncDiagnosticsModel
    let statusLabel: String
    private static let visibleWordCount = 30

    var body: some View {
        if let snapshot = model.snapshot {
            diagnosticRow("Track", snapshot.trackDescription)
            diagnosticRow("Engine", snapshot.engine.title)
            diagnosticRow("Audio Received", "\(snapshot.audioSeconds)s")
            // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
            diagnosticRow("Chunks Aligned", "\(snapshot.resultCount)")
            diagnosticRow("Words Heard", "\(snapshot.totalRecognizedWords)")
            diagnosticRow("Lines Matched", "\(snapshot.matchedLineCount)/\(snapshot.totalLines)")
            diagnosticRow("Words Matched", "\(snapshot.matchedWordCount)")
            // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
            diagnosticRow("Measured Offset", AudioSyncDiagnostics.formatOffset(snapshot.medianOffset))
            if let note = snapshot.note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Text("Recent Words")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(recentWordsText(snapshot))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            if !snapshot.lineResults.isEmpty {
                Text("Line Alignment (source → aligned)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ScrollView {
                    Text(snapshot.formattedLineResults())
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
            }

            HStack {
                Spacer()
                // mutation-exempt: SwiftUI button wiring; unit tests do not drive the view, expires 2027-06-13, approved by @TrigrD3
                Button {
                    model.copyReport(statusLabel: statusLabel, report: snapshot.report())
                } label: {
                    ZStack {
                        // Keeps the wider label's width while "Copied" shows, so the button never shrinks under the cursor.
                        Text("Copy Diagnostics").hidden()
                        Text(model.reportIsCopied ? "Copied" : "Copy Diagnostics")
                    }
                }
            }
        } else {
            // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
            Text("No live sync since BarTune started. Play a song without a saved sync, or click Re-sync Audio.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func diagnosticRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    func recentWordsText(_ snapshot: AudioSyncDiagnostics) -> String {
        let words = snapshot.recentWords.suffix(Self.visibleWordCount)
        guard !words.isEmpty else { return "No words aligned yet." }
        return words
            .map { "\(AudioSyncDiagnostics.formatTime($0.startTime))  \($0.text)" }
            .joined(separator: "\n")
    }
}

struct CachedSongFileSheet: View {
    let song: CachedSongSummary
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [LyricLine] = []

    private var fileURL: URL {
        LyricsDiskCache.default.fileURL(forCacheKey: song.cacheKey)
    }

    private var syncFileURL: URL {
        AudioSyncedLyricsCache.default.fileURL(forCacheKey: song.cacheKey)
    }

    nonisolated private static func loadLines(cacheKey: String, syncFileURL: URL) -> [LyricLine] {
        if let syncedData = try? Data(contentsOf: syncFileURL),
           let record = try? JSONDecoder().decode(AudioSyncedLyricsRecord.self, from: syncedData),
           !record.lines.isEmpty {
            return record.lines
        }
        return LyricsDiskCache.default.loadByCacheKey(cacheKey)?.lines ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.headline)
                        .lineLimit(1)
                    if !song.artist.isEmpty {
                        Text(song.artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Lyrics file: \(fileURL.lastPathComponent)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if let engine = song.syncEngine {
                    // mutation-exempt: SwiftUI label literal; unit tests do not render SettingsView, expires 2027-06-13, approved by @TrigrD3
                    Text("Audio sync file: \(syncFileURL.lastPathComponent)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.green)
                        .textSelection(.enabled)
                        .help("Synced by \(engine.title)")
                }
            }

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(lines) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(formatTimestamp(line.timestamp))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 54, alignment: .leading)
                            Text(line.text.isEmpty ? "♪" : line.text)
                                .font(.callout)
                                .textSelection(.enabled)
                            Spacer(minLength: 0)
                            if !line.words.isEmpty {
                                Text("\(line.words.count)w")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 520, height: 380)
        .task(id: song.cacheKey) {
            let cacheKey = song.cacheKey
            let syncURL = syncFileURL
            lines = await Task.detached(priority: .userInitiated) {
                Self.loadLines(cacheKey: cacheKey, syncFileURL: syncURL)
            }.value
        }
    }

    private func formatTimestamp(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let mins = Int(clamped) / 60
        let secs = clamped - Double(mins * 60)
        return String(format: "%02d:%05.2f", mins, secs)
    }
}

@MainActor
final class ResourceMetricsModel: ObservableObject {
    @Published var tracker = ResourceMetricsTracker()
    private let sampleInterval: TimeInterval
    private var timer: Timer?

    init(sampleInterval: TimeInterval = 2.0) {
        self.sampleInterval = sampleInterval
    }

    func sample() {
        let metrics = AppResourceMetrics.sample()
        tracker.record(cpuPercent: metrics.cpuPercent, memoryBytes: metrics.memoryBytes)
    }

    func startSampling() {
        guard timer == nil else { return }
        sample()
        timer = MainModeScheduling.scheduledTimer(
            timeInterval: sampleInterval,
            repeats: true,
            tolerance: sampleInterval * 0.15
        ) { [weak self] _ in
            Task { @MainActor in
                self?.sample()
            }
        }
    }

    func stopSampling() {
        timer?.invalidate()
        timer = nil
    }
}

/// Owns the 2 s metrics timer so each sample re-renders only this view, not the whole Settings form (#200).
private struct AppPerformanceContent: View {
    @ObservedObject var metrics: ResourceMetricsModel

    var body: some View {
        HStack {
            Text("CPU Usage")
            Spacer()
            Text(String(
                format: "%.1f%% (avg %.1f%%)",
                metrics.tracker.latestCPUPercent,
                metrics.tracker.averageCPUPercent
            ))
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }

        HStack {
            Text("Memory Usage")
            Spacer()
            let currentMem = ByteCountFormatter.string(
                fromByteCount: Int64(metrics.tracker.latestMemoryBytes),
                countStyle: .memory
            )
            let avgMem = ByteCountFormatter.string(
                fromByteCount: Int64(metrics.tracker.averageMemoryBytes),
                countStyle: .memory
            )
            Text("\(currentMem) (avg \(avgMem))")
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }

        HStack {
            Text("Averaged over \(metrics.tracker.sampleCount) \(metrics.tracker.sampleCount == 1 ? "sample" : "samples")")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Reset Average") {
                metrics.tracker.reset()
                metrics.sample()
            }
            .controlSize(.small)
            .disabled(metrics.tracker.sampleCount <= 1)
        }
        .onAppear {
            metrics.startSampling()
        }
        .onDisappear {
            metrics.stopSampling()
        }
    }
}

struct ResourceMetricsTracker: Equatable {
    private(set) var sampleCount: Int = 0
    private(set) var latestCPUPercent: Double = 0
    private(set) var latestMemoryBytes: UInt64 = 0
    private var totalCPUPercent: Double = 0
    private var totalMemoryBytes: Double = 0

    var averageCPUPercent: Double {
        guard sampleCount > 0 else { return 0 }
        return totalCPUPercent / Double(sampleCount)
    }

    var averageMemoryBytes: UInt64 {
        guard sampleCount > 0 else { return 0 }
        return UInt64((totalMemoryBytes / Double(sampleCount)).rounded())
    }

    mutating func record(cpuPercent: Double, memoryBytes: UInt64) {
        sampleCount += 1
        latestCPUPercent = cpuPercent
        latestMemoryBytes = memoryBytes
        totalCPUPercent += cpuPercent
        totalMemoryBytes += Double(memoryBytes)
    }

    mutating func reset() {
        sampleCount = 0
        latestCPUPercent = 0
        latestMemoryBytes = 0
        totalCPUPercent = 0
        totalMemoryBytes = 0
    }
}

enum AppResourceMetrics {
    static func sample() -> (cpuPercent: Double, memoryBytes: UInt64) {
        (cpuPercent: currentCPUPercent(), memoryBytes: currentMemoryBytes())
    }

    private static func currentMemoryBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard status == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
    }

    private static func currentCPUPercent() -> Double {
        var threads: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &threadCount) == KERN_SUCCESS,
              let threadList = threads
        else { return 0 }

        defer {
            for i in 0..<Int(threadCount) {
                mach_port_deallocate(mach_task_self_, threadList[i])
            }
            let size = vm_size_t(Int(threadCount) * MemoryLayout<thread_t>.size)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threadList), size)
        }

        let threadBasicInfoCount = mach_msg_type_number_t(
            MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        var totalCPU = 0.0
        for i in 0..<Int(threadCount) {
            var info = thread_basic_info()
            var count = threadBasicInfoCount
            let status = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                    thread_info(threadList[i], thread_flavor_t(THREAD_BASIC_INFO), intPtr, &count)
                }
            }
            if status == KERN_SUCCESS && (info.flags & TH_FLAGS_IDLE) == 0 {
                totalCPU += (Double(info.cpu_usage) / Double(TH_USAGE_SCALE)) * 100.0
            }
        }
        return totalCPU
    }
}

private struct VisualizerPreviewStrip: View {
    @ObservedObject var state: LyricsState
    let isAnimating: Bool

    private var backdropColor: Color {
        if state.themeMode == .albumTint, let colors = state.albumColors {
            return Color(nsColor: colors.backdropNSColor).opacity(state.backgroundOpacity)
        }
        return Color(nsColor: .windowBackgroundColor).opacity(state.backgroundOpacity)
    }

    private var equalizerColor: Color {
        let themeFallback: Color = if state.themeMode != .system, let colors = state.albumColors {
            Color(nsColor: colors.accentNSColor)
        } else {
            Color.accentColor
        }
        return state.visualizerColorTheme.resolvedColor(fallback: themeFallback)
    }

    private var textColor: Color {
        let base: Color = switch state.themeMode {
        case .system:
            Color.primary
        case .albumAccent:
            if let colors = state.albumColors {
                Color(nsColor: colors.accentNSColor)
            } else {
                Color.primary
            }
        case .albumTint:
            Color.white
        }
        return state.lyricsColorPreset.resolvedColor(fallback: base, customHex: state.customLyricsColorHex)
    }

    private var previewText: String {
        state.currentText.isEmpty ? "Now playing in your menu bar" : state.currentText
    }

    var body: some View {
        ZStack(alignment: .leading) {
            backdropColor

            HStack(spacing: 7) {
                if state.showEqualizer {
                    EqualizerIconView(
                        isPlaying: isAnimating,
                        tint: equalizerColor,
                        lowCPUMode: true,
                        style: state.visualizerStyle,
                        width: state.visualizerWidth,
                        liveLevels: state.visualizerDrawsLiveLevels ? state.visualizerLevels : nil,
                        outputLatency: state.outputLatencySeconds
                    )
                }

                Text(previewText)
                    .font(state.fontOption.font(size: state.fontSize, weight: state.fontWeight))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .shadow(
                        color: state.karaokeGlowEnabled ? textColor.opacity(0.55) : .clear,
                        radius: state.karaokeGlowEnabled ? 4 : 0
                    )

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 28)
        .clipShape(RoundedRectangle(cornerRadius: state.barCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: state.barCornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .animation(.easeInOut(duration: 0.2), value: state.showEqualizer)
    }
}

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let state: LyricsState
    private let cacheRemover: OfflineCacheRemover
    private let appUpdater: AppUpdaterModel
    private let diagnostics: AudioSyncDiagnosticsModel
    private let userDefaults: UserDefaults
    private let onOpenLyricTimingEditor: () -> Void
    private var window: NSWindow?

    init(
        state: LyricsState,
        cacheRemover: OfflineCacheRemover,
        appUpdater: AppUpdaterModel,
        diagnostics: AudioSyncDiagnosticsModel,
        userDefaults: UserDefaults = .standard,
        onOpenLyricTimingEditor: @escaping () -> Void = {}
    ) {
        self.state = state
        self.cacheRemover = cacheRemover
        self.appUpdater = appUpdater
        self.diagnostics = diagnostics
        self.userDefaults = userDefaults
        self.onOpenLyricTimingEditor = onOpenLyricTimingEditor
        super.init()
    }

    func show() {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let initialTab = SettingsTab.load(from: userDefaults)
        let hosting = NSHostingController(
            rootView: SettingsView(
                state: state,
                cacheRemover: cacheRemover,
                updater: appUpdater,
                diagnostics: diagnostics,
                userDefaults: userDefaults,
                onOpenLyricTimingEditor: onOpenLyricTimingEditor,
                onSelectTab: { [weak self] tab in
                    self?.window?.title = tab.windowTitle
                }
            )
        )
        let win = NSWindow(contentViewController: hosting)
        win.title = initialTab.windowTitle
        win.setContentSize(SettingsWindowLayout.size)
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        self.window = win
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        window = nil
    }
}

/// Pure VoiceOver label and value formatters for Settings controls so SwiftUI views and unit tests share one source of truth.
enum SettingsAccessibility {
    static let updateAvailableLabel = "Update available"
    static let spotlightWidthLabel = "Spotlight Width"
    static let backgroundOpacityLabel = "Background Opacity"
    static let barCornerRadiusLabel = "Bar Corner Radius"
    static let fontSizeLabel = "Font Size"
    static let lineTransitionSpeedLabel = "Line Transition Speed"
    static let visualizerWidthLabel = "Visualizer Width"
    static let lyricsOffsetLabel = "Lyrics Offset"

    static func menuBarPetPreviewLabel(character: MenuBarPetCharacter) -> String {
        "Preview of \(character.title) menu bar pet"
    }

    static func sidebarVersionLabel(version: String, hasAvailableUpdate: Bool) -> String {
        hasAvailableUpdate ? "\(version), \(updateAvailableLabel)" : version
    }

    static func pointsValue(_ value: Double) -> String {
        "\(Int(value.rounded())) pt"
    }

    static func decimalPointsValue(_ value: Double) -> String {
        String(format: "%.1f pt", value)
    }

    static func percentageValue(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded()))%"
    }

    static func secondsValue(_ seconds: Double) -> String {
        String(format: "%.2f s", seconds)
    }

    static func timingOffsetValue(_ seconds: Double) -> String {
        let normalized = abs(seconds) < 0.005 ? 0.0 : seconds
        let sign = normalized > 0 ? "+" : ""
        return String(format: "%@%.2fs", sign, normalized)
    }

    static func inspectCachedSongLabel(title: String) -> String {
        normalizedTitle(title).map { "Inspect lyrics for \($0)" } ?? "Inspect cached lyrics"
    }

    static func revealCachedSongLabel(title: String) -> String {
        normalizedTitle(title).map { "Reveal \($0) in Finder" } ?? "Reveal cached file in Finder"
    }

    static func deleteCachedSongLabel(title: String) -> String {
        normalizedTitle(title).map { "Delete cached lyrics for \($0)" } ?? "Delete cached lyrics"
    }

    private static func normalizedTitle(_ title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
