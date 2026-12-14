import AppKit
import Combine
import os

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    /// Interpolated track clock vs player position on every poll; `scripts/playback-clock-report.py` summarizes it.
    private static let clockLogger = Logger(subsystem: "com.arya.BarTune", category: "playback-clock")
    private let state: LyricsState
    private let spotifyMonitor: SpotifyMonitor
    private let lyricsFetcher: LyricsFetcher
    private let lyricsRetryDelays: [Duration]
    let lyricsTranslator: LyricsTranslator
    private let colorExtractor: AlbumArtColorExtractor
    private let appUpdater = AppUpdaterModel(defaults: .standard)
    private let audioSyncManager: AudioSyncManager
    private let audioOutputLatencyMonitor = AudioOutputLatencyMonitor()
    private let visualizerFeed: VisualizerAudioFeed
    private let customLyricsStore: CustomLyricsStore
    private var overlayController: OverlayWindowController?
    private var menuBarPetController: MenuBarPetWindowController?
    private var settingsController: SettingsWindowController?
    private var lyricTimingEditorController: LyricTimingEditorWindowController?
    private var lastLoadedTrack: TrackInfo?
    private var lastFetchedLines: [LyricLine] = []
    private var customLyricsGeneration: [String: Int] = [:]

    /// Reads a track's custom lyrics off the main actor; tests replace it to hold a read open.
    var customLyricsReader: @Sendable (String, CustomLyricsStore) async -> [LyricLine]? = { trackId, store in
        await Task.detached(priority: .userInitiated) { store.load(trackId: trackId)?.lines }.value
    }

    /// A custom-lyrics read handed to `resolvedAction`: `.read(nil)` means the read found no record.
    private enum CustomLinesRead {
        case read([LyricLine]?)
        case notRead
    }

    private var statusItem: NSStatusItem?
    private var trackMenuItem: NSMenuItem?
    private var playPauseMenuItem: NSMenuItem?
    private var toggleMenuItem: NSMenuItem?
    private var offsetMenuItem: NSMenuItem?
    private var hoverModeItems: [HoverMode: NSMenuItem] = [:]

    private var lastFetchedTrackId: String?
    private(set) var fetchTask: Task<Void, Never>?
    private var translateTask: Task<Void, Never>?
    private var colorTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    /// The last lyrics retry delay repeats until lyrics load or the track changes.
    init(
        state: LyricsState? = nil,
        spotifyMonitor: SpotifyMonitor? = nil,
        lyricsFetcher: LyricsFetcher = LyricsFetcher(),
        lyricsTranslator: LyricsTranslator = LyricsTranslator(onDeviceTranslator: LyricsTranslator.appleOnDeviceTranslator),
        colorExtractor: AlbumArtColorExtractor = AlbumArtColorExtractor(),
        audioSyncManager: AudioSyncManager? = nil,
        lyricsRetryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(30)],
        audioSyncCache: AudioSyncedLyricsCache = .default,
        customLyricsStore: CustomLyricsStore = .default,
        makeVisualizerFeed: @MainActor (LyricsState) -> VisualizerAudioFeed = {
            VisualizerAudioFeed(state: $0, capture: ProcessTapVisualizerCapture())
        }
    ) {
        let resolvedState = state ?? LyricsState(userDefaults: .standard)
        self.state = resolvedState
        self.spotifyMonitor = spotifyMonitor ?? SpotifyMonitor()
        self.lyricsFetcher = lyricsFetcher
        self.lyricsRetryDelays = lyricsRetryDelays
        self.lyricsTranslator = lyricsTranslator
        self.colorExtractor = colorExtractor
        self.audioSyncManager = audioSyncManager ?? AudioSyncManager(state: resolvedState, cache: audioSyncCache)
        self.customLyricsStore = customLyricsStore
        self.visualizerFeed = makeVisualizerFeed(resolvedState)
        super.init()
        self.spotifyMonitor.nextLineBoundaryInterval = { [weak resolvedState] in
            resolvedState?.nextLineTransitionInterval()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        URLCache.shared = URLCache(memoryCapacity: 2 * 1024 * 1024, diskCapacity: 10 * 1024 * 1024)
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = Self.makeMainMenu()

        setupStatusBarMenu()
        appUpdater.confirmBeforeInstall = { [weak self] in
            self?.lyricTimingEditorController?.confirmDiscardUnsavedChangesIfNeeded() ?? true
        }
        let overlay = OverlayWindowController(state: state, trackedMenu: statusItem?.menu)
        overlayController = overlay
        menuBarPetController = MenuBarPetWindowController(state: state, overlayController: overlay)
        settingsController = SettingsWindowController(
            state: state,
            cacheRemover: OfflineCacheRemover(
                fetcher: lyricsFetcher,
                translator: lyricsTranslator,
                beforeAudioSyncRemoval: { [audioSyncManager] cacheKey in
                    await audioSyncManager.cancelPendingTailFinalizations(cacheKey: cacheKey)
                }
            ),
            appUpdater: appUpdater,
            diagnostics: audioSyncManager.diagnostics,
            onOpenLyricTimingEditor: { [weak self] in
                self?.openLyricTimingEditor()
            }
        )
        lyricTimingEditorController = LyricTimingEditorWindowController(
            state: state,
            customLyricsStore: customLyricsStore,
            onSeek: { [weak self] trackId, seconds in
                self?.spotifyMonitor.sendCommand(.seek(seconds), expectedTrackId: trackId)
            },
            onTogglePlayPause: { [weak self] trackId in
                self?.spotifyMonitor.sendCommand(.playPause, expectedTrackId: trackId)
            },
            onPreviousTrack: { [weak self] trackId in
                self?.spotifyMonitor.sendCommand(.previousTrack, expectedTrackId: trackId)
            },
            onNextTrack: { [weak self] trackId in
                self?.spotifyMonitor.sendCommand(.nextTrack, expectedTrackId: trackId)
            },
            onSelectSource: { [weak self] track, source, prefetchedLines in
                let custom = source == .custom ? prefetchedLines : nil
                let retained = source == .custom ? nil : prefetchedLines
                return self?.selectLyricSource(source, for: track, customLines: custom, retainedLines: retained) ?? []
            },
            onSaveCustom: { [weak self] track, lines, explicitEndIndices in
                try self?.saveCustomLyrics(lines, for: track, explicitEndLineIndices: explicitEndIndices)
            },
            onDeleteCustom: { [weak self] track in
                try self?.deleteCustomLyrics(for: track) ?? []
            },
            vocalEnvelopeProvider: { [weak self] trackId in
                self?.audioSyncManager.vocalEnvelope(for: trackId)
            },
            vocalEnvelopeDidChange: audioSyncManager.vocalEnvelopeDidChange
        )

        startPlaybackMonitoring()
    }

    func startPlaybackMonitoring() {
        cancellables.removeAll()
        audioOutputLatencyMonitor.start { [weak self] latency in
            guard let self, self.state.outputLatencySeconds != latency else { return }
            self.state.outputLatencySeconds = latency
        }
        visualizerFeed.start()
        spotifyMonitor.onUpdate = { [weak self] snapshot in
            self?.handlePlaybackUpdate(snapshot)
        }
        spotifyMonitor.start(
            lowCPUMode: state.lowCPUMode,
            browserMusicEnabled: state.browserMusicEnabled,
            browserYouTubeVideosEnabled: state.browserYouTubeVideosEnabled
        )

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                self?.audioSyncManager.stopLiveSession()
            }
            .store(in: &cancellables)

        state.$isEnabled
            .dropFirst()
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                self?.spotifyMonitor.refreshInterpolationTimer()
            }
            .store(in: &cancellables)

        state.$offsetSeconds
            .dropFirst()
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                self?.spotifyMonitor.refreshInterpolationTimer()
            }
            .store(in: &cancellables)

        state.rawLinesDidChange
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] in
                self?.spotifyMonitor.refreshInterpolationTimer()
            }
            .store(in: &cancellables)
        workspaceCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                self?.spotifyMonitor.poll()
            }
            .store(in: &cancellables)

        state.$lowCPUMode
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] lowCPU in
                self?.spotifyMonitor.setLowCPUMode(lowCPU)
            }
            .store(in: &cancellables)

        state.$browserMusicEnabled
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] enabled in
                guard let self else { return }
                self.spotifyMonitor.setBrowserMusicEnabled(enabled)
                if !enabled, self.lastFetchedTrackId?.hasPrefix("browser:") == true {
                    self.clearActivePlayback()
                }
            }
            .store(in: &cancellables)

        state.$browserYouTubeVideosEnabled
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] enabled in
                self?.spotifyMonitor.setBrowserYouTubeVideosEnabled(enabled)
            }
            .store(in: &cancellables)

        state.$isEnabled
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] enabled in
                self?.toggleMenuItem?.state = enabled ? .on : .off
            }
            .store(in: &cancellables)

        state.$trackSummary
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] summary in
                self?.trackMenuItem?.title = summary
            }
            .store(in: &cancellables)

        state.$isPlaying
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] isPlaying in
                self?.playPauseMenuItem?.title = isPlaying ? "Pause" : "Play"
            }
            .store(in: &cancellables)

        state.$hoverMode
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] mode in
                self?.syncHoverModeMenu(mode)
            }
            .store(in: &cancellables)

        state.$offsetSeconds.combineLatest(state.$showsCustomLyrics)
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] offset, showsCustomLyrics in
                self?.offsetMenuItem?.title = Self.offsetMenuTitle(offset: offset, showsCustomLyrics: showsCustomLyrics)
            }
            .store(in: &cancellables)

        state.$translateLyrics
            .dropFirst()
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] enabled in
                if enabled {
                    self?.translateCurrentTrack()
                } else {
                    self?.translateTask?.cancel()
                }
            }
            .store(in: &cancellables)

        state.$translationLanguage
            .dropFirst()
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                guard let self, self.state.translateLyrics else { return }
                self.translateCurrentTrack()
            }
            .store(in: &cancellables)

        state.onResyncCurrentTrack = { [weak self] in
            self?.resyncCurrentTrackIfAutomatic()
        }

        state.$audioSyncEngine
            .dropFirst()
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                self?.restartAudioSyncForCurrentTrack()
            }
            .store(in: &cancellables)

        state.$vocalIsolationMode
            .removeDuplicates()
            .dropFirst()
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                guard let self, self.state.audioSyncEngine == .lyricsAlignment else { return }
                self.restartAudioSyncForCurrentTrack()
            }
            .store(in: &cancellables)
    }

    func applicationWillTerminate(_ notification: Notification) {
        menuBarPetController = nil
        stopPlaybackMonitoring()
    }

    func stopPlaybackMonitoring() {
        cancellables.removeAll()
        audioOutputLatencyMonitor.stop()
        visualizerFeed.stop()
        audioSyncManager.stop()
        spotifyMonitor.stop()
        fetchTask?.cancel()
        translateTask?.cancel()
        colorTask?.cancel()
    }

    private func setupStatusBarMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: "BarTune")
            button.image?.isTemplate = true
        }

        let menu = NSMenu()

        let trackItem = NSMenuItem(title: "Not Playing", action: nil, keyEquivalent: "")
        trackItem.isEnabled = false
        menu.addItem(trackItem)
        self.trackMenuItem = trackItem

        let playPauseItem = NSMenuItem(title: "Play", action: #selector(togglePlayPause), keyEquivalent: "")
        playPauseItem.target = self
        menu.addItem(playPauseItem)
        self.playPauseMenuItem = playPauseItem

        let nextItem = NSMenuItem(title: "Next Track", action: #selector(nextTrack), keyEquivalent: "")
        nextItem.target = self
        menu.addItem(nextItem)

        let prevItem = NSMenuItem(title: "Previous Track", action: #selector(previousTrack), keyEquivalent: "")
        prevItem.target = self
        menu.addItem(prevItem)

        menu.addItem(.separator())

        let toggleItem = NSMenuItem(title: "Show Lyrics", action: #selector(toggleLyrics), keyEquivalent: "l")
        toggleItem.target = self
        toggleItem.state = .on
        menu.addItem(toggleItem)
        self.toggleMenuItem = toggleItem

        let hoverMenuItem = NSMenuItem(title: "Hover Mode", action: nil, keyEquivalent: "")
        let hoverSubmenu = NSMenu()
        for mode in HoverMode.allCases {
            let modeItem = NSMenuItem(title: mode.title, action: #selector(selectHoverMode(_:)), keyEquivalent: "")
            modeItem.target = self
            modeItem.representedObject = mode.rawValue
            modeItem.state = (mode == state.hoverMode) ? .on : .off
            hoverSubmenu.addItem(modeItem)
            hoverModeItems[mode] = modeItem
        }
        hoverMenuItem.submenu = hoverSubmenu
        menu.addItem(hoverMenuItem)

        menu.addItem(.separator())

        let offsetHeader = NSMenuItem(title: "Lyrics Offset: 0.0s", action: nil, keyEquivalent: "")
        offsetHeader.isEnabled = false
        menu.addItem(offsetHeader)
        self.offsetMenuItem = offsetHeader

        let earlierItem = NSMenuItem(title: "Lyrics 0.5s Earlier", action: #selector(nudgeEarlier), keyEquivalent: "")
        earlierItem.target = self
        menu.addItem(earlierItem)

        let laterItem = NSMenuItem(title: "Lyrics 0.5s Later", action: #selector(nudgeLater), keyEquivalent: "")
        laterItem.target = self
        menu.addItem(laterItem)

        let resetItem = NSMenuItem(title: "Reset Offset", action: #selector(resetOffset), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)

        let resyncItem = NSMenuItem(title: "Re-sync Audio…", action: #selector(resyncAudio), keyEquivalent: "")
        resyncItem.target = self
        resyncItem.toolTip = "Clears cached audio sync for this track and re-aligns it."
        menu.addItem(resyncItem)

        let editTimingItem = NSMenuItem(title: "Edit Lyric Timing…", action: #selector(openLyricTimingEditor), keyEquivalent: "")
        editTimingItem.target = self
        menu.addItem(editTimingItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "Quit BarTune", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    /// Windows get ⌘, ⌘Q ⌘W ⌘M, and text fields ⌘Z, ⌘X, ⌘C, ⌘V and ⌘A, only through main-menu items;
    /// an accessory app never shows this menu.
    static func makeMainMenu() -> NSMenu {
        let appMenu = NSMenu(title: "BarTune")
        appMenu.addItem(withTitle: "Settings…", action: #selector(AppDelegate.openSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit BarTune", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")

        let mainMenu = NSMenu()
        for submenu in [appMenu, fileMenu, editMenu, windowMenu] {
            let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            mainMenu.addItem(item)
        }
        return mainMenu
    }

    private func syncHoverModeMenu(_ active: HoverMode) {
        for (mode, item) in hoverModeItems {
            item.state = (mode == active) ? .on : .off
        }
    }

    func waitForPendingFetch() async {
        await fetchTask?.value
    }

    private func clearActivePlayback() {
        if lastFetchedTrackId != nil {
            lastFetchedTrackId = nil
            lastLoadedTrack = nil
            lastFetchedLines = []
            fetchTask?.cancel()
            translateTask?.cancel()
            colorTask?.cancel()
            // Playback often ends here with the track, so its last lines still need the audio heard so far.
            audioSyncManager.handleTrackChanged()
            state.audioSyncStatus = .idle
            state.setTrack(nil, lyrics: [])
        }
        state.updatePlayback(isPlaying: false, position: 0)
    }

    func handlePlaybackUpdate(_ snapshot: PlaybackSnapshot) {
        let activeTrack = snapshot.track.flatMap { track in
            (track.id.hasPrefix("browser:") && !state.browserMusicEnabled) ? nil : track
        }
        guard snapshot.isRunning, let track = activeTrack else {
            clearActivePlayback()
            return
        }
        let clockError = track.id == lastFetchedTrackId
            ? snapshot.sampledAt.flatMap { state.clockError(reportedPosition: snapshot.position, at: $0) }
            : nil
        let anchorBefore = state.playbackAnchorInstant

        if track.id != lastFetchedTrackId {
            lastFetchedTrackId = track.id
            lastLoadedTrack = track
            lastFetchedLines = []
            fetchTask?.cancel()
            translateTask?.cancel()
            colorTask?.cancel()
            audioSyncManager.handleTrackChanged()
            state.audioSyncStatus = .idle
            state.setTrack(track, lyrics: [])

            fetchTask = Task { [weak self] in
                await self?.loadLyrics(for: track)
            }

            colorTask = Task { [weak self] in
                guard let self else { return }
                let colors = await self.colorExtractor.extractColors(from: track.artworkURL)
                guard !Task.isCancelled,
                      self.lastFetchedTrackId == track.id
                else { return }
                self.state.albumColors = colors
            }
        } else if track.sourceBundleId != lastLoadedTrack?.sourceBundleId {
            lastLoadedTrack = track
            audioSyncManager.updateSourceBundle(for: track)
        }

        let displayInstant = state.now()
        state.updatePlayback(
            isPlaying: snapshot.isPlaying,
            position: snapshot.position,
            playbackRate: snapshot.playbackRate,
            sampledAt: snapshot.sampledAt,
            syncAt: snapshot.sampledAt.map { max($0, displayInstant) }
        )
        if let clockError, snapshot.isPlaying {
            let roundTrip = (snapshot.roundTrip ?? 0) * 1000
            let reanchored = state.playbackAnchorInstant != anchorBefore
            Self.clockLogger.debug(
                "clock track=\(track.id, privacy: .public) error_ms=\(clockError * 1000, format: .fixed(precision: 1), privacy: .public) rtt_ms=\(roundTrip, format: .fixed(precision: 1), privacy: .public) reanchored=\(reanchored, privacy: .public)"
            )
        }
        audioSyncManager.handlePlaybackStateChanged(isPlaying: snapshot.isPlaying, position: snapshot.position)
    }

    private func loadLyrics(for track: TrackInfo) async {
        // Apply Custom lyrics immediately when selected, without waiting for network fetch.
        let initialGeneration = customLyricsGeneration[track.id]
        let initialCustomLines = await readCustomLines(for: track.id)
        let resolvedInitialGeneration = customLyricsGeneration[track.id]
        guard !Task.isCancelled, lastFetchedTrackId == track.id else { return }

        if state.lyricSourceChoice(for: track.id) == .custom,
           let initialCustomLines,
           !initialCustomLines.isEmpty {
            let resolvedTrack = lastLoadedTrack ?? track
            apply(.useCustom(initialCustomLines), for: resolvedTrack)
            return
        }

        var retries = 0
        while true {
            let lookup = await lyricsFetcher.lookupLyrics(for: track)
            guard !Task.isCancelled,
                  lastFetchedTrackId == track.id,
                  !(track.id.hasPrefix("browser:") && !state.browserMusicEnabled)
            else { return }
            guard let lyrics = lookup else {
                // A provider failed transiently (e.g. offline), so retry while this track stays current.
                if retries == 0 {
                    // Meanwhile show a cached audio sync record, as a confirmed miss would.
                    // Reread only if custom lyrics may have been saved/deleted while the lookup ran.
                    let currentCustomLines = (customLyricsGeneration[track.id] == resolvedInitialGeneration && initialGeneration == resolvedInitialGeneration)
                        ? initialCustomLines
                        : await readCustomLines(for: track.id)
                    guard !Task.isCancelled, lastFetchedTrackId == track.id else { return }
                    let resolvedTrack = lastLoadedTrack ?? track
                    if case .useAutomatic = resolvedAction(for: resolvedTrack, fetchedLines: [], customLines: .read(currentCustomLines)) {
                        audioSyncManager.handleTrackLoaded(track: resolvedTrack, rawLines: [])
                    }
                }
                let delay = lyricsRetryDelays[min(retries, lyricsRetryDelays.count - 1)]
                retries += 1
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard lastFetchedTrackId == track.id else { return }
                continue
            }
            lastFetchedLines = lyrics
            let latestCustomLines = (customLyricsGeneration[track.id] == resolvedInitialGeneration && initialGeneration == resolvedInitialGeneration)
                ? initialCustomLines
                : await readCustomLines(for: track.id)
            guard !Task.isCancelled, lastFetchedTrackId == track.id else { return }
            let resolvedTrack = lastLoadedTrack ?? track
            apply(resolvedAction(for: resolvedTrack, fetchedLines: lyrics, customLines: .read(latestCustomLines)), for: resolvedTrack)
            return
        }
    }

    /// Rereads when a save or delete for this track lands mid-read, so a stale file never wins.
    private func readCustomLines(for trackId: String) async -> [LyricLine]? {
        while true {
            let generation = customLyricsGeneration[trackId]
            let lines = await customLyricsReader(trackId, customLyricsStore)
            if generation == customLyricsGeneration[trackId] { return lines }
        }
    }

    private func resolvedAction(
        for track: TrackInfo,
        fetchedLines: [LyricLine],
        customLines: CustomLinesRead = .notRead
    ) -> ResolvedLyricAction {
        let resolvedCustom: [LyricLine]? = switch customLines {
        case let .read(lines): lines
        case .notRead: customLyricsStore.load(trackId: track.id)?.lines
        }
        return LyricSourceResolver.resolve(
            choice: state.lyricSourceChoice(for: track.id),
            customLines: resolvedCustom,
            fetchedLines: fetchedLines,
            audioSyncEngine: state.audioSyncEngine
        )
    }

    private func applyResolvedLyricSource(for track: TrackInfo, fetchedLines: [LyricLine]) {
        apply(resolvedAction(for: track, fetchedLines: fetchedLines), for: track)
    }

    private func apply(_ action: ResolvedLyricAction, for track: TrackInfo) {
        switch action {
        case let .useDefault(lines), let .useCustom(lines):
            state.setTrack(track, lyrics: lines, isCustom: action == .useCustom(lines))
            // The previous track's tail finalizer may still be saving, so end only the live session.
            audioSyncManager.stopLiveSession()
            state.audioSyncStatus = action.skippedSyncStatus(audioSyncEngine: state.audioSyncEngine) ?? .idle
            state.refreshActiveLineForCurrentPosition()
        case let .useAutomatic(lines):
            state.setTrack(track, lyrics: lines)
            audioSyncManager.handleTrackLoaded(track: track, rawLines: lines) { [weak self] in
                guard lines.isEmpty, let self, self.state.translateLyrics, !self.state.rawLyricLines.isEmpty else { return }
                self.translateCurrentTrack()
            }
            state.refreshActiveLineForCurrentPosition()
        }
        if state.translateLyrics, !state.rawLyricLines.isEmpty {
            translateCurrentTrack()
        }
        spotifyMonitor.refreshInterpolationTimer()
    }

    @discardableResult
    func selectLyricSource(
        _ source: TrackLyricSource,
        for track: TrackInfo,
        customLines: [LyricLine]?,
        retainedLines: [LyricLine]? = nil
    ) -> [LyricLine] {
        state.setLyricSourceChoice(source, for: track.id)
        if let loadedTrack = lastLoadedTrack, loadedTrack.id == track.id {
            let action = LyricSourceResolver.resolve(
                choice: source,
                customLines: customLines,
                fetchedLines: lastFetchedLines,
                audioSyncEngine: state.audioSyncEngine
            )
            apply(action, for: loadedTrack)
            if source != .custom, lastFetchedLines.isEmpty {
                fetchTask?.cancel()
                fetchTask = Task { [weak self] in
                    await self?.loadLyrics(for: loadedTrack)
                }
            }
            return state.rawLyricLines
        }
        if source == .custom {
            return customLines ?? []
        }
        return retainedLines ?? Self.loadRetainedTrackLines(trackId: track.id, source: source)
    }

    func saveCustomLyrics(
        _ lines: [LyricLine],
        for track: TrackInfo,
        explicitEndLineIndices: Set<Int> = []
    ) throws {
        guard !lines.isEmpty else {
            throw CustomLyricsStoreError.emptyLyrics
        }
        let record = CustomLyricsRecord(
            trackId: track.id,
            title: track.title,
            artist: track.artist,
            savedAt: Date(),
            lines: lines,
            explicitEndLineIndices: explicitEndLineIndices
        )
        try customLyricsStore.save(record)
        customLyricsGeneration[track.id, default: 0] += 1
        state.setLyricSourceChoice(.custom, for: track.id)
        guard let loadedTrack = lastLoadedTrack, loadedTrack.id == track.id else { return }
        apply(.useCustom(lines), for: loadedTrack)
    }

    @discardableResult
    func deleteCustomLyrics(for track: TrackInfo) throws -> [LyricLine] {
        try customLyricsStore.remove(trackId: track.id)
        customLyricsGeneration[track.id, default: 0] += 1
        if state.lyricSourceChoice(for: track.id) == .custom {
            state.setLyricSourceChoice(nil, for: track.id)
        }
        if let loadedTrack = lastLoadedTrack, loadedTrack.id == track.id {
            applyResolvedLyricSource(for: loadedTrack, fetchedLines: lastFetchedLines)
            if lastFetchedLines.isEmpty {
                fetchTask?.cancel()
                fetchTask = Task { [weak self] in
                    await self?.loadLyrics(for: loadedTrack)
                }
            }
            return state.rawLyricLines
        }
        let fallbackSource = LyricSourceResolver.effectiveSource(
            choice: state.lyricSourceChoice(for: track.id),
            hasCustomLyrics: false,
            audioSyncEngine: state.audioSyncEngine
        )
        return Self.loadRetainedTrackLines(trackId: track.id, source: fallbackSource)
    }

    nonisolated static func loadRetainedTrackLines(
        trackId: String,
        source: TrackLyricSource,
        customLines: [LyricLine]? = nil
    ) -> [LyricLine] {
        switch source {
        case .custom:
            return customLines ?? []
        case .defaultSource:
            return LyricsDiskCache.default.load(trackId: trackId) ?? []
        case .automatic:
            if let synced = AudioSyncedLyricsCache.default.load(trackId: trackId)?.lines {
                return synced
            }
            return LyricsDiskCache.default.load(trackId: trackId) ?? []
        }
    }

    private func resyncCurrentTrackIfAutomatic() {
        guard let track = lastLoadedTrack else { return }
        let action = resolvedAction(for: track, fetchedLines: lastFetchedLines)
        guard case let .useAutomatic(lines) = action else {
            stopAudioSync(skippedBy: action)
            return
        }
        guard !lines.isEmpty else { return }
        audioSyncManager.handleTrackLoaded(track: track, rawLines: lines, forceResync: true)
    }

    private func restartAudioSyncForCurrentTrack() {
        guard let track = lastLoadedTrack else {
            audioSyncManager.stop()
            state.audioSyncStatus = .idle
            return
        }
        let action = resolvedAction(for: track, fetchedLines: lastFetchedLines)
        switch action {
        case let .useAutomatic(lines):
            guard !lines.isEmpty else {
                audioSyncManager.stop()
                state.audioSyncStatus = .idle
                return
            }
            audioSyncManager.handleTrackLoaded(track: track, rawLines: lines)
        case let .useDefault(lines):
            state.setTrack(track, lyrics: lines)
            stopAudioSync(skippedBy: action)
            state.refreshActiveLineForCurrentPosition()
        case .useCustom:
            stopAudioSync(skippedBy: action)
        }
    }

    private func stopAudioSync(skippedBy action: ResolvedLyricAction) {
        audioSyncManager.stop()
        state.audioSyncStatus = action.skippedSyncStatus(audioSyncEngine: state.audioSyncEngine) ?? .idle
    }

    private func translateCurrentTrack() {
        translateTask?.cancel()
        guard let trackId = lastFetchedTrackId else { return }
        let lines = state.rawLyricLines
        guard !lines.isEmpty else { return }
        let targetLang = state.translationLanguage

        translateTask = Task { [weak self] in
            guard let self else { return }
            let translated = await self.lyricsTranslator.translate(
                lines: lines,
                trackId: trackId,
                targetLanguage: targetLang,
                onPartialResults: { partial in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrentTranslationTrack(trackId, targetLang) else { return }
                        _ = self.state.setTranslatedLines(partial, sourceLines: lines)
                    }
                }
            )
            guard !Task.isCancelled, self.isCurrentTranslationTrack(trackId, targetLang)
            else { return }
            guard self.state.setTranslatedLines(translated, sourceLines: lines) else {
                self.translateCurrentTrack()
                return
            }
        }
    }

    /// True while a translation for `trackId`/`targetLang` still belongs to the current track.
    private func isCurrentTranslationTrack(_ trackId: String, _ targetLang: TranslationLanguage) -> Bool {
        lastFetchedTrackId == trackId
            && state.translationLanguage == targetLang
            && !(trackId.hasPrefix("browser:") && !state.browserMusicEnabled)
    }

    @objc private func togglePlayPause() {
        spotifyMonitor.sendCommand(.playPause)
    }

    @objc private func nextTrack() {
        spotifyMonitor.sendCommand(.nextTrack)
    }

    @objc private func previousTrack() {
        spotifyMonitor.sendCommand(.previousTrack)
    }

    @objc private func toggleLyrics() {
        state.isEnabled.toggle()
        toggleMenuItem?.state = state.isEnabled ? .on : .off
    }

    @objc private func selectHoverMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = HoverMode(rawValue: raw) else { return }
        state.hoverMode = mode
    }

    @objc private func nudgeEarlier() {
        state.offsetSeconds += 0.5
    }

    @objc private func nudgeLater() {
        state.offsetSeconds -= 0.5
    }

    @objc private func resetOffset() {
        state.offsetSeconds = 0.0
    }

    /// Asks before discarding the pending track's saved audio sync; tests replace it.
    var confirmResyncAudio: (String) -> Bool = { message in
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Re-sync Audio?"
        alert.informativeText = message
        alert.addButton(withTitle: "Re-sync")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc private func resyncAudio() {
        guard let pendingTrack = state.currentTrack else { return }
        let message = SettingsView.resyncAudioConfirmationMessage(
            title: pendingTrack.title,
            artist: pendingTrack.artist
        )
        guard confirmResyncAudio(message) else { return }
        SettingsView.resyncAudioIfTrackMatches(pendingTrackId: pendingTrack.id, in: state)
    }

    /// The menu bar offset header; Custom lyrics ignore the offset, so it reads Off rather than a stale value.
    static func offsetMenuTitle(offset: Double, showsCustomLyrics: Bool) -> String {
        if showsCustomLyrics { return "Lyrics Offset: Off for Custom Lyrics" }
        let sign = offset > 0 ? "+" : ""
        return String(format: "Lyrics Offset: %@%.1fs", sign, offset)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(resyncAudio) {
            return state.canResyncCurrentTrack
        }
        if menuItem.action == #selector(nudgeEarlier) || menuItem.action == #selector(nudgeLater)
            || menuItem.action == #selector(resetOffset) {
            return !state.showsCustomLyrics
        }
        return true
    }

    @objc private func openLyricTimingEditor() {
        lyricTimingEditorController?.show()
    }

    /// Shows the Settings window; tests replace it.
    lazy var showSettings: () -> Void = { [weak self] in
        self?.settingsController?.show()
    }

    @objc private func openSettings() {
        showSettings()
    }

    /// Opening BarTune again (Finder, Spotlight, `open -a`) shows Settings, since the app has no Dock icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if case .installing = appUpdater.state {
            return .terminateNow
        }
        guard lyricTimingEditorController?.confirmDiscardUnsavedChangesIfNeeded() ?? true else {
            return .terminateCancel
        }
        return .terminateNow
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
