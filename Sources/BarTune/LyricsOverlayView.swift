import SwiftUI
import AppKit

struct EqualizerIconView: View {
    let isPlaying: Bool
    let tint: Color
    let lowCPUMode: Bool
    let style: VisualizerStyle
    let width: Double
    /// The player's analyzed audio to draw; nil draws the Animated loop.
    var liveLevels: VisualizerLevelStore?
    /// Seconds the drawing trails the capture, so it moves with what the speakers play.
    var outputLatency: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let w = CGFloat(width)
        CALayerEqualizerView(
            isPlaying: isPlaying,
            tint: NSColor(tint),
            style: style,
            width: w,
            reduceMotion: reduceMotion,
            lowCPUMode: lowCPUMode,
            liveLevels: liveLevels,
            outputLatency: outputLatency
        )
        .frame(width: w, height: 12)
    }
}

struct CALayerEqualizerView: NSViewRepresentable {
    let isPlaying: Bool
    let tint: NSColor
    let style: VisualizerStyle
    let width: CGFloat
    let reduceMotion: Bool
    let lowCPUMode: Bool
    var liveLevels: VisualizerLevelStore?
    var outputLatency: Double = 0

    func makeNSView(context: Context) -> EqualizerLayerHostView {
        let view = EqualizerLayerHostView()
        view.update(self)
        return view
    }

    func updateNSView(_ nsView: EqualizerLayerHostView, context: Context) {
        nsView.update(self)
    }

    static func dismantleNSView(_ nsView: EqualizerLayerHostView, coordinator _: ()) {
        nsView.tearDown()
    }
}

final class EqualizerLayerHostView: NSView {
    private var currentStyle: VisualizerStyle?
    private var currentWidth: CGFloat = 0
    private var currentIsPlaying: Bool = false
    private var currentReduceMotion: Bool = false
    private var currentLowCPUMode: Bool = false
    private var currentTint: NSColor = .labelColor
    private var currentLiveLevels: VisualizerLevelStore?
    private var currentOutputLatency: Double = 0
    private(set) var itemLayers: [CALayer] = []
    private var lastBuiltWidth: CGFloat = 0
    private var liveTimer: Timer?
    private var lastLiveTick: Double?
    private var motion = VisualizerMotionState()

    private var liveTickInterval: Double { currentLowCPUMode ? 1.0 / 15 : 1.0 / 30 }
    var isDrawingLiveLevels: Bool { liveTimer != nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        if itemLayers.isEmpty || abs(bounds.width - lastBuiltWidth) > 0.5 {
            rebuildIfNeeded(forceLayout: true)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentsScale()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateContentsScale()
        applyTint()
    }

    func update(_ props: CALayerEqualizerView) {
        let needsRebuild = currentStyle != props.style || abs(currentWidth - props.width) > 0.5 || itemLayers.isEmpty
        let animationChanged = currentIsPlaying != props.isPlaying
            || currentReduceMotion != props.reduceMotion
            || currentLowCPUMode != props.lowCPUMode
            || currentLiveLevels !== props.liveLevels
        let tintChanged = currentTint != props.tint

        currentStyle = props.style
        currentWidth = props.width
        currentIsPlaying = props.isPlaying
        currentReduceMotion = props.reduceMotion
        currentLowCPUMode = props.lowCPUMode
        currentTint = props.tint
        currentLiveLevels = props.liveLevels
        currentOutputLatency = props.outputLatency

        if needsRebuild {
            rebuildIfNeeded(forceLayout: true)
        } else {
            if tintChanged {
                applyTint()
            }
            if animationChanged {
                applyAnimations()
            }
        }
    }

    func tearDown() {
        stopLiveTimer()
        for item in itemLayers {
            item.removeAllAnimations()
            if currentStyle == .note {
                item.contents = nil
            }
            item.removeFromSuperlayer()
        }
        itemLayers.removeAll()
    }

    private var resolvedBackingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    private func updateContentsScale() {
        let scale = resolvedBackingScale
        switch currentStyle {
        case .vinyl:
            if let container = itemLayers.first, let subs = container.sublayers {
                for sub in subs {
                    sub.contentsScale = scale
                }
            }
        case .note:
            itemLayers.first?.contentsScale = scale
        case .wave:
            waveShape?.contentsScale = scale
        case .bars, .dots, .none:
            break
        }
    }

    private func rebuildIfNeeded(forceLayout: Bool) {
        guard forceLayout, let root = layer, let style = currentStyle else { return }
        tearDown()
        lastBuiltWidth = bounds.width

        let w = max(1, currentWidth > 0 ? currentWidth : bounds.width)
        let h: CGFloat = 12
        let scale = resolvedBackingScale

        switch style {
        case .bars:
            let barCount = max(3, min(8, Int((Double(w) / 4.2).rounded())))
            let barW: CGFloat = 2.2
            let spacing: CGFloat = 2.0
            let totalW = CGFloat(barCount) * barW + CGFloat(max(0, barCount - 1)) * spacing
            let startX = max(0, (w - totalW) / 2)
            for idx in 0..<barCount {
                let bar = CALayer()
                bar.anchorPoint = CGPoint(x: 0.5, y: 0.0)
                bar.bounds = CGRect(x: 0, y: 0, width: barW, height: 11.0)
                bar.position = CGPoint(x: startX + CGFloat(idx) * (barW + spacing) + barW / 2, y: 0)
                bar.cornerRadius = barW / 2
                root.addSublayer(bar)
                itemLayers.append(bar)
            }

        case .dots:
            let dotCount = max(3, min(7, Int((Double(w) / 5.5).rounded())))
            let baseSize: CGFloat = 3.2
            let spacing: CGFloat = 2.5
            let totalW = CGFloat(dotCount) * baseSize + CGFloat(max(0, dotCount - 1)) * spacing
            let startX = max(0, (w - totalW) / 2)
            for idx in 0..<dotCount {
                let dot = CALayer()
                dot.bounds = CGRect(x: 0, y: 0, width: baseSize, height: baseSize)
                dot.position = CGPoint(x: startX + CGFloat(idx) * (baseSize + spacing) + baseSize / 2, y: h / 2)
                dot.cornerRadius = baseSize / 2
                root.addSublayer(dot)
                itemLayers.append(dot)
            }

        case .vinyl:
            let container = CALayer()
            container.bounds = CGRect(x: 0, y: 0, width: 12, height: 12)
            container.position = CGPoint(x: w / 2, y: h / 2)

            let outer = CAShapeLayer()
            outer.path = CGPath(ellipseIn: CGRect(x: 0.7, y: 0.7, width: 10.6, height: 10.6), transform: nil)
            outer.fillColor = nil
            outer.lineWidth = 1.4
            outer.contentsScale = scale
            container.addSublayer(outer)

            let arc = CAShapeLayer()
            let arcPath = CGMutablePath()
            arcPath.addArc(center: CGPoint(x: 6, y: 6), radius: 3.1, startAngle: 0, endAngle: .pi * 0.7, clockwise: false)
            arc.path = arcPath
            arc.fillColor = nil
            arc.lineWidth = 1.0
            arc.contentsScale = scale
            container.addSublayer(arc)

            let centerDot = CALayer()
            centerDot.bounds = CGRect(x: 0, y: 0, width: 2.5, height: 2.5)
            centerDot.position = CGPoint(x: 6, y: 6)
            centerDot.cornerRadius = 1.25
            container.addSublayer(centerDot)

            root.addSublayer(container)
            itemLayers.append(container)

        case .note:
            let noteLayer = CALayer()
            noteLayer.bounds = CGRect(x: 0, y: 0, width: 12, height: 12)
            noteLayer.position = CGPoint(x: w / 2, y: h / 2)
            noteLayer.contentsGravity = .resizeAspect
            noteLayer.contentsScale = scale
            root.addSublayer(noteLayer)
            itemLayers.append(noteLayer)

        case .wave:
            let container = CALayer()
            container.frame = CGRect(x: 0, y: 0, width: w, height: h)
            container.masksToBounds = true
            let shape = CAShapeLayer()
            shape.frame = container.bounds
            shape.fillColor = nil
            shape.lineWidth = 1.6
            shape.lineCap = .round
            shape.lineJoin = .round
            shape.contentsScale = scale
            container.addSublayer(shape)
            root.addSublayer(container)
            itemLayers.append(container)
        }

        applyTint()
        applyAnimations()
    }

    private func applyTint() {
        guard let style = currentStyle else { return }
        var resolvedTint = currentTint
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedTint = currentTint.usingColorSpace(.sRGB) ?? currentTint
        }
        let cgColor = resolvedTint.cgColor
        switch style {
        case .bars, .dots:
            for item in itemLayers {
                item.backgroundColor = cgColor
            }
        case .vinyl:
            guard let container = itemLayers.first, let subs = container.sublayers, subs.count >= 3 else { return }
            (subs[0] as? CAShapeLayer)?.strokeColor = cgColor
            (subs[1] as? CAShapeLayer)?.strokeColor = resolvedTint.withAlphaComponent(0.65).cgColor
            subs[2].backgroundColor = cgColor
        case .note:
            guard let noteLayer = itemLayers.first else { return }
            let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            if let symbol = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?
                .withSymbolConfiguration(cfg) {
                let tinted = NSImage(size: symbol.size, flipped: false) { [resolvedTint] rect in
                    symbol.draw(in: rect)
                    resolvedTint.set()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                noteLayer.contents = tinted
            }
        case .wave:
            waveShape?.strokeColor = cgColor
        }
    }

    private var waveShape: CAShapeLayer? {
        itemLayers.first?.sublayers?.first as? CAShapeLayer
    }

    private var frameRange: CAFrameRateRange {
        currentLowCPUMode
            ? CAFrameRateRange(minimum: 10, maximum: 15, preferred: 10)
            : CAFrameRateRange(minimum: 24, maximum: 60, preferred: 30)
    }

    private func applyAnimations() {
        guard let style = currentStyle else { return }
        stopLiveTimer()
        let shouldAnimate = currentIsPlaying && !currentReduceMotion
        let frameRange = frameRange
        waveShape?.removeAllAnimations()
        if shouldAnimate, currentLiveLevels != nil {
            for item in itemLayers {
                item.removeAllAnimations()
            }
            startLiveTimer()
            return
        }

        for (idx, item) in itemLayers.enumerated() {
            item.removeAllAnimations()
            switch style {
            case .bars:
                if shouldAnimate {
                    let anim = CABasicAnimation(keyPath: "transform.scale.y")
                    anim.fromValue = 0.28
                    anim.toValue = 1.0
                    anim.duration = 0.34
                    anim.autoreverses = true
                    anim.repeatCount = .infinity
                    anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    anim.timeOffset = Double(idx) * 0.14
                    anim.preferredFrameRateRange = frameRange
                    item.add(anim, forKey: "barBounce")
                    item.transform = CATransform3DIdentity
                } else {
                    item.transform = CATransform3DMakeScale(1.0, 0.25, 1.0)
                }

            case .dots:
                if shouldAnimate {
                    let anim = CABasicAnimation(keyPath: "transform.scale")
                    anim.fromValue = 0.52
                    anim.toValue = 1.0
                    anim.duration = 0.36
                    anim.autoreverses = true
                    anim.repeatCount = .infinity
                    anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    anim.timeOffset = Double(idx) * 0.13
                    anim.preferredFrameRateRange = frameRange
                    item.add(anim, forKey: "dotPulse")
                    item.transform = CATransform3DIdentity
                } else {
                    item.transform = CATransform3DMakeScale(0.55, 0.55, 1.0)
                }

            case .vinyl:
                if shouldAnimate {
                    let anim = CABasicAnimation(keyPath: "transform.rotation.z")
                    anim.fromValue = 0.0
                    anim.toValue = -Double.pi * 2.0
                    anim.duration = 3.0
                    anim.repeatCount = .infinity
                    anim.preferredFrameRateRange = frameRange
                    item.transform = CATransform3DIdentity
                    item.add(anim, forKey: "vinylSpin")
                } else {
                    item.transform = CATransform3DIdentity
                }

            case .note:
                if shouldAnimate {
                    let anim = CABasicAnimation(keyPath: "transform.scale")
                    anim.fromValue = 0.88
                    anim.toValue = 1.02
                    anim.duration = 0.65
                    anim.autoreverses = true
                    anim.repeatCount = .infinity
                    anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    anim.preferredFrameRateRange = frameRange
                    item.add(anim, forKey: "notePulse")
                    item.transform = CATransform3DIdentity
                } else {
                    item.transform = CATransform3DMakeScale(0.9, 0.9, 1.0)
                }

            case .wave:
                guard let shape = waveShape else { break }
                let wavelength = VisualizerPose.waveLength(width: currentWidth)
                let amplitude = currentIsPlaying ? 12 * 0.38 : VisualizerPose.restingWaveAmplitude
                shape.path = Self.path(through: VisualizerPose.animatedWavePoints(width: currentWidth, height: 12, amplitude: amplitude))
                if shouldAnimate {
                    let anim = CABasicAnimation(keyPath: "transform.translation.x")
                    anim.fromValue = 0
                    anim.toValue = -wavelength
                    anim.duration = 2 * .pi / VisualizerMotionState.waveRadiansPerSecond
                    anim.repeatCount = .infinity
                    anim.preferredFrameRateRange = frameRange
                    shape.add(anim, forKey: "waveScroll")
                }
            }
        }
    }

    private func startLiveTimer() {
        lastLiveTick = nil
        liveTimer = MainModeScheduling.scheduledTimer(timeInterval: liveTickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tickLive()
            }
        }
        tickLive()
    }

    private func stopLiveTimer() {
        liveTimer?.invalidate()
        liveTimer = nil
    }

    private func tickLive() {
        let now = ProcessInfo.processInfo.systemUptime
        let levels = currentLiveLevels?.levels(at: now - currentOutputLatency) ?? .silent
        let elapsed = lastLiveTick.map { now - $0 } ?? 0
        lastLiveTick = now
        applyLiveFrame(levels, elapsed: elapsed)
    }

    /// Draws `levels`, easing from the current pose over one tick; `elapsed` advances the wave and the record.
    func applyLiveFrame(_ levels: VisualizerLevels, elapsed: Double) {
        guard let style = currentStyle else { return }
        motion.advance(by: elapsed, levels: levels)
        switch style {
        case .bars:
            for (bar, scale) in zip(itemLayers, VisualizerPose.barScales(levels, count: itemLayers.count)) {
                ease(bar, to: CATransform3DMakeScale(1, scale, 1))
            }
        case .dots:
            for (dot, scale) in zip(itemLayers, VisualizerPose.dotScales(levels, count: itemLayers.count)) {
                ease(dot, to: CATransform3DMakeScale(scale, scale, 1))
            }
        case .vinyl:
            let scale = VisualizerPose.vinylScale(levels)
            for record in itemLayers {
                ease(record, to: CATransform3DScale(CATransform3DMakeRotation(motion.vinylAngle, 0, 0, 1), scale, scale, 1))
            }
        case .note:
            let scale = VisualizerPose.noteScale(levels)
            for note in itemLayers {
                ease(note, to: CATransform3DMakeScale(scale, scale, 1))
            }
        case .wave:
            guard let shape = waveShape else { return }
            let points = VisualizerPose.wavePoints(
                levels,
                phase: motion.wavePhase,
                width: currentWidth,
                height: 12,
                pointCount: VisualizerPose.wavePointCount(width: currentWidth)
            )
            let path = Self.path(through: points)
            let anim = CABasicAnimation(keyPath: "path")
            anim.fromValue = shape.presentation()?.path ?? shape.path
            anim.toValue = path
            anim.duration = liveTickInterval
            anim.preferredFrameRateRange = frameRange
            shape.path = path
            // Keyed like the implicit animation the assignment adds, so this one replaces it.
            shape.add(anim, forKey: "path")
        }
    }

    /// Eases `layer` to `transform` over one tick, at the overlay's frame rate.
    private func ease(_ layer: CALayer, to transform: CATransform3D) {
        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = NSValue(caTransform3D: layer.presentation()?.transform ?? layer.transform)
        anim.toValue = NSValue(caTransform3D: transform)
        anim.duration = liveTickInterval
        anim.preferredFrameRateRange = frameRange
        layer.transform = transform
        layer.add(anim, forKey: "transform")
    }

    private static func path(through points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: points)
        return path
    }
}

struct KaraokeLineView: View {
    let text: String
    let state: LyricsState
    var line: LyricLine?
    var nextTimestamp: Double?
    let font: Font
    /// Same font as `font`, for measuring word boundaries; nil keeps the character-share edge.
    var measureFont: NSFont?
    let unsungColor: Color
    let sungColor: Color
    let karaokeEnabled: Bool
    let isPlaying: Bool
    let lowCPUMode: Bool
    var sweepFrameRate: SweepFrameRate = .fps60
    var glowEnabled: Bool = false
    var wordPopEnabled: Bool = false
    var typingCaretEnabled: Bool = false

    static let caretWidth: CGFloat = 1.5

    func sweepView(for size: CGSize) -> KaraokeSweepView {
        KaraokeSweepView(
            text: text,
            state: state,
            line: line ?? state.activeLine,
            nextTimestamp: nextTimestamp ?? state.activeLineNextTimestamp,
            anchorPosition: state.playbackAnchorPosition,
            anchorInstant: state.playbackAnchorInstant,
            playbackRate: state.playbackRate,
            offsetSeconds: state.activeOffsetSeconds,
            outputLatencyCompensation: state.activeOutputLatencyCompensation,
            clockRevision: state.playbackClockRevision,
            measureFont: measureFont,
            unsungColor: unsungColor,
            sungColor: sungColor,
            karaokeEnabled: karaokeEnabled,
            isPlaying: isPlaying,
            lowCPUMode: lowCPUMode,
            sweepFrameRate: sweepFrameRate,
            glowEnabled: glowEnabled,
            wordPopEnabled: wordPopEnabled,
            typingCaretEnabled: typingCaretEnabled,
            availableWidth: size.width,
            containerHeight: size.height
        )
    }

    var body: some View {
        GeometryReader { container in
            sweepView(for: container.size)
                .frame(width: container.size.width, height: container.size.height, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(text)
                .accessibilityAddTraits(.isStaticText)
                .accessibilityHidden(text.isEmpty)
        }
        .clipped()
    }
}

struct CursorCutoutMask: View {
    let cursorX: CGFloat?
    let spotlightWidth: Double

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            if let cx = cursorX {
                let clearHalf: CGFloat = CGFloat(spotlightWidth) / 2.0
                let feather: CGFloat = 24

                let s1 = max(0, min(1, (cx - clearHalf - feather) / w))
                let s2 = max(s1, min(1, (cx - clearHalf) / w))
                let s3 = max(s2, min(1, (cx + clearHalf) / w))
                let s4 = max(s3, min(1, (cx + clearHalf + feather) / w))

                LinearGradient(
                    stops: [
                        .init(color: .white, location: 0),
                        .init(color: .white, location: s1),
                        .init(color: .clear, location: s2),
                        .init(color: .clear, location: s3),
                        .init(color: .white, location: s4),
                        .init(color: .white, location: 1)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            } else {
                Color.white
            }
        }
    }
}

struct LyricsOverlayView: View {
    @ObservedObject var state: LyricsState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hideSyncedBadge: Bool = false
    @State private var badgeDismissTask: Task<Void, Never>?

    private var increaseContrast: Bool {
        colorSchemeContrast == .increased
    }

    private var activeBackdropColor: Color {
        let opacity = OverlayContrast.barOpacity(
            state.backgroundOpacity,
            increaseContrast: increaseContrast,
            reduceTransparency: reduceTransparency
        )
        if state.themeMode == .albumTint, let colors = state.albumColors {
            return Color(nsColor: colors.backdropNSColor).opacity(opacity)
        }
        return Color(nsColor: .windowBackgroundColor).opacity(opacity)
    }

    private var activeEqualizerColor: Color {
        let themeFallback: Color = if state.themeMode != .system, let colors = state.albumColors {
            Color(nsColor: colors.accentNSColor)
        } else {
            Color.accentColor
        }
        return state.visualizerColorTheme.resolvedColor(fallback: themeFallback)
    }

    private var activeSungColor: Color {
        let themeBase: Color = switch state.themeMode {
        case .system:
            Color.primary
        case .albumAccent:
            if let colors = state.albumColors {
                Color(nsColor: colors.accentNSColor(increaseContrast: increaseContrast))
            } else {
                Color.primary
            }
        case .albumTint:
            Color.white
        }
        return state.lyricsColorPreset.resolvedColor(fallback: themeBase, customHex: state.customLyricsColorHex)
    }

    private var activeUnsungColor: Color {
        let opacity = OverlayContrast.unsungOpacity(themeMode: state.themeMode, increaseContrast: increaseContrast)
        switch state.themeMode {
        case .albumTint:
            return Color.white.opacity(opacity)
        case .system, .albumAccent:
            return Color.primary.opacity(opacity)
        }
    }

    private func syncBadgeForegroundColor(isSynced: Bool) -> Color {
        if isSynced {
            return state.themeMode == .albumTint ? Color.white : Color.green
        }
        return state.themeMode == .albumTint ? Color.white.opacity(0.85) : Color.secondary
    }

    private func syncBadgeBackgroundColor(isSynced: Bool) -> Color {
        if isSynced {
            return state.themeMode == .albumTint ? Color.white.opacity(0.18) : Color.green.opacity(0.14)
        }
        return state.themeMode == .albumTint ? Color.white.opacity(0.12) : Color.primary.opacity(0.08)
    }

    private func handleBadgeAutoDismiss(for status: AudioSyncStatus) {
        badgeDismissTask?.cancel()
        badgeDismissTask = nil
        if status.isFinished {
            hideSyncedBadge = false
            badgeDismissTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                guard !Task.isCancelled else { return }
                hideSyncedBadge = true
            }
        } else {
            hideSyncedBadge = false
        }
    }

    private var leadKaraokeView: some View {
        OverlayHiddenPaused(visibilityState: state.visibilityState) { hidden in
            KaraokeLineView(
                text: state.currentText,
                state: state,
                font: state.fontOption.font(size: state.fontSize, weight: state.fontWeight),
                measureFont: state.fontOption.nsFont(size: state.fontSize, weight: state.fontWeight),
                unsungColor: activeUnsungColor,
                sungColor: activeSungColor,
                karaokeEnabled: state.karaokeAnimationEnabled,
                isPlaying: !hidden && state.isEnabled && state.isPlaying,
                lowCPUMode: state.lowCPUMode,
                sweepFrameRate: state.sweepFrameRate,
                glowEnabled: state.karaokeGlowEnabled,
                wordPopEnabled: state.wordPopEnabled,
                typingCaretEnabled: state.typingCaretEnabled
            )
        }
    }

    var body: some View {
        ZStack(alignment: .leading) {
            activeBackdropColor
                .animation(.easeInOut(duration: 0.45), value: state.albumColors?.accentR)

            HStack(spacing: 7) {
                if state.showEqualizer {
                    OverlayHiddenPaused(visibilityState: state.visibilityState) { hidden in
                        EqualizerIconView(
                            isPlaying: !hidden && state.isEnabled && state.isPlaying && state.animateVisualizer,
                            tint: activeEqualizerColor,
                            lowCPUMode: state.lowCPUMode,
                            style: state.visualizerStyle,
                            width: state.visualizerWidth,
                            liveLevels: state.visualizerDrawsLiveLevels ? state.visualizerLevels : nil,
                            outputLatency: state.outputLatencySeconds
                        )
                    }
                }

                GeometryReader { geo in
                    let totalWidth = geo.size.width
                    let showBacking = totalWidth >= 140
                        && state.separateBackingVocalSweep
                        && state.activeBackingLine != nil
                        && !state.activeBackingText.isEmpty
                    let backingCap = min(150.0, max(0.0, totalWidth * 0.35))

                    HStack(spacing: 7) {
                        ZStack(alignment: .leading) {
                            if state.lineTransitionStyle == .none {
                                leadKaraokeView
                            } else {
                                leadKaraokeView
                                    .id(
                                        "\(state.currentLineId)-\(state.romanizeJapanese)-\(state.romanizeKorean)-\(state.romanizeChinese)-\(state.translateLyrics)-\(state.translationLanguage.rawValue)"
                                    )
                                    .transition(LineTransition.transition(for: state.lineTransitionStyle, reduceMotion: reduceMotion))
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        // Old and new line overlap in one clipped slot, so slides travel the bar instead of spilling out of it.
                        .clipped()
                        .animation(
                            LineTransition.animation(
                                for: state.lineTransitionStyle,
                                duration: state.lineTransitionDuration,
                                reduceMotion: reduceMotion
                            ),
                            value: state.currentLineId
                        )

                        if showBacking, let backingLine = state.activeBackingLine {
                            let backingFontSize = max(9.5, state.fontSize - 2.0)
                            let baseNSFont = state.fontOption.nsFont(size: backingFontSize, weight: state.fontWeight)
                            let backingMeasureFont = NSFontManager.shared.convert(baseNSFont, toHaveTrait: .italicFontMask)
                            let measuredWidth = ceil(
                                (state.activeBackingText as NSString).size(withAttributes: [.font: backingMeasureFont]).width
                            ) + 8
                            OverlayHiddenPaused(visibilityState: state.visibilityState) { hidden in
                                KaraokeLineView(
                                    text: state.activeBackingText,
                                    state: state,
                                    line: backingLine,
                                    nextTimestamp: state.activeBackingEndTimestamp,
                                    font: state.fontOption.font(size: backingFontSize, weight: state.fontWeight).italic(),
                                    measureFont: backingMeasureFont,
                                    unsungColor: activeUnsungColor.opacity(0.75),
                                    sungColor: activeSungColor.opacity(0.85),
                                    karaokeEnabled: state.karaokeAnimationEnabled,
                                    isPlaying: !hidden && state.isEnabled && state.isPlaying,
                                    lowCPUMode: state.lowCPUMode,
                                    sweepFrameRate: state.sweepFrameRate,
                                    glowEnabled: false,
                                    wordPopEnabled: state.wordPopEnabled,
                                    typingCaretEnabled: false
                                )
                            }
                            .id(state.activeBackingLineId)
                            .frame(width: min(backingCap, max(24, measuredWidth)))
                            .clipped()
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .trailing)))
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
                    .animation(.easeInOut(duration: 0.2), value: state.activeBackingLineId)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if state.showTrackTitle, !state.trackSummary.isEmpty, state.trackSummary != "Not Playing" {
                    OverlayHiddenPaused(visibilityState: state.visibilityState) { hidden in
                        HStack(spacing: 5) {
                            MarqueeTrackLabelView(
                                text: state.trackSummary,
                                color: activeUnsungColor,
                                maxWidth: 116,
                                isPlaying: !hidden && state.isEnabled && state.isPlaying,
                                lowCPUMode: state.lowCPUMode
                            )

                            if state.showElapsedTime {
                                ElapsedTimeLabelView(
                                    state: state,
                                    color: activeUnsungColor,
                                    isPlaying: !hidden && state.isEnabled && state.isPlaying
                                )
                            }
                        }
                    }
                    .layoutPriority(1)
                    .transition(.opacity)
                }

                if state.showSyncBadge, let badge = state.audioSyncStatus.overlayBadge {
                    OverlayHiddenPaused(visibilityState: state.visibilityState) { hidden in
                        SyncStatusBadgeView(
                            badge: badge,
                            compact: !badge.isAnimating && hideSyncedBadge,
                            foreground: syncBadgeForegroundColor(isSynced: badge.isSynced),
                            background: syncBadgeBackgroundColor(isSynced: badge.isSynced),
                            lowCPUMode: state.lowCPUMode,
                            isOverlayHidden: hidden
                        )
                    }
                    .fixedSize()
                    .layoutPriority(2)
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.85)),
                        removal: .opacity.combined(with: .scale(scale: 0.92))
                    ))
                }
            }
            .padding(.horizontal, 10)
            .animation(
                reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.32, dampingFraction: 0.82),
                value: state.audioSyncStatus.overlayBadge
            )
            .animation(.easeOut(duration: 0.35), value: hideSyncedBadge)
            .onChange(of: state.audioSyncStatus) { newStatus in
                handleBadgeAutoDismiss(for: newStatus)
            }
            .onChange(of: state.trackSummary) { _ in
                handleBadgeAutoDismiss(for: state.audioSyncStatus)
            }
            .onAppear {
                handleBadgeAutoDismiss(for: state.audioSyncStatus)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: state.barCornerRadius, style: .continuous))
        .modifier(
            OverlaySpotlightModifier(
                hoverState: state.hoverState,
                isSpotlightEnabled: state.hoverMode == .spotlight,
                spotlightWidth: state.spotlightWidth
            )
        )
    }
}

private struct OverlayHiddenPaused<Content: View>: View {
    @ObservedObject var visibilityState: OverlayVisibilityState
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(visibilityState.isOverlayHidden)
    }
}

private struct OverlaySpotlightModifier: ViewModifier {
    @ObservedObject var hoverState: OverlayHoverState
    let isSpotlightEnabled: Bool
    let spotlightWidth: Double

    func body(content: Content) -> some View {
        content
            .modifier(
                SpotlightMaskModifier(
                    cursorX: isSpotlightEnabled ? hoverState.cursorLocalX : nil,
                    spotlightWidth: spotlightWidth
                )
            )
            .animation(.easeOut(duration: 0.08), value: hoverState.cursorLocalX == nil)
    }
}

private struct SyncStatusBadgeView: View {
    let badge: OverlaySyncBadge
    let compact: Bool
    let foreground: Color
    let background: Color
    let lowCPUMode: Bool
    var isOverlayHidden: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if compact && !badge.isAnimating {
            Image(systemName: badge.symbolName)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(foreground)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.85)))
        } else {
            TimelineView(.animation(minimumInterval: lowCPUMode ? 0.30 : 0.12, paused: isOverlayHidden || !badge.isAnimating)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let pulse = badge.isAnimating ? (0.55 + 0.45 * abs(sin(t * 3.2))) : 1.0
                let iconScale = badge.isAnimating && !reduceMotion ? (0.88 + 0.16 * abs(sin(t * 3.2))) : 1.0
                let dotPhase = Int(t * 2.2) % 3

                HStack(spacing: 3) {
                    Image(systemName: badge.symbolName)
                        .font(.system(size: 9.5, weight: .semibold))
                        .scaleEffect(iconScale)
                        .opacity(pulse)

                    Text(badge.text)
                        .font(.system(size: 10, weight: .medium))

                    if badge.isAnimating {
                        HStack(spacing: 1.5) {
                            ForEach(0..<3, id: \.self) { idx in
                                Circle()
                                    .fill(foreground)
                                    .frame(width: 2.2, height: 2.2)
                                    .opacity(idx == dotPhase ? 1.0 : 0.30)
                            }
                        }
                        .padding(.leading, 1)
                    }
                }
                .foregroundStyle(foreground)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule(style: .continuous)
                        .fill(background)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(foreground.opacity(badge.isAnimating ? (0.18 + 0.22 * pulse) : 0.28), lineWidth: 0.5)
                )
            }
        }
    }
}

private struct SpotlightMaskModifier: ViewModifier {
    let cursorX: CGFloat?
    let spotlightWidth: Double

    func body(content: Content) -> some View {
        if let cursorX {
            content
                .compositingGroup()
                .mask(CursorCutoutMask(cursorX: cursorX, spotlightWidth: spotlightWidth))
        } else {
            content
        }
    }
}

enum MarqueeScrollCalculator {
    static let gap: CGFloat = 24

    /// Computes horizontal scroll offset for a smoothly looping marquee label.
    /// Returns `0` when the text already fits inside `containerWidth`.
    static func offset(
        at elapsed: Double,
        textWidth: CGFloat,
        containerWidth: CGFloat,
        speed: Double = 24.0,
        pauseDuration: Double = 1.6
    ) -> CGFloat {
        guard textWidth > containerWidth + 1, speed > 0 else { return 0 }
        let travel = Double(textWidth + gap)
        let scrollDuration = travel / speed
        let cycle = pauseDuration + scrollDuration
        let phase = elapsed.truncatingRemainder(dividingBy: cycle)
        guard phase > pauseDuration else { return 0 }
        return -CGFloat((phase - pauseDuration) * speed)
    }
}

private struct MarqueeTrackLabelView: View {
    let text: String
    let color: Color
    let maxWidth: CGFloat
    let isPlaying: Bool
    let lowCPUMode: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
    @MainActor private static var widthCache: [String: CGFloat] = [:]

    @MainActor
    private static func measureWidth(for text: String) -> CGFloat {
        if let cached = widthCache[text] {
            return cached
        }
        let size = (text as NSString).size(withAttributes: [.font: font])
        let width = ceil(size.width) + 2
        if widthCache.count >= 64 {
            widthCache.removeAll()
        }
        widthCache[text] = width
        return width
    }

    var body: some View {
        let textWidth = Self.measureWidth(for: text)
        let needsScroll = textWidth > maxWidth + 1 && !reduceMotion
        let displayWidth = textWidth > maxWidth + 1 ? maxWidth : textWidth

        MarqueeTrackLayerView(
            text: text,
            font: Self.font,
            color: color,
            textWidth: textWidth,
            needsScroll: needsScroll,
            isPlaying: isPlaying,
            lowCPUMode: lowCPUMode
        )
        .frame(width: displayWidth, height: 14, alignment: .leading)
        .clipped()
    }
}

private struct MarqueeTrackLayerView: NSViewRepresentable {
    let text: String
    let font: NSFont
    let color: Color
    let textWidth: CGFloat
    let needsScroll: Bool
    let isPlaying: Bool
    let lowCPUMode: Bool

    func makeNSView(context _: Context) -> MarqueeTrackLayerNSView {
        let view = MarqueeTrackLayerNSView()
        view.apply(self)
        return view
    }

    func updateNSView(_ nsView: MarqueeTrackLayerNSView, context _: Context) {
        nsView.apply(self)
    }

    static func dismantleNSView(_ nsView: MarqueeTrackLayerNSView, coordinator _: ()) {
        nsView.tearDown()
    }
}

@MainActor
private final class MarqueeTrackLayerNSView: NSView {
    private struct RenderKey: Equatable {
        let text: String
        let colorCG: CGColor
        let scale: CGFloat
        let appearanceName: String
        let needsScroll: Bool
    }

    private struct AnimKey: Equatable {
        let textWidth: CGFloat
        let needsScroll: Bool
        let isPlaying: Bool
        let lowCPUMode: Bool
    }

    private let trackLayer = CALayer()
    private var currentRenderKey: RenderKey?
    private var currentAnimKey: AnimKey?
    private var lastProps: MarqueeTrackLayerView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(trackLayer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let lastProps {
            apply(lastProps)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let lastProps {
            apply(lastProps)
        }
    }

    func tearDown() {
        trackLayer.removeAnimation(forKey: "marqueeScroll")
        lastProps = nil
    }

    func apply(_ props: MarqueeTrackLayerView) {
        lastProps = props
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        var resolvedColor: NSColor = .secondaryLabelColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedColor = NSColor(props.color).usingColorSpace(.sRGB) ?? NSColor(props.color)
        }
        let colorCG = resolvedColor.cgColor
        let renderKey = RenderKey(
            text: props.text,
            colorCG: colorCG,
            scale: scale,
            appearanceName: effectiveAppearance.name.rawValue,
            needsScroll: props.needsScroll
        )

        if renderKey != currentRenderKey {
            currentRenderKey = renderKey
            let attr = NSAttributedString(string: props.text, attributes: [.font: props.font, .foregroundColor: resolvedColor])
            let ctLine = CTLineCreateWithAttributedString(attr)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            _ = CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading)
            let textHeight = ceil(max(1, ascent + descent))
            let singleW = max(1, props.textWidth)
            let gap = MarqueeScrollCalculator.gap
            let totalW = props.needsScroll ? (singleW * 2 + gap) : singleW

            let pxW = max(1, Int(ceil(totalW * scale)))
            let pxH = max(1, Int(ceil(textHeight * scale)))
            var cgImage: CGImage?
            if let ctx = CGContext(
                data: nil,
                width: pxW,
                height: pxH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGImageByteOrderInfo.order32Host.rawValue
            ) {
                ctx.scaleBy(x: scale, y: scale)
                ctx.textPosition = CGPoint(x: 0, y: descent)
                CTLineDraw(ctLine, ctx)
                if props.needsScroll {
                    ctx.textPosition = CGPoint(x: singleW + gap, y: descent)
                    CTLineDraw(ctLine, ctx)
                }
                cgImage = ctx.makeImage()
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trackLayer.contents = cgImage
            trackLayer.contentsScale = scale
            let yOffset = max(0, (14.0 - textHeight) * 0.5)
            trackLayer.frame = CGRect(x: 0, y: yOffset, width: totalW, height: textHeight)
            CATransaction.commit()
        }

        let animKey = AnimKey(
            textWidth: props.textWidth,
            needsScroll: props.needsScroll,
            isPlaying: props.isPlaying,
            lowCPUMode: props.lowCPUMode
        )
        guard animKey != currentAnimKey else { return }
        currentAnimKey = animKey

        trackLayer.removeAnimation(forKey: "marqueeScroll")
        if props.needsScroll, props.isPlaying {
            let speed = 24.0
            let pauseDuration = 1.6
            let travel = Double(props.textWidth + MarqueeScrollCalculator.gap)
            let cycle = pauseDuration + travel / speed
            let anim = CAKeyframeAnimation(keyPath: "transform.translation.x")
            anim.values = [0.0, 0.0, -travel]
            anim.keyTimes = [0.0, NSNumber(value: pauseDuration / cycle), 1.0]
            anim.duration = cycle
            anim.repeatCount = .infinity
            anim.calculationMode = .linear
            anim.preferredFrameRateRange = props.lowCPUMode
                ? CAFrameRateRange(minimum: 10, maximum: 15, preferred: 10)
                : CAFrameRateRange(minimum: 24, maximum: 60, preferred: 30)
            trackLayer.add(anim, forKey: "marqueeScroll")
        }
    }
}

enum ElapsedTimeFormatter {
    static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let totalSeconds = Int(min(seconds, Double(Int.max / 2)))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

private struct ElapsedTimeLabelView: View {
    let state: LyricsState
    let color: Color
    let isPlaying: Bool

    var body: some View {
        if isPlaying {
            TimelineView(.periodic(from: .now, by: 1.0)) { _ in
                timeText(for: state.currentPlaybackPosition())
            }
        } else {
            timeText(for: state.currentPlaybackPosition())
        }
    }

    private func timeText(for seconds: Double) -> some View {
        Text(ElapsedTimeFormatter.format(seconds))
            .font(.system(size: 10.5, weight: .regular).monospacedDigit())
            .foregroundStyle(color)
            .fixedSize(horizontal: true, vertical: false)
    }
}

/// How strongly the overlay draws unsung lyrics and its bar under the system contrast settings.
enum OverlayContrast {
    /// Opacity applied to `Color.primary` (or white on Album Tint) for lyrics not yet sung.
    static func unsungOpacity(themeMode: ThemeMode, increaseContrast: Bool) -> Double {
        if increaseContrast {
            return 0.75
        }
        switch themeMode {
        case .albumTint: return 0.55
        // Color.primary is already 85% opaque, so 0.65 is the lowest that reaches 4.5:1 on a light bar.
        case .system, .albumAccent: return 0.65
        }
    }

    /// Increase Contrast and Reduce Transparency both make the bar fully opaque.
    static func barOpacity(_ chosen: Double, increaseContrast: Bool, reduceTransparency: Bool) -> Double {
        increaseContrast || reduceTransparency ? 1.0 : chosen
    }
}

/// The look and timing of the change from one lyric line to the next.
/// With Reduce Motion on, every style but None becomes a crossfade at the chosen speed.
enum LineTransition {
    static func transition(for style: LineTransitionStyle, reduceMotion: Bool) -> AnyTransition {
        if reduceMotion, style != .none {
            return .opacity
        }
        switch style {
        case .subtle:
            return .asymmetric(
                insertion: .opacity.combined(with: .offset(y: 6)),
                removal: .opacity.combined(with: .offset(y: -6))
            )
        case .slide:
            return .asymmetric(
                insertion: .move(edge: .bottom).combined(with: .opacity),
                removal: .move(edge: .top).combined(with: .opacity)
            )
        case .blurFade:
            return .modifier(active: BlurFade(amount: 1), identity: BlurFade(amount: 0))
        case .pop:
            return .asymmetric(
                insertion: .scale(scale: 0.7, anchor: .leading).combined(with: .opacity),
                removal: .scale(scale: 1.12, anchor: .leading).combined(with: .opacity)
            )
        case .push:
            return .asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity)
            )
        case .none:
            return .identity
        }
    }

    static func animation(for style: LineTransitionStyle, duration: Double, reduceMotion: Bool) -> Animation? {
        if reduceMotion, style != .none {
            return .easeInOut(duration: duration)
        }
        switch style {
        case .subtle: return .spring(response: duration, dampingFraction: 0.85)
        case .slide, .push: return .spring(response: duration, dampingFraction: 0.86)
        case .blurFade: return .easeInOut(duration: duration)
        case .pop: return .spring(response: duration, dampingFraction: 0.55)
        case .none: return nil
        }
    }
}

private struct BlurFade: ViewModifier {
    /// 0 is the settled line, 1 fully blurred and transparent.
    let amount: Double

    func body(content: Content) -> some View {
        content
            .blur(radius: 6 * amount)
            .opacity(1 - amount)
    }
}
