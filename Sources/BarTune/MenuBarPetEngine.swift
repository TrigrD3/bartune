import CoreGraphics
import Foundation

/// One contiguous walkable span across the menu bar, in pet-window-local X coordinates.
struct MenuBarWalkSegment: Equatable, Sendable {
    let minX: CGFloat
    let maxX: CGFloat
}

/// Geometry of the full-width menu bar strip a pet can walk across, split around any camera notch.
struct MenuBarWalkTrack: Equatable, Sendable {
    static let spriteSize = CGSize(
        width: CGFloat(MenuBarPetSprites.pixelWidth),
        height: CGFloat(MenuBarPetSprites.pixelHeight)
    )
    /// Keeps the pet clear of the Apple logo on the far left of the menu bar.
    static let appleLogoInset: CGFloat = 38
    static let trailingEdgeInset: CGFloat = 12
    static let notchEdgePadding: CGFloat = 4
    /// Visual breathing room kept between the pet and any blocked menu bar region (such as the lyrics pill).
    static let blockedFrameMargin: CGFloat = 8

    let windowFrame: CGRect
    let segments: [MenuBarWalkSegment]

    /// Computes walkable menu bar segments for notched (left + right of notch) and non-notched displays,
    /// subtracting any blocked screen-coordinate frames (such as the visible lyrics overlay).
    static func make(
        screenFrame: CGRect,
        visibleFrame: CGRect,
        auxiliaryTopLeftArea: CGRect?,
        auxiliaryTopRightArea: CGRect?,
        petWidth: CGFloat = spriteSize.width,
        blockedFrames: [CGRect] = [],
        blockedMargin: CGFloat = blockedFrameMargin
    ) -> MenuBarWalkTrack {
        let windowFrame: CGRect
        let baseSpaces: [(minX: CGFloat, maxX: CGFloat)]

        if let leftArea = auxiliaryTopLeftArea, let rightArea = auxiliaryTopRightArea {
            let barBottom = min(leftArea.minY, rightArea.minY)
            let barTop = max(leftArea.maxY, rightArea.maxY)
            windowFrame = CGRect(
                x: screenFrame.minX,
                y: barBottom,
                width: screenFrame.width,
                height: max(20, barTop - barBottom)
            )
            var notchedSpaces: [(minX: CGFloat, maxX: CGFloat)] = []
            let leftMinX = leftArea.minX - screenFrame.minX + appleLogoInset
            let leftMaxX = leftArea.maxX - screenFrame.minX - notchEdgePadding
            if leftMaxX - leftMinX >= petWidth {
                notchedSpaces.append((leftMinX, leftMaxX))
            }
            let rightMinX = rightArea.minX - screenFrame.minX + notchEdgePadding
            let rightMaxX = rightArea.maxX - screenFrame.minX - trailingEdgeInset
            if rightMaxX - rightMinX >= petWidth {
                notchedSpaces.append((rightMinX, rightMaxX))
            }
            let fallbackMaxX = max(appleLogoInset + petWidth, screenFrame.width - trailingEdgeInset)
            baseSpaces = notchedSpaces.isEmpty ? [(appleLogoInset, fallbackMaxX)] : notchedSpaces
        } else {
            let barHeight = max(24, screenFrame.maxY - visibleFrame.maxY)
            windowFrame = CGRect(
                x: screenFrame.minX,
                y: screenFrame.maxY - barHeight,
                width: screenFrame.width,
                height: barHeight
            )
            let maxX = max(appleLogoInset + petWidth, screenFrame.width - trailingEdgeInset)
            baseSpaces = [(appleLogoInset, maxX)]
        }

        let blockedIntervals = blockedFrames.compactMap { rect -> (minX: CGFloat, maxX: CGFloat)? in
            guard !rect.isNull, rect.width > 0, rect.height > 0,
                  rect.maxY > windowFrame.minY, rect.minY < windowFrame.maxY
            else { return nil }
            return (
                minX: rect.minX - screenFrame.minX - blockedMargin,
                maxX: rect.maxX - screenFrame.minX + blockedMargin
            )
        }

        let segments = segmentsFromSpaces(baseSpaces, subtracting: blockedIntervals, petWidth: petWidth)
        return MenuBarWalkTrack(windowFrame: windowFrame, segments: segments)
    }

    private static func segmentsFromSpaces(
        _ spaces: [(minX: CGFloat, maxX: CGFloat)],
        subtracting blockedIntervals: [(minX: CGFloat, maxX: CGFloat)],
        petWidth: CGFloat
    ) -> [MenuBarWalkSegment] {
        var remaining = spaces
        for blocked in blockedIntervals {
            var next: [(minX: CGFloat, maxX: CGFloat)] = []
            for space in remaining {
                if blocked.maxX <= space.minX || blocked.minX >= space.maxX {
                    next.append(space)
                } else {
                    if blocked.minX > space.minX {
                        next.append((space.minX, blocked.minX))
                    }
                    if blocked.maxX < space.maxX {
                        next.append((blocked.maxX, space.maxX))
                    }
                }
            }
            remaining = next
        }

        let fitting = remaining.compactMap { space -> MenuBarWalkSegment? in
            let maxOriginX = space.maxX - petWidth
            guard maxOriginX >= space.minX else { return nil }
            return MenuBarWalkSegment(minX: space.minX, maxX: maxOriginX)
        }
        let comfortable = fitting.filter { ($0.maxX - $0.minX) >= petWidth }
        return comfortable.isEmpty ? fitting : comfortable
    }

    /// Compact single-segment track for the live preview strip in Settings.
    static func previewTrack(
        width: CGFloat,
        height: CGFloat,
        petWidth: CGFloat = spriteSize.width
    ) -> MenuBarWalkTrack {
        let inset: CGFloat = 10
        let maxX = max(inset, width - petWidth - inset)
        return MenuBarWalkTrack(
            windowFrame: CGRect(x: 0, y: 0, width: width, height: height),
            segments: [MenuBarWalkSegment(minX: inset, maxX: maxX)]
        )
    }
}

/// High-level state of the menu bar pet.
enum MenuBarPetBehavior: Equatable, Sendable {
    case sleeping
    case wakingUp
    case walking
    case sprinting
    case jamming
    case trick
    case chilling
    case crossingNotch
}

/// Aerial move a pet performs on a drop.
enum MenuBarPetTrickStyle: Equatable, Sendable {
    /// Tucked 360° backflip.
    case flip
    /// Tucked 360° forward roll.
    case roll
    /// Long, floaty leap with flapping wings.
    case hover
    /// High jump that throws the limbs wide at the top.
    case starJump
    /// Forward leap leaning into the landing.
    case pounce
}

/// Per-character motion personality: speed, jump height, squash elasticity, and tricks.
struct MenuBarPetMotionProfile: Equatable, Sendable {
    let walkSpeed: CGFloat
    let sprintSpeed: CGFloat
    let jump: CGFloat
    /// Squash-and-stretch elasticity; 1 is the cat's.
    let squash: CGFloat
    /// Height of the hop on every walking stride, in sprite pixels.
    let strideHop: CGFloat
    /// Side-to-side waddle while sprinting, in degrees.
    let sprintSway: CGFloat
    let primaryTrick: MenuBarPetTrickStyle
    let secondaryTrick: MenuBarPetTrickStyle

    static func profile(for character: MenuBarPetCharacter) -> Self {
        switch character {
        case .cat:
            Self(walkSpeed: 1, sprintSpeed: 2.2, jump: 1, squash: 1, strideHop: 0.6, sprintSway: 0, primaryTrick: .flip, secondaryTrick: .pounce)
        case .dog:
            Self(walkSpeed: 1.1, sprintSpeed: 2.6, jump: 0.95, squash: 1, strideHop: 0.6, sprintSway: 0, primaryTrick: .starJump, secondaryTrick: .flip)
        case .duck:
            Self(walkSpeed: 0.9, sprintSpeed: 2.1, jump: 0.95, squash: 1, strideHop: 0.5, sprintSway: 12, primaryTrick: .hover, secondaryTrick: .flip)
        case .frog:
            Self(walkSpeed: 0.95, sprintSpeed: 2.2, jump: 1.25, squash: 1.1, strideHop: 3, sprintSway: 0, primaryTrick: .flip, secondaryTrick: .starJump)
        case .slime:
            Self(walkSpeed: 0.85, sprintSpeed: 2, jump: 1.05, squash: 1.6, strideHop: 0.8, sprintSway: 0, primaryTrick: .roll, secondaryTrick: .starJump)
        }
    }
}

/// Tiny pixel effects that float off the pet.
enum MenuBarPetParticleKind: CaseIterable, Sendable {
    case note
    case doubleNote
    case sparkle
    case dust
    case sleepZ

    var life: Double {
        switch self {
        case .note, .doubleNote: 0.9
        case .sparkle: 0.45
        case .dust: 0.35
        case .sleepZ: 1.6
        }
    }
}

/// One live particle in window-local points (`x`, `y` are its bottom-left corner).
struct MenuBarPetParticle: Equatable, Sendable {
    var kind: MenuBarPetParticleKind
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var age = 0.0

    var opacity: CGFloat {
        let t = age / kind.life
        return CGFloat(max(0, 1 - t * t))
    }
}

/// Fixed pool of three particle slots, so a tick never allocates; a new particle replaces the oldest.
struct MenuBarPetParticles: Equatable, Sendable {
    static let capacity = 3

    private var first: MenuBarPetParticle?
    private var second: MenuBarPetParticle?
    private var third: MenuBarPetParticle?
    private var nextSlot = 0

    subscript(slot: Int) -> MenuBarPetParticle? {
        get {
            switch slot {
            case 0: first
            case 1: second
            default: third
            }
        }
        set {
            switch slot {
            case 0: first = newValue
            case 1: second = newValue
            default: third = newValue
            }
        }
    }

    var activeCount: Int {
        (0..<Self.capacity).filter { self[$0] != nil }.count
    }

    mutating func spawn(_ particle: MenuBarPetParticle) {
        self[nextSlot] = particle
        nextSlot = (nextSlot + 1) % Self.capacity
    }

    mutating func removeAll() {
        self = Self()
    }
}

/// Pure visual pose produced by `MenuBarPetEngine` for one animation tick.
struct MenuBarPetRenderState: Equatable, Sendable {
    let x: CGFloat
    let hopOffsetY: CGFloat
    let scaleX: CGFloat
    let scaleY: CGFloat
    var rotationZ: CGFloat = 0
    var offsetX: CGFloat = 0
    let opacity: CGFloat
    let pose: MenuBarPetPose
    let facingLeft: Bool
    let behavior: MenuBarPetBehavior
    /// Window-local bounding box of the scaled, rotated sprite: everything the sprite draws lies inside it.
    var spriteFrame: CGRect = .zero
    var particles = MenuBarPetParticles()
}

/// Per-tick playback and environment inputs for `MenuBarPetEngine`.
struct MenuBarPetInput: Equatable, Sendable {
    var isPlaying: Bool
    var levels: VisualizerLevels = .silent
    var usesLiveAudio: Bool = false
    var reduceMotion: Bool = false
    var track: MenuBarWalkTrack
    var character: MenuBarPetCharacter = .cat
    /// Window-local Y of the sprite's feet at rest.
    var baselineY: CGFloat = 2
    /// Points per sprite pixel (2 in the Settings preview).
    var spriteScale: CGFloat = 1
}

/// Pure, deterministic state machine driving walking, sprints, beat jams, drop tricks, quiet idles, notch
/// crossings, and sleep, sized to the menu bar's free headroom and kept clear of blocked regions.
struct MenuBarPetEngine: Equatable, Sendable {
    static let silenceSleepDelay = 1.5
    static let silentLoudnessThreshold: Float = 0.03
    static let syntheticBeatInterval = 0.5
    static let walkBaseSpeed: CGFloat = 40
    static let walkEnergyBoost: CGFloat = 22
    static let notchCrossDuration = 0.5
    static let beatEnvelopeDecaySeconds = 0.18
    static let strideStepInterval = 0.22
    static let sprintStrideInterval = 0.1
    static let fastEnergySeconds = 0.35
    static let slowEnergySeconds = 4.0
    static let energeticThreshold: Float = 0.46
    static let hypeThreshold: Float = 0.62
    static let quietThreshold: Float = 0.25
    static let quietChillDelay = 2.5
    static let dropRiseThreshold: Float = 0.13
    static let bassKickThreshold: Float = 0.85
    static let minBeatSpacing = 0.25
    static let trickCooldownSeconds = 3.0
    static let sprintCooldownSeconds = 6.0
    static let wakeDuration = 0.4
    static let beatHopDuration = 0.3
    static let trickCrouchDuration = 0.1
    static let landingSquashSeconds = 0.12
    static let blinkInterval = 3.4
    static let blinkDuration = 0.14
    static let lookAroundInterval = 1.4
    static let sleepZInterval = 1.3
    static let particlePixels: CGFloat = 6
    /// The sprite's squash, tilt, and sway may reach this far past its walkable span, half the blocked-frame margin.
    static let blockedClearance = MenuBarWalkTrack.blockedFrameMargin / 2
    /// Animated mode's 40-beat phrase, one energy per 4 beats: a quiet verse, a build, the drop into a loud
    /// chorus, and an outro, so the pet chills, jams, sprints, and flips without live audio.
    static let phraseEnergy: [Float] = [0.2, 0.2, 0.2, 0.45, 0.6, 0.92, 0.92, 0.88, 0.6, 0.4]
    static let walkDurations = [4.0, 3.2, 5.0, 3.6]
    static let jamDurations = [4.5, 3.5, 5.5]
    static let sprintDurations = [2.0, 1.6, 2.4]
    static let chillDurations = [2.5, 2.0, 3.0]

    private struct Motion {
        var pose: MenuBarPetPose
        var hop: CGFloat = 0
        var scaleX: CGFloat = 1
        var scaleY: CGFloat = 1
        var rotation: CGFloat = 0
        var offsetX: CGFloat = 0
        var opacity: CGFloat = 1
    }

    private struct Stage {
        let spriteWidth: CGFloat
        let spriteHeight: CGFloat
        let baselineY: CGFloat
        let windowHeight: CGFloat
        let scale: CGFloat

        init(input: MenuBarPetInput) {
            scale = input.spriteScale
            spriteWidth = CGFloat(MenuBarPetSprites.pixelWidth) * scale
            spriteHeight = CGFloat(MenuBarPetSprites.pixelHeight) * scale
            baselineY = input.baselineY
            windowHeight = input.track.windowFrame.height
        }

        /// Free space above the resting sprite.
        var headroom: CGFloat { max(0, windowHeight - baselineY - spriteHeight) }
        var particleSize: CGFloat { MenuBarPetEngine.particlePixels * scale }
    }

    private(set) var x: CGFloat = 0
    private(set) var segmentIndex = 0
    private(set) var facingLeft = false
    private(set) var behavior: MenuBarPetBehavior = .sleeping
    private(set) var beatParity = 0
    private(set) var beatCountTotal: UInt32 = 0
    private(set) var beatEnvelope: Float = 0
    private(set) var fastEnergy: Float = 0
    private(set) var slowEnergy: Float = 0
    private(set) var trickStyle: MenuBarPetTrickStyle = .flip
    private(set) var particles = MenuBarPetParticles()

    private var behaviorElapsed = 0.0
    private var behaviorDuration = 0.0
    private var decisionCount = 0
    private var trickCount = 0
    private var strideElapsed = 0.0
    private var strideToggle = false
    private var silenceElapsed = 0.0
    private var quietElapsed = 0.0
    private var sinceBeat = 0.0
    private var syntheticBeatElapsed = 0.0
    private var lastLiveBeatCount: UInt32?
    private var lastPulse: Float = 0
    private var trickCooldown = 0.0
    private var sprintCooldown = 0.0
    private var leapElapsed = 0.0
    private var leapDuration = 0.0
    private var leapHeight: CGFloat = 0
    private var landingElapsed = 1.0
    private var blinkElapsed = 0.0
    private var sleepZElapsed = 0.0
    private var notchFromSegment = 0
    private var notchToSegment = 0

    /// Advances the pet by `rawDT` seconds and returns the pose to draw on the sprite layer.
    mutating func advance(dt rawDT: Double, input: MenuBarPetInput) -> MenuBarPetRenderState {
        let dt = min(0.2, max(0, rawDT))
        let stage = Stage(input: input)
        let segments = input.track.segments
        guard !segments.isEmpty else {
            settleAsleep(clearingParticles: true)
            return render(Motion(pose: .sleep, opacity: 0), stage: stage, segment: nil)
        }

        silenceElapsed = (input.usesLiveAudio && input.levels.loudness < Self.silentLoudnessThreshold) ? (silenceElapsed + dt) : 0
        let shouldSleep = !input.isPlaying || input.reduceMotion || (input.usesLiveAudio && silenceElapsed >= Self.silenceSleepDelay)
        if shouldSleep {
            // Paused or Reduce Motion: a still frame, since the timer stops. Live silence: snore with rising z.
            let snoring = input.isPlaying && !input.reduceMotion
            settleAsleep(clearingParticles: !snoring)
            relocateToNearestValidPosition(in: segments)
            if snoring {
                snore(dt: dt, stage: stage)
            }
            return render(Motion(pose: .sleep), stage: stage, segment: segments[segmentIndex])
        }

        if behavior == .crossingNotch {
            if !segments.indices.contains(notchFromSegment) || !segments.indices.contains(notchToSegment) {
                begin(.walking)
                relocateToNearestValidPosition(in: segments)
            }
        } else {
            relocateToNearestValidPosition(in: segments)
        }

        let profile = MenuBarPetMotionProfile.profile(for: input.character)
        if behavior == .sleeping {
            particles.removeAll()
            begin(.wakingUp)
            startLeap(height: min(stage.headroom * 0.5, 6 * stage.scale) * profile.jump, duration: Self.wakeDuration)
            emit(.sparkle, stage: stage)
        }

        let beat = updateBeatSignal(dt: dt, levels: input.levels, usesLiveAudio: input.usesLiveAudio)
        quietElapsed = fastEnergy < Self.quietThreshold ? quietElapsed + dt : 0
        trickCooldown -= dt
        sprintCooldown -= dt
        // A drop: a beat landing on a sudden surge into a loud passage.
        let drop = beat && fastEnergy >= Self.energeticThreshold && fastEnergy - slowEnergy >= Self.dropRiseThreshold
            && trickCooldown <= 0
        chooseBehavior(drop: drop, profile: profile, stage: stage)

        var motion = switch behavior {
        case .crossingNotch:
            stepNotchCrossing(dt: dt, segments: segments)
        case .walking:
            stepWalking(dt: dt, segments: segments, profile: profile, stage: stage)
        case .sprinting:
            stepSprinting(dt: dt, segments: segments, profile: profile, stage: stage)
        case .jamming:
            stepJamming(dt: dt, beat: beat, profile: profile, stage: stage)
        case .trick:
            stepTrick(dt: dt, segment: segments[segmentIndex], profile: profile, stage: stage)
        case .chilling:
            stepChilling(dt: dt, profile: profile)
        case .wakingUp, .sleeping:
            stepWakingUp(dt: dt)
        }
        applyLeap(to: &motion, dt: dt, profile: profile)
        advanceParticles(dt: dt)
        return render(motion, stage: stage, segment: segments[segmentIndex])
    }

    private mutating func updateBeatSignal(dt: Double, levels: VisualizerLevels, usesLiveAudio: Bool) -> Bool {
        sinceBeat += dt
        let beatTriggered: Bool
        let loudness: Float
        if usesLiveAudio {
            let counterBeat: Bool = if let previous = lastLiveBeatCount {
                levels.beatCount != previous
            } else {
                levels.beatPulse >= 0.8
            }
            // A bass kick the beat gate missed still counts, once it is clear of the last beat.
            let kick = levels.pulse >= Self.bassKickThreshold && lastPulse < Self.bassKickThreshold
            lastLiveBeatCount = levels.beatCount
            lastPulse = levels.pulse
            beatTriggered = counterBeat || (kick && sinceBeat >= Self.minBeatSpacing)
            loudness = levels.loudness
        } else {
            lastLiveBeatCount = nil
            syntheticBeatElapsed += dt
            beatTriggered = syntheticBeatElapsed >= Self.syntheticBeatInterval
            syntheticBeatElapsed = syntheticBeatElapsed.truncatingRemainder(dividingBy: Self.syntheticBeatInterval)
            loudness = Self.phraseEnergy[Int(beatCountTotal / 4) % Self.phraseEnergy.count]
        }
        fastEnergy += (loudness - fastEnergy) * Float(1 - exp(-dt / Self.fastEnergySeconds))
        slowEnergy += (loudness - slowEnergy) * Float(1 - exp(-dt / Self.slowEnergySeconds))
        if beatTriggered {
            beatEnvelope = 1
            beatCountTotal &+= 1
            beatParity = Int(beatCountTotal % 2)
            sinceBeat = 0
        } else {
            let decayed = beatEnvelope * Float(exp(-dt / Self.beatEnvelopeDecaySeconds))
            beatEnvelope = usesLiveAudio ? max(levels.beatPulse * 0.75, decayed) : decayed
        }
        return beatTriggered
    }

    private mutating func relocateToNearestValidPosition(in segments: [MenuBarWalkSegment]) {
        var bestIndex = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, seg) in segments.enumerated() {
            let distance = max(0, max(seg.minX - x, x - seg.maxX))
            if distance < bestDistance {
                bestDistance = distance
                bestIndex = index
            }
        }
        segmentIndex = bestIndex
        let seg = segments[bestIndex]
        x = min(seg.maxX, max(seg.minX, x))
    }

    private mutating func settleAsleep(clearingParticles: Bool) {
        behavior = .sleeping
        beatEnvelope = 0
        behaviorElapsed = 0
        leapElapsed = 0
        leapDuration = 0
        landingElapsed = 1
        if clearingParticles {
            particles.removeAll()
            sleepZElapsed = 0
        }
    }

    private mutating func snore(dt: Double, stage: Stage) {
        sleepZElapsed += dt
        if sleepZElapsed >= Self.sleepZInterval {
            sleepZElapsed -= Self.sleepZInterval
            // Rises from the curled pose's baked Z, at the top of the sprite's tail end.
            let zX = facingLeft ? x + 2 * stage.scale : x + stage.spriteWidth - 2 * stage.scale - stage.particleSize
            particles.spawn(MenuBarPetParticle(
                kind: .sleepZ,
                x: zX,
                y: stage.baselineY + stage.spriteHeight - 6 * stage.scale,
                vx: (facingLeft ? -2 : 2) * stage.scale,
                vy: 4 * stage.scale
            ))
        }
        advanceParticles(dt: dt)
    }

    private mutating func chooseBehavior(drop: Bool, profile: MenuBarPetMotionProfile, stage: Stage) {
        switch behavior {
        case .walking, .jamming, .sprinting, .chilling: break
        case .sleeping, .wakingUp, .trick, .crossingNotch: return
        }
        if drop {
            beginTrick(profile: profile, stage: stage)
        } else if quietElapsed >= Self.quietChillDelay, behavior != .chilling {
            begin(.chilling)
        } else if behaviorElapsed >= behaviorDuration {
            begin(nextBehavior())
        }
    }

    private func nextBehavior() -> MenuBarPetBehavior {
        switch behavior {
        case .walking:
            fastEnergy >= Self.energeticThreshold && sprintCooldown <= 0 ? .sprinting : .jamming
        case .sprinting, .trick:
            fastEnergy < Self.energeticThreshold ? (behavior == .trick ? .walking : .chilling)
                : (sprintCooldown <= 0 ? .sprinting : .jamming)
        case .chilling:
            quietElapsed > 0 ? .chilling : .walking
        default:
            .walking
        }
    }

    private mutating func begin(_ next: MenuBarPetBehavior) {
        behavior = next
        behaviorElapsed = 0
        decisionCount += 1
        let durations: [Double] = switch next {
        case .walking: Self.walkDurations
        case .jamming: Self.jamDurations
        case .sprinting: Self.sprintDurations
        case .chilling: Self.chillDurations
        case .trick: [trickStyle == .hover ? 0.9 : 0.7]
        case .crossingNotch: [Self.notchCrossDuration]
        case .wakingUp, .sleeping: [Self.wakeDuration]
        }
        behaviorDuration = durations[decisionCount % durations.count]
        if next == .sprinting {
            sprintCooldown = Self.sprintCooldownSeconds
        }
    }

    private mutating func beginTrick(profile: MenuBarPetMotionProfile, stage: Stage) {
        trickStyle = trickCount % 2 == 0 ? profile.primaryTrick : profile.secondaryTrick
        trickCount += 1
        trickCooldown = Self.trickCooldownSeconds
        begin(.trick)
        emit(.sparkle, stage: stage)
    }

    private mutating func startLeap(height: CGFloat, duration: Double) {
        leapElapsed = 0
        leapDuration = duration
        leapHeight = height
    }

    /// Adds the ballistic leap: stretch on takeoff, then a squash on landing that springs back.
    private mutating func applyLeap(to motion: inout Motion, dt: Double, profile: MenuBarPetMotionProfile) {
        let airborne = leapElapsed < leapDuration
        leapElapsed += dt
        landingElapsed += dt
        if airborne, leapElapsed >= leapDuration {
            landingElapsed = 0
        }
        let elasticity = profile.squash
        if leapElapsed < leapDuration {
            let progress = leapElapsed / leapDuration
            motion.hop += leapHeight * Self.arc(progress)
            let stretch = CGFloat(max(0, 1 - 2 * progress))
            motion.scaleX *= 1 - 0.12 * elasticity * stretch
            motion.scaleY *= 1 + 0.16 * elasticity * stretch
        }
        let squash = CGFloat(max(0, 1 - landingElapsed / Self.landingSquashSeconds))
        motion.scaleX *= 1 + 0.2 * elasticity * squash
        motion.scaleY *= 1 - 0.2 * elasticity * squash
    }

    private static func arc(_ progress: Double) -> CGFloat {
        CGFloat(4 * progress * (1 - progress))
    }

    private var forward: CGFloat { facingLeft ? -1 : 1 }

    /// Walks `distance` along the current segment, crossing to the next one or turning around at its ends.
    private mutating func move(distance: CGFloat, segments: [MenuBarWalkSegment], profile: MenuBarPetMotionProfile, stage: Stage) {
        let seg = segments[segmentIndex]
        x += forward * distance

        if !facingLeft, x >= seg.maxX {
            x = seg.maxX
            if segmentIndex + 1 < segments.count {
                beginCrossing(to: segmentIndex + 1, profile: profile, stage: stage)
            } else {
                facingLeft = true
            }
        } else if facingLeft, x <= seg.minX {
            x = seg.minX
            if segmentIndex > 0 {
                beginCrossing(to: segmentIndex - 1, profile: profile, stage: stage)
            } else {
                facingLeft = false
            }
        }
    }

    private mutating func beginCrossing(to destination: Int, profile: MenuBarPetMotionProfile, stage: Stage) {
        notchFromSegment = segmentIndex
        notchToSegment = destination
        particles.removeAll()
        begin(.crossingNotch)
        startLeap(height: min(stage.headroom * 0.7, 9 * stage.scale) * profile.jump, duration: Self.notchCrossDuration)
    }

    private mutating func stepNotchCrossing(dt: Double, segments: [MenuBarWalkSegment]) -> Motion {
        let fromSeg = segments[notchFromSegment]
        let toSeg = segments[notchToSegment]
        behaviorElapsed += dt
        let progress = min(1.0, behaviorElapsed / Self.notchCrossDuration)
        let movingRight = notchToSegment > notchFromSegment
        let departureX = movingRight ? fromSeg.maxX : fromSeg.minX
        let landingX = movingRight ? toSeg.minX : toSeg.maxX
        // The pet is only ever at the departure or the landing point, never over the gap between them.
        let opacity: CGFloat
        if progress < 0.5 {
            x = departureX
            segmentIndex = notchFromSegment
            opacity = CGFloat(max(0, 1 - progress / 0.35))
        } else {
            x = landingX
            segmentIndex = notchToSegment
            opacity = CGFloat(max(0, (progress - 0.65) / 0.35))
        }
        if progress >= 1.0 {
            begin(.walking)
        }
        return Motion(pose: .air, opacity: opacity)
    }

    private mutating func stepWakingUp(dt: Double) -> Motion {
        behaviorElapsed += dt
        let pose: MenuBarPetPose = behaviorElapsed < Self.wakeDuration * 0.3 ? .blink : .air
        if behaviorElapsed >= Self.wakeDuration {
            begin(.walking)
        }
        return Motion(pose: pose)
    }

    private mutating func stepWalking(
        dt: Double,
        segments: [MenuBarWalkSegment],
        profile: MenuBarPetMotionProfile,
        stage: Stage
    ) -> Motion {
        behaviorElapsed += dt
        strideElapsed += dt
        let speed = (Self.walkBaseSpeed + Self.walkEnergyBoost * CGFloat(fastEnergy)) * profile.walkSpeed
        move(distance: speed * CGFloat(dt), segments: segments, profile: profile, stage: stage)

        if strideElapsed >= Self.strideStepInterval {
            strideElapsed -= Self.strideStepInterval
            strideToggle.toggle()
        }
        blinkElapsed = (blinkElapsed + dt).truncatingRemainder(dividingBy: Self.blinkInterval)
        let blinking = blinkElapsed >= Self.blinkInterval - Self.blinkDuration
        let strideHop = profile.strideHop * stage.scale * Self.arc(strideElapsed / Self.strideStepInterval)
        return Motion(
            pose: blinking ? .blink : (strideToggle ? .walkB : .walkA),
            hop: strideHop + CGFloat(beatEnvelope) * 1.5 * stage.scale
        )
    }

    private mutating func stepSprinting(
        dt: Double,
        segments: [MenuBarWalkSegment],
        profile: MenuBarPetMotionProfile,
        stage: Stage
    ) -> Motion {
        behaviorElapsed += dt
        strideElapsed += dt
        let speed = (Self.walkBaseSpeed + Self.walkEnergyBoost * CGFloat(fastEnergy)) * profile.sprintSpeed
        move(distance: speed * CGFloat(dt), segments: segments, profile: profile, stage: stage)

        if strideElapsed >= Self.sprintStrideInterval {
            strideElapsed -= Self.sprintStrideInterval
            strideToggle.toggle()
            if strideToggle {
                emitDust(stage: stage)
            }
        }
        let lean = -forward * Self.degrees(12)
        let sway = (strideToggle ? 1 : -1) * Self.degrees(profile.sprintSway)
        return Motion(
            pose: strideToggle ? .dash : .walkB,
            hop: profile.strideHop * 0.5 * stage.scale * Self.arc(strideElapsed / Self.sprintStrideInterval),
            rotation: lean + sway
        )
    }

    private mutating func stepJamming(dt: Double, beat: Bool, profile: MenuBarPetMotionProfile, stage: Stage) -> Motion {
        behaviorElapsed += dt
        let hype = fastEnergy >= Self.hypeThreshold
        if beat {
            let energy = CGFloat(min(1.2, 0.6 + 0.6 * fastEnergy))
            startLeap(height: min(stage.headroom * 0.42, 7 * stage.scale) * profile.jump * energy, duration: Self.beatHopDuration)
            emit(beatParity == 0 ? .note : .doubleNote, stage: stage)
            if hype, beatCountTotal % 4 == 0 {
                emit(.sparkle, stage: stage)
            }
        }
        let side: CGFloat = beatParity == 0 ? 1 : -1
        return Motion(
            pose: hype ? .hype : (beatParity == 0 ? .beatLeft : .beatRight),
            rotation: side * Self.degrees(10) * CGFloat(beatEnvelope),
            offsetX: side * stage.scale * CGFloat(beatEnvelope)
        )
    }

    private mutating func stepTrick(
        dt: Double,
        segment: MenuBarWalkSegment,
        profile: MenuBarPetMotionProfile,
        stage: Stage
    ) -> Motion {
        let wasCrouching = behaviorElapsed < Self.trickCrouchDuration
        behaviorElapsed += dt
        if behaviorElapsed < Self.trickCrouchDuration {
            return Motion(pose: .walkA, scaleX: 1 + 0.12 * profile.squash, scaleY: 1 - 0.14 * profile.squash)
        }
        if wasCrouching {
            let height = min(stage.headroom * 0.82, 13 * stage.scale) * profile.jump
            startLeap(height: height, duration: behaviorDuration - Self.trickCrouchDuration)
            emit(.sparkle, stage: stage)
        }
        let progress = min(1, (behaviorElapsed - Self.trickCrouchDuration) / (behaviorDuration - Self.trickCrouchDuration))
        if behaviorElapsed >= behaviorDuration {
            begin(nextBehavior())
        }
        let turn = CGFloat(progress * progress * (3 - 2 * progress)) * 2 * .pi
        switch trickStyle {
        case .flip:
            return Motion(pose: .air, scaleX: 0.84, scaleY: 0.84, rotation: forward * turn)
        case .roll:
            return Motion(pose: .air, scaleX: 0.84, scaleY: 0.84, rotation: -forward * turn)
        case .hover:
            return Motion(pose: Int(behaviorElapsed / 0.08) % 2 == 0 ? .air : .hype)
        case .starJump:
            return Motion(pose: progress > 0.3 && progress < 0.7 ? .hype : .air)
        case .pounce:
            x = min(segment.maxX, max(segment.minX, x + forward * 70 * stage.scale * CGFloat(dt)))
            return Motion(pose: .dash, rotation: -forward * Self.degrees(14) * CGFloat(1 - 2 * progress))
        }
    }

    private mutating func stepChilling(dt: Double, profile: MenuBarPetMotionProfile) -> Motion {
        let previous = behaviorElapsed
        behaviorElapsed += dt
        // Looks left and right, grooming between glances.
        if Int(behaviorElapsed / Self.lookAroundInterval) != Int(previous / Self.lookAroundInterval) {
            facingLeft.toggle()
        }
        let jiggle = (profile.squash - 1) * 0.1 * CGFloat(sin(behaviorElapsed * 2 * .pi * 1.6))
        return Motion(
            pose: Int(behaviorElapsed / 0.7) % 2 == 0 ? .blink : .walkA,
            scaleX: 1 + jiggle,
            scaleY: 1 - jiggle
        )
    }

    private static func degrees(_ value: CGFloat) -> CGFloat {
        value * .pi / 180
    }

    /// Floats a particle above the pet when the bar has room, else off its back shoulder.
    private mutating func emit(_ kind: MenuBarPetParticleKind, stage: Stage) {
        let size = stage.particleSize
        let roomAbove = stage.headroom >= size + stage.scale
        let particle = if roomAbove {
            MenuBarPetParticle(
                kind: kind,
                x: x + stage.spriteWidth / 2 - size / 2 + forward * 3 * stage.scale,
                y: stage.baselineY + stage.spriteHeight - 2 * stage.scale,
                vx: forward * 2 * stage.scale,
                vy: 8 * stage.scale
            )
        } else {
            MenuBarPetParticle(
                kind: kind,
                x: facingLeft ? x + stage.spriteWidth - stage.scale : x - size + stage.scale,
                y: stage.baselineY + stage.spriteHeight * 0.45,
                vx: -forward * 6 * stage.scale,
                vy: 5 * stage.scale
            )
        }
        particles.spawn(particle)
    }

    private mutating func emitDust(stage: Stage) {
        particles.spawn(MenuBarPetParticle(
            kind: .dust,
            x: facingLeft ? x + stage.spriteWidth - stage.scale : x - stage.particleSize + stage.scale,
            y: max(0, stage.baselineY - stage.scale),
            vx: -forward * 10 * stage.scale,
            vy: 2 * stage.scale
        ))
    }

    private mutating func advanceParticles(dt: Double) {
        for slot in 0..<MenuBarPetParticles.capacity {
            guard var particle = particles[slot] else { continue }
            particle.age += dt
            particle.x += particle.vx * CGFloat(dt)
            particle.y += particle.vy * CGFloat(dt)
            particles[slot] = particle.age < particle.kind.life ? particle : nil
        }
    }

    /// Fits a value into `[low, high]`, or centres it when the range is too small to hold it.
    private static func fit(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
        low <= high ? min(high, max(low, value)) : (low + high) / 2
    }

    /// Clamps the drawn sprite and particles inside the menu bar window and the walkable segment, then
    /// packages the tick's render state.
    private mutating func render(_ motion: Motion, stage: Stage, segment: MenuBarWalkSegment?) -> MenuBarPetRenderState {
        let width = stage.spriteWidth
        let height = stage.spriteHeight
        let cosine = abs(cos(motion.rotation))
        let sine = abs(sin(motion.rotation))
        let boxWidth = width * motion.scaleX * cosine + height * motion.scaleY * sine
        let boxHeight = width * motion.scaleX * sine + height * motion.scaleY * cosine
        let restCenterY = stage.baselineY + height * motion.scaleY / 2
        let hop = Self.fit(motion.hop, boxHeight / 2 - restCenterY, stage.windowHeight - boxHeight / 2 - restCenterY)
        var centerX = x + width / 2 + motion.offsetX
        if let segment {
            centerX = Self.fit(
                centerX,
                segment.minX - Self.blockedClearance + boxWidth / 2,
                segment.maxX + width + Self.blockedClearance - boxWidth / 2
            )
            let size = stage.particleSize
            for slot in 0..<MenuBarPetParticles.capacity {
                guard var particle = particles[slot] else { continue }
                particle.x = Self.fit(particle.x, segment.minX, segment.maxX + width - size)
                particle.y = Self.fit(particle.y, 0, stage.windowHeight - size)
                particles[slot] = particle
            }
        }
        return MenuBarPetRenderState(
            x: x,
            hopOffsetY: hop,
            scaleX: motion.scaleX,
            scaleY: motion.scaleY,
            rotationZ: motion.rotation,
            offsetX: centerX - x - width / 2,
            opacity: motion.opacity,
            pose: motion.pose,
            facingLeft: facingLeft,
            behavior: behavior,
            spriteFrame: CGRect(
                x: centerX - boxWidth / 2,
                y: restCenterY + hop - boxHeight / 2,
                width: boxWidth,
                height: boxHeight
            ),
            particles: particles
        )
    }
}
