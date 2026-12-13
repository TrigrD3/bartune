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

    let windowFrame: CGRect
    let segments: [MenuBarWalkSegment]

    /// Computes walkable menu bar segments for notched (left + right of notch) and non-notched displays.
    static func make(
        screenFrame: CGRect,
        visibleFrame: CGRect,
        auxiliaryTopLeftArea: CGRect?,
        auxiliaryTopRightArea: CGRect?,
        petWidth: CGFloat = spriteSize.width
    ) -> MenuBarWalkTrack {
        if let leftArea = auxiliaryTopLeftArea, let rightArea = auxiliaryTopRightArea {
            let barBottom = min(leftArea.minY, rightArea.minY)
            let barTop = max(leftArea.maxY, rightArea.maxY)
            let windowFrame = CGRect(
                x: screenFrame.minX,
                y: barBottom,
                width: screenFrame.width,
                height: max(20, barTop - barBottom)
            )
            var segments: [MenuBarWalkSegment] = []
            let leftMinX = leftArea.minX - screenFrame.minX + appleLogoInset
            let leftMaxX = leftArea.maxX - screenFrame.minX - petWidth - notchEdgePadding
            if leftMaxX >= leftMinX {
                segments.append(MenuBarWalkSegment(minX: leftMinX, maxX: leftMaxX))
            }
            let rightMinX = rightArea.minX - screenFrame.minX + notchEdgePadding
            let rightMaxX = rightArea.maxX - screenFrame.minX - petWidth - trailingEdgeInset
            if rightMaxX >= rightMinX {
                segments.append(MenuBarWalkSegment(minX: rightMinX, maxX: rightMaxX))
            }
            let fallbackMax = max(appleLogoInset, screenFrame.width - petWidth - trailingEdgeInset)
            let resolved = segments.isEmpty ? [MenuBarWalkSegment(minX: appleLogoInset, maxX: fallbackMax)] : segments
            return MenuBarWalkTrack(windowFrame: windowFrame, segments: resolved)
        }

        let barHeight = max(24, screenFrame.maxY - visibleFrame.maxY)
        let windowFrame = CGRect(
            x: screenFrame.minX,
            y: screenFrame.maxY - barHeight,
            width: screenFrame.width,
            height: barHeight
        )
        let maxX = max(appleLogoInset, screenFrame.width - petWidth - trailingEdgeInset)
        return MenuBarWalkTrack(
            windowFrame: windowFrame,
            segments: [MenuBarWalkSegment(minX: appleLogoInset, maxX: maxX)]
        )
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
    case walking
    case jamming
    case crossingNotch
}

/// Pure visual pose produced by `MenuBarPetEngine` for one animation tick.
struct MenuBarPetRenderState: Equatable, Sendable {
    let x: CGFloat
    let hopOffsetY: CGFloat
    let scaleX: CGFloat
    let scaleY: CGFloat
    let opacity: CGFloat
    let pose: MenuBarPetPose
    let facingLeft: Bool
    let behavior: MenuBarPetBehavior
}

/// Per-tick playback and environment inputs for `MenuBarPetEngine`.
struct MenuBarPetInput: Equatable, Sendable {
    var isPlaying: Bool
    var levels: VisualizerLevels = .silent
    var usesLiveAudio: Bool = false
    var reduceMotion: Bool = false
    var track: MenuBarWalkTrack
}

/// Pure, deterministic state machine driving walking, notch crossings, sleep/idle, and beat jamming.
struct MenuBarPetEngine: Equatable, Sendable {
    static let silenceSleepDelay = 1.5
    static let silentLoudnessThreshold: Float = 0.03
    static let syntheticBeatInterval = 0.5
    static let walkPhaseDuration = 5.0
    static let jamPhaseDuration = 4.0
    static let walkBaseSpeed: CGFloat = 28
    static let walkEnergyBoost: CGFloat = 14
    static let notchCrossDuration = 0.36
    static let beatEnvelopeDecaySeconds = 0.18
    static let hypeEnergyThreshold: Float = 0.55
    static let hypeLoudnessThreshold: Float = 0.45
    static let strideStepInterval = 0.22

    private(set) var x: CGFloat = 0
    private(set) var segmentIndex = 0
    private(set) var facingLeft = false
    private(set) var behavior: MenuBarPetBehavior = .sleeping
    private(set) var beatParity = 0
    private(set) var beatCountTotal: UInt32 = 0
    private(set) var beatEnvelope: Float = 0
    private(set) var energyEMA: Float = 0

    private var phaseElapsed = 0.0
    private var strideElapsed = 0.0
    private var strideToggle = false
    private var silenceElapsed = 0.0
    private var syntheticBeatElapsed = 0.0
    private var lastLiveBeatCount: UInt32?
    private var notchCrossElapsed = 0.0
    private var notchFromSegment = 0
    private var notchToSegment = 0

    /// Advances the pet by `rawDT` seconds and returns the pose to draw on the sprite layer.
    mutating func advance(dt rawDT: Double, input: MenuBarPetInput) -> MenuBarPetRenderState {
        let dt = min(0.2, max(0, rawDT))
        let segments = input.track.segments
        segmentIndex = min(max(0, segmentIndex), max(0, segments.count - 1))
        let activeSegment = segments[segmentIndex]
        if behavior != .crossingNotch {
            x = min(activeSegment.maxX, max(activeSegment.minX, x))
        }

        silenceElapsed = (input.usesLiveAudio && input.levels.loudness < Self.silentLoudnessThreshold) ? (silenceElapsed + dt) : 0
        let shouldSleep = !input.isPlaying || input.reduceMotion || (input.usesLiveAudio && silenceElapsed >= Self.silenceSleepDelay)
        if shouldSleep {
            behavior = .sleeping
            beatEnvelope = 0
            phaseElapsed = 0
            return MenuBarPetRenderState(
                x: x,
                hopOffsetY: 0,
                scaleX: 1,
                scaleY: 1,
                opacity: 1,
                pose: .sleep,
                facingLeft: facingLeft,
                behavior: .sleeping
            )
        }

        if behavior == .sleeping {
            behavior = .walking
            phaseElapsed = 0
        }

        updateBeatSignal(dt: dt, levels: input.levels, usesLiveAudio: input.usesLiveAudio)

        let isHype = input.usesLiveAudio
            ? (energyEMA >= Self.hypeEnergyThreshold && input.levels.loudness >= Self.hypeLoudnessThreshold && beatEnvelope > 0.35)
            : (beatCountTotal > 0 && beatCountTotal % 4 == 0 && beatEnvelope > 0.35)

        switch behavior {
        case .crossingNotch:
            return stepNotchCrossing(dt: dt, segments: segments)
        case .walking:
            return stepWalking(dt: dt, segments: segments, isHype: isHype)
        case .jamming:
            return stepJamming(dt: dt, isHype: isHype)
        case .sleeping:
            return MenuBarPetRenderState(
                x: x,
                hopOffsetY: 0,
                scaleX: 1,
                scaleY: 1,
                opacity: 1,
                pose: .sleep,
                facingLeft: facingLeft,
                behavior: .sleeping
            )
        }
    }

    private mutating func updateBeatSignal(dt: Double, levels: VisualizerLevels, usesLiveAudio: Bool) {
        if usesLiveAudio {
            let energyAlpha = Float(1 - exp(-dt / 1.0))
            energyEMA += (levels.loudness - energyEMA) * energyAlpha
            let beatTriggered: Bool = if let previous = lastLiveBeatCount {
                levels.beatCount != previous
            } else {
                levels.beatPulse >= 0.8
            }
            lastLiveBeatCount = levels.beatCount
            if beatTriggered {
                beatEnvelope = 1
                beatCountTotal &+= 1
                beatParity = Int(levels.beatCount % 2)
            } else {
                let decayed = beatEnvelope * Float(exp(-dt / Self.beatEnvelopeDecaySeconds))
                beatEnvelope = max(levels.beatPulse * 0.75, decayed)
            }
        } else {
            lastLiveBeatCount = nil
            energyEMA = 0.5
            syntheticBeatElapsed += dt
            if syntheticBeatElapsed >= Self.syntheticBeatInterval {
                syntheticBeatElapsed -= Self.syntheticBeatInterval
                beatEnvelope = 1
                beatCountTotal &+= 1
                beatParity = Int(beatCountTotal % 2)
            } else {
                beatEnvelope *= Float(exp(-dt / Self.beatEnvelopeDecaySeconds))
            }
        }
    }

    private mutating func stepNotchCrossing(dt: Double, segments: [MenuBarWalkSegment]) -> MenuBarPetRenderState {
        guard let fromSeg = segments.indices.contains(notchFromSegment) ? segments[notchFromSegment] : nil,
              let toSeg = segments.indices.contains(notchToSegment) ? segments[notchToSegment] : nil
        else {
            behavior = .walking
            return MenuBarPetRenderState(
                x: x,
                hopOffsetY: 0,
                scaleX: 1,
                scaleY: 1,
                opacity: 1,
                pose: .walkA,
                facingLeft: facingLeft,
                behavior: .walking
            )
        }
        notchCrossElapsed += dt
        let progress = min(1.0, notchCrossElapsed / Self.notchCrossDuration)
        let movingRight = notchToSegment > notchFromSegment
        let departureX = movingRight ? fromSeg.maxX : fromSeg.minX
        let landingX = movingRight ? toSeg.minX : toSeg.maxX
        let hop = CGFloat(sin(progress * Double.pi) * 4.5)
        let opacity: CGFloat
        if progress < 0.5 {
            x = departureX
            opacity = CGFloat(max(0, 1 - progress / 0.35))
        } else {
            x = landingX
            opacity = CGFloat(max(0, (progress - 0.65) / 0.35))
        }
        if progress >= 1.0 {
            segmentIndex = notchToSegment
            x = landingX
            behavior = .walking
            phaseElapsed = 0
        }
        return MenuBarPetRenderState(
            x: x,
            hopOffsetY: hop,
            scaleX: 1,
            scaleY: 1,
            opacity: opacity,
            pose: .walkB,
            facingLeft: facingLeft,
            behavior: behavior
        )
    }

    private mutating func stepWalking(
        dt: Double,
        segments: [MenuBarWalkSegment],
        isHype: Bool
    ) -> MenuBarPetRenderState {
        let seg = segments[segmentIndex]
        phaseElapsed += dt
        strideElapsed += dt
        let speed = Self.walkBaseSpeed + Self.walkEnergyBoost * CGFloat(energyEMA)
        x += (facingLeft ? -1 : 1) * speed * CGFloat(dt)

        if !facingLeft, x >= seg.maxX {
            x = seg.maxX
            if segmentIndex + 1 < segments.count {
                notchFromSegment = segmentIndex
                notchToSegment = segmentIndex + 1
                notchCrossElapsed = 0
                behavior = .crossingNotch
            } else {
                facingLeft = true
            }
        } else if facingLeft, x <= seg.minX {
            x = seg.minX
            if segmentIndex > 0 {
                notchFromSegment = segmentIndex
                notchToSegment = segmentIndex - 1
                notchCrossElapsed = 0
                behavior = .crossingNotch
            } else {
                facingLeft = false
            }
        }

        if strideElapsed >= Self.strideStepInterval {
            strideElapsed -= Self.strideStepInterval
            strideToggle.toggle()
        }

        if behavior == .walking, phaseElapsed >= Self.walkPhaseDuration {
            behavior = .jamming
            phaseElapsed = 0
        }

        let pose: MenuBarPetPose = isHype ? .hype : (strideToggle ? .walkB : .walkA)
        return MenuBarPetRenderState(
            x: x,
            hopOffsetY: CGFloat(beatEnvelope) * 2.0,
            scaleX: 1,
            scaleY: 1,
            opacity: 1,
            pose: pose,
            facingLeft: facingLeft,
            behavior: behavior
        )
    }

    private mutating func stepJamming(dt: Double, isHype: Bool) -> MenuBarPetRenderState {
        phaseElapsed += dt
        let env = CGFloat(beatEnvelope)
        let pose: MenuBarPetPose
        let hop: CGFloat
        let scaleX: CGFloat
        let scaleY: CGFloat
        if isHype {
            pose = .hype
            hop = env * 4.0
            scaleX = 1 - 0.04 * env
            scaleY = 1 + 0.08 * env
        } else if beatEnvelope > 0.28 {
            pose = beatParity == 0 ? .beatLeft : .beatRight
            hop = env * 2.5
            scaleX = 1 + 0.06 * env
            scaleY = 1 - 0.06 * env
        } else {
            pose = .walkA
            hop = 0
            scaleX = 1
            scaleY = 1
        }
        if phaseElapsed >= Self.jamPhaseDuration {
            behavior = .walking
            phaseElapsed = 0
        }
        return MenuBarPetRenderState(
            x: x,
            hopOffsetY: hop,
            scaleX: scaleX,
            scaleY: scaleY,
            opacity: 1,
            pose: pose,
            facingLeft: facingLeft,
            behavior: behavior
        )
    }
}
