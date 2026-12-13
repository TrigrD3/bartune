import AppKit
@testable import BarTune
import CoreGraphics
import SwiftUI
import XCTest

final class MenuBarPetSpritesTests: XCTestCase {
    private func rgbaBytes(from image: CGImage) throws -> [UInt8] {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    func testAllFiveCharactersAndSixPosesRenderCrisp18x16Sprites() throws {
        XCTAssertEqual(MenuBarPetCharacter.allCases, [.cat, .dog, .duck, .frog, .slime])
        XCTAssertEqual(MenuBarPetCharacter.allCases.map(\.title), ["Cat", "Dog", "Duck", "Frog", "Slime"])

        var characterSignatures = Set<Data>()
        for character in MenuBarPetCharacter.allCases {
            var poseSignatures = Set<Data>()
            for pose in MenuBarPetPose.allCases {
                let grid = MenuBarPetSprites.grid(for: character, pose: pose)
                XCTAssertEqual(grid.count, MenuBarPetSprites.pixelHeight, "\(character) \(pose)")
                XCTAssertTrue(grid.allSatisfy { $0.count == MenuBarPetSprites.pixelWidth }, "\(character) \(pose)")

                for isDark in [false, true] {
                    let image = try XCTUnwrap(
                        MenuBarPetSprites.renderImage(character: character, pose: pose, facingLeft: false, isDarkAppearance: isDark),
                        "\(character) \(pose) dark=\(isDark)"
                    )
                    XCTAssertEqual(image.width, MenuBarPetSprites.pixelWidth)
                    XCTAssertEqual(image.height, MenuBarPetSprites.pixelHeight)
                    let bytes = try rgbaBytes(from: image)
                    let opaqueCount = stride(from: 3, to: bytes.count, by: 4).filter { bytes[$0] > 0 }.count
                    XCTAssertGreaterThan(opaqueCount, 40, "\(character) \(pose) should be visible")
                    if isDark {
                        poseSignatures.insert(Data(bytes))
                    }
                }
            }
            XCTAssertEqual(poseSignatures.count, MenuBarPetPose.allCases.count, "\(character) poses should all be distinct")
            let walkImg = try XCTUnwrap(MenuBarPetSprites.renderImage(character: character, pose: .walkA, isDarkAppearance: true))
            try characterSignatures.insert(Data(rgbaBytes(from: walkImg)))
        }
        XCTAssertEqual(characterSignatures.count, MenuBarPetCharacter.allCases.count)
    }

    func testOutlineAdaptsToLightAndDarkAppearancesAndFlipMirrorsPixels() throws {
        let light = try XCTUnwrap(MenuBarPetSprites.renderImage(character: .duck, pose: .walkA, facingLeft: false, isDarkAppearance: false))
        let dark = try XCTUnwrap(MenuBarPetSprites.renderImage(character: .duck, pose: .walkA, facingLeft: false, isDarkAppearance: true))
        let flipped = try XCTUnwrap(MenuBarPetSprites.renderImage(character: .duck, pose: .walkA, facingLeft: true, isDarkAppearance: true))

        let lightBytes = try rgbaBytes(from: light)
        let darkBytes = try rgbaBytes(from: dark)
        let flippedBytes = try rgbaBytes(from: flipped)

        XCTAssertNotEqual(lightBytes, darkBytes)
        XCTAssertNotEqual(darkBytes, flippedBytes)

        // Verify exact horizontal mirror on every row.
        let w = MenuBarPetSprites.pixelWidth
        let h = MenuBarPetSprites.pixelHeight
        for y in 0..<h {
            for x in 0..<w {
                let leftOffset = (y * w + x) * 4
                let mirroredOffset = (y * w + (w - 1 - x)) * 4
                XCTAssertEqual(darkBytes[leftOffset..<(leftOffset + 4)], flippedBytes[mirroredOffset..<(mirroredOffset + 4)])
            }
        }
    }
}

final class MenuBarPetEngineTests: XCTestCase {
    private let nonNotchedTrack = MenuBarWalkTrack.make(
        screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
        auxiliaryTopLeftArea: nil,
        auxiliaryTopRightArea: nil
    )

    private let notchedTrack = MenuBarWalkTrack.make(
        screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
        auxiliaryTopLeftArea: CGRect(x: 0, y: 945, width: 650, height: 37),
        auxiliaryTopRightArea: CGRect(x: 862, y: 945, width: 650, height: 37)
    )

    func testTrackBuildsOneSegmentWithoutNotchAndTwoSegmentsAroundNotch() throws {
        XCTAssertEqual(nonNotchedTrack.segments.count, 1)
        XCTAssertEqual(nonNotchedTrack.windowFrame, CGRect(x: 0, y: 876, width: 1440, height: 24))
        let single = try XCTUnwrap(nonNotchedTrack.segments.first)
        XCTAssertEqual(single.minX, MenuBarWalkTrack.appleLogoInset)
        XCTAssertGreaterThan(single.maxX, 1300)

        XCTAssertEqual(notchedTrack.segments.count, 2)
        XCTAssertEqual(notchedTrack.windowFrame, CGRect(x: 0, y: 945, width: 1512, height: 37))
        let leftSeg = try XCTUnwrap(notchedTrack.segments.first)
        let rightSeg = try XCTUnwrap(notchedTrack.segments.dropFirst().first)
        XCTAssertLessThan(leftSeg.maxX, 650)
        XCTAssertGreaterThan(rightSeg.minX, 862)
        XCTAssertGreaterThan(rightSeg.maxX, 1400)

        let tinyNotch = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 600),
            visibleFrame: CGRect(x: 0, y: 0, width: 100, height: 570),
            auxiliaryTopLeftArea: CGRect(x: 0, y: 570, width: 20, height: 30),
            auxiliaryTopRightArea: CGRect(x: 80, y: 570, width: 20, height: 30)
        )
        XCTAssertEqual(tinyNotch.segments.count, 1)

        let preview = MenuBarWalkTrack.previewTrack(width: 240, height: 40, petWidth: 36)
        XCTAssertEqual(preview.segments, [MenuBarWalkSegment(minX: 10, maxX: 194)])
    }

    func testSleepsWhenPausedReduceMotionOrLiveAudioSilent() {
        var engine = MenuBarPetEngine()
        let paused = engine.advance(
            dt: 0.1,
            input: MenuBarPetInput(isPlaying: false, track: nonNotchedTrack)
        )
        XCTAssertEqual(paused.behavior, .sleeping)
        XCTAssertEqual(paused.pose, .sleep)
        XCTAssertEqual(paused.hopOffsetY, 0)
        XCTAssertEqual(paused.x, MenuBarWalkTrack.appleLogoInset)

        let reduced = engine.advance(
            dt: 0.1,
            input: MenuBarPetInput(
                isPlaying: true,
                levels: VisualizerLevels(bands: Array(repeating: 1, count: 8), loudness: 1, pulse: 1, beatPulse: 1, beatCount: 1),
                usesLiveAudio: true,
                reduceMotion: true,
                track: nonNotchedTrack
            )
        )
        XCTAssertEqual(reduced.behavior, .sleeping)
        XCTAssertEqual(reduced.pose, .sleep)

        // Wake up with live sound, then stay silent past silenceSleepDelay (1.5 s) -> sleeps again.
        let awake = engine.advance(
            dt: 0.1,
            input: MenuBarPetInput(
                isPlaying: true,
                levels: VisualizerLevels(bands: Array(repeating: 0.5, count: 8), loudness: 0.5, pulse: 0, beatPulse: 0, beatCount: 1),
                usesLiveAudio: true,
                track: nonNotchedTrack
            )
        )
        XCTAssertEqual(awake.behavior, .walking)

        var last = awake
        for _ in 0..<20 {
            last = engine.advance(
                dt: 0.1,
                input: MenuBarPetInput(isPlaying: true, usesLiveAudio: true, track: nonNotchedTrack)
            )
        }
        XCTAssertEqual(last.behavior, .sleeping)
        XCTAssertEqual(last.pose, .sleep)
    }

    func testAnimatedModeAlternatesWalkingAndJammingWithBeatParityAndHype() {
        var engine = MenuBarPetEngine()
        var seenWalkPoses = Set<MenuBarPetPose>()
        var seenJamPoses = Set<MenuBarPetPose>()
        var sawJamming = false
        var returnedToWalkingAfterJam = false

        for _ in 0..<220 {
            let state = engine.advance(
                dt: 0.05,
                input: MenuBarPetInput(isPlaying: true, track: nonNotchedTrack)
            )
            if state.behavior == .walking {
                seenWalkPoses.insert(state.pose)
                if sawJamming {
                    returnedToWalkingAfterJam = true
                }
            } else if state.behavior == .jamming {
                sawJamming = true
                seenJamPoses.insert(state.pose)
            }
        }

        XCTAssertTrue(seenWalkPoses.contains(.walkA))
        XCTAssertTrue(seenWalkPoses.contains(.walkB))
        XCTAssertTrue(sawJamming)
        XCTAssertTrue(returnedToWalkingAfterJam)
        XCTAssertTrue(seenJamPoses.contains(.beatLeft))
        XCTAssertTrue(seenJamPoses.contains(.beatRight))
        XCTAssertTrue(seenJamPoses.contains(.hype))
    }

    func testLiveAudioDrivesAlternatingBeatHitsAndHypeAtLowFPS() {
        var engine = MenuBarPetEngine()
        // Advance past walkPhaseDuration into jamming using moderate loudness.
        var beatCount: UInt32 = 0
        for step in 0..<85 {
            if step % 8 == 0 {
                beatCount += 1
            }
            let levels = VisualizerLevels(
                bands: Array(repeating: 0.3, count: 8),
                loudness: 0.3,
                pulse: 0,
                beatPulse: step % 8 == 0 ? 1 : 0.1,
                beatCount: beatCount
            )
            _ = engine.advance(
                dt: 1.0 / 15.0,
                input: MenuBarPetInput(isPlaying: true, levels: levels, usesLiveAudio: true, track: nonNotchedTrack)
            )
        }
        XCTAssertEqual(engine.behavior, .jamming)

        // Trigger two consecutive live beats at moderate energy -> alternating beatLeft & beatRight.
        beatCount += 1
        let beatA = engine.advance(
            dt: 1.0 / 15.0,
            input: MenuBarPetInput(
                isPlaying: true,
                levels: VisualizerLevels(bands: Array(repeating: 0.3, count: 8), loudness: 0.3, pulse: 0, beatPulse: 1, beatCount: beatCount),
                usesLiveAudio: true,
                track: nonNotchedTrack
            )
        )
        beatCount += 1
        let beatB = engine.advance(
            dt: 1.0 / 15.0,
            input: MenuBarPetInput(
                isPlaying: true,
                levels: VisualizerLevels(bands: Array(repeating: 0.3, count: 8), loudness: 0.3, pulse: 0, beatPulse: 1, beatCount: beatCount),
                usesLiveAudio: true,
                track: nonNotchedTrack
            )
        )
        XCTAssertEqual(Set([beatA.pose, beatB.pose]), Set([.beatLeft, .beatRight]))
        XCTAssertGreaterThan(beatA.hopOffsetY, 1.0)

        // Ramp energy high -> next beat hits hype pose with higher bounce.
        var hypeState = beatB
        for step in 0..<30 {
            if step == 29 {
                beatCount += 1
            }
            let loud = VisualizerLevels(
                bands: Array(repeating: 0.9, count: 8),
                loudness: 0.9,
                pulse: 1,
                beatPulse: step == 29 ? 1 : 0.1,
                beatCount: beatCount
            )
            hypeState = engine.advance(
                dt: 1.0 / 15.0,
                input: MenuBarPetInput(isPlaying: true, levels: loud, usesLiveAudio: true, track: nonNotchedTrack)
            )
        }
        XCTAssertEqual(hypeState.pose, .hype)
        XCTAssertGreaterThan(hypeState.hopOffsetY, 2.5)
    }

    func testRoamsFullNotchedMenuBarAcrossNotchAndBack() {
        let compactNotched = MenuBarWalkTrack(
            windowFrame: CGRect(x: 0, y: 945, width: 500, height: 37),
            segments: [
                MenuBarWalkSegment(minX: 40, maxX: 140),
                MenuBarWalkSegment(minX: 300, maxX: 400),
            ]
        )
        var engine = MenuBarPetEngine()
        var visitedLeft = false
        var visitedRight = false
        var sawNotchCrossing = false
        var sawFadeDuringCrossing = false
        var returnedToLeftFromRight = false

        for _ in 0..<600 {
            let state = engine.advance(
                dt: 0.05,
                input: MenuBarPetInput(isPlaying: true, track: compactNotched)
            )
            if state.behavior == .crossingNotch {
                sawNotchCrossing = true
                if state.opacity < 0.5 {
                    sawFadeDuringCrossing = true
                }
            }
            if engine.segmentIndex == 0 {
                visitedLeft = true
                if visitedRight {
                    returnedToLeftFromRight = true
                }
            } else if engine.segmentIndex == 1 {
                visitedRight = true
            }
        }

        XCTAssertTrue(visitedLeft)
        XCTAssertTrue(visitedRight)
        XCTAssertTrue(sawNotchCrossing)
        XCTAssertTrue(sawFadeDuringCrossing)
        XCTAssertTrue(returnedToLeftFromRight)
    }

    func testReversesAtNonNotchedEdgesAndRecoversIfScreenLosesNotchMidCrossing() {
        let narrow = MenuBarWalkTrack(
            windowFrame: CGRect(x: 0, y: 876, width: 120, height: 24),
            segments: [MenuBarWalkSegment(minX: 40, maxX: 90)]
        )
        var engine = MenuBarPetEngine()
        var sawRightward = false
        var sawLeftward = false
        for _ in 0..<120 {
            let state = engine.advance(
                dt: 0.05,
                input: MenuBarPetInput(isPlaying: true, track: narrow)
            )
            if state.facingLeft {
                sawLeftward = true
            } else {
                sawRightward = true
            }
        }
        XCTAssertTrue(sawRightward)
        XCTAssertTrue(sawLeftward)

        // Enter crossingNotch on a 2-segment track, then switch to 1-segment track -> recovers cleanly.
        let twoSeg = MenuBarWalkTrack(
            windowFrame: CGRect(x: 0, y: 945, width: 300, height: 37),
            segments: [
                MenuBarWalkSegment(minX: 40, maxX: 60),
                MenuBarWalkSegment(minX: 180, maxX: 220),
            ]
        )
        var notchEngine = MenuBarPetEngine()
        for _ in 0..<30 {
            _ = notchEngine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: twoSeg))
            if notchEngine.behavior == .crossingNotch { break }
        }
        XCTAssertEqual(notchEngine.behavior, .crossingNotch)
        let recovered = notchEngine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: narrow))
        XCTAssertEqual(recovered.behavior, .walking)
    }
}

@MainActor
final class MenuBarPetIntegrationTests: XCTestCase {
    private let spotify: Set<String> = ["com.spotify.client"]

    private func makeTestPanel(_ frame: NSRect) -> NSPanel {
        NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
    }

    func testLyricsStatePersistsMenuBarPetSettingsAndDefaultsSafely() {
        let ud = InMemoryUserDefaults()
        let initial = LyricsState(userDefaults: ud)
        XCTAssertFalse(initial.showMenuBarPet)
        XCTAssertEqual(initial.menuBarPetCharacter, .cat)

        initial.showMenuBarPet = true
        initial.menuBarPetCharacter = .frog

        let reloaded = LyricsState(userDefaults: ud)
        XCTAssertTrue(reloaded.showMenuBarPet)
        XCTAssertEqual(reloaded.menuBarPetCharacter, .frog)

        ud.set("invalid-character", forKey: "bartune.menuBarPetCharacter")
        XCTAssertEqual(LyricsState(userDefaults: ud).menuBarPetCharacter, .cat)
    }

    func testCaptureConditionsAllowStandalonePetInReactsToMusicWithoutPromptingInAnimated() {
        let standalonePet = VisualizerCaptureConditions(
            motion: .reactsToMusic,
            showsVisualizer: false,
            animates: false,
            showsPet: true,
            lyricsShown: false,
            isPlaying: true,
            reduceMotion: false,
            playerTargets: spotify
        )
        XCTAssertEqual(standalonePet.captureTargets, spotify)

        var animatedPet = standalonePet
        animatedPet.motion = .animated
        XCTAssertEqual(animatedPet.captureTargets, [])

        var pausedPet = standalonePet
        pausedPet.isPlaying = false
        XCTAssertEqual(pausedPet.captureTargets, [])

        var reducedPet = standalonePet
        reducedPet.reduceMotion = true
        XCTAssertEqual(reducedPet.captureTargets, [])
    }

    func testVisualizerAudioFeedSubscribesToShowMenuBarPet() async {
        let ud = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: ud)
        state.showEqualizer = false
        state.showMenuBarPet = false
        state.visualizerMotion = .reactsToMusic
        state.setTrack(TrackInfo(id: "spotify:track:pet", title: "T", artist: "A", album: "", duration: 180, artworkURL: nil), lyrics: [])
        state.updatePlayback(isPlaying: true, position: 1)

        let capture = StubPetCapture()
        let feed = VisualizerAudioFeed(state: state, capture: capture, reduceMotion: { false })
        feed.start()
        await feed.settled()
        XCTAssertTrue(capture.starts.isEmpty)

        state.showMenuBarPet = true
        await waitUntil { capture.starts == [self.spotify] }
        feed.stop()
        await feed.settled()
    }

    func testMenuBarPetHostViewAppliesNearestFilterAndAppearanceUpdates() {
        let view = MenuBarPetHostView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        XCTAssertEqual(view.spriteLayer.magnificationFilter, .nearest)
        XCTAssertEqual(view.spriteLayer.minificationFilter, .nearest)

        let track = MenuBarWalkTrack.previewTrack(width: 200, height: 24)
        view.isDarkAppearanceProvider = { true }
        let state = view.tick(
            dt: 0.1,
            input: MenuBarPetInput(isPlaying: true, track: track),
            character: .slime
        )
        XCTAssertEqual(view.currentCharacter, .slime)
        XCTAssertNotNil(view.spriteLayer.contents)
        XCTAssertEqual(view.lastRenderState, state)

        let darkContents = view.spriteLayer.contents as AnyObject?
        // Calling apply again with the exact same pose/appearance hits the sprite cache.
        view.apply(character: .slime, renderState: state, baselineY: 2)
        XCTAssertIdentical(darkContents, view.spriteLayer.contents as AnyObject?)

        view.isDarkAppearanceProvider = { false }
        view.viewDidChangeEffectiveAppearance()
        let lightContents = view.spriteLayer.contents as AnyObject?
        XCTAssertNotIdentical(darkContents, lightContents)
    }

    func testMenuBarPetWindowControllerManagesVisibilityTimerFullscreenAndResize() async throws {
        let ud = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: ud)
        state.showMenuBarPet = false
        state.menuBarPetCharacter = .dog
        state.updatePlayback(isPlaying: true, position: 1)

        var screenMetrics = MenuBarPetWindowController.PetScreenMetrics(
            frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 876)
        )
        var reduceMotion = false
        let workspaceCenter = NotificationCenter()
        let appCenter = NotificationCenter()

        let controller = MenuBarPetWindowController(
            state: state,
            panelFactory: { [self] in makeTestPanel($0) },
            screenMetricsProvider: { _ in screenMetrics },
            workspaceNotificationCenter: workspaceCenter,
            notificationCenter: appCenter,
            reduceMotionProvider: { reduceMotion }
        )

        let panel = try XCTUnwrap(controller.panel)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.isOpaque)
        XCTAssertEqual(panel.level, MenuBarPetWindowController.petWindowLevel)
        XCTAssertFalse(controller.isTimerRunning)

        // Enabling pet while playing starts timer and renders sprite.
        state.showMenuBarPet = true
        await waitUntil { controller.isTimerRunning }
        XCTAssertEqual(controller.hostView?.currentCharacter, .dog)

        // Stepping live animation reads from visualizerLevels when live.
        state.visualizerMotion = .reactsToMusic
        state.visualizerAudioStatus = .live
        state.visualizerLevels.append([VisualizerFrame(
            uptime: ProcessInfo.processInfo.systemUptime,
            levels: VisualizerLevels(bands: Array(repeating: 0.7, count: 8), loudness: 0.7, pulse: 1, beatPulse: 1, beatCount: 3),
            isAudible: true
        )])
        controller.stepAnimation(dt: 0.05)
        XCTAssertEqual(controller.hostView?.lastRenderState?.behavior, .walking)

        // Switching to a notched screen via notification updates currentTrack to 2 segments.
        screenMetrics = MenuBarPetWindowController.PetScreenMetrics(
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 945),
            auxiliaryTopLeftArea: NSRect(x: 0, y: 945, width: 650, height: 37),
            auxiliaryTopRightArea: NSRect(x: 862, y: 945, width: 650, height: 37)
        )
        appCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await waitUntil { controller.currentTrack.segments.count == 2 }

        // Reduce Motion stops timer and puts pet to sleep.
        reduceMotion = true
        workspaceCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        await waitUntil { !controller.isTimerRunning }
        XCTAssertEqual(controller.hostView?.lastRenderState?.pose, .sleep)

        // Restore motion, then simulate fullscreen (non-notched, zero menu bar height) -> hides pet.
        reduceMotion = false
        workspaceCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        await waitUntil { controller.isTimerRunning }

        screenMetrics = MenuBarPetWindowController.PetScreenMetrics(
            frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900)
        )
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { !controller.isTimerRunning }
        XCTAssertTrue(MenuBarPetWindowController.isFullscreenHidden(hideInFullscreen: true, screen: screenMetrics))
        XCTAssertFalse(MenuBarPetWindowController.isFullscreenHidden(hideInFullscreen: false, screen: screenMetrics))

        // Nil screen metrics uses safe fallback track.
        let fallback = MenuBarPetWindowController.computeTrack(screen: nil)
        XCTAssertEqual(fallback.segments.count, 1)

        controller.tearDown()
        XCTAssertFalse(controller.isTimerRunning)

        // After tearDown, screen notifications no longer reposition the track.
        screenMetrics = MenuBarPetWindowController.PetScreenMetrics(
            frame: NSRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: NSRect(x: 0, y: 0, width: 1920, height: 1056)
        )
        let beforeTearDownTrack = controller.currentTrack
        appCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await assertStaysTrue(for: .milliseconds(50)) { controller.currentTrack == beforeTearDownTrack }
    }

    func testMenuBarPetPreviewHostViewAnimatesAndTearsDownCleanly() throws {
        let store = VisualizerLevelStore()
        let host = MenuBarPetPreviewHostView(frame: NSRect(x: 0, y: 0, width: 280, height: 40))
        let animatedProps = MenuBarPetPreviewView(
            character: .duck,
            isAnimating: true,
            usesLiveAudio: false,
            liveLevels: store,
            outputLatency: 0,
            reduceMotion: false
        )
        host.update(animatedProps)
        XCTAssertTrue(host.isTimerRunning)
        let firstTimer = try XCTUnwrap(host.timer)

        // A second update while already animating reuses the existing timer instead of recreating it.
        host.update(animatedProps)
        XCTAssertIdentical(host.timer, firstTimer)
        host.layout()

        host.update(MenuBarPetPreviewView(
            character: .duck,
            isAnimating: true,
            usesLiveAudio: true,
            liveLevels: store,
            outputLatency: 0,
            reduceMotion: true
        ))
        XCTAssertFalse(host.isTimerRunning)

        host.update(animatedProps)
        XCTAssertTrue(host.isTimerRunning)
        host.tearDown()
        XCTAssertFalse(host.isTimerRunning)
    }

    func testSettingsCopyAndSectionHideSubRowsAndFooterWhenPetIsOff() {
        XCTAssertNil(MenuBarPetSettingsCopy.footer(showPet: false, showVisualizer: true, motion: .reactsToMusic))
        XCTAssertNil(MenuBarPetSettingsCopy.footer(showPet: false, showVisualizer: false, motion: .animated))
        XCTAssertEqual(
            MenuBarPetSettingsCopy.footer(showPet: true, showVisualizer: true, motion: .reactsToMusic),
            VisualizerMotion.reactsToMusic.footer
        )
        XCTAssertEqual(
            MenuBarPetSettingsCopy.footer(showPet: true, showVisualizer: false, motion: .animated),
            VisualizerMotion.animated.footer
        )
        let combinedAnimated = MenuBarPetSettingsCopy.footer(showPet: true, showVisualizer: true, motion: .animated)
        XCTAssertNotNil(combinedAnimated)
        XCTAssertNotEqual(combinedAnimated, VisualizerMotion.reactsToMusic.footer)
        XCTAssertEqual(SettingsAccessibility.menuBarPetPreviewLabel(character: .duck), "Preview of Duck menu bar pet")

        let ud = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: ud)
        state.showEqualizer = true
        state.showMenuBarPet = false

        func sectionHeight() -> CGFloat {
            NSHostingView(
                rootView: Form { MenuBarPetSettingsSection(state: state, isAppearanceSelected: true) }
                    .formStyle(.grouped)
                    .frame(width: 500)
            ).fittingSize.height
        }

        let offHeight = sectionHeight()
        state.showMenuBarPet = true
        let onWithVizHeight = sectionHeight()
        state.showEqualizer = false
        let onStandaloneHeight = sectionHeight()

        XCTAssertGreaterThan(onWithVizHeight, offHeight + 40)
        XCTAssertGreaterThan(onStandaloneHeight, onWithVizHeight + 10)
    }
}

@MainActor
private final class StubPetCapture: VisualizerCapturing {
    private(set) var starts: [Set<String>] = []

    func start(targetBundleIds: Set<String>, handlers _: VisualizerCaptureHandlers) {
        starts.append(targetBundleIds)
    }

    func stop() {}
}
