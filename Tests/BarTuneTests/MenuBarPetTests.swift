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

    func testTrackSubtractsBlockedLyricsOnNonNotchedAndNotchedScreensAndFiltersSlivers() throws {
        let petWidth = MenuBarWalkTrack.spriteSize.width
        let margin = MenuBarWalkTrack.blockedFrameMargin

        // Non-notched 1440x900 with standard left lyrics pill (38 ..< 604.8).
        let leftLyrics = CGRect(x: 38, y: 877, width: 566.8, height: 22)
        let nonNotchedBlocked = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            blockedFrames: [leftLyrics]
        )
        XCTAssertEqual(nonNotchedBlocked.segments.count, 1)
        let rightOnly = try XCTUnwrap(nonNotchedBlocked.segments.first)
        XCTAssertEqual(rightOnly.minX, leftLyrics.maxX + margin, accuracy: 0.001)
        XCTAssertEqual(rightOnly.maxX, 1440 - petWidth - MenuBarWalkTrack.trailingEdgeInset, accuracy: 0.001)

        // Middle blocked pill splits a non-notched bar into two walkable segments.
        let middleLyrics = CGRect(x: 400, y: 877, width: 300, height: 22)
        let splitTrack = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            blockedFrames: [middleLyrics]
        )
        XCTAssertEqual(splitTrack.segments.count, 2)
        let splitLeft = try XCTUnwrap(splitTrack.segments.first)
        let splitRight = try XCTUnwrap(splitTrack.segments.dropFirst().first)
        XCTAssertEqual(splitLeft.minX, MenuBarWalkTrack.appleLogoInset, accuracy: 0.001)
        XCTAssertEqual(splitLeft.maxX, middleLyrics.minX - margin - petWidth, accuracy: 0.001)
        XCTAssertEqual(splitRight.minX, middleLyrics.maxX + margin, accuracy: 0.001)

        // Sliver narrower than petWidth * 2 is dropped when a wider segment exists.
        // Left space is [38, 66 - 8 = 58] -> width 20 (fits petWidth=18, but < 36), right space is wide.
        let sliverLeftTrack = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            blockedFrames: [CGRect(x: 66, y: 877, width: 200, height: 22)]
        )
        XCTAssertEqual(sliverLeftTrack.segments.count, 1)
        let sliverOnly = try XCTUnwrap(sliverLeftTrack.segments.first)
        XCTAssertEqual(sliverOnly.minX, 266 + margin, accuracy: 0.001)

        // Sliver strictly narrower than petWidth is always dropped, while a single [petWidth, petWidth * 2) fallback survives.
        // Left space [38, 48] = 10 pt (< 18 -> dropped); right space [1404, 1428] = 24 pt (18 <= 24 < 36 -> fallback kept).
        let narrowFallbackTrack = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            blockedFrames: [CGRect(x: 56, y: 877, width: 1340, height: 22)]
        )
        XCTAssertEqual(narrowFallbackTrack.segments.count, 1)
        let narrowOnly = try XCTUnwrap(narrowFallbackTrack.segments.first)
        XCTAssertEqual(narrowOnly.minX, 1404, accuracy: 0.001)
        XCTAssertEqual(narrowOnly.maxX, 1428 - petWidth, accuracy: 0.001)

        // Zero walkable space when blocked frame covers the whole menu bar.
        let fullyBlocked = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            blockedFrames: [CGRect(x: 0, y: 876, width: 1440, height: 24)]
        )
        XCTAssertTrue(fullyBlocked.segments.isEmpty)

        // Empty or vertically non-overlapping (other display) blocked frames are ignored.
        let ignoredBlocked = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            blockedFrames: [
                .null,
                CGRect(x: 38, y: 877, width: 0, height: 22),
                CGRect(x: 38, y: 1200, width: 500, height: 22),
            ]
        )
        XCTAssertEqual(ignoredBlocked.segments, nonNotchedTrack.segments)

        // Notched display with full left-of-notch lyrics pill keeps only right-of-notch segment.
        let notchedFullLeft = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            auxiliaryTopLeftArea: CGRect(x: 0, y: 945, width: 650, height: 37),
            auxiliaryTopRightArea: CGRect(x: 862, y: 945, width: 650, height: 37),
            blockedFrames: [CGRect(x: 38, y: 947, width: 606, height: 33)]
        )
        XCTAssertEqual(notchedFullLeft.segments.count, 1)
        let notchedRightOnly = try XCTUnwrap(notchedFullLeft.segments.first)
        XCTAssertGreaterThan(notchedRightOnly.minX, 862)

        // Notched display with narrower lyrics pill keeps both the gap before the notch and right-of-notch.
        let notchedPartialLeft = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            auxiliaryTopLeftArea: CGRect(x: 0, y: 945, width: 650, height: 37),
            auxiliaryTopRightArea: CGRect(x: 862, y: 945, width: 650, height: 37),
            blockedFrames: [CGRect(x: 38, y: 947, width: 260, height: 33)]
        )
        XCTAssertEqual(notchedPartialLeft.segments.count, 2)
        let notchedGap = try XCTUnwrap(notchedPartialLeft.segments.first)
        let notchedRight = try XCTUnwrap(notchedPartialLeft.segments.dropFirst().first)
        XCTAssertEqual(notchedGap.minX, 298 + margin, accuracy: 0.001)
        XCTAssertLessThan(notchedGap.maxX, 650)
        XCTAssertGreaterThan(notchedRight.minX, 862)

        // Secondary monitor with non-zero screenFrame.minX maps screen coords into local window coords.
        let secondaryBlocked = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 1440, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 1440, y: 0, width: 1440, height: 876),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            blockedFrames: [CGRect(x: 1478, y: 877, width: 560, height: 22)]
        )
        XCTAssertEqual(secondaryBlocked.segments.count, 1)
        let secondaryOnly = try XCTUnwrap(secondaryBlocked.segments.first)
        XCTAssertEqual(secondaryOnly.minX, 38 + 560 + margin, accuracy: 0.001)
    }

    func testMultiHundredTickSimulationNeverOverlapsBlockedLyricsAcrossTurnsAndHops() {
        let petWidth = MenuBarWalkTrack.spriteSize.width
        let margin = MenuBarWalkTrack.blockedFrameMargin

        // Single right-hand segment beside left lyrics pill.
        let leftLyrics = CGRect(x: 38, y: 877, width: 566, height: 22)
        let rightTrack = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            blockedFrames: [leftLyrics]
        )
        var engine = MenuBarPetEngine()
        var sawRightward = false
        var sawLeftward = false
        var bouncedOffLyricsBoundary = false
        for _ in 0..<2400 {
            let state = engine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: rightTrack))
            let petMinX = state.x
            let petMaxX = state.x + petWidth
            XCTAssertTrue(
                petMaxX <= leftLyrics.minX - margin + 0.001 || petMinX >= leftLyrics.maxX + margin - 0.001,
                "Pet [\(petMinX), \(petMaxX)] overlapped blocked lyrics [\(leftLyrics.minX), \(leftLyrics.maxX)]"
            )
            if state.facingLeft {
                sawLeftward = true
            } else {
                sawRightward = true
                if sawLeftward {
                    bouncedOffLyricsBoundary = true
                }
            }
        }
        XCTAssertTrue(sawRightward)
        XCTAssertTrue(sawLeftward)
        XCTAssertTrue(bouncedOffLyricsBoundary)

        // Two segments separated by a blocked lyrics pill in the middle: hops never enter the blocked range.
        let centerLyrics = CGRect(x: 200, y: 877, width: 220, height: 22)
        let splitTrack = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 640, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 640, height: 876),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            blockedFrames: [centerLyrics]
        )
        XCTAssertEqual(splitTrack.segments.count, 2)
        var hopEngine = MenuBarPetEngine()
        var visitedLeft = false
        var visitedRight = false
        for _ in 0..<600 {
            let state = hopEngine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: splitTrack))
            let petMinX = state.x
            let petMaxX = state.x + petWidth
            XCTAssertTrue(
                petMaxX <= centerLyrics.minX - margin + 0.001 || petMinX >= centerLyrics.maxX + margin - 0.001,
                "Hopping pet [\(petMinX), \(petMaxX)] overlapped blocked lyrics [\(centerLyrics.minX), \(centerLyrics.maxX)]"
            )
            if hopEngine.segmentIndex == 0 { visitedLeft = true }
            if hopEngine.segmentIndex == 1 { visitedRight = true }
        }
        XCTAssertTrue(visitedLeft)
        XCTAssertTrue(visitedRight)
    }

    func testDynamicRelocationWhenLyricsAppearWidenHideAndWhenNoSpaceRemains() {
        let petWidth = MenuBarWalkTrack.spriteSize.width
        let margin = MenuBarWalkTrack.blockedFrameMargin

        // Walk pet into the left region while lyrics are hidden.
        var engine = MenuBarPetEngine()
        for _ in 0..<40 {
            _ = engine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: nonNotchedTrack))
        }
        XCTAssertLessThan(engine.x, 300)

        // Lyrics appear over the pet -> immediate relocation clear of the lyrics pill on dt = 0.
        let leftLyrics = CGRect(x: 38, y: 877, width: 566, height: 22)
        let blockedTrack = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            blockedFrames: [leftLyrics]
        )
        let relocated = engine.advance(dt: 0, input: MenuBarPetInput(isPlaying: true, track: blockedTrack))
        XCTAssertGreaterThanOrEqual(relocated.x, leftLyrics.maxX + margin - 0.001)

        // Lyrics widen further while paused/sleeping -> sleeping pet still relocates clear of lyrics.
        let widerLyrics = CGRect(x: 38, y: 877, width: 760, height: 22)
        let widerBlockedTrack = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            blockedFrames: [widerLyrics]
        )
        let sleepingRelocated = engine.advance(dt: 0, input: MenuBarPetInput(isPlaying: false, track: widerBlockedTrack))
        XCTAssertEqual(sleepingRelocated.behavior, .sleeping)
        XCTAssertGreaterThanOrEqual(sleepingRelocated.x, widerLyrics.maxX + margin - 0.001)

        // Nearest-segment selection when lyrics split a bar around the pet's current X.
        var splitEngine = MenuBarPetEngine()
        let singleNearRight = MenuBarWalkTrack(
            windowFrame: CGRect(x: 0, y: 876, width: 1440, height: 24),
            segments: [MenuBarWalkSegment(minX: 590, maxX: 610)]
        )
        _ = splitEngine.advance(dt: 0, input: MenuBarPetInput(isPlaying: true, track: singleNearRight))
        XCTAssertEqual(splitEngine.x, 590, accuracy: 0.001)

        let splitAroundPet = MenuBarWalkTrack(
            windowFrame: CGRect(x: 0, y: 876, width: 1440, height: 24),
            segments: [
                MenuBarWalkSegment(minX: 38, maxX: 250),
                MenuBarWalkSegment(minX: 660, maxX: 1410),
            ]
        )
        let nearest = splitEngine.advance(dt: 0, input: MenuBarPetInput(isPlaying: true, track: splitAroundPet))
        XCTAssertEqual(splitEngine.segmentIndex, 1)
        XCTAssertEqual(nearest.x, 660, accuracy: 0.001)

        // Pet already inside the second segment stays put without jumping when a split occurs to its left.
        var stayEngine = MenuBarPetEngine()
        _ = stayEngine.advance(
            dt: 0,
            input: MenuBarPetInput(
                isPlaying: true,
                track: MenuBarWalkTrack(
                    windowFrame: CGRect(x: 0, y: 876, width: 1440, height: 24),
                    segments: [MenuBarWalkSegment(minX: 900, maxX: 1410)]
                )
            )
        )
        let stayed = stayEngine.advance(dt: 0, input: MenuBarPetInput(isPlaying: true, track: splitAroundPet))
        XCTAssertEqual(stayEngine.segmentIndex, 1)
        XCTAssertEqual(stayed.x, 900, accuracy: 0.001)

        // Mid-crossing recovery when the destination segment vanishes due to newly appeared lyrics.
        let twoSeg = MenuBarWalkTrack(
            windowFrame: CGRect(x: 0, y: 945, width: 600, height: 37),
            segments: [
                MenuBarWalkSegment(minX: 40, maxX: 60),
                MenuBarWalkSegment(minX: 300, maxX: 500),
            ]
        )
        var crossingEngine = MenuBarPetEngine()
        for _ in 0..<30 {
            _ = crossingEngine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: twoSeg))
            if crossingEngine.behavior == .crossingNotch { break }
        }
        XCTAssertEqual(crossingEngine.behavior, .crossingNotch)
        let rightOnlyTrack = MenuBarWalkTrack(
            windowFrame: CGRect(x: 0, y: 945, width: 600, height: 37),
            segments: [MenuBarWalkSegment(minX: 300, maxX: 500)]
        )
        let recovered = crossingEngine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: rightOnlyTrack))
        XCTAssertEqual(recovered.behavior, .walking)
        XCTAssertGreaterThanOrEqual(recovered.x, 300)

        // Zero walkable space hides pet cleanly (opacity 0, sleeping) and recovers when space returns.
        let emptyTrack = MenuBarWalkTrack(
            windowFrame: CGRect(x: 0, y: 876, width: 1440, height: 24),
            segments: []
        )
        let hidden = engine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: emptyTrack))
        XCTAssertEqual(hidden.opacity, 0)
        XCTAssertEqual(hidden.behavior, .sleeping)

        // Restoring full track when lyrics hide allows walking back into the left region.
        let restored = engine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: nonNotchedTrack))
        XCTAssertEqual(restored.opacity, 1)
        XCTAssertEqual(restored.behavior, .walking)
        XCTAssertGreaterThanOrEqual(restored.x + petWidth, MenuBarWalkTrack.appleLogoInset + petWidth)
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

    func testMenuBarPetWindowControllerAvoidsLiveOverlayShowHideMoveAndZeroSpace() async throws {
        let ud = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: ud)
        state.isEnabled = true
        state.showMenuBarPet = true
        state.setTrack(
            TrackInfo(id: "spotify:track:avoid", title: "Avoid", artist: "Artist", album: "", duration: 180, artworkURL: nil),
            lyrics: [LyricLine(id: 0, timestamp: 0, text: "First lyric line")]
        )
        state.updatePlayback(isPlaying: true, position: 1)

        var screenFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        var visibleFrame = NSRect(x: 0, y: 0, width: 1440, height: 876)
        var screenQueryCount = 0

        let overlay = OverlayWindowController(
            state: state,
            panelFactory: { [self] in makeTestPanel($0) },
            screenMetricsProvider: { _ in
                OverlayWindowController.OverlayScreenMetrics(frame: screenFrame, visibleFrame: visibleFrame)
            },
            mouseLocationProvider: { .zero },
            workspaceNotificationCenter: NotificationCenter(),
            menuNotificationCenter: NotificationCenter()
        )
        let initialOverlayFrame = try XCTUnwrap(overlay.visibleOverlayFrame)

        let pet = MenuBarPetWindowController(
            state: state,
            overlayController: overlay,
            panelFactory: { [self] in makeTestPanel($0) },
            screenMetricsProvider: { _ in
                screenQueryCount += 1
                return MenuBarPetWindowController.PetScreenMetrics(frame: screenFrame, visibleFrame: visibleFrame)
            },
            workspaceNotificationCenter: NotificationCenter(),
            notificationCenter: NotificationCenter(),
            reduceMotionProvider: { false }
        )

        // Starts immediately clear of the visible lyrics pill.
        XCTAssertEqual(pet.blockedLyricsFrame, initialOverlayFrame)
        let blockedMinX = try XCTUnwrap(pet.currentTrack.segments.first?.minX)
        XCTAssertEqual(blockedMinX, initialOverlayFrame.maxX + MenuBarWalkTrack.blockedFrameMargin, accuracy: 0.001)
        let initialPetX = try XCTUnwrap(pet.hostView?.lastRenderState?.x)
        XCTAssertGreaterThanOrEqual(initialPetX, blockedMinX - 0.001)
        XCTAssertTrue(pet.isTimerRunning)

        // Updating with the identical blocked frame is a no-op (zero redundant screen lookups).
        let queriesBeforeNoOp = screenQueryCount
        pet.updateBlockedLyricsFrame(initialOverlayFrame)
        XCTAssertEqual(screenQueryCount, queriesBeforeNoOp)

        // OverlayWindowController deduplicates redundant frame publications when nothing changed.
        var overlayPublishCount = 0
        let existingCallback = overlay.onVisibleOverlayFrameChange
        overlay.onVisibleOverlayFrameChange = { frame in
            overlayPublishCount += 1
            existingCallback?(frame)
        }
        overlay.refreshVisibility()
        XCTAssertEqual(overlayPublishCount, 0)

        // Turning Show Lyrics OFF frees the full menu bar.
        state.isEnabled = false
        await waitUntil { pet.blockedLyricsFrame == nil }
        XCTAssertEqual(pet.currentTrack.segments.first?.minX ?? -1, MenuBarWalkTrack.appleLogoInset, accuracy: 0.001)

        // Turning Show Lyrics ON immediately moves the pet clear of the lyrics pill again.
        state.isEnabled = true
        await waitUntil { pet.blockedLyricsFrame == initialOverlayFrame }
        let relocatedX = try XCTUnwrap(pet.hostView?.lastRenderState?.x)
        XCTAssertGreaterThanOrEqual(relocatedX, initialOverlayFrame.maxX + MenuBarWalkTrack.blockedFrameMargin - 0.001)

        // Resizing the display updates overlay bounds and propagates dynamically to the pet controller.
        screenFrame = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        visibleFrame = NSRect(x: 0, y: 0, width: 1920, height: 1056)
        overlay.repositionPanel()
        let resizedOverlayFrame = try XCTUnwrap(overlay.visibleOverlayFrame)
        XCTAssertNotEqual(resizedOverlayFrame, initialOverlayFrame)
        XCTAssertEqual(pet.blockedLyricsFrame, resizedOverlayFrame)
        XCTAssertEqual(
            pet.currentTrack.segments.first?.minX ?? -1,
            resizedOverlayFrame.maxX + MenuBarWalkTrack.blockedFrameMargin,
            accuracy: 0.001
        )

        // Zero walkable space hides the pet and stops its timer instead of overlapping lyrics.
        pet.updateBlockedLyricsFrame(NSRect(x: 0, y: 1056, width: 1920, height: 24))
        XCTAssertTrue(pet.currentTrack.segments.isEmpty)
        XCTAssertFalse(pet.isTimerRunning)
        XCTAssertFalse(MenuBarPetWindowController.shouldDisplayPet(showMenuBarPet: true, isHiddenByFullscreen: false, hasWalkableSpace: false))

        // Clearing the full-bar block restores visibility and timer.
        pet.updateBlockedLyricsFrame(nil)
        XCTAssertFalse(pet.currentTrack.segments.isEmpty)
        XCTAssertTrue(pet.isTimerRunning)

        // Tearing down detaches from overlay callbacks.
        pet.tearDown()
        state.isEnabled = false
        await assertStaysTrue(for: .milliseconds(50)) { pet.blockedLyricsFrame == nil }
        state.isEnabled = true
        await assertStaysTrue(for: .milliseconds(50)) { pet.blockedLyricsFrame == nil }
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
