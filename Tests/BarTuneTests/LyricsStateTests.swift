@testable import BarTune
import AppKit
import Combine
import SwiftUI
import XCTest

@MainActor
final class LyricsStateTests: XCTestCase {
    private func makeIsolatedState() -> (LyricsState, UserDefaults) {
        let ud = InMemoryUserDefaults()
        return (LyricsState(userDefaults: ud), ud)
    }

    func testAlignmentModelPreferenceDefaultsToNeuralEngineAndPersists() {
        let (state, ud) = makeIsolatedState()
        XCTAssertEqual(state.alignmentModel, .neuralEngine)

        state.alignmentModel = .gpu

        XCTAssertEqual(ud.string(forKey: AlignerModelVariant.preferenceKey), "gpu")
        XCTAssertEqual(LyricsState(userDefaults: ud).alignmentModel, .gpu)
        XCTAssertEqual(AlignerModelVariant.preferred(in: ud), .gpu)
    }

    func testResyncAudioMenuItemFollowsResyncAvailabilityAndTriggersResync() {
        let (state, ud) = makeIsolatedState()
        let appDelegate = AppDelegate(state: state)
        let action = NSSelectorFromString("resyncAudio")
        let item = NSMenuItem(title: "Re-sync Audio", action: action, keyEquivalent: "")
        item.target = appDelegate
        var presentationActions: [WindowPresentation.Action] = []
        appDelegate.presentation = WindowPresentation(staysInBackground: false)
        appDelegate.presentation.perform = { action, _ in presentationActions.append(action) }

        state.audioSyncEngine = .lyricsAlignment
        state.setTrack(nil, lyrics: [])
        state.audioSyncStatus = .idle
        XCTAssertFalse(appDelegate.validateMenuItem(item), "No lyrics: nothing to re-sync")

        let cachedOnlyTrack = TrackInfo(id: "cached-only", title: "Cached", artist: "Only", album: "", duration: 200, artworkURL: nil)
        state.setTrack(cachedOnlyTrack, lyrics: [])
        state.applyAudioSyncedLines([LyricLine(id: 0, timestamp: 1, text: "Restored line")])
        state.audioSyncStatus = .cached(.lyricsAlignment)
        XCTAssertTrue(state.hasLyrics)
        XCTAssertFalse(appDelegate.validateMenuItem(item), "Saved sync without fetched lyrics cannot be re-synced")

        state.setTrack(nil, lyrics: [LyricLine(id: 0, timestamp: 1, text: "Fetched line")])
        XCTAssertTrue(appDelegate.validateMenuItem(item))

        state.audioSyncEngine = .off
        XCTAssertFalse(appDelegate.validateMenuItem(item), "Audio sync is turned off")
        state.audioSyncEngine = .lyricsAlignment

        state.audioSyncStatus = .offForTrack(.custom)
        XCTAssertFalse(appDelegate.validateMenuItem(item), "Audio sync is off for this song")

        var resyncCount = 0
        state.onResyncCurrentTrack = { resyncCount += 1 }
        var confirmMessages: [String] = []
        appDelegate.confirmResyncAudio = { message in
            confirmMessages.append(message)
            return true
        }
        appDelegate.perform(action)
        XCTAssertTrue(confirmMessages.isEmpty, "No current track: confirmation should not run")
        XCTAssertEqual(resyncCount, 0)

        let firstTrack = TrackInfo(
            id: "track-1",
            title: "Midnight City",
            artist: "M83",
            album: "Hurry Up, We're Dreaming",
            duration: 243,
            artworkURL: nil
        )
        let firstLyrics = [LyricLine(id: 0, timestamp: 1, text: "Waiting in a car")]
        state.setTrack(firstTrack, lyrics: firstLyrics)

        appDelegate.confirmResyncAudio = { message in
            confirmMessages.append(message)
            return false
        }
        appDelegate.perform(action)
        XCTAssertEqual(resyncCount, 0, "Cancelling the confirmation keeps the saved sync")
        XCTAssertEqual(confirmMessages.count, 1)
        XCTAssertEqual(presentationActions, [.activateApp], "The confirmation must open in front of the user's app")
        XCTAssertTrue(confirmMessages[0].contains("Midnight City — M83"))

        appDelegate.confirmResyncAudio = { message in
            confirmMessages.append(message)
            return true
        }
        appDelegate.perform(action)
        XCTAssertEqual(resyncCount, 1)
        XCTAssertEqual(confirmMessages.count, 2)
        XCTAssertTrue(confirmMessages[1].contains("Midnight City — M83"))

        let otherTrack = TrackInfo(
            id: "track-2",
            title: "Outro",
            artist: "M83",
            album: "Hurry Up, We're Dreaming",
            duration: 247,
            artworkURL: nil
        )
        let otherLyrics = [LyricLine(id: 0, timestamp: 2, text: "I'm the king of my own land")]
        appDelegate.confirmResyncAudio = { message in
            confirmMessages.append(message)
            state.setTrack(otherTrack, lyrics: otherLyrics)
            return true
        }
        appDelegate.perform(action)
        XCTAssertEqual(resyncCount, 1, "Track changed before confirmation returned: must not re-sync the new song")
        XCTAssertEqual(confirmMessages.count, 3)
        XCTAssertTrue(confirmMessages[2].contains("Midnight City — M83"))

        SettingsView.resyncAudioIfTrackMatches(pendingTrackId: otherTrack.id, in: state)
        XCTAssertEqual(resyncCount, 2, "Matching pending track id should re-sync")

        SettingsView.resyncAudioIfTrackMatches(pendingTrackId: firstTrack.id, in: state)
        XCTAssertEqual(resyncCount, 2, "Mismatched pending track id should not re-sync")

        let namedMessage = SettingsView.resyncAudioConfirmationMessage(title: "Midnight City", artist: "M83")
        XCTAssertEqual(
            namedMessage,
            "Deletes the saved audio sync for \"Midnight City — M83\" and aligns it again as it plays. Fetched and custom lyrics are kept."
        )

        let soloMessage = SettingsView.resyncAudioConfirmationMessage(title: "Solo", artist: "")
        XCTAssertEqual(
            soloMessage,
            "Deletes the saved audio sync for \"Solo\" and aligns it again as it plays. Fetched and custom lyrics are kept."
        )
    }

    func testReSyncAudioIsDisabledWhileTheAlignmentModelIsMissing() {
        let (state, _) = makeIsolatedState()
        let appDelegate = AppDelegate(state: state)
        let action = NSSelectorFromString("resyncAudio")
        let item = NSMenuItem(title: "Re-sync Audio", action: action, keyEquivalent: "")
        item.target = appDelegate

        state.audioSyncEngine = .lyricsAlignment
        let track = TrackInfo(id: "track-1", title: "Midnight City", artist: "M83", album: "", duration: 243, artworkURL: nil)
        state.setTrack(track, lyrics: [LyricLine(id: 0, timestamp: 1, text: "Waiting in a car")])
        state.audioSyncStatus = .idle
        XCTAssertTrue(state.canResyncCurrentTrack)
        XCTAssertTrue(appDelegate.validateMenuItem(item))

        state.alignmentModelInstalled = false
        XCTAssertFalse(state.canResyncCurrentTrack, "Re-sync without a model deletes the sync with no way to rebuild it")
        XCTAssertFalse(appDelegate.validateMenuItem(item))
        XCTAssertEqual(item.toolTip, "Download the alignment model in Settings → Audio Sync → Models.")

        state.audioSyncStatus = .cached(.lyricsAlignment)
        XCTAssertFalse(state.canResyncCurrentTrack, "A saved sync is not re-synced away while the model is missing")

        state.alignmentModelInstalled = true
        XCTAssertTrue(state.canResyncCurrentTrack, "Installing the model re-enables re-sync")
        XCTAssertTrue(appDelegate.validateMenuItem(item))
        XCTAssertEqual(item.toolTip, SettingsView.resyncAudioHelpText(modelInstalled: true))
    }

    func testRemovingTheLastAlignmentModelInSettingsDisablesReSync() throws {
        let (state, _) = makeIsolatedState()
        let models = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: models) }
        state.audioSyncEngine = .lyricsAlignment
        let track = TrackInfo(id: "track-1", title: "Midnight City", artist: "M83", album: "", duration: 243, artworkURL: nil)
        state.setTrack(track, lyrics: [LyricLine(id: 0, timestamp: 1, text: "Waiting in a car")])
        let compiled = models.appendingPathComponent(AlignerModelVariant.neuralEngine.compiledName, isDirectory: true)
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)

        let installed = SettingsView.publishInstalledAligners(to: state, in: models)
        XCTAssertEqual(installed.variants, [.neuralEngine])
        XCTAssertTrue(state.canResyncCurrentTrack)

        try FileManager.default.removeItem(at: compiled)
        let removed = SettingsView.publishInstalledAligners(to: state, in: models)
        XCTAssertTrue(removed.variants.isEmpty)
        XCTAssertFalse(state.canResyncCurrentTrack, "Removing the last model mid-track must disable Re-sync")
    }

    func testOutputLatencyDelaysDisplayWithoutChangingTrackPosition() {
        let (state, ud) = makeIsolatedState()

        XCTAssertTrue(state.compensateOutputLatency)
        XCTAssertEqual(state.outputLatencySeconds, 0)
        let sample = PlaybackClock.now().addingTimeInterval(60)
        let lead = LyricLine(id: 0, timestamp: 1, duration: 1, text: "Lead", words: [
            WordTimestamp(timestamp: 1.875, duration: 0.125, text: "Lead"),
        ])
        let next = LyricLine(id: 1, timestamp: 2.1, text: "Next")
        let font = NSFont.systemFont(ofSize: 14)
        state.lineTransitionStartsEarly = false
        state.setTrack(nil, lyrics: [lead, next])
        state.offsetSeconds = 0.2
        state.outputLatencySeconds = 0.4
        state.updatePlayback(isPlaying: true, position: 2, playbackRate: 2, sampledAt: sample)

        XCTAssertEqual(state.activeLine, lead)
        XCTAssertEqual(state.liveProgress(at: sample, font: font), 0)
        XCTAssertEqual(state.liveProgress(at: sample.addingTimeInterval(0.05), font: font), 0)
        let duringWord = sample.addingTimeInterval(0.25)
        XCTAssertEqual(state.liveProgress(at: duringWord, font: font), 0.2, accuracy: 1e-5)
        XCTAssertEqual(state.currentPlaybackPosition(at: duringWord), 2.5, accuracy: 1e-5)

        state.compensateOutputLatency = false
        XCTAssertEqual(state.activeLine, next)
        XCTAssertFalse(LyricsState(userDefaults: ud).compensateOutputLatency)
        state.compensateOutputLatency = true
        XCTAssertEqual(state.activeLine, lead)
        state.outputLatencySeconds = 0.04
        XCTAssertEqual(state.activeLine, next)
        XCTAssertEqual(state.currentPlaybackPosition(at: duringWord), 2.5, accuracy: 1e-5)
    }

    func testOffsetMenuHeaderReadsOffInsteadOfTheStoredOffsetForCustomLyrics() {
        XCTAssertEqual(AppDelegate.offsetMenuTitle(offset: 0.5, showsCustomLyrics: false), "Lyrics Offset: +0.50s")
        XCTAssertEqual(AppDelegate.offsetMenuTitle(offset: -1.0, showsCustomLyrics: false), "Lyrics Offset: -1.00s")
        XCTAssertEqual(AppDelegate.offsetMenuTitle(offset: 0.05, showsCustomLyrics: false), "Lyrics Offset: +0.05s")
        XCTAssertEqual(AppDelegate.offsetMenuTitle(offset: 0.25, showsCustomLyrics: false), "Lyrics Offset: +0.25s")
        XCTAssertEqual(AppDelegate.offsetMenuTitle(offset: -0.15, showsCustomLyrics: false), "Lyrics Offset: -0.15s")
        XCTAssertEqual(AppDelegate.offsetMenuTitle(offset: 0.0, showsCustomLyrics: false), "Lyrics Offset: 0.00s")
        XCTAssertEqual(AppDelegate.offsetMenuTitle(offset: 0.5, showsCustomLyrics: true), "Lyrics Offset: Off for Custom Lyrics")
    }

    func testOffsetMenuNudgesByOffsetStepAndClamps() throws {
        let (state, _) = makeIsolatedState()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offset-nudge-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let appDelegate = AppDelegate(
            state: state,
            lyricsFetcher: LyricsFetcher(diskCache: LyricsDiskCache(directory: directory.appendingPathComponent("lyrics", isDirectory: true))),
            audioSyncCache: AudioSyncedLyricsCache(directory: directory.appendingPathComponent("sync", isDirectory: true)),
            customLyricsStore: CustomLyricsStore(directory: directory.appendingPathComponent("custom", isDirectory: true))
        )

        let menu = appDelegate.makeStatusMenu()
        let earlierItem = try XCTUnwrap(menu.items.first { $0.action == NSSelectorFromString("nudgeEarlier") })
        let laterItem = try XCTUnwrap(menu.items.first { $0.action == NSSelectorFromString("nudgeLater") })
        let resetItem = try XCTUnwrap(menu.items.first { $0.action == NSSelectorFromString("resetOffset") })
        XCTAssertEqual(earlierItem.title, "Lyrics 0.05s Earlier")
        XCTAssertEqual(laterItem.title, "Lyrics 0.05s Later")
        XCTAssertEqual(earlierItem.keyEquivalent, "")
        XCTAssertEqual(laterItem.keyEquivalent, "")
        XCTAssertTrue(appDelegate.validateMenuItem(earlierItem))
        XCTAssertTrue(appDelegate.validateMenuItem(laterItem))
        XCTAssertFalse(appDelegate.validateMenuItem(resetItem))

        appDelegate.perform(earlierItem.action)
        XCTAssertEqual(state.offsetSeconds, 0.05, accuracy: 1e-9)
        XCTAssertEqual(AppDelegate.offsetMenuTitle(offset: state.offsetSeconds, showsCustomLyrics: false), "Lyrics Offset: +0.05s")
        XCTAssertTrue(appDelegate.validateMenuItem(resetItem))

        appDelegate.perform(laterItem.action)
        XCTAssertEqual(state.offsetSeconds, 0.0, accuracy: 1e-9)
        XCTAssertEqual(AppDelegate.offsetMenuTitle(offset: state.offsetSeconds, showsCustomLyrics: false), "Lyrics Offset: 0.00s")
        XCTAssertFalse(appDelegate.validateMenuItem(resetItem))

        appDelegate.perform(laterItem.action)
        XCTAssertEqual(state.offsetSeconds, -0.05, accuracy: 1e-9)
        XCTAssertEqual(AppDelegate.offsetMenuTitle(offset: state.offsetSeconds, showsCustomLyrics: false), "Lyrics Offset: -0.05s")
        XCTAssertTrue(appDelegate.validateMenuItem(resetItem))

        state.offsetSeconds = 0.005
        XCTAssertFalse(appDelegate.validateMenuItem(resetItem))
        state.offsetSeconds = -0.005
        XCTAssertFalse(appDelegate.validateMenuItem(resetItem))
        state.offsetSeconds = 0.01
        XCTAssertTrue(appDelegate.validateMenuItem(resetItem))
        state.offsetSeconds = -0.01
        XCTAssertTrue(appDelegate.validateMenuItem(resetItem))

        state.offsetSeconds = 4.95
        appDelegate.perform(earlierItem.action)
        XCTAssertEqual(state.offsetSeconds, 5.0, accuracy: 1e-9)
        XCTAssertFalse(appDelegate.validateMenuItem(earlierItem))
        XCTAssertTrue(appDelegate.validateMenuItem(laterItem))
        appDelegate.perform(earlierItem.action)
        XCTAssertEqual(state.offsetSeconds, 5.0, accuracy: 1e-9)

        state.offsetSeconds = -4.95
        appDelegate.perform(laterItem.action)
        XCTAssertEqual(state.offsetSeconds, -5.0, accuracy: 1e-9)
        XCTAssertTrue(appDelegate.validateMenuItem(earlierItem))
        XCTAssertFalse(appDelegate.validateMenuItem(laterItem))
        appDelegate.perform(laterItem.action)
        XCTAssertEqual(state.offsetSeconds, -5.0, accuracy: 1e-9)

        state.offsetSeconds = 6.0
        XCTAssertFalse(appDelegate.validateMenuItem(earlierItem))
        XCTAssertTrue(appDelegate.validateMenuItem(laterItem))
        appDelegate.perform(laterItem.action)
        XCTAssertEqual(state.offsetSeconds, 5.0, accuracy: 1e-9)

        state.offsetSeconds = -6.0
        XCTAssertTrue(appDelegate.validateMenuItem(earlierItem))
        XCTAssertFalse(appDelegate.validateMenuItem(laterItem))
        appDelegate.perform(earlierItem.action)
        XCTAssertEqual(state.offsetSeconds, -5.0, accuracy: 1e-9)

        state.offsetSeconds = 0.0
        for _ in 0..<100 {
            appDelegate.perform(laterItem.action)
        }
        XCTAssertEqual(state.offsetSeconds, -5.0)
        XCTAssertFalse(appDelegate.validateMenuItem(laterItem))

        state.offsetSeconds = 0.0
        for _ in 0..<100 {
            appDelegate.perform(earlierItem.action)
        }
        XCTAssertEqual(state.offsetSeconds, 5.0)
        XCTAssertFalse(appDelegate.validateMenuItem(earlierItem))

        let track = TrackInfo(id: "spotify:track:offset-menu", title: "Custom", artist: "Band", album: "", duration: 200, artworkURL: nil)
        appDelegate.handlePlaybackUpdate(PlaybackSnapshot(isRunning: true, isPlaying: true, track: track, position: 1))
        try appDelegate.saveCustomLyrics([LyricLine(id: 0, timestamp: 1, text: "Custom")], for: track)
        XCTAssertFalse(appDelegate.validateMenuItem(earlierItem))
        XCTAssertFalse(appDelegate.validateMenuItem(laterItem))
        XCTAssertFalse(appDelegate.validateMenuItem(resetItem))
    }

    func testOffsetResetRuleMatchesThresholdAndCustomLyrics() throws {
        let (state, defaults) = makeIsolatedState()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offset-reset-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let appDelegate = AppDelegate(
            state: state,
            lyricsFetcher: LyricsFetcher(diskCache: LyricsDiskCache(directory: directory.appendingPathComponent("lyrics", isDirectory: true))),
            audioSyncCache: AudioSyncedLyricsCache(directory: directory.appendingPathComponent("sync", isDirectory: true)),
            customLyricsStore: CustomLyricsStore(directory: directory.appendingPathComponent("custom", isDirectory: true))
        )
        let track = TrackInfo(id: "spotify:track:offset-reset", title: "Custom", artist: "Band", album: "", duration: 200, artworkURL: nil)
        appDelegate.handlePlaybackUpdate(PlaybackSnapshot(isRunning: true, isPlaying: true, track: track, position: 1))

        XCTAssertFalse(state.canResetOffset)
        state.offsetSeconds = 0.01
        XCTAssertTrue(state.canResetOffset)
        XCTAssertEqual(defaults.dictionary(forKey: "bartune.trackOffsets")?[track.id] as? Double, 0.01)

        state.offsetSeconds = 0.005
        XCTAssertFalse(state.canResetOffset)
        XCTAssertNil(defaults.dictionary(forKey: "bartune.trackOffsets")?[track.id])

        state.offsetSeconds = -0.005
        XCTAssertFalse(state.canResetOffset)
        state.offsetSeconds = -0.01
        XCTAssertTrue(state.canResetOffset)

        try appDelegate.saveCustomLyrics([LyricLine(id: 0, timestamp: 1, text: "Custom")], for: track)
        XCTAssertFalse(state.canResetOffset)
    }

    func testSettingsOffsetStepperUsesOffsetStepAndRange() async throws {
        let (state, defaults) = makeIsolatedState()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offset-stepper-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let lyricsCache = LyricsDiskCache(directory: directory.appendingPathComponent("lyrics-settings", isDirectory: true))
        let offline: LyricsFetcher.DataLoader = { _ in throw URLError(.notConnectedToInternet) }
        SettingsTab.save(.lyrics, to: defaults)
        let settingsView = SettingsView(
            state: state,
            cacheRemover: OfflineCacheRemover(
                fetcher: LyricsFetcher(diskCache: lyricsCache, dataLoader: offline),
                translator: LyricsTranslator(diskCache: lyricsCache, dataLoader: offline),
                lyricsCache: lyricsCache,
                syncCache: AudioSyncedLyricsCache(directory: directory.appendingPathComponent("sync-settings", isDirectory: true))
            ),
            updater: AppUpdaterModel(
                currentVersion: AppVersionInfo(shortVersion: "0.15.0", buildNumber: "1"),
                service: AppUpdateService(dataLoader: { _ in throw URLError(.notConnectedToInternet) }),
                isAppleSilicon: true,
                defaults: defaults
            ),
            diagnostics: AudioSyncDiagnosticsModel(),
            userDefaults: defaults
        )
        let hosting = NSHostingView(rootView: settingsView)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: SettingsWindowLayout.size),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        addTeardownBlock { window.close() }
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        func findStepper(in element: Any) -> NSStepper? {
            if let stepper = element as? NSStepper {
                return stepper
            }
            if let view = element as? NSView {
                for subview in view.subviews {
                    if let match = findStepper(in: subview) {
                        return match
                    }
                }
            }
            return nil
        }
        var foundStepper: NSStepper?
        await waitUntil {
            hosting.layoutSubtreeIfNeeded()
            foundStepper = findStepper(in: hosting)
            return foundStepper != nil
        }
        let stepper = try XCTUnwrap(foundStepper)
        state.offsetSeconds = 0.0
        stepper.doubleValue = stepper.maxValue
        stepper.sendAction(stepper.action, to: stepper.target)
        XCTAssertEqual(state.offsetSeconds, 0.05, accuracy: 1e-9)

        state.offsetSeconds = 4.95
        await waitUntil {
            hosting.layoutSubtreeIfNeeded()
            return stepper.isEnabled
        }
        stepper.doubleValue = stepper.maxValue
        stepper.sendAction(stepper.action, to: stepper.target)
        XCTAssertEqual(state.offsetSeconds, 5.0, accuracy: 1e-9)

        state.offsetSeconds = -4.95
        await waitUntil {
            hosting.layoutSubtreeIfNeeded()
            return stepper.isEnabled
        }
        stepper.doubleValue = stepper.minValue
        stepper.sendAction(stepper.action, to: stepper.target)
        XCTAssertEqual(state.offsetSeconds, -5.0, accuracy: 1e-9)

        state.offsetSeconds = 0.0
        for _ in 0..<100 {
            stepper.doubleValue = stepper.minValue
            stepper.sendAction(stepper.action, to: stepper.target)
        }
        XCTAssertEqual(state.offsetSeconds, -5.0)

        state.offsetSeconds = 0.0
        for _ in 0..<100 {
            stepper.doubleValue = stepper.maxValue
            stepper.sendAction(stepper.action, to: stepper.target)
        }
        XCTAssertEqual(state.offsetSeconds, 5.0)
    }

    func testLyricsOffsetShiftsFetchedLyricsButNeverCustomLyrics() async throws {
        let (state, _) = makeIsolatedState()
        state.audioSyncEngine = .off
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offset-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let lyricsCache = LyricsDiskCache(directory: directory.appendingPathComponent("lyrics", isDirectory: true))
        let track = TrackInfo(id: "spotify:track:offset", title: "Offset", artist: "Band", album: "", duration: 200, artworkURL: nil)
        lyricsCache.save(trackId: track.id, lines: [LyricLine(id: 0, timestamp: 10, text: "Fetched line")])
        let appDelegate = AppDelegate(
            state: state,
            lyricsFetcher: LyricsFetcher(diskCache: lyricsCache),
            audioSyncCache: AudioSyncedLyricsCache(directory: directory.appendingPathComponent("sync", isDirectory: true)),
            customLyricsStore: CustomLyricsStore(directory: directory.appendingPathComponent("custom", isDirectory: true))
        )
        let offsetItems = ["nudgeEarlier", "nudgeLater", "resetOffset"].map { name in
            let item = NSMenuItem(title: name, action: NSSelectorFromString(name), keyEquivalent: "")
            item.target = appDelegate
            return item
        }
        let lineView = KaraokeLineView(
            text: "", state: state, font: .body, unsungColor: .gray, sungColor: .white,
            karaokeEnabled: true, isPlaying: true, lowCPUMode: false
        )
        func sweepOffsets() -> [Double] {
            let sweep = lineView.sweepView(for: CGSize(width: 200, height: 24))
            return [sweep.offsetSeconds, sweep.refreshingClock(from: state).offsetSeconds]
        }

        appDelegate.handlePlaybackUpdate(PlaybackSnapshot(isRunning: true, isPlaying: true, track: track, position: 12))
        await appDelegate.waitForPendingFetch()
        state.offsetSeconds = 0.6
        XCTAssertEqual(state.displayPosition(for: 12), 12.6, accuracy: 1e-9)
        XCTAssertEqual(sweepOffsets(), [0.6, 0.6])
        XCTAssertTrue(offsetItems.allSatisfy(appDelegate.validateMenuItem))

        let customLines = [LyricLine(id: 0, timestamp: 10.4, duration: 4, text: "Hand-timed line")]
        try appDelegate.saveCustomLyrics(customLines, for: track)
        XCTAssertEqual(state.displayPosition(for: 12), 12, accuracy: 1e-9, "Custom lines were timed by ear")
        XCTAssertEqual(sweepOffsets(), [0, 0])
        XCTAssertEqual(state.offsetSeconds, 0.6, accuracy: 1e-9, "The stored offset is kept")
        XCTAssertFalse(offsetItems.contains(where: appDelegate.validateMenuItem))

        appDelegate.selectLyricSource(.defaultSource, for: track, customLines: customLines)
        XCTAssertEqual(state.displayPosition(for: 12), 12.6, accuracy: 1e-9)
        XCTAssertEqual(sweepOffsets(), [0.6, 0.6])
        XCTAssertTrue(offsetItems.allSatisfy(appDelegate.validateMenuItem))
    }

    func testLyricReplacementUsesCompensatedDisplayPosition() {
        let (state, ud) = makeIsolatedState()

        let first = LyricLine(id: 0, timestamp: 1, text: "First")
        let second = LyricLine(id: 1, timestamp: 2, text: "Second")
        state.setTrack(nil, lyrics: [first, second])
        state.translateLyrics = true
        state.lineTransitionStartsEarly = false
        state.outputLatencySeconds = 0.4
        state.updatePlayback(isPlaying: true, position: 2.2, sampledAt: PlaybackClock.now().addingTimeInterval(60))

        let translation = LyricLine(id: 0, timestamp: 1, text: "Translated first")
        state.setTranslatedLines([translation])
        XCTAssertEqual(state.currentText, translation.text)
        state.setTranslatedLines([])
        XCTAssertEqual(state.currentText, first.text)

        let resyncedFirst = LyricLine(id: 0, timestamp: 1.2, text: first.text)
        state.applyAudioSyncedLines([resyncedFirst, second])
        XCTAssertEqual(state.activeLine, resyncedFirst)
        XCTAssertEqual(state.rawLyricLines, [resyncedFirst, second])
    }

    func testClockErrorIsTheOverlayClockMinusThePositionReportedAtTheSampleTime() throws {
        let (state, ud) = makeIsolatedState()

        state.updatePlayback(isPlaying: true, position: 42.0, playbackRate: 1.5)
        let anchor = state.playbackAnchorInstant
        let error = try XCTUnwrap(state.clockError(reportedPosition: 44.94, at: anchor.addingTimeInterval(2)))
        XCTAssertEqual(error, 0.06, accuracy: 1e-9)

        state.updatePlayback(isPlaying: false, position: 45.0)
        XCTAssertNil(state.clockError(reportedPosition: 45.0, at: PlaybackClock.now()))
    }

    func testPlaybackClockAnchorsAtWhenThePlayerReportedThePosition() throws {
        let (state, ud) = makeIsolatedState()

        let sampledAt = PlaybackClock.now().addingTimeInterval(-0.06)
        state.updatePlayback(isPlaying: true, position: 30.0, sampledAt: sampledAt)
        XCTAssertEqual(state.playbackAnchorInstant, sampledAt)
        XCTAssertEqual(try XCTUnwrap(state.clockError(reportedPosition: 30.0, at: sampledAt)), 0, accuracy: 1e-9)

        let nextSample = sampledAt.addingTimeInterval(3)
        state.updatePlayback(isPlaying: true, position: 33.01, sampledAt: nextSample)
        XCTAssertEqual(state.playbackAnchorInstant, sampledAt)
    }

    func testCapturePlaybackClockNeverMixesFieldsOfAResume() {
        let (state, ud) = makeIsolatedState()
        state.updatePlayback(isPlaying: false, position: 10.0, sampledAt: PlaybackClock.now().addingTimeInterval(-60))

        var midUpdate: [LyricsState.PlaybackClockSnapshot] = []
        let sub = state.$playbackRate.dropFirst().sink { _ in midUpdate.append(state.currentPlaybackClock()) }
        defer { sub.cancel() }
        state.updatePlayback(isPlaying: true, position: 30.0, playbackRate: 2.0)

        XCTAssertEqual(midUpdate.count, 1)
        XCTAssertEqual(midUpdate.first?.isPlaying, false)
        XCTAssertEqual(midUpdate.first?.anchorPosition, 10.0)
        let clock = state.currentPlaybackClock()
        XCTAssertTrue(clock.isPlaying)
        XCTAssertEqual(clock.anchorPosition, 30.0)
        XCTAssertEqual(clock.rate, 2.0)
    }

    func testDirectTrackSwitchToEmptyLyricsClearsPreviousLyric() {
        let (state, ud) = makeIsolatedState()

        let trackA = TrackInfo(
            id: "track:a",
            title: "Song A",
            artist: "Artist A",
            album: "",
            duration: 180,
            artworkURL: nil
        )
        let trackB = TrackInfo(
            id: "track:b",
            title: "Instrumental B",
            artist: "Artist B",
            album: "",
            duration: 200,
            artworkURL: nil
        )

        state.setTrack(trackA, lyrics: [
            LyricLine(id: 0, timestamp: 1.0, duration: 4.0, text: "Song A lyric"),
        ])
        state.updatePlayback(isPlaying: true, position: 2.0)
        XCTAssertEqual(state.currentText, "Song A lyric")
        XCTAssertEqual(state.currentLineId, 0)
        XCTAssertEqual(state.activeLine?.text, "Song A lyric")
        XCTAssertTrue(state.shouldShowOverlay)

        state.setTrack(trackB, lyrics: [])
        state.updatePlayback(isPlaying: true, position: 1.5)

        XCTAssertEqual(state.currentText, "")
        XCTAssertEqual(state.currentLineId, -1)
        XCTAssertNil(state.activeLine)
        XCTAssertEqual(state.activeLineNextTimestamp, 0.0)
        XCTAssertFalse(state.shouldShowOverlay)
    }

    func testDirectTrackSwitchWithMatchingLineIdDisplaysNewTrackLyric() {
        let (state, ud) = makeIsolatedState()

        let trackA = TrackInfo(
            id: "track:a",
            title: "Song A",
            artist: "Artist A",
            album: "",
            duration: 180,
            artworkURL: nil
        )
        let trackB = TrackInfo(
            id: "track:b",
            title: "Song B",
            artist: "Artist B",
            album: "",
            duration: 200,
            artworkURL: nil
        )

        state.setTrack(trackA, lyrics: [
            LyricLine(id: 0, timestamp: 1.0, duration: 4.0, text: "Song A opening"),
        ])
        state.updatePlayback(isPlaying: true, position: 2.0)
        XCTAssertEqual(state.currentText, "Song A opening")

        state.setTrack(trackB, lyrics: [
            LyricLine(id: 0, timestamp: 1.0, duration: 4.0, text: "Song B opening"),
        ])
        state.updatePlayback(isPlaying: true, position: 2.0)

        XCTAssertEqual(state.currentText, "Song B opening")
        XCTAssertEqual(state.activeLine?.text, "Song B opening")
        XCTAssertEqual(state.currentLineId, 0)
    }

    func testTrackSwitchThroughEmptyFetchThenMatchingLineIdDisplaysNewLyric() {
        let (state, ud) = makeIsolatedState()

        let trackA = TrackInfo(
            id: "track:a",
            title: "Song A",
            artist: "Artist A",
            album: "",
            duration: 180,
            artworkURL: nil
        )
        let trackB = TrackInfo(
            id: "track:b",
            title: "Song B",
            artist: "Artist B",
            album: "",
            duration: 200,
            artworkURL: nil
        )

        state.setTrack(trackA, lyrics: [
            LyricLine(id: 0, timestamp: 1.0, duration: 4.0, text: "Song A opening"),
        ])
        state.updatePlayback(isPlaying: true, position: 2.0)
        XCTAssertEqual(state.currentText, "Song A opening")

        state.setTrack(trackB, lyrics: [])
        state.updatePlayback(isPlaying: true, position: 1.2)
        XCTAssertEqual(state.currentText, "")
        XCTAssertEqual(state.currentLineId, -1)

        state.setTrack(trackB, lyrics: [
            LyricLine(id: 0, timestamp: 1.0, duration: 5.0, text: "Song B opening"),
        ])
        state.updatePlayback(isPlaying: true, position: 1.5)
        XCTAssertEqual(state.currentText, "Song B opening")
        XCTAssertEqual(state.activeLine?.text, "Song B opening")
    }

    func testPlayingEmptyLyricsDoesNotEmitRepeatedObjectWillChange() {
        let (state, ud) = makeIsolatedState()

        let track = TrackInfo(
            id: "track:inst",
            title: "Instrumental",
            artist: "Artist",
            album: "",
            duration: 180,
            artworkURL: nil
        )
        state.setTrack(track, lyrics: [])
        state.updatePlayback(isPlaying: true, position: 1.0)

        var changeCount = 0
        let cancellable = state.objectWillChange.sink { _ in
            changeCount += 1
        }
        defer { cancellable.cancel() }

        for step in 1...50 {
            state.updatePlayback(isPlaying: true, position: 1.0 + Double(step) * 0.1)
        }

        XCTAssertEqual(changeCount, 0, "Repeated ticks on an instrumental track must not trigger SwiftUI redraws")
    }

    func testRemovedEnginesReadAsOff() {
        let (_, ud) = makeIsolatedState()
        ud.set("appleSpeech", forKey: "bartune.audioSyncEngine")
        XCTAssertEqual(LyricsState(userDefaults: ud).audioSyncEngine, .off)

        ud.set("whisper", forKey: "bartune.audioSyncEngine")
        XCTAssertEqual(LyricsState(userDefaults: ud).audioSyncEngine, .off)
        XCTAssertEqual(AudioSyncEngine.allCases, [.off, .lyricsAlignment])
    }

    func testPersistedPreferencesWriteOnlyToInjectedUserDefaultsSuite() {
        let standard = UserDefaults.standard
        let trackedKeys = [
            "bartune.hoverMode",
            "bartune.spotlightWidth",
            "bartune.themeMode",
            "bartune.fontOption",
            "bartune.fontWeight",
            "bartune.karaokeEnabled",
            "bartune.showEqualizer",
            "bartune.animateVisualizer",
            "bartune.visualizerStyle",
            "bartune.visualizerColorTheme",
            "bartune.visualizerWidth",
            "bartune.fontSize",
            "bartune.backgroundOpacity",
            "bartune.romanizeJapanese",
            "bartune.romanizeKorean",
            "bartune.romanizeChinese",
            "bartune.translateLyrics",
            "bartune.translationLanguage",
            "bartune.lowCPUMode",
            "bartune.browserMusicEnabled",
            "bartune.browserYouTubeVideosEnabled",
            "bartune.audioSyncEngine",
            "bartune.vocalIsolationMode",
            "bartune.showSyncBadge",
            "bartune.lyricsColorPreset",
            "bartune.customLyricsColorHex",
            "bartune.karaokeGlowEnabled",
            "bartune.barCornerRadius",
            "bartune.showTrackTitle",
            "bartune.showElapsedTime",
        ]
        let sentinel = "__bartune_test_sentinel__"
        var originalStandard: [String: Any] = [:]
        for key in trackedKeys {
            if let existing = standard.object(forKey: key) {
                originalStandard[key] = existing
            }
            standard.set(sentinel, forKey: key)
        }
        defer {
            for key in trackedKeys {
                if let previous = originalStandard[key] {
                    standard.set(previous, forKey: key)
                } else {
                    standard.removeObject(forKey: key)
                }
            }
        }

        let (state, ud) = makeIsolatedState()

        XCTAssertTrue(state.browserMusicEnabled)
        XCTAssertFalse(state.browserYouTubeVideosEnabled)

        state.hoverMode = .hideAll
        state.spotlightWidth = 112.0
        state.themeMode = .albumTint
        state.fontOption = .sfMono
        state.fontWeight = .bold
        state.karaokeAnimationEnabled = false
        state.showEqualizer = false
        state.animateVisualizer = false
        state.visualizerStyle = .wave
        state.visualizerColorTheme = .sunset
        state.visualizerWidth = 34.0
        state.fontSize = 14.5
        state.backgroundOpacity = 0.82
        state.romanizeJapanese = false
        state.romanizeKorean = false
        state.romanizeChinese = false
        state.translateLyrics = true
        state.translationLanguage = .spanish
        state.lowCPUMode = false
        state.browserMusicEnabled = false
        state.browserYouTubeVideosEnabled = true
        state.audioSyncEngine = .lyricsAlignment
        XCTAssertEqual(state.vocalIsolationMode, .off)
        state.vocalIsolationMode = .on
        state.showSyncBadge = false
        state.lyricsColorPreset = .electricCyan
        state.customLyricsColorHex = "#123456"
        state.karaokeGlowEnabled = true
        state.barCornerRadius = 11.0
        state.showTrackTitle = false
        state.showElapsedTime = false

        for key in trackedKeys {
            XCTAssertEqual(
                standard.string(forKey: key),
                sentinel,
                "Setting \(key) must not write to UserDefaults.standard when an isolated suite is injected"
            )
        }

        let reloaded = LyricsState(userDefaults: ud)
        XCTAssertEqual(reloaded.hoverMode, .hideAll)
        XCTAssertEqual(reloaded.spotlightWidth, 112.0, accuracy: 0.01)
        XCTAssertEqual(reloaded.themeMode, .albumTint)
        XCTAssertEqual(reloaded.fontOption, .sfMono)
        XCTAssertEqual(reloaded.fontWeight, .bold)
        XCTAssertFalse(reloaded.karaokeAnimationEnabled)
        XCTAssertFalse(reloaded.showEqualizer)
        XCTAssertFalse(reloaded.animateVisualizer)
        XCTAssertEqual(reloaded.visualizerStyle, .wave)
        XCTAssertEqual(reloaded.visualizerColorTheme, .sunset)
        XCTAssertEqual(reloaded.visualizerWidth, 34.0, accuracy: 0.01)
        XCTAssertEqual(reloaded.fontSize, 14.5, accuracy: 0.01)
        XCTAssertEqual(reloaded.backgroundOpacity, 0.82, accuracy: 0.01)
        XCTAssertFalse(reloaded.romanizeJapanese)
        XCTAssertFalse(reloaded.romanizeKorean)
        XCTAssertFalse(reloaded.romanizeChinese)
        XCTAssertTrue(reloaded.translateLyrics)
        XCTAssertEqual(reloaded.translationLanguage, .spanish)
        XCTAssertFalse(reloaded.lowCPUMode)
        XCTAssertFalse(reloaded.browserMusicEnabled)
        XCTAssertTrue(reloaded.browserYouTubeVideosEnabled)
        XCTAssertEqual(reloaded.audioSyncEngine, .lyricsAlignment)
        XCTAssertEqual(reloaded.vocalIsolationMode, .on)
        XCTAssertFalse(reloaded.showSyncBadge)
        XCTAssertEqual(reloaded.lyricsColorPreset, .electricCyan)
        XCTAssertEqual(reloaded.customLyricsColorHex, "#123456")
        XCTAssertTrue(reloaded.karaokeGlowEnabled)
        XCTAssertEqual(reloaded.barCornerRadius, 11.0, accuracy: 0.01)
        XCTAssertFalse(reloaded.showTrackTitle)
        XCTAssertFalse(reloaded.showElapsedTime)
    }

    func testVocalIsolationModePersistsNonDefaultValuesAndMigratesLegacyBool() {
        let (state, ud) = makeIsolatedState()

        XCTAssertEqual(state.vocalIsolationMode, .off)

        state.vocalIsolationMode = .automatic
        XCTAssertEqual(LyricsState(userDefaults: ud).vocalIsolationMode, .automatic)

        state.vocalIsolationMode = .on
        XCTAssertEqual(LyricsState(userDefaults: ud).vocalIsolationMode, .on)

        let legacyOnDefaults = InMemoryUserDefaults()
        legacyOnDefaults.set(true, forKey: "bartune.isolateVocals")
        XCTAssertEqual(LyricsState(userDefaults: legacyOnDefaults).vocalIsolationMode, .on)

        legacyOnDefaults.set("off", forKey: "bartune.vocalIsolationMode")
        XCTAssertEqual(LyricsState(userDefaults: legacyOnDefaults).vocalIsolationMode, .off)

        let legacyOffDefaults = InMemoryUserDefaults()
        legacyOffDefaults.set(false, forKey: "bartune.isolateVocals")
        XCTAssertEqual(LyricsState(userDefaults: legacyOffDefaults).vocalIsolationMode, .off)
    }

    func testIssue470OutroShowsIdleNoteAfterTheLastSungLine() {
        let (state, _) = makeIsolatedState()
        let yrc = """
        [252500,4100](252500,700,0)Relax, (253200,500,0)said (253700,500,0)the (254200,600,0)night (254800,700,0)man
        [257100,2900](257100,300,0)but (257400,300,0)you (257700,300,0)can (258000,500,0)never (258500,1500,0)leave
        [260090,1090](260090,1090,0)Producer : Bill Szymczyk
        [261180,1070](261180,1070,0)Lead Vocals : Don Henley
        [262250,32460](262250,32460,0)12- & 6-String Electric Guitars : Don Felder
        [294710,96570](294710,96570,0)12-String Acoustic Guitar : Glenn Frey
        [391280,30](391280,30,0)Electric Guitar, Bass, Drums & Percussion, Backing Vocals
        """
        let track = TrackInfo(
            id: "browser:www.youtube.com:dLl4PZtxia8",
            title: "Hotel California",
            artist: "Eagles",
            album: "",
            duration: 391.4,
            artworkURL: nil
        )
        state.setTrack(track, lyrics: YRCParser.parse(yrc))

        state.updatePlayback(isPlaying: true, position: 258.0)
        XCTAssertEqual(state.currentText, "but you can never leave")

        for position in [262.0, 270.0, 300.0, 390.0] {
            state.updatePlayback(isPlaying: true, position: position)
            XCTAssertEqual(state.currentText, "♪", "The outro at \(position) s shows the idle note")
        }
    }

    func testLongIntroShowsOverlayBeforeFirstLyricLine() {
        let (state, ud) = makeIsolatedState()

        let track = TrackInfo(
            id: "track:long-intro",
            title: "Long Intro",
            artist: "Artist",
            album: "",
            duration: 240,
            artworkURL: nil
        )
        state.setTrack(track, lyrics: [
            LyricLine(id: 0, timestamp: 30.0, duration: 4.0, text: "First sung line"),
        ])
        state.updatePlayback(isPlaying: true, position: 1.0)

        XCTAssertEqual(state.currentText, "♪")
        XCTAssertEqual(state.currentLineId, -1)
        XCTAssertNil(state.activeLine)
        XCTAssertTrue(state.shouldShowOverlay)

        state.updatePlayback(isPlaying: true, position: 30.2)
        XCTAssertEqual(state.currentText, "First sung line")
        XCTAssertEqual(state.currentLineId, 0)
        XCTAssertTrue(state.shouldShowOverlay)

        state.updatePlayback(isPlaying: false, position: 30.2)
        XCTAssertFalse(state.shouldShowOverlay)
    }

    private func romanizedText(of line: LyricLine, after before: [LyricLine] = [], set enable: (LyricsState) -> Void) -> String {
        let (state, _) = makeIsolatedState()
        enable(state)
        state.applyAudioSyncedLines(before + [line])
        state.updatePlayback(isPlaying: true, position: line.timestamp + 0.1)
        return state.currentText
    }

    private func syllableLine(_ text: String, _ tokens: [String]) -> LyricLine {
        LyricLine(id: 0, timestamp: 10.0, text: text, words: tokens.enumerated().map { index, token in
            WordTimestamp(timestamp: 10.0 + Double(index) * 0.2, duration: 0.2, text: token)
        })
    }

    func testRomajiKeepsALatinWordTimedBySyllableWhole() {
        let japanese = LyricLine(id: 0, timestamp: 2.0, text: "まだ消えない未来")
        var line = syllableLine("I'd sacrifice an angel", ["I'd ", "sa", "cri", "fice ", "an ", "an", "gel"])
        line = LyricLine(id: 1, timestamp: line.timestamp, text: line.text, words: line.words)
        let text = romanizedText(of: line, after: [japanese]) { $0.romanizeJapanese = true }
        XCTAssertEqual(text, "I'd sacrifice an angel")
    }

    func testKoreanRomanizationKeepsAWordTimedBySyllableWhole() {
        let line = syllableLine("사랑해 너를", ["사", "랑", "해 ", "너", "를"])
        let text = romanizedText(of: line) { $0.romanizeKorean = true }
        XCTAssertEqual(text.split(separator: " ").count, 2, text)
    }

    func testPinyinKeepsASpaceAfterEachCharacterTimedOnItsOwn() {
        let line = syllableLine("我爱你", ["我", "爱", "你"])
        let text = romanizedText(of: line) { $0.romanizeChinese = true }
        XCTAssertEqual(text.split(separator: " ").count, 3, text)
    }

    func testTrackOffsetsEvictionNeverRemovesJustSavedTrack() {
        let ud = InMemoryUserDefaults()

        var initialOffsets: [String: Double] = [:]
        for i in 0..<500 {
            initialOffsets["track:\(i)"] = 0.25
        }
        ud.set(initialOffsets, forKey: "bartune.trackOffsets")

        let state = LyricsState(userDefaults: ud)
        let newTrack = TrackInfo(id: "track:newest", title: "Newest", artist: "Artist", album: "", duration: 180, artworkURL: nil)
        state.setTrack(newTrack, lyrics: [])
        state.offsetSeconds = 0.5

        let persisted = ud.dictionary(forKey: "bartune.trackOffsets") as? [String: Double]
        XCTAssertEqual(persisted?["track:newest"], 0.5)
        XCTAssertEqual(persisted?.count, 500)
        XCTAssertEqual(LyricsState.evictionVictim(in: ["track:newest", "track:older"], excluding: "track:newest"), "track:older")
    }

    func testCursorLocalXDoesNotTriggerLyricsStateObjectWillChange() {
        let (state, ud) = makeIsolatedState()

        var stateChangedCount = 0
        let cancellable = state.objectWillChange.sink { _ in
            stateChangedCount += 1
        }
        defer { cancellable.cancel() }

        state.cursorLocalX = 42.0
        XCTAssertEqual(state.hoverState.cursorLocalX, 42.0)
        XCTAssertEqual(stateChangedCount, 0)
    }

    func testOverlayDisplayPreferenceAndHideInFullscreenPersist() {
        let ud = InMemoryUserDefaults()

        let state = LyricsState(userDefaults: ud)
        XCTAssertEqual(state.overlayDisplayPreference, .automatic)
        XCTAssertTrue(state.hideInFullscreen)

        state.overlayDisplayPreference = .primary
        state.hideInFullscreen = false

        let reloaded = LyricsState(userDefaults: ud)
        XCTAssertEqual(reloaded.overlayDisplayPreference, .primary)
        XCTAssertFalse(reloaded.hideInFullscreen)
    }

    func testHandlePlaybackUpdateDoesNotRewindActiveLineAcrossBoundaryUsingPastPollMidpoint() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BarTuneBoundarySnapTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (state, _) = makeIsolatedState()
        state.audioSyncEngine = .off
        state.lineTransitionStyle = .subtle
        state.lineTransitionDuration = 0.15
        state.lineTransitionStartsEarly = true

        let track = TrackInfo(id: "spotify:track:boundary-snap", title: "Track", artist: "Artist", album: "Album", duration: 180, artworkURL: nil)
        let lines = [
            LyricLine(id: 42, timestamp: 106.81, duration: 3.11, text: "Previous line"),
            LyricLine(id: 43, timestamp: 111.35, duration: 1.70, text: "Next line"),
        ]
        let lyricsCache = LyricsDiskCache(directory: tempDir.appendingPathComponent("lyrics", isDirectory: true), maxEntries: 10)
        lyricsCache.save(trackId: track.id, lines: lines, title: track.title, artist: track.artist)
        let fetcher = LyricsFetcher(diskCache: lyricsCache) { _ in throw URLError(.badURL) }
        let app = AppDelegate(
            state: state,
            lyricsFetcher: fetcher,
            lyricsRetryDelays: [.seconds(60)],
            audioSyncCache: AudioSyncedLyricsCache(directory: tempDir.appendingPathComponent("sync", isDirectory: true))
        )
        defer { app.stopPlaybackMonitoring() }

        let initialAnchor = PlaybackClock.now().addingTimeInterval(-0.24)
        app.handlePlaybackUpdate(PlaybackSnapshot(
            isRunning: true,
            isPlaying: true,
            track: track,
            position: 111.00,
            playbackRate: 1.0,
            sampledAt: initialAnchor
        ))
        await app.fetchTask?.value
        XCTAssertEqual(state.currentLineId, 43)

        let pollMidpoint1 = PlaybackClock.now().addingTimeInterval(-0.085)
        app.handlePlaybackUpdate(PlaybackSnapshot(
            isRunning: true,
            isPlaying: true,
            track: track,
            position: 111.15,
            playbackRate: 1.0,
            sampledAt: pollMidpoint1,
            roundTrip: 0.17
        ))

        XCTAssertEqual(state.playbackAnchorInstant, initialAnchor)
        XCTAssertEqual(
            state.currentLineId,
            43,
            "A poll sampled before a boundary must not snap the already-transitioned display line backwards"
        )

        app.handlePlaybackUpdate(PlaybackSnapshot(
            isRunning: true,
            isPlaying: true,
            track: track,
            position: 111.25,
            playbackRate: 1.0,
            sampledAt: PlaybackClock.now().addingTimeInterval(-0.08)
        ))
        let pollMidpoint2 = PlaybackClock.now().addingTimeInterval(-0.07)
        app.handlePlaybackUpdate(PlaybackSnapshot(
            isRunning: true,
            isPlaying: true,
            track: track,
            position: 111.15,
            playbackRate: 1.0,
            sampledAt: pollMidpoint2,
            roundTrip: 0.14
        ))

        XCTAssertEqual(state.playbackAnchorInstant, pollMidpoint2)
        XCTAssertEqual(state.currentLineId, 43)
    }
}
