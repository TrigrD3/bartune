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

    func testAllFiveCharactersAndNinePosesRenderCrisp18x16Sprites() throws {
        XCTAssertEqual(MenuBarPetCharacter.allCases, [.cat, .dog, .duck, .frog, .slime])
        XCTAssertEqual(MenuBarPetPose.allCases.count, 9)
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

    func testParticleIconsRenderCrisp6x6InDistinctShapes() throws {
        var shapes = Set<Data>()
        for kind in MenuBarPetParticleKind.allCases {
            let grid = MenuBarPetSprites.particleGrid(for: kind)
            XCTAssertEqual(grid.count, MenuBarPetSprites.particlePixelSize)
            XCTAssertTrue(grid.allSatisfy { $0.count == MenuBarPetSprites.particlePixelSize })
            let image = try XCTUnwrap(MenuBarPetSprites.renderParticleImage(kind: kind, character: .frog, isDarkAppearance: true))
            XCTAssertEqual(image.width, 6)
            XCTAssertEqual(image.height, 6)
            let bytes = try rgbaBytes(from: image)
            XCTAssertGreaterThan(stride(from: 3, to: bytes.count, by: 4).filter { bytes[$0] > 0 }.count, 5, "\(kind)")
            shapes.insert(Data(bytes))
        }
        XCTAssertEqual(shapes.count, MenuBarPetParticleKind.allCases.count)

        for kind in [MenuBarPetParticleKind.sleepZ, .dust] {
            let light = try rgbaBytes(from: XCTUnwrap(MenuBarPetSprites.renderParticleImage(kind: kind, character: .cat, isDarkAppearance: false)))
            let dark = try rgbaBytes(from: XCTUnwrap(MenuBarPetSprites.renderParticleImage(kind: kind, character: .cat, isDarkAppearance: true)))
            XCTAssertNotEqual(light, dark, "\(kind)")
        }
        let catNote = try rgbaBytes(from: XCTUnwrap(MenuBarPetSprites.renderParticleImage(kind: .doubleNote, character: .cat)))
        let slimeNote = try rgbaBytes(from: XCTUnwrap(MenuBarPetSprites.renderParticleImage(kind: .doubleNote, character: .slime)))
        XCTAssertNotEqual(catNote, slimeNote)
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

        let awake = engine.advance(
            dt: 0.1,
            input: MenuBarPetInput(
                isPlaying: true,
                levels: VisualizerLevels(bands: Array(repeating: 0.5, count: 8), loudness: 0.5, pulse: 0, beatPulse: 0, beatCount: 1),
                usesLiveAudio: true,
                track: nonNotchedTrack
            )
        )
        XCTAssertEqual(awake.behavior, .wakingUp)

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

    private func song(at seconds: Double, dropAt: Double = 6) -> VisualizerLevels {
        let beatCount = UInt32(seconds * 2)
        let loudness: Float = seconds < dropAt ? 0.15 : 0.9
        return VisualizerLevels(
            bands: Array(repeating: loudness, count: 8),
            loudness: loudness,
            pulse: 0,
            beatPulse: 0,
            beatCount: beatCount
        )
    }

    private func record(
        seconds: Double,
        dt: Double,
        engine: inout MenuBarPetEngine,
        input: (Double) -> MenuBarPetInput
    ) -> [MenuBarPetRenderState] {
        var states: [MenuBarPetRenderState] = []
        var time = 0.0
        while time < seconds {
            time += dt
            states.append(engine.advance(dt: dt, input: input(time)))
        }
        return states
    }

    func testAnimatedPhraseCyclesThroughChillJamSprintAndDropTricks() {
        var engine = MenuBarPetEngine()
        let states = record(seconds: 60, dt: 1.0 / 30.0, engine: &engine) { _ in
            MenuBarPetInput(isPlaying: true, track: self.nonNotchedTrack, character: .cat)
        }
        let behaviors = Set(states.map(\.behavior))
        XCTAssertEqual(behaviors, [.wakingUp, .walking, .sprinting, .jamming, .trick, .chilling])
        XCTAssertEqual(states.first?.behavior, .wakingUp)

        let jamPoses = Set(states.filter { $0.behavior == .jamming }.map(\.pose))
        XCTAssertTrue(jamPoses.isSuperset(of: [.beatLeft, .beatRight, .hype]))
        XCTAssertTrue(Set(states.filter { $0.behavior == .walking }.map(\.pose)).isSuperset(of: [.walkA, .walkB, .blink]))
        XCTAssertTrue(Set(states.filter { $0.behavior == .sprinting }.map(\.pose)).contains(.dash))
        XCTAssertTrue(Set(states.filter { $0.behavior == .chilling }.map(\.pose)).isSuperset(of: [.blink, .walkA]))

        let jamTilts = states.filter { $0.behavior == .jamming }.map(\.rotationZ)
        XCTAssertGreaterThan(jamTilts.max() ?? 0, 0.1)
        XCTAssertLessThan(jamTilts.min() ?? 0, -0.1)
        let tricks = states.filter { $0.behavior == .trick }
        XCTAssertGreaterThan(tricks.map { abs($0.rotationZ) }.max() ?? 0, .pi)
        XCTAssertLessThan(tricks.first?.scaleY ?? 1, 0.9)
        XCTAssertGreaterThan(tricks.map(\.hopOffsetY).max() ?? 0, 3)
        XCTAssertGreaterThan(states.filter { $0.behavior == .jamming }.map(\.scaleX).max() ?? 0, 1.15)
        XCTAssertTrue(states.contains { state in
            state.behavior == .jamming && (0..<3).contains { state.particles[$0]?.kind == .sparkle && (state.particles[$0]?.age ?? 1) < 0.04 }
        })
        let sprintStarts = zip(states, states.dropFirst()).enumerated()
            .filter { $1.0.behavior != .sprinting && $1.1.behavior == .sprinting }
            .map { Double($0.offset) / 30 }
        XCTAssertGreaterThan(sprintStarts.count, 1)
        XCTAssertTrue(zip(sprintStarts, sprintStarts.dropFirst()).allSatisfy { $1 - $0 >= 6 }, "\(sprintStarts)")
        XCTAssertEqual(Set(states.filter { $0.behavior == .chilling }.map(\.facingLeft)), [false, true])

        let sprintLean = states.filter { $0.behavior == .sprinting }.map { abs($0.rotationZ) }.max() ?? 0
        XCTAssertGreaterThan(sprintLean, 0.15)
        let kinds = Set(states.flatMap { state in (0..<3).compactMap { state.particles[$0]?.kind } })
        XCTAssertEqual(kinds, [.note, .doubleNote, .sparkle, .dust])
    }

    func testLiveDropTriggersOneTrickThenCooldownAndQuietVerseChills() {
        var engine = MenuBarPetEngine()
        let states = record(seconds: 8, dt: 1.0 / 15.0, engine: &engine) { time in
            MenuBarPetInput(isPlaying: true, levels: self.song(at: time), usesLiveAudio: true, track: self.nonNotchedTrack)
        }
        let verse = states.prefix(Int(6 * 15) - 1)
        XCTAssertTrue(verse.contains { $0.behavior == .chilling }, "quiet verse should chill")
        XCTAssertFalse(verse.contains { $0.behavior == .trick || $0.behavior == .sprinting })

        let afterDrop = Array(states.suffix(from: 6 * 15))
        let trickStart = afterDrop.firstIndex { $0.behavior == .trick }
        XCTAssertNotNil(trickStart)
        XCTAssertLessThan(trickStart ?? .max, 9)
        let trickEnd = afterDrop.lastIndex { $0.behavior == .trick } ?? 0
        XCTAssertLessThan(trickEnd - (trickStart ?? 0), 12)
        XCTAssertFalse(afterDrop.suffix(from: trickEnd + 1).contains { $0.behavior == .trick })
        XCTAssertEqual(engine.trickStyle, .flip)
    }

    func testBassKickCountsAsBeatOnlyClearOfTheLastBeat() {
        var engine = MenuBarPetEngine()
        func levels(pulse: Float) -> VisualizerLevels {
            VisualizerLevels(bands: Array(repeating: 0.5, count: 8), loudness: 0.5, pulse: pulse, beatPulse: 0, beatCount: 7)
        }
        let input = { (pulse: Float) in
            MenuBarPetInput(isPlaying: true, levels: levels(pulse: pulse), usesLiveAudio: true, track: self.nonNotchedTrack)
        }
        _ = engine.advance(dt: 0.05, input: input(0))
        let start = engine.beatCountTotal
        _ = engine.advance(dt: 0.3, input: input(0.9))
        XCTAssertEqual(engine.beatCountTotal, start + 1)
        _ = engine.advance(dt: 0.05, input: input(0.9))
        XCTAssertEqual(engine.beatCountTotal, start + 1, "a held pulse is one kick")
        _ = engine.advance(dt: 0.05, input: input(0.2))
        _ = engine.advance(dt: 0.05, input: input(0.95))
        XCTAssertEqual(engine.beatCountTotal, start + 1, "a kick inside minBeatSpacing is ignored")
        _ = engine.advance(dt: 0.2, input: input(0.2))
        _ = engine.advance(dt: 0.05, input: input(0.95))
        XCTAssertEqual(engine.beatCountTotal, start + 2)
    }

    func testPausingMidTrickFreezesACleanSleepAndPlayWakesWithAPerkHop() {
        var engine = MenuBarPetEngine()
        var time = 0.0
        var state = engine.advance(dt: 0, input: MenuBarPetInput(isPlaying: true, track: nonNotchedTrack))
        while state.behavior != .trick || abs(state.rotationZ) < 0.5 {
            time += 1.0 / 30.0
            state = engine.advance(dt: 1.0 / 30.0, input: MenuBarPetInput(isPlaying: true, track: nonNotchedTrack))
            XCTAssertLessThan(time, 40, "Animated mode should flip within one phrase")
            if time >= 40 { return }
        }
        XCTAssertGreaterThan(engine.particles.activeCount, 0)

        let paused = engine.advance(dt: 0, input: MenuBarPetInput(isPlaying: false, track: nonNotchedTrack))
        XCTAssertEqual(paused.behavior, .sleeping)
        XCTAssertEqual(paused.pose, .sleep)
        XCTAssertEqual(paused.rotationZ, 0)
        XCTAssertEqual(paused.scaleX, 1)
        XCTAssertEqual(paused.scaleY, 1)
        XCTAssertEqual(paused.hopOffsetY, 0)
        XCTAssertEqual(paused.particles.activeCount, 0)

        let woke = engine.advance(dt: 0, input: MenuBarPetInput(isPlaying: true, track: nonNotchedTrack))
        XCTAssertEqual(woke.behavior, .wakingUp)
        XCTAssertEqual(woke.pose, .blink)
        XCTAssertEqual(woke.particles[0]?.kind, .sparkle)
        let wakeStates = record(seconds: 0.5, dt: 1.0 / 30.0, engine: &engine) { _ in
            MenuBarPetInput(isPlaying: true, track: self.nonNotchedTrack)
        }
        XCTAssertTrue(wakeStates.contains { $0.pose == .air && $0.hopOffsetY > 2 })
        XCTAssertEqual(wakeStates.last?.behavior, .walking)
    }

    func testLiveSilenceSnoresWithRisingZButPauseAndReduceMotionStayStill() {
        var engine = MenuBarPetEngine()
        let silent = MenuBarPetInput(isPlaying: true, usesLiveAudio: true, track: nonNotchedTrack, character: .duck)
        let states = record(seconds: 5, dt: 1.0 / 15.0, engine: &engine) { _ in silent }
        XCTAssertEqual(states.last?.behavior, .sleeping)
        let zs = states.compactMap { state in (0..<3).compactMap { state.particles[$0] }.first { $0.kind == .sleepZ } }
        XCTAssertGreaterThan(zs.count, 10)
        XCTAssertGreaterThan(zs.last?.y ?? 0, zs.first?.y ?? 0, "z floats up")

        let paused = engine.advance(dt: 1.0 / 15.0, input: MenuBarPetInput(isPlaying: false, track: nonNotchedTrack))
        XCTAssertEqual(paused.particles.activeCount, 0)
        var still = engine
        let pausedAgain = record(seconds: 3, dt: 1.0 / 15.0, engine: &still) { _ in
            MenuBarPetInput(isPlaying: false, track: self.nonNotchedTrack)
        }
        XCTAssertTrue(pausedAgain.allSatisfy { $0.particles.activeCount == 0 })
        let reduced = record(seconds: 3, dt: 1.0 / 15.0, engine: &engine) { _ in
            MenuBarPetInput(isPlaying: true, reduceMotion: true, track: self.nonNotchedTrack)
        }
        XCTAssertTrue(reduced.allSatisfy { $0.particles.activeCount == 0 && $0.pose == .sleep })
    }

    func testCharactersMoveDifferently() {
        func run(_ character: MenuBarPetCharacter) -> [MenuBarPetRenderState] {
            var engine = MenuBarPetEngine()
            return record(seconds: 40, dt: 1.0 / 30.0, engine: &engine) { _ in
                MenuBarPetInput(isPlaying: true, track: self.notchedTrack, character: character, baselineY: 5.25)
            }
        }
        let cat = run(.cat)
        let frog = run(.frog)
        let slime = run(.slime)
        let duck = run(.duck)
        let dog = run(.dog)
        func peakWalkHop(_ states: [MenuBarPetRenderState]) -> CGFloat {
            states.filter { $0.behavior == .walking }.map(\.hopOffsetY).max() ?? 0
        }
        XCTAssertGreaterThan(peakWalkHop(frog), peakWalkHop(cat) + 1)
        XCTAssertGreaterThan(slime.map(\.scaleX).max() ?? 0, (cat.map(\.scaleX).max() ?? 0) + 0.05)
        let duckSway = duck.filter { $0.behavior == .sprinting }.map(\.rotationZ)
        XCTAssertGreaterThan((duckSway.max() ?? 0) - (duckSway.min() ?? 0), 0.3)
        XCTAssertTrue(duck.contains { $0.behavior == .trick && $0.pose == .hype }, "duck hovers with flapping wings")
        XCTAssertTrue(dog.contains { $0.behavior == .trick && $0.pose == .hype && $0.rotationZ == 0 }, "dog star-jumps")
        func firstFlipDirection(_ states: [MenuBarPetRenderState]) -> CGFloat {
            let state = states.first { $0.behavior == .trick && abs($0.rotationZ) > 1 }
            return (state?.rotationZ ?? 0) * ((state?.facingLeft ?? false) ? -1 : 1)
        }
        XCTAssertGreaterThan(firstFlipDirection(cat), 0)
        XCTAssertLessThan(firstFlipDirection(slime), 0)
        func sprintSpeed(_ states: [MenuBarPetRenderState]) -> CGFloat {
            zip(states, states.dropFirst())
                .filter { $0.behavior == .sprinting && $1.behavior == .sprinting && $0.facingLeft == $1.facingLeft }
                .map { abs($1.x - $0.x) * 30 }
                .max() ?? 0
        }
        XCTAssertGreaterThan(sprintSpeed(dog), sprintSpeed(cat) + 10)
        XCTAssertGreaterThan(sprintSpeed(cat), 85)
    }

    func testLeapsAndParticlesUseTheBarsHeadroomWithoutClipping() {
        func run(track: MenuBarWalkTrack, baselineY: CGFloat, scale: CGFloat = 1) -> [MenuBarPetRenderState] {
            var engine = MenuBarPetEngine()
            return record(seconds: 40, dt: 1.0 / 30.0, engine: &engine) { _ in
                MenuBarPetInput(isPlaying: true, track: track, character: .frog, baselineY: baselineY, spriteScale: scale)
            }
        }
        let tight = run(track: nonNotchedTrack, baselineY: 2)
        let roomy = run(track: notchedTrack, baselineY: 5.25)
        let peak = { (states: [MenuBarPetRenderState]) in states.map(\.spriteFrame.maxY).max() ?? 0 }
        XCTAssertGreaterThan(peak(roomy), 34)
        XCTAssertLessThanOrEqual(peak(roomy), 37.001)
        XCTAssertGreaterThan(peak(tight), 22)
        XCTAssertLessThanOrEqual(peak(tight), 24.001)

        func firstNote(_ states: [MenuBarPetRenderState]) -> (MenuBarPetRenderState, MenuBarPetParticle)? {
            for state in states {
                for slot in 0..<3 {
                    if let particle = state.particles[slot], particle.kind == .note, particle.age < 0.05 {
                        return (state, particle)
                    }
                }
            }
            return nil
        }
        if let (state, note) = firstNote(roomy) {
            XCTAssertGreaterThan(note.y, 5.25 + 12)
            XCTAssertTrue(note.x > state.x && note.x < state.x + 18)
        } else {
            XCTFail("no note on the notched bar")
        }
        if let (state, note) = firstNote(tight) {
            XCTAssertLessThan(note.y, 2 + 12)
            XCTAssertTrue(note.x + 6 <= state.x + 1 || note.x >= state.x + 17)
        } else {
            XCTFail("no note on the 24 pt bar")
        }

        let preview = MenuBarWalkTrack.previewTrack(width: 420, height: MenuBarPetPreviewHostView.stripHeight, petWidth: 36)
        let previewStates = run(track: preview, baselineY: 2, scale: 2)
        XCTAssertGreaterThan(peak(previewStates), 50)
        XCTAssertLessThanOrEqual(peak(previewStates), 54.001)
    }

    func testDrawnPetAndParticlesNeverLeaveTheBarOrTouchTheLyrics() {
        let margin = MenuBarWalkTrack.blockedFrameMargin
        let lyricsLeft = CGRect(x: 38, y: 877, width: 566, height: 22)
        let lyricsMiddle = CGRect(x: 520, y: 947, width: 300, height: 33)
        let stages: [(name: String, track: MenuBarWalkTrack, lyrics: CGRect, baselineY: CGFloat)] = [
            ("24 pt bar", MenuBarWalkTrack.make(
                screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
                auxiliaryTopLeftArea: nil,
                auxiliaryTopRightArea: nil,
                blockedFrames: [lyricsLeft]
            ), lyricsLeft, 2),
            ("notched bar", MenuBarWalkTrack.make(
                screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
                auxiliaryTopLeftArea: CGRect(x: 0, y: 945, width: 650, height: 37),
                auxiliaryTopRightArea: CGRect(x: 862, y: 945, width: 650, height: 37),
                blockedFrames: [lyricsMiddle]
            ), lyricsMiddle, 5.25),
        ]
        for stage in stages {
            let height = stage.track.windowFrame.height
            let lyricsMinX = stage.lyrics.minX - margin / 2
            let lyricsMaxX = stage.lyrics.maxX + margin / 2
            for character in MenuBarPetCharacter.allCases {
                for live in [false, true] {
                    for fps in [15.0, 30.0] {
                        var engine = MenuBarPetEngine()
                        var sawTrick = false
                        let states = record(seconds: 45, dt: 1 / fps, engine: &engine) { time in
                            MenuBarPetInput(
                                isPlaying: true,
                                levels: live ? self.song(at: time, dropAt: 5) : .silent,
                                usesLiveAudio: live,
                                track: stage.track,
                                character: character,
                                baselineY: stage.baselineY
                            )
                        }
                        let label = "\(stage.name) \(character) live=\(live) fps=\(fps)"
                        for state in states {
                            sawTrick = sawTrick || state.behavior == .trick
                            let frame = state.spriteFrame
                            XCTAssertGreaterThanOrEqual(frame.minY, -0.001, label)
                            XCTAssertLessThanOrEqual(frame.maxY, height + 0.001, label)
                            XCTAssertTrue(frame.maxX <= lyricsMinX + 0.001 || frame.minX >= lyricsMaxX - 0.001, "\(label) sprite \(frame)")
                            for slot in 0..<3 {
                                guard let particle = state.particles[slot] else { continue }
                                XCTAssertGreaterThanOrEqual(particle.y, -0.001, label)
                                XCTAssertLessThanOrEqual(particle.y + 6, height + 0.001, label)
                                XCTAssertTrue(
                                    particle.x + 6 <= stage.lyrics.minX - margin + 0.001 || particle.x >= stage.lyrics.maxX + margin - 0.001,
                                    "\(label) \(particle.kind) at \(particle.x)"
                                )
                            }
                        }
                        XCTAssertTrue(sawTrick, label)
                    }
                }
            }
        }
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

        let fullyBlocked = MenuBarWalkTrack.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 876),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            blockedFrames: [CGRect(x: 0, y: 876, width: 1440, height: 24)]
        )
        XCTAssertTrue(fullyBlocked.segments.isEmpty)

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
        var returnedToLeftFromRight = false
        for _ in 0..<600 {
            let state = hopEngine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: splitTrack))
            let petMinX = state.x
            let petMaxX = state.x + petWidth
            XCTAssertTrue(
                petMaxX <= centerLyrics.minX - margin + 0.001 || petMinX >= centerLyrics.maxX + margin - 0.001,
                "Hopping pet [\(petMinX), \(petMaxX)] overlapped blocked lyrics [\(centerLyrics.minX), \(centerLyrics.maxX)]"
            )
            if hopEngine.segmentIndex == 0 {
                visitedLeft = true
                if visitedRight {
                    returnedToLeftFromRight = true
                }
            }
            if hopEngine.segmentIndex == 1 { visitedRight = true }
        }
        XCTAssertTrue(visitedLeft)
        XCTAssertTrue(visitedRight)
        XCTAssertTrue(returnedToLeftFromRight)
    }

    func testDynamicRelocationWhenLyricsAppearWidenHideAndWhenNoSpaceRemains() {
        let petWidth = MenuBarWalkTrack.spriteSize.width
        let margin = MenuBarWalkTrack.blockedFrameMargin

        var engine = MenuBarPetEngine()
        for _ in 0..<40 {
            _ = engine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: nonNotchedTrack))
        }
        XCTAssertLessThan(engine.x, 300)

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

        let emptyTrack = MenuBarWalkTrack(
            windowFrame: CGRect(x: 0, y: 876, width: 1440, height: 24),
            segments: []
        )
        let hidden = engine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: emptyTrack))
        XCTAssertEqual(hidden.opacity, 0)
        XCTAssertEqual(hidden.behavior, .sleeping)

        let restored = engine.advance(dt: 0.05, input: MenuBarPetInput(isPlaying: true, track: nonNotchedTrack))
        XCTAssertEqual(restored.opacity, 1)
        XCTAssertEqual(restored.behavior, .wakingUp)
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

        XCTAssertEqual(initial.menuBarPetStatusAreaWidth, 400)
        initial.menuBarPetStatusAreaWidth = 620
        XCTAssertEqual(LyricsState(userDefaults: ud).menuBarPetStatusAreaWidth, 620)
        ud.set(5000.0, forKey: "bartune.menuBarPetStatusAreaWidth")
        XCTAssertEqual(LyricsState(userDefaults: ud).menuBarPetStatusAreaWidth, 800)
        ud.set(-40.0, forKey: "bartune.menuBarPetStatusAreaWidth")
        XCTAssertEqual(LyricsState(userDefaults: ud).menuBarPetStatusAreaWidth, 0)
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
            input: MenuBarPetInput(isPlaying: true, track: track, character: .slime)
        )
        XCTAssertEqual(view.currentCharacter, .slime)
        XCTAssertNotNil(view.spriteLayer.contents)
        XCTAssertEqual(view.lastRenderState, state)

        let darkContents = view.spriteLayer.contents as AnyObject?
        view.apply(character: .slime, renderState: state)
        XCTAssertIdentical(darkContents, view.spriteLayer.contents as AnyObject?)

        view.isDarkAppearanceProvider = { false }
        view.viewDidChangeEffectiveAppearance()
        let lightContents = view.spriteLayer.contents as AnyObject?
        XCTAssertNotIdentical(darkContents, lightContents)
    }

    func testHostViewDrawsTheEnginesFrameAndReusesThreeParticleLayers() throws {
        let view = MenuBarPetHostView(frame: NSRect(x: 0, y: 0, width: 420, height: 54))
        view.spriteScale = 2
        view.isDarkAppearanceProvider = { true }
        XCTAssertEqual(view.particleLayers.count, 3)
        XCTAssertTrue(view.particleLayers.allSatisfy { $0.isHidden && $0.magnificationFilter == .nearest })
        let originalLayers = view.particleLayers.map(ObjectIdentifier.init)

        let track = MenuBarWalkTrack.previewTrack(width: 420, height: 54, petWidth: 36)
        var sawRotatedFrame = false
        var sawParticle = false
        var particleContents: [AnyObject] = []
        for _ in 0..<900 {
            let state = view.tick(dt: 1.0 / 30.0, input: MenuBarPetInput(isPlaying: true, track: track, character: .cat))
            let drawn = view.spriteLayer.frame
            XCTAssertEqual(drawn.minX, state.spriteFrame.minX, accuracy: 0.01)
            XCTAssertEqual(drawn.minY, state.spriteFrame.minY, accuracy: 0.01)
            XCTAssertEqual(drawn.width, state.spriteFrame.width, accuracy: 0.01)
            XCTAssertEqual(drawn.height, state.spriteFrame.height, accuracy: 0.01)
            sawRotatedFrame = sawRotatedFrame || abs(state.rotationZ) > 0.5
            for (slot, layer) in view.particleLayers.enumerated() {
                let particle = state.particles[slot]
                XCTAssertEqual(layer.isHidden, particle == nil)
                if let particle {
                    sawParticle = true
                    XCTAssertEqual(layer.frame.minX, particle.x, accuracy: 0.001)
                    XCTAssertEqual(layer.frame.minY, particle.y, accuracy: 0.001)
                    XCTAssertEqual(layer.frame.width, 12, accuracy: 0.001)
                    XCTAssertEqual(layer.opacity, Float(particle.opacity), accuracy: 0.001)
                    let contents = try XCTUnwrap(layer.contents as AnyObject?)
                    if !particleContents.contains(where: { $0 === contents }) {
                        particleContents.append(contents)
                    }
                }
            }
        }
        XCTAssertTrue(sawRotatedFrame)
        XCTAssertTrue(sawParticle)
        XCTAssertEqual(view.particleLayers.map(ObjectIdentifier.init), originalLayers)
        XCTAssertEqual(view.layer?.sublayers?.count, 4)
        XCTAssertLessThanOrEqual(particleContents.count, MenuBarPetParticleKind.allCases.count)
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

        state.showMenuBarPet = true
        await waitUntil { controller.isTimerRunning }
        XCTAssertEqual(controller.hostView?.currentCharacter, .dog)

        state.visualizerMotion = .reactsToMusic
        state.visualizerAudioStatus = .live
        state.visualizerLevels.append([VisualizerFrame(
            uptime: ProcessInfo.processInfo.systemUptime,
            levels: VisualizerLevels(bands: Array(repeating: 0.7, count: 8), loudness: 0.7, pulse: 1, beatPulse: 1, beatCount: 3),
            isAudible: true
        )])
        controller.stepAnimation(dt: 0.05)
        XCTAssertNotEqual(controller.hostView?.lastRenderState?.behavior, .sleeping)
        XCTAssertGreaterThan(controller.hostView?.engine.fastEnergy ?? 0, 0)

        screenMetrics = MenuBarPetWindowController.PetScreenMetrics(
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 945),
            auxiliaryTopLeftArea: NSRect(x: 0, y: 945, width: 650, height: 37),
            auxiliaryTopRightArea: NSRect(x: 862, y: 945, width: 650, height: 37)
        )
        appCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await waitUntil { controller.currentTrack.segments.count == 2 }

        reduceMotion = true
        workspaceCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        await waitUntil { !controller.isTimerRunning }
        XCTAssertEqual(controller.hostView?.lastRenderState?.pose, .sleep)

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

        let fallback = MenuBarPetWindowController.computeTrack(screen: nil, statusAreaWidth: 400)
        XCTAssertEqual(fallback.segments.count, 1)

        controller.tearDown()
        XCTAssertFalse(controller.isTimerRunning)

        screenMetrics = MenuBarPetWindowController.PetScreenMetrics(
            frame: NSRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: NSRect(x: 0, y: 0, width: 1920, height: 1056)
        )
        let beforeTearDownTrack = controller.currentTrack
        appCenter.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await assertStaysTrue(for: .milliseconds(50)) { controller.currentTrack == beforeTearDownTrack }
    }

    func testIsFullscreenHiddenFollowsSpaceTypeWhenMenuBarGapPersists() {
        let gapScreen = MenuBarPetWindowController.PetScreenMetrics(
            frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 870)
        )
        XCTAssertFalse(MenuBarPetWindowController.isFullscreenHidden(hideInFullscreen: true, screen: gapScreen))

        let fullscreenGapScreen = MenuBarPetWindowController.PetScreenMetrics(
            frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 870),
            isFullscreenSpace: true
        )
        XCTAssertTrue(MenuBarPetWindowController.isFullscreenHidden(hideInFullscreen: true, screen: fullscreenGapScreen))
        XCTAssertFalse(MenuBarPetWindowController.isFullscreenHidden(hideInFullscreen: false, screen: fullscreenGapScreen))

        let notched = MenuBarPetWindowController.PetScreenMetrics(
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 945),
            auxiliaryTopLeftArea: NSRect(x: 0, y: 945, width: 650, height: 37),
            isFullscreenSpace: true
        )
        XCTAssertFalse(MenuBarPetWindowController.isFullscreenHidden(hideInFullscreen: true, screen: notched))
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

        XCTAssertEqual(pet.blockedLyricsFrame, initialOverlayFrame)
        let blockedMinX = try XCTUnwrap(pet.currentTrack.segments.first?.minX)
        XCTAssertEqual(blockedMinX, initialOverlayFrame.maxX + MenuBarWalkTrack.blockedFrameMargin, accuracy: 0.001)
        let initialPetX = try XCTUnwrap(pet.hostView?.lastRenderState?.x)
        XCTAssertGreaterThanOrEqual(initialPetX, blockedMinX - 0.001)
        XCTAssertTrue(pet.isTimerRunning)

        let queriesBeforeNoOp = screenQueryCount
        pet.updateBlockedLyricsFrame(initialOverlayFrame)
        XCTAssertEqual(screenQueryCount, queriesBeforeNoOp)

        var overlayPublishCount = 0
        let existingCallback = overlay.onVisibleOverlayFrameChange
        overlay.onVisibleOverlayFrameChange = { frame in
            overlayPublishCount += 1
            existingCallback?(frame)
        }
        overlay.refreshVisibility()
        XCTAssertEqual(overlayPublishCount, 0)

        state.isEnabled = false
        await waitUntil { pet.blockedLyricsFrame == nil }
        XCTAssertEqual(pet.currentTrack.segments.first?.minX ?? -1, MenuBarWalkTrack.appleLogoInset, accuracy: 0.001)

        state.isEnabled = true
        await waitUntil { pet.blockedLyricsFrame == initialOverlayFrame }
        let relocatedX = try XCTUnwrap(pet.hostView?.lastRenderState?.x)
        XCTAssertGreaterThanOrEqual(relocatedX, initialOverlayFrame.maxX + MenuBarWalkTrack.blockedFrameMargin - 0.001)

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

        pet.updateBlockedLyricsFrame(NSRect(x: 0, y: 1056, width: 1920, height: 24))
        XCTAssertTrue(pet.currentTrack.segments.isEmpty)
        XCTAssertFalse(pet.isTimerRunning)
        XCTAssertFalse(MenuBarPetWindowController.shouldDisplayPet(showMenuBarPet: true, isHiddenByFullscreen: false, hasWalkableSpace: false))

        pet.updateBlockedLyricsFrame(nil)
        XCTAssertFalse(pet.currentTrack.segments.isEmpty)
        XCTAssertTrue(pet.isTimerRunning)

        pet.tearDown()
        state.isEnabled = false
        await assertStaysTrue(for: .milliseconds(50)) { pet.blockedLyricsFrame == nil }
        state.isEnabled = true
        await assertStaysTrue(for: .milliseconds(50)) { pet.blockedLyricsFrame == nil }
    }

    func testComputeTrackKeepsThePetOutOfTheStatusAreaZone() throws {
        let petWidth = MenuBarWalkTrack.spriteSize.width
        let margin = MenuBarWalkTrack.blockedFrameMargin

        let flat = MenuBarPetWindowController.PetScreenMetrics(
            frame: NSRect(x: 1440, y: 0, width: 1280, height: 800),
            visibleFrame: NSRect(x: 1440, y: 0, width: 1280, height: 776)
        )
        let flatSegment = try XCTUnwrap(
            MenuBarPetWindowController.computeTrack(screen: flat, statusAreaWidth: 560).segments.last
        )
        XCTAssertEqual(flatSegment.maxX, 1280 - 560 - margin - petWidth, accuracy: 0.001)

        let fullSegment = try XCTUnwrap(
            MenuBarPetWindowController.computeTrack(screen: flat, statusAreaWidth: 0).segments.last
        )
        XCTAssertEqual(fullSegment.maxX, 1280 - MenuBarWalkTrack.trailingEdgeInset - petWidth, accuracy: 0.001)

        let notched = MenuBarPetWindowController.PetScreenMetrics(
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 945),
            auxiliaryTopLeftArea: NSRect(x: 0, y: 945, width: 662, height: 37),
            auxiliaryTopRightArea: NSRect(x: 850, y: 945, width: 662, height: 37)
        )
        let notchedTrack = MenuBarPetWindowController.computeTrack(screen: notched, statusAreaWidth: 400)
        XCTAssertEqual(notchedTrack.segments.count, 2)
        let left = try XCTUnwrap(notchedTrack.segments.first)
        XCTAssertEqual(left.maxX, 662 - MenuBarWalkTrack.notchEdgePadding - petWidth, accuracy: 0.001)
        let right = try XCTUnwrap(notchedTrack.segments.last)
        XCTAssertEqual(right.minX, 850 + MenuBarWalkTrack.notchEdgePadding, accuracy: 0.001)
        XCTAssertEqual(right.maxX, 1512 - 400 - margin - petWidth, accuracy: 0.001)
    }

    func testMenuBarPetWindowControllerFollowsTheSpaceForIconsSetting() async throws {
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.menuBarPetStatusAreaWidth = 300
        let pet = MenuBarPetWindowController(
            state: state,
            panelFactory: { [self] in makeTestPanel($0) },
            screenMetricsProvider: { _ in
                MenuBarPetWindowController.PetScreenMetrics(
                    frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                    visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 876)
                )
            },
            workspaceNotificationCenter: NotificationCenter(),
            notificationCenter: NotificationCenter(),
            reduceMotionProvider: { false }
        )
        func walkEnd() -> CGFloat? { pet.currentTrack.segments.last?.maxX }
        let petWidth = MenuBarWalkTrack.spriteSize.width
        let margin = MenuBarWalkTrack.blockedFrameMargin

        let initialEnd = try XCTUnwrap(walkEnd())
        XCTAssertEqual(initialEnd, 1440 - 300 - margin - petWidth, accuracy: 0.001)
        await assertStaysTrue(for: .milliseconds(50)) { walkEnd() == initialEnd }

        state.menuBarPetStatusAreaWidth = 700
        await waitUntil { walkEnd().map { abs($0 - (1440 - 700 - margin - petWidth)) < 0.001 } ?? false }

        pet.tearDown()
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
            reduceMotion: false,
            lowCPUMode: false
        )
        host.update(animatedProps)
        XCTAssertTrue(host.isTimerRunning)
        let firstTimer = try XCTUnwrap(host.timer)

        host.update(animatedProps)
        XCTAssertIdentical(host.timer, firstTimer)
        host.layout()

        host.update(MenuBarPetPreviewView(
            character: .duck,
            isAnimating: true,
            usesLiveAudio: true,
            liveLevels: store,
            outputLatency: 0,
            reduceMotion: true,
            lowCPUMode: false
        ))
        XCTAssertFalse(host.isTimerRunning)

        host.update(animatedProps)
        XCTAssertTrue(host.isTimerRunning)
        XCTAssertEqual(host.frameInterval, 1.0 / 30.0, accuracy: 0.0001)
        let fullRateTimer = try XCTUnwrap(host.timer)

        host.update(MenuBarPetPreviewView(
            character: .duck,
            isAnimating: true,
            usesLiveAudio: false,
            liveLevels: store,
            outputLatency: 0,
            reduceMotion: false,
            lowCPUMode: true
        ))
        XCTAssertEqual(host.frameInterval, 1.0 / 15.0, accuracy: 0.0001)
        XCTAssertNotIdentical(host.timer, fullRateTimer)
        XCTAssertEqual(try XCTUnwrap(host.timer).timeInterval, 1.0 / 15.0, accuracy: 0.0001)
        host.tearDown()
        XCTAssertFalse(host.isTimerRunning)
    }

    func testPetSettingsShowTheSpaceForIconsSliderOnlyWhileThePetIsOn() async {
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.showMenuBarPet = true
        state.showEqualizer = true
        let hosting = NSHostingView(
            rootView: Form { MenuBarPetSettingsSection(state: state, isAppearanceSelected: false) }.formStyle(.grouped)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 900),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        defer { window.contentView = nil }

        func allViews() -> [NSView] {
            hosting.layoutSubtreeIfNeeded()
            func walk(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(walk) }
            return walk(hosting)
        }
        func sliders() -> [NSView] {
            allViews().filter {
                $0 is NSSlider || (String(describing: type(of: $0)) == "_FocusRingView" && $0.frame.height <= 24)
            }
        }
        if await !waitUntil({ sliders().count == 1 }) {
            XCTFail("views: " + allViews().map { String(describing: type(of: $0)).prefix(48) }.joined(separator: ", "))
        }
        XCTAssertGreaterThan(sliders().first?.frame.width ?? 0, 200)

        state.showMenuBarPet = false
        await waitUntil { sliders().isEmpty }
    }

    func testSpaceForIconsHelperSaysThePetHidesWithNoRoomLeft() {
        XCTAssertEqual(
            MenuBarPetSettingsCopy.iconSpaceHelper,
            "The pet stays out of this space at the right of the menu bar. "
                + "Raise it if the pet covers your icons. With no room left, the pet hides; lower it to bring the pet back."
        )
    }

    func testSettingsCopyAndSectionHideSubRowsAndFooterWhenPetIsOff() throws {
        XCTAssertNil(MenuBarPetSettingsCopy.footer(
            showPet: false,
            showVisualizer: true,
            motion: .reactsToMusic,
            reduceMotion: false,
            lowCPUMode: true
        ))
        XCTAssertNil(MenuBarPetSettingsCopy.footer(
            showPet: false,
            showVisualizer: false,
            motion: .animated,
            reduceMotion: true,
            lowCPUMode: false
        ))

        let reduceMotionFooter = try XCTUnwrap(MenuBarPetSettingsCopy.footer(
            showPet: true,
            showVisualizer: false,
            motion: .animated,
            reduceMotion: true,
            lowCPUMode: true
        ))
        XCTAssertTrue(reduceMotionFooter.contains("Reduce Motion"))
        XCTAssertTrue(reduceMotionFooter.contains("asleep"))
        XCTAssertFalse(reduceMotionFooter.contains("15 fps"))
        XCTAssertEqual(
            reduceMotionFooter,
            MenuBarPetSettingsCopy.footer(
                showPet: true,
                showVisualizer: true,
                motion: .reactsToMusic,
                reduceMotion: true,
                lowCPUMode: false
            )
        )

        let standaloneAnimatedFull = try XCTUnwrap(MenuBarPetSettingsCopy.footer(
            showPet: true,
            showVisualizer: false,
            motion: .animated,
            reduceMotion: false,
            lowCPUMode: false
        ))
        XCTAssertNotEqual(standaloneAnimatedFull, VisualizerMotion.animated.footer)
        XCTAssertTrue(standaloneAnimatedFull.contains("Walks and jams"))
        XCTAssertTrue(standaloneAnimatedFull.contains("no recording permission"))
        XCTAssertFalse(standaloneAnimatedFull.contains("15 fps"))

        let standaloneAnimatedLowCPU = try XCTUnwrap(MenuBarPetSettingsCopy.footer(
            showPet: true,
            showVisualizer: false,
            motion: .animated,
            reduceMotion: false,
            lowCPUMode: true
        ))
        XCTAssertTrue(standaloneAnimatedLowCPU.contains("Walks and jams"))
        XCTAssertTrue(standaloneAnimatedLowCPU.contains("15 fps"))
        XCTAssertTrue(standaloneAnimatedLowCPU.contains("Low CPU"))

        let combinedAnimated = try XCTUnwrap(MenuBarPetSettingsCopy.footer(
            showPet: true,
            showVisualizer: true,
            motion: .animated,
            reduceMotion: false,
            lowCPUMode: false
        ))
        XCTAssertTrue(combinedAnimated.contains("Walks and jams"))
        XCTAssertTrue(combinedAnimated.contains("Visualizer"))
        XCTAssertFalse(combinedAnimated.localizedCaseInsensitiveContains("above"))
        XCTAssertNotEqual(combinedAnimated, VisualizerMotion.reactsToMusic.footer)

        let reactsFull = try XCTUnwrap(MenuBarPetSettingsCopy.footer(
            showPet: true,
            showVisualizer: true,
            motion: .reactsToMusic,
            reduceMotion: false,
            lowCPUMode: false
        ))
        XCTAssertTrue(reactsFull.contains("Follows the song"))
        XCTAssertTrue(reactsFull.contains("System Audio Recording"))
        XCTAssertFalse(reactsFull.contains("15 fps"))

        let reactsLowCPU = try XCTUnwrap(MenuBarPetSettingsCopy.footer(
            showPet: true,
            showVisualizer: false,
            motion: .reactsToMusic,
            reduceMotion: false,
            lowCPUMode: true
        ))
        XCTAssertTrue(reactsLowCPU.contains("Follows the song"))
        XCTAssertTrue(reactsLowCPU.contains("15 fps"))

        XCTAssertTrue(MenuBarPetSettingsCopy.previewLabel.localizedCaseInsensitiveContains("sample preview"))
        XCTAssertTrue(MenuBarPetSettingsCopy.previewLabel.contains("2×"))
        XCTAssertTrue(MenuBarPetSettingsCopy.previewLabel.contains("24 pt"))
        XCTAssertEqual(SettingsAccessibility.menuBarPetPreviewLabel(character: .duck), "Preview of Duck menu bar pet")

        let ud = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: ud)
        state.showEqualizer = true
        state.showMenuBarPet = false

        let previewStripHeight = NSHostingView(
            rootView: MenuBarPetPreviewStrip(state: state, isAnimating: false, reduceMotion: false)
                .frame(width: 400)
        ).fittingSize.height
        XCTAssertGreaterThan(previewStripHeight, MenuBarPetPreviewHostView.stripHeight + 10)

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
