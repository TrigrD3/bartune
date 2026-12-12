import AppKit
import Combine
import CoreText
import QuartzCore
import SwiftUI

/// Core Animation–backed karaoke line renderer that schedules sweep mask, overflow scroll,
/// typing caret, and word-pop keyframes on the render server rather than rebuilding SwiftUI
/// views on a per-frame timer.
struct KaraokeSweepView: NSViewRepresentable {
    let text: String
    let state: LyricsState
    let line: LyricLine?
    let nextTimestamp: Double
    let anchorPosition: Double
    let anchorInstant: PlaybackClock.Instant
    let playbackRate: Double
    let offsetSeconds: Double
    let outputLatencyCompensation: Double
    let clockRevision: UInt64
    let measureFont: NSFont?
    let unsungColor: Color
    let sungColor: Color
    let karaokeEnabled: Bool
    let isPlaying: Bool
    let lowCPUMode: Bool
    var sweepFrameRate: SweepFrameRate = .fps60
    let glowEnabled: Bool
    let wordPopEnabled: Bool
    let typingCaretEnabled: Bool
    let availableWidth: CGFloat
    let containerHeight: CGFloat

    static func effectiveSweepFPS(
        lowCPUMode: Bool,
        frameRate: SweepFrameRate,
        displayMaxFPS: Int
    ) -> Int {
        lowCPUMode ? 15 : frameRate.effectiveFPS(displayMaxFPS: displayMaxFPS)
    }

    /// One frame of the effective sweep rate so Core Animation's next composite lands on the beat rather than one frame behind.
    static func displayLeadSeconds(
        lowCPUMode: Bool,
        frameRate: SweepFrameRate,
        displayMaxFPS: Int
    ) -> TimeInterval {
        1.0 / Double(effectiveSweepFPS(lowCPUMode: lowCPUMode, frameRate: frameRate, displayMaxFPS: displayMaxFPS))
    }

    static func preferredFrameRateRange(
        lowCPUMode: Bool,
        frameRate: SweepFrameRate,
        displayMaxFPS: Int
    ) -> CAFrameRateRange {
        if lowCPUMode {
            return CAFrameRateRange(minimum: 10, maximum: 30, preferred: 15)
        }
        let fps = Float(frameRate.effectiveFPS(displayMaxFPS: displayMaxFPS))
        return CAFrameRateRange(minimum: min(30, fps), maximum: fps, preferred: fps)
    }

    static func sweepFeatherWidth(textWidth: CGFloat) -> CGFloat {
        CGFloat(min(0.25 * Double(max(1, textWidth)), 6.0))
    }

    func makeNSView(context _: Context) -> KaraokeSweepNSView {
        let view = KaraokeSweepNSView(frame: NSRect(x: 0, y: 0, width: availableWidth, height: containerHeight))
        view.apply(self)
        return view
    }

    func updateNSView(_ nsView: KaraokeSweepNSView, context _: Context) {
        nsView.apply(self)
    }

    static func dismantleNSView(_ nsView: KaraokeSweepNSView, coordinator _: ()) {
        nsView.tearDown()
    }

    /// Returns a copy whose playback clock and playing state reflect `state`'s latest settled values.
    @MainActor
    func refreshingClock(from state: LyricsState) -> KaraokeSweepView {
        KaraokeSweepView(
            text: text,
            state: state,
            line: line,
            nextTimestamp: (state.activeLine == line)
                ? state.activeLineNextTimestamp
                : (state.activeBackingLine == line ? state.activeBackingEndTimestamp : nextTimestamp),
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
            isPlaying: isPlaying && state.isPlaying,
            lowCPUMode: lowCPUMode,
            sweepFrameRate: sweepFrameRate,
            glowEnabled: glowEnabled,
            wordPopEnabled: wordPopEnabled,
            typingCaretEnabled: typingCaretEnabled,
            availableWidth: availableWidth,
            containerHeight: containerHeight
        )
    }
}

@MainActor
final class KaraokeSweepNSView: NSView {
    private struct RenderKey: Equatable {
        let text: String
        let fontName: String
        let fontSize: CGFloat
        let unsungRGBA: CGColor?
        let sungRGBA: CGColor?
        let backingScale: CGFloat
        let appearanceName: String
        let karaokeEnabled: Bool
        let glowEnabled: Bool
        let needsWhiteCopy: Bool
    }

    private struct TextMetrics {
        let exactWidth: CGFloat
        let imageWidth: CGFloat
        let textHeight: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
        let glowPadding: CGFloat
    }

    private struct WordPopLayers {
        let transformLayer = CALayer()
        let contentLayer = CALayer()
        let spanMask = CALayer()
        let unsungLayer = CALayer()
        let sungGlowLayer = CALayer()
        let sungLayer = CALayer()
        let sweepMaskGroup = CALayer()
        let sweepSolidLayer = CALayer()
        let sweepFeatherLayer = CAGradientLayer()
        let brightnessLayer = CALayer()
        let baseCutoutMask = CAShapeLayer()
    }

    private static let deviceRGB = CGColorSpaceCreateDeviceRGB()
    private static let bakedGlowBlur: CGFloat = 4
    private static let bakedGlowPadding: CGFloat = 8

    private let scrollContainerLayer = CALayer()
    private let baseSweptLayer = CALayer()
    private let unsungLayer = CALayer()
    private let sungGlowLayer = CALayer()
    private let sungLayer = CALayer()
    private let sweepMaskGroup = CALayer()
    private let sweepSolidLayer = CALayer()
    private let sweepFeatherLayer = CAGradientLayer()

    private var wordPopLayers: WordPopLayers?
    private let caretLayer = CALayer()

    private var currentRenderKey: RenderKey?
    private var currentScheduleKey: KaraokeSweepSchedule.ScheduleKey?

    /// Test seam; nil uses `OverlayWindowController.overlayDisplayMaxFPS(screen: window?.screen)`.
    var displayMaxFPSOverride: Int?

    /// Test seam; defaults to the system Reduce Motion setting.
    var reduceMotionProvider: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private var displayMaxFPS: Int {
        displayMaxFPSOverride ?? OverlayWindowController.overlayDisplayMaxFPS(screen: window?.screen)
    }
    private var currentMetrics = TextMetrics(
        exactWidth: 0,
        imageWidth: 1,
        textHeight: 16,
        ascent: 13,
        descent: 3,
        glowPadding: 0
    )
    private var lastAppliedScale: CGFloat?
    private var lastAppliedMaxFPS: Int?
    private var lastAppliedProps: KaraokeSweepView?
    private var wasPlaying = false
    private var resolvedSungCGColor: CGColor = NSColor.white.cgColor
    private weak var observedState: LyricsState?
    private var clockCancellable: AnyCancellable?
    private var screenParamsCancellable: AnyCancellable?
    private var windowScreenCancellable: AnyCancellable?
    private var displayOptionsCancellable: AnyCancellable?
    private let notificationCenter: NotificationCenter
    private let workspaceNotificationCenter: NotificationCenter

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    private var accessibilityLyricText: String {
        lastAppliedProps?.text ?? ""
    }

    override func isAccessibilityElement() -> Bool {
        !accessibilityLyricText.isEmpty
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        accessibilityLyricText.isEmpty ? nil : .staticText
    }

    override func accessibilityLabel() -> String? {
        nil
    }

    override func accessibilityValue() -> Any? {
        accessibilityLyricText.isEmpty ? nil : accessibilityLyricText
    }

    override func accessibilityChildren() -> [Any]? {
        nil
    }

    convenience override init(frame frameRect: NSRect) {
        self.init(
            frame: frameRect,
            notificationCenter: .default,
            workspaceNotificationCenter: NSWorkspace.shared.notificationCenter
        )
    }

    init(
        frame frameRect: NSRect,
        notificationCenter: NotificationCenter,
        workspaceNotificationCenter: NotificationCenter
    ) {
        self.notificationCenter = notificationCenter
        self.workspaceNotificationCenter = workspaceNotificationCenter
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setupLayers()
        screenParamsCancellable = notificationCenter.publisher(
            for: NSApplication.didChangeScreenParametersNotification
        )
        .sink { [weak self] _ in
            self?.handleScreenChange()
        }
        displayOptionsCancellable = workspaceNotificationCenter.publisher(
            for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
        )
        .receive(on: MainModeScheduling.scheduler)
        .sink { [weak self] _ in
            guard let self, let props = self.lastAppliedProps else { return }
            self.apply(props)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowScreenCancellable = window.map { win in
            notificationCenter.publisher(
                for: NSWindow.didChangeScreenNotification,
                object: win
            )
            .sink { [weak self] _ in
                self?.handleScreenChange()
            }
        }
        handleScreenChange()
    }

    func handleScreenChange() {
        guard let props = lastAppliedProps else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let maxFPS = displayMaxFPS
        guard scale != lastAppliedScale || maxFPS != lastAppliedMaxFPS else { return }
        apply(props)
    }

    func tearDown() {
        removeAllLayerAnimations()
        clockCancellable?.cancel()
        clockCancellable = nil
        screenParamsCancellable?.cancel()
        screenParamsCancellable = nil
        windowScreenCancellable?.cancel()
        windowScreenCancellable = nil
        displayOptionsCancellable?.cancel()
        displayOptionsCancellable = nil
        lastAppliedProps = nil
    }

    override func layout() {
        super.layout()
        guard let props = lastAppliedProps else { return }
        let height = bounds.height > 0 ? bounds.height : props.containerHeight
        updateStaticGeometry(height: height)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let props = lastAppliedProps {
            apply(props, forceRedraw: true)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let props = lastAppliedProps {
            apply(props, forceRedraw: true)
        }
    }

    private func setupLayers() {
        guard let root = layer else { return }
        root.masksToBounds = false

        scrollContainerLayer.anchorPoint = CGPoint(x: 0, y: 0)
        scrollContainerLayer.masksToBounds = false
        root.addSublayer(scrollContainerLayer)

        baseSweptLayer.anchorPoint = CGPoint(x: 0, y: 0)
        baseSweptLayer.masksToBounds = false
        scrollContainerLayer.addSublayer(baseSweptLayer)

        unsungLayer.contentsGravity = .left
        baseSweptLayer.addSublayer(unsungLayer)

        sungGlowLayer.anchorPoint = CGPoint(x: 0, y: 0)
        sungGlowLayer.masksToBounds = false
        sungGlowLayer.shadowOffset = .zero
        baseSweptLayer.addSublayer(sungGlowLayer)

        sungLayer.contentsGravity = .left
        sungGlowLayer.addSublayer(sungLayer)

        setupSweepMask(group: sweepMaskGroup, solid: sweepSolidLayer, feather: sweepFeatherLayer)

        caretLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        caretLayer.cornerRadius = KaraokeLineView.caretWidth / 2
        caretLayer.isHidden = true
        scrollContainerLayer.addSublayer(caretLayer)
    }

    private func ensureWordPopLayers() -> WordPopLayers {
        if let existing = wordPopLayers {
            return existing
        }
        let pop = WordPopLayers()
        pop.transformLayer.anchorPoint = CGPoint(x: 0, y: 0)
        pop.transformLayer.masksToBounds = false
        pop.transformLayer.shadowOffset = .zero
        pop.transformLayer.isHidden = true
        scrollContainerLayer.addSublayer(pop.transformLayer)

        pop.contentLayer.anchorPoint = CGPoint(x: 0, y: 0)
        pop.contentLayer.masksToBounds = false
        pop.transformLayer.addSublayer(pop.contentLayer)

        pop.spanMask.anchorPoint = CGPoint(x: 0, y: 0)
        pop.spanMask.backgroundColor = NSColor.white.cgColor
        pop.contentLayer.mask = pop.spanMask

        pop.unsungLayer.contentsGravity = .left
        pop.contentLayer.addSublayer(pop.unsungLayer)

        pop.sungGlowLayer.anchorPoint = CGPoint(x: 0, y: 0)
        pop.sungGlowLayer.masksToBounds = false
        pop.sungGlowLayer.shadowOffset = .zero
        pop.contentLayer.addSublayer(pop.sungGlowLayer)

        pop.sungLayer.contentsGravity = .left
        pop.sungGlowLayer.addSublayer(pop.sungLayer)

        setupSweepMask(group: pop.sweepMaskGroup, solid: pop.sweepSolidLayer, feather: pop.sweepFeatherLayer)
        pop.sungLayer.mask = pop.sweepMaskGroup

        pop.brightnessLayer.contentsGravity = .left
        pop.brightnessLayer.opacity = 0
        pop.contentLayer.addSublayer(pop.brightnessLayer)

        pop.baseCutoutMask.anchorPoint = CGPoint(x: 0, y: 0)
        pop.baseCutoutMask.fillRule = .evenOdd
        pop.baseCutoutMask.fillColor = NSColor.white.cgColor

        pop.unsungLayer.contents = unsungLayer.contents
        pop.sungLayer.contents = sungLayer.contents
        pop.unsungLayer.contentsScale = unsungLayer.contentsScale
        pop.sungLayer.contentsScale = sungLayer.contentsScale

        wordPopLayers = pop
        return pop
    }

    private func setupSweepMask(group: CALayer, solid: CALayer, feather: CAGradientLayer) {
        group.anchorPoint = CGPoint(x: 0, y: 0)
        solid.backgroundColor = NSColor.white.cgColor
        feather.colors = [NSColor.white.cgColor, NSColor.clear.cgColor]
        feather.startPoint = CGPoint(x: 0, y: 0.5)
        feather.endPoint = CGPoint(x: 1, y: 0.5)
        group.addSublayer(solid)
        group.addSublayer(feather)
    }

    func apply(_ props: KaraokeSweepView, forceRedraw: Bool = false) {
        lastAppliedProps = props
        if observedState !== props.state {
            observedState = props.state
            clockCancellable = props.state.playbackClockDidChange.sink { [weak self] _ in
                guard let self, let currentProps = self.lastAppliedProps else { return }
                guard !currentProps.state.isPlaying
                    || currentProps.line == nil
                    || currentProps.line == currentProps.state.activeLine
                    || currentProps.line == currentProps.state.activeBackingLine
                else { return }
                self.apply(currentProps.refreshingClock(from: currentProps.state))
            }
        }
        let font = props.measureFont ?? NSFont.systemFont(ofSize: 13)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let height = bounds.height > 0 ? bounds.height : max(1, props.containerHeight)

        var resolvedUnsung: NSColor = .labelColor
        var resolvedSung: NSColor = .labelColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedUnsung = NSColor(props.unsungColor).usingColorSpace(.sRGB) ?? NSColor(props.unsungColor)
            resolvedSung = NSColor(props.sungColor).usingColorSpace(.sRGB) ?? NSColor(props.sungColor)
        }
        let unsungCG = resolvedUnsung.cgColor
        let sungCG = resolvedSung.cgColor
        resolvedSungCGColor = sungCG

        let needsWhiteCopy = props.wordPopEnabled && props.karaokeEnabled
        let renderKey = RenderKey(
            text: props.text,
            fontName: font.fontName,
            fontSize: font.pointSize,
            unsungRGBA: unsungCG,
            sungRGBA: sungCG,
            backingScale: scale,
            appearanceName: effectiveAppearance.name.rawValue,
            karaokeEnabled: props.karaokeEnabled,
            glowEnabled: props.glowEnabled,
            needsWhiteCopy: needsWhiteCopy
        )

        let renderChanged = forceRedraw || renderKey != currentRenderKey
        var builtCTLine: CTLine?
        if renderChanged {
            currentRenderKey = renderKey
            builtCTLine = rebuildTextImages(
                props: props,
                font: font,
                unsungColor: resolvedUnsung,
                sungColor: resolvedSung,
                scale: scale
            )
            updateStaticGeometry(height: height)
        }

        let resolvedMaxFPS = displayMaxFPS
        lastAppliedScale = scale
        lastAppliedMaxFPS = resolvedMaxFPS

        let resolvedLine = props.line ?? LyricLine(id: -1, timestamp: 0, duration: nil, text: props.text)
        let boundaries: [Double]? = props.line.flatMap { props.state.wordBoundaries(for: $0, font: font, ctLine: builtCTLine) }

        let scheduleKey = KaraokeSweepSchedule.ScheduleKey(
            line: resolvedLine,
            nextTimestamp: props.nextTimestamp,
            anchorPosition: props.anchorPosition,
            anchorInstant: props.anchorInstant,
            playbackRate: props.playbackRate,
            offsetSeconds: props.offsetSeconds,
            outputLatencyCompensation: props.outputLatencyCompensation,
            isPlaying: props.isPlaying,
            boundaries: boundaries,
            textWidth: currentMetrics.exactWidth,
            availableWidth: props.availableWidth,
            karaokeEnabled: props.karaokeEnabled,
            glowEnabled: props.glowEnabled,
            wordPopEnabled: props.wordPopEnabled,
            typingCaretEnabled: props.typingCaretEnabled,
            lowCPUMode: props.lowCPUMode,
            sweepFrameRate: props.sweepFrameRate,
            displayMaxFPS: resolvedMaxFPS,
            reduceMotion: reduceMotionProvider()
        )

        let previousScheduleKey = currentScheduleKey
        let scheduleChanged = renderChanged || scheduleKey != previousScheduleKey
        guard scheduleChanged else { return }
        currentScheduleKey = scheduleKey

        let sameLineForPause = previousScheduleKey?.line.id == scheduleKey.line.id
            && previousScheduleKey?.line.text == scheduleKey.line.text
        if wasPlaying, !props.isPlaying, sameLineForPause {
            freezeAtPresentation(props: props, height: height)
            wasPlaying = false
            return
        }

        wasPlaying = props.isPlaying
        applySchedule(props: props, line: resolvedLine, boundaries: boundaries, height: height)
    }

    private func rebuildTextImages(
        props: KaraokeSweepView,
        font: NSFont,
        unsungColor: NSColor,
        sungColor: NSColor,
        scale: CGFloat
    ) -> CTLine? {
        let text = props.text
        let needsWhiteCopy = props.wordPopEnabled && props.karaokeEnabled
        let sungAttr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: sungColor])
        let ctLine = CTLineCreateWithAttributedString(sungAttr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let rawWidth = text.isEmpty ? 0 : CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading)
        let imageWidth = ceil(max(1, rawWidth))
        let textHeight = ceil(max(1, ascent + descent))

        let glowPadding: CGFloat = props.glowEnabled ? Self.bakedGlowPadding : 0

        currentMetrics = TextMetrics(
            exactWidth: CGFloat(max(0, rawWidth)),
            imageWidth: imageWidth,
            textHeight: textHeight,
            ascent: ascent,
            descent: descent,
            glowPadding: glowPadding
        )

        let unsungAttr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: unsungColor])
        let unsungImg = renderTextCGImage(unsungAttr, width: imageWidth, height: textHeight, descent: descent, scale: scale)
        let glowColor: CGColor? = props.glowEnabled ? resolvedSungCGColor.copy(alpha: 0.55) : nil
        let sungImg = renderTextCGImage(
            ctLine: ctLine,
            width: imageWidth,
            height: textHeight,
            descent: descent,
            scale: scale,
            padding: glowPadding,
            glowColor: glowColor
        )
        let whiteImg: CGImage? = if needsWhiteCopy {
            renderTextCGImage(
                NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white]),
                width: imageWidth,
                height: textHeight,
                descent: descent,
                scale: scale
            )
        } else {
            nil
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        unsungLayer.contents = unsungImg
        sungLayer.contents = sungImg
        unsungLayer.contentsScale = scale
        sungLayer.contentsScale = scale

        if needsWhiteCopy {
            let pop = ensureWordPopLayers()
            pop.unsungLayer.contents = unsungImg
            pop.sungLayer.contents = sungImg
            pop.brightnessLayer.contents = whiteImg
            pop.unsungLayer.contentsScale = scale
            pop.sungLayer.contentsScale = scale
            pop.brightnessLayer.contentsScale = scale
        } else if let pop = wordPopLayers {
            pop.unsungLayer.contents = unsungImg
            pop.sungLayer.contents = sungImg
            pop.brightnessLayer.contents = nil
            pop.unsungLayer.contentsScale = scale
            pop.sungLayer.contentsScale = scale
        }
        CATransaction.commit()
        return text.isEmpty ? nil : ctLine
    }

    private func renderTextCGImage(
        _ attr: NSAttributedString,
        width: CGFloat,
        height: CGFloat,
        descent: CGFloat,
        scale: CGFloat
    ) -> CGImage? {
        renderTextCGImage(
            ctLine: CTLineCreateWithAttributedString(attr),
            width: width,
            height: height,
            descent: descent,
            scale: scale
        )
    }

    private func renderTextCGImage(
        ctLine: CTLine,
        width: CGFloat,
        height: CGFloat,
        descent: CGFloat,
        scale: CGFloat,
        padding: CGFloat = 0,
        glowColor: CGColor? = nil
    ) -> CGImage? {
        let paddedWidth = width + padding * 2
        let paddedHeight = height + padding * 2
        let pxW = max(1, Int(ceil(paddedWidth * scale)))
        let pxH = max(1, Int(ceil(paddedHeight * scale)))
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.deviceRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGImageByteOrderInfo.order32Host.rawValue
        ) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        if let glowColor {
            ctx.setShadow(offset: .zero, blur: Self.bakedGlowBlur, color: glowColor)
        }
        ctx.textPosition = CGPoint(x: padding, y: descent + padding)
        CTLineDraw(ctLine, ctx)
        return ctx.makeImage()
    }

    private var isRightToLeft: Bool {
        Self.isRightToLeftText(lastAppliedProps?.text ?? "")
    }

    private static func isRightToLeftText(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0590...0x05FF).contains(v)
                || (0x0600...0x06FF).contains(v)
                || (0x0750...0x077F).contains(v)
                || (0x08A0...0x08FF).contains(v)
                || (0xFB50...0xFDFF).contains(v)
                || (0xFE70...0xFEFF).contains(v) {
                return true
            }
        }
        return false
    }

    private func updateStaticGeometry(height: CGFloat) {
        let imageWidth = currentMetrics.imageWidth
        let textHeight = currentMetrics.textHeight
        let glowPadding = currentMetrics.glowPadding
        let textY = (height - textHeight) / 2
        let textFrame = CGRect(x: 0, y: textY, width: imageWidth, height: textHeight)
        let sungTextFrame = textFrame.insetBy(dx: -glowPadding, dy: -glowPadding)
        let containerBounds = CGRect(x: 0, y: 0, width: imageWidth, height: height)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        scrollContainerLayer.bounds = containerBounds
        baseSweptLayer.bounds = containerBounds
        baseSweptLayer.position = .zero

        unsungLayer.frame = textFrame
        sungGlowLayer.frame = containerBounds
        sungLayer.frame = sungTextFrame

        var maskTargets: [(CALayer, CALayer, CAGradientLayer)] = [
            (sweepMaskGroup, sweepSolidLayer, sweepFeatherLayer),
        ]

        if let pop = wordPopLayers {
            pop.baseCutoutMask.bounds = containerBounds
            pop.baseCutoutMask.position = .zero
            pop.transformLayer.bounds = containerBounds
            pop.transformLayer.position = .zero
            pop.contentLayer.frame = containerBounds
            pop.unsungLayer.frame = textFrame
            pop.sungGlowLayer.frame = containerBounds
            pop.sungLayer.frame = sungTextFrame
            pop.brightnessLayer.frame = textFrame
            maskTargets.append((pop.sweepMaskGroup, pop.sweepSolidLayer, pop.sweepFeatherLayer))
        }

        let featherWidth = KaraokeSweepView.sweepFeatherWidth(textWidth: currentMetrics.exactWidth)
        let maskHeight = textHeight + max(16, glowPadding * 2)
        let solidWidth = imageWidth + 8 + glowPadding * 2
        let rtl = isRightToLeft
        for (group, solid, feather) in maskTargets {
            group.bounds = CGRect(x: 0, y: 0, width: 1, height: maskHeight)
            group.position.y = glowPadding - 8
            if rtl {
                solid.frame = CGRect(x: featherWidth, y: 0, width: solidWidth, height: maskHeight)
                feather.frame = CGRect(x: 0, y: 0, width: featherWidth, height: maskHeight)
                feather.startPoint = CGPoint(x: 1, y: 0.5)
                feather.endPoint = CGPoint(x: 0, y: 0.5)
            } else {
                solid.frame = CGRect(x: -(solidWidth + featherWidth), y: 0, width: solidWidth, height: maskHeight)
                feather.frame = CGRect(x: -featherWidth, y: 0, width: featherWidth, height: maskHeight)
                feather.startPoint = CGPoint(x: 0, y: 0.5)
                feather.endPoint = CGPoint(x: 1, y: 0.5)
            }
        }

        let fontSize = lastAppliedProps?.measureFont?.pointSize ?? 13
        let caretHeight = fontSize * 1.15
        caretLayer.bounds = CGRect(x: 0, y: 0, width: KaraokeLineView.caretWidth, height: caretHeight)
        caretLayer.position.y = height / 2

        CATransaction.commit()
    }

    private func freezeAtPresentation(props: KaraokeSweepView, height _: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if let p = sweepMaskGroup.presentation() {
            sweepMaskGroup.position.x = p.position.x
        }
        if let p = scrollContainerLayer.presentation() {
            scrollContainerLayer.position.x = p.position.x
        }
        if let p = caretLayer.presentation() {
            caretLayer.position.x = p.position.x
            caretLayer.opacity = p.opacity
        }
        if let pop = wordPopLayers {
            if let p = pop.sweepMaskGroup.presentation() {
                pop.sweepMaskGroup.position.x = p.position.x
            }
            if let p = pop.transformLayer.presentation() {
                pop.transformLayer.transform = p.transform
                pop.transformLayer.shadowOpacity = p.shadowOpacity
                pop.transformLayer.shadowRadius = p.shadowRadius
            }
            if let p = pop.brightnessLayer.presentation() {
                pop.brightnessLayer.opacity = p.opacity
            }
            if let p = pop.spanMask.presentation() {
                pop.spanMask.position.x = p.position.x
                pop.spanMask.bounds = p.bounds
            }
            if let p = pop.baseCutoutMask.presentation(), let path = p.path {
                pop.baseCutoutMask.path = path
            }
        }

        removeAllLayerAnimations()
        if !props.karaokeEnabled {
            wordPopLayers?.transformLayer.isHidden = true
            caretLayer.isHidden = true
            baseSweptLayer.mask = nil
        }

        CATransaction.commit()
    }

    private func removeAllLayerAnimations() {
        sweepMaskGroup.removeAllAnimations()
        scrollContainerLayer.removeAllAnimations()
        caretLayer.removeAllAnimations()
        if let pop = wordPopLayers {
            pop.sweepMaskGroup.removeAllAnimations()
            pop.transformLayer.removeAllAnimations()
            pop.spanMask.removeAllAnimations()
            pop.brightnessLayer.removeAllAnimations()
            pop.baseCutoutMask.removeAllAnimations()
        }
    }

    private func applySchedule(
        props: KaraokeSweepView,
        line: LyricLine,
        boundaries: [Double]?,
        height: CGFloat
    ) {
        let frameRange = KaraokeSweepView.preferredFrameRateRange(
            lowCPUMode: props.lowCPUMode,
            frameRate: props.sweepFrameRate,
            displayMaxFPS: displayMaxFPS
        )
        let exactWidth = currentMetrics.exactWidth

        let scheduleInstant = props.state.now()
        let scheduleCA = CACurrentMediaTime()
        let leadSeconds = KaraokeSweepView.displayLeadSeconds(
            lowCPUMode: props.lowCPUMode,
            frameRate: props.sweepFrameRate,
            displayMaxFPS: displayMaxFPS
        )
        let beginTime = props.isPlaying ? (scheduleCA - leadSeconds) : scheduleCA

        let hasActiveLine = props.line != nil
        let currentPos = hasActiveLine
            ? LyricsState.displayPosition(
                clock: LyricsState.PlaybackClockSnapshot(
                    anchorPosition: props.anchorPosition,
                    anchorInstant: props.anchorInstant,
                    rate: props.playbackRate,
                    isPlaying: props.isPlaying
                ),
                offsetSeconds: props.offsetSeconds,
                outputLatencyCompensation: props.outputLatencyCompensation,
                at: scheduleInstant
            )
            : line.timestamp
        let schedule = KaraokeSweepSchedule(
            line: line,
            nextTimestamp: props.nextTimestamp,
            boundaries: boundaries,
            currentPosition: currentPos,
            playbackRate: props.playbackRate,
            isPlaying: props.isPlaying && hasActiveLine
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        removeAllLayerAnimations()

        // Glow is baked into `sungImg` when `props.glowEnabled` is true; keep CALayer shadow disabled
        // to avoid per-frame WindowServer Gaussian blur.
        sungGlowLayer.shadowOpacity = 0
        sungGlowLayer.shadowRadius = 0
        if let pop = wordPopLayers {
            pop.sungGlowLayer.shadowOpacity = 0
            pop.sungGlowLayer.shadowRadius = 0
        }

        // Karaoke disabled shows full sung text while still scrolling overflowing lines.
        if props.karaokeEnabled {
            unsungLayer.isHidden = false
            sungLayer.mask = sweepMaskGroup
            applySweepAnimation(
                to: sweepMaskGroup,
                schedule: schedule,
                beginTime: beginTime,
                frameRange: frameRange
            )
        } else {
            unsungLayer.isHidden = true
            sungLayer.mask = nil
        }

        // Overflow horizontal scroll.
        let trailingInset = (props.typingCaretEnabled && props.karaokeEnabled) ? KaraokeLineView.caretWidth : 0
        let scrollKeys = schedule.scrollOffsets(
            textWidth: exactWidth,
            availableWidth: props.availableWidth,
            trailingInset: trailingInset
        )
        applyScrollAnimation(
            scrollKeys: scrollKeys,
            beginTime: beginTime,
            frameRange: frameRange
        )

        // Typing caret.
        if props.typingCaretEnabled, props.karaokeEnabled, exactWidth > 0 {
            caretLayer.isHidden = false
            caretLayer.backgroundColor = resolvedSungCGColor
            applyCaretAnimation(
                schedule: schedule,
                beginTime: beginTime,
                blinkPhaseReference: scheduleCA,
                isPlaying: props.isPlaying && hasActiveLine,
                frameRange: frameRange
            )
        } else {
            caretLayer.isHidden = true
        }

        // Word Pop.
        if props.wordPopEnabled, props.karaokeEnabled, props.isPlaying, hasActiveLine, !schedule.wordPopEvents.isEmpty {
            let pop = ensureWordPopLayers()
            pop.transformLayer.isHidden = false
            pop.transformLayer.shadowColor = resolvedSungCGColor
            baseSweptLayer.mask = pop.baseCutoutMask
            applySweepAnimation(
                to: pop.sweepMaskGroup,
                schedule: schedule,
                beginTime: beginTime,
                frameRange: frameRange
            )
            applyWordPopAnimations(
                on: pop,
                events: schedule.wordPopEvents,
                height: height,
                beginTime: beginTime,
                frameRange: frameRange
            )
        } else {
            if let pop = wordPopLayers {
                pop.transformLayer.isHidden = true
                pop.transformLayer.transform = CATransform3DIdentity
                pop.transformLayer.shadowOpacity = 0
                pop.brightnessLayer.opacity = 0
            }
            baseSweptLayer.mask = nil
        }

        CATransaction.commit()
    }

    private func applySweepAnimation(
        to maskGroup: CALayer,
        schedule: KaraokeSweepSchedule,
        beginTime: CFTimeInterval,
        frameRange: CAFrameRateRange
    ) {
        let exactWidth = currentMetrics.exactWidth
        let xOffset = Double(currentMetrics.glowPadding)
        let featherWidth = KaraokeSweepView.sweepFeatherWidth(textWidth: exactWidth)
        let rtl = isRightToLeft
        func edgeX(for progress: Double, finished: Bool) -> Double {
            if rtl {
                if finished || progress >= 1.0 - 1e-9 {
                    return Double(-featherWidth)
                }
                if progress <= 1e-9, currentMetrics.glowPadding > 0 {
                    return Double(currentMetrics.imageWidth + currentMetrics.glowPadding * 2)
                }
                return xOffset + Double(exactWidth) - progress * Double(exactWidth)
            }
            if finished || progress >= 1.0 - 1e-9 {
                return xOffset + Double(exactWidth + currentMetrics.glowPadding + featherWidth)
            }
            if progress <= 1e-9, currentMetrics.glowPadding > 0 {
                return 0
            }
            return xOffset + progress * Double(exactWidth)
        }

        let keys = schedule.keyframes
        guard keys.count > 1, let totalDuration = keys.last?.time, totalDuration > 1e-6 else {
            let p = keys.first?.progress ?? 0
            maskGroup.position.x = CGFloat(edgeX(for: p, finished: p >= 1.0 - 1e-9))
            return
        }

        var values: [NSNumber] = []
        var keyTimes: [NSNumber] = []
        values.reserveCapacity(keys.count + 1)
        keyTimes.reserveCapacity(keys.count + 1)

        for key in keys {
            // Keep edge strictly <= progress * exactWidth until the final instant, then extend to light the end solid.
            let x: Double = if key.progress <= 1e-9, currentMetrics.glowPadding > 0 {
                rtl ? Double(currentMetrics.imageWidth + currentMetrics.glowPadding * 2) : 0
            } else if rtl {
                xOffset + Double(exactWidth) - key.progress * Double(exactWidth)
            } else {
                xOffset + key.progress * Double(exactWidth)
            }
            values.append(NSNumber(value: x))
            keyTimes.append(NSNumber(value: min(1.0, max(0.0, key.time / totalDuration))))
        }
        if let last = keys.last, last.progress >= 1.0 - 1e-9 {
            values.append(NSNumber(value: edgeX(for: last.progress, finished: true)))
            keyTimes.append(NSNumber(value: 1.0))
        }

        let anim = CAKeyframeAnimation(keyPath: "position.x")
        anim.values = values
        anim.keyTimes = keyTimes
        anim.duration = totalDuration
        anim.beginTime = beginTime
        anim.calculationMode = .linear
        anim.isRemovedOnCompletion = false
        anim.fillMode = .forwards
        anim.preferredFrameRateRange = frameRange
        maskGroup.position.x = CGFloat(values.last?.doubleValue ?? 0)
        maskGroup.add(anim, forKey: "sweepMask")
    }

    private func applyScrollAnimation(
        scrollKeys: [KaraokeSweepSchedule.OffsetKeyframe],
        beginTime: CFTimeInterval,
        frameRange: CAFrameRateRange
    ) {
        guard scrollKeys.count > 1, let totalDuration = scrollKeys.last?.time, totalDuration > 1e-6 else {
            scrollContainerLayer.position.x = scrollKeys.first?.offset ?? 0
            return
        }

        let values = scrollKeys.map { NSNumber(value: Double($0.offset)) }
        let keyTimes = scrollKeys.map { NSNumber(value: min(1.0, max(0.0, $0.time / totalDuration))) }
        let anim = CAKeyframeAnimation(keyPath: "position.x")
        anim.values = values
        anim.keyTimes = keyTimes
        anim.duration = totalDuration
        anim.beginTime = beginTime
        anim.calculationMode = .linear
        anim.isRemovedOnCompletion = false
        anim.fillMode = .forwards
        anim.preferredFrameRateRange = frameRange
        scrollContainerLayer.position.x = scrollKeys.last?.offset ?? 0
        scrollContainerLayer.add(anim, forKey: "scrollOffset")
    }

    private func applyCaretAnimation(
        schedule: KaraokeSweepSchedule,
        beginTime: CFTimeInterval,
        blinkPhaseReference: CFTimeInterval,
        isPlaying: Bool,
        frameRange: CAFrameRateRange
    ) {
        let exactWidth = currentMetrics.exactWidth
        let xKeys = schedule.caretXKeyframes(textWidth: exactWidth)
        if xKeys.count > 1, let totalDuration = xKeys.last?.time, totalDuration > 1e-6 {
            let anim = CAKeyframeAnimation(keyPath: "position.x")
            anim.values = xKeys.map { NSNumber(value: Double($0.offset)) }
            anim.keyTimes = xKeys.map { NSNumber(value: min(1.0, max(0.0, $0.time / totalDuration))) }
            anim.duration = totalDuration
            anim.beginTime = beginTime
            anim.calculationMode = .linear
            anim.isRemovedOnCompletion = false
            anim.fillMode = .forwards
            anim.preferredFrameRateRange = frameRange
            caretLayer.position.x = xKeys.last?.offset ?? 0
            caretLayer.add(anim, forKey: "caretX")
        } else {
            caretLayer.position.x = xKeys.first?.offset ?? 0
        }

        guard isPlaying, !schedule.waitingIntervals.isEmpty else {
            caretLayer.opacity = 1.0
            return
        }

        let baseRefTime = blinkPhaseReference
        func blinkOpacity(at offset: Double) -> Double {
            0.55 + 0.45 * cos((baseRefTime + offset) * 2.0 * .pi)
        }

        let finiteEnd = schedule.waitingIntervals.last?.start ?? 0
        caretLayer.opacity = 1.0

        if finiteEnd > 1e-6 {
            var opValues: [NSNumber] = []
            var opTimes: [NSNumber] = []
            var cursor = 0.0
            let blinkStep = 1.0 / 16.0

            for interval in schedule.waitingIntervals {
                let waitStart = min(finiteEnd, max(0, interval.start))
                if waitStart > cursor + 1e-6 {
                    // Solid while a word is sung.
                    opValues.append(NSNumber(value: 1.0))
                    opTimes.append(NSNumber(value: cursor / finiteEnd))
                    opValues.append(NSNumber(value: 1.0))
                    opTimes.append(NSNumber(value: waitStart / finiteEnd))
                }
                guard let end = interval.end else { break }
                let waitEnd = min(finiteEnd, max(waitStart, end))
                let span = waitEnd - waitStart
                if span > 1e-6 {
                    let steps = max(1, Int(ceil(span / blinkStep)))
                    for s in 0...steps {
                        let t = waitStart + span * Double(s) / Double(steps)
                        opValues.append(NSNumber(value: blinkOpacity(at: t)))
                        opTimes.append(NSNumber(value: min(1.0, t / finiteEnd)))
                    }
                }
                cursor = waitEnd
            }

            if !opValues.isEmpty {
                let finiteAnim = CAKeyframeAnimation(keyPath: "opacity")
                finiteAnim.values = opValues
                finiteAnim.keyTimes = opTimes
                finiteAnim.duration = finiteEnd
                finiteAnim.beginTime = beginTime
                finiteAnim.calculationMode = .linear
                finiteAnim.isRemovedOnCompletion = true
                finiteAnim.preferredFrameRateRange = frameRange
                caretLayer.add(finiteAnim, forKey: "caretBlinkFinite")
            }
        }

        // Open-ended 1 Hz cosine blink once all words finish.
        let tailSteps = 16
        var tailValues: [NSNumber] = []
        var tailTimes: [NSNumber] = []
        for s in 0...tailSteps {
            let u = Double(s) / Double(tailSteps)
            tailValues.append(NSNumber(value: blinkOpacity(at: finiteEnd + u)))
            tailTimes.append(NSNumber(value: u))
        }
        let tailAnim = CAKeyframeAnimation(keyPath: "opacity")
        tailAnim.values = tailValues
        tailAnim.keyTimes = tailTimes
        tailAnim.duration = 1.0
        tailAnim.beginTime = beginTime + finiteEnd
        tailAnim.repeatCount = .infinity
        tailAnim.calculationMode = .linear
        tailAnim.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 24, preferred: 20)
        caretLayer.add(tailAnim, forKey: "caretBlinkTail")
    }

    private func applyWordPopAnimations(
        on pop: WordPopLayers,
        events: [KaraokeSweepSchedule.WordPopEvent],
        height: CGFloat,
        beginTime: CFTimeInterval,
        frameRange: CAFrameRateRange
    ) {
        let exactWidth = currentMetrics.exactWidth
        guard let totalDuration = events.last?.endTime, totalDuration > 1e-6 else { return }

        let outerRect = CGRect(x: -16, y: -16, width: currentMetrics.imageWidth + 32, height: height + 32)
        let fullOuterPath = CGMutablePath()
        fullOuterPath.addRect(outerRect)

        func cutoutPath(startX: CGFloat, width: CGFloat) -> CGPath {
            let p = CGMutablePath()
            p.addRect(outerRect)
            p.addRect(CGRect(x: startX, y: -16, width: width, height: height + 32))
            return p
        }

        func popTransform(strength: Double, centerX: CGFloat) -> NSValue {
            guard strength > 1e-6 else { return NSValue(caTransform3D: CATransform3DIdentity) }
            let s = 1.0 + 0.08 * strength
            let dy = 2.0 * strength
            var t = CATransform3DIdentity
            t = CATransform3DTranslate(t, centerX, height / 2 + dy, 0)
            t = CATransform3DScale(t, s, s, 1)
            t = CATransform3DTranslate(t, -centerX, -(height / 2), 0)
            return NSValue(caTransform3D: t)
        }

        struct MaskInterval {
            let startTime: Double
            let endTime: Double
            let startX: CGFloat
            let width: CGFloat
        }

        var maskIntervals: [MaskInterval] = []

        var linTimes: [NSNumber] = []
        var transforms: [NSValue] = []
        var shadowOpacities: [NSNumber] = []
        var shadowRadii: [NSNumber] = []
        var brightnessOpacities: [NSNumber] = []

        func appendLinear(time: Double, strength: Double, centerX: CGFloat) {
            let kt = NSNumber(value: min(1.0, max(0.0, time / totalDuration)))
            linTimes.append(kt)
            transforms.append(popTransform(strength: strength, centerX: centerX))
            shadowOpacities.append(NSNumber(value: Float(0.6 * strength)))
            shadowRadii.append(NSNumber(value: 3.0 * strength))
            brightnessOpacities.append(NSNumber(value: Float(0.18 * strength)))
        }

        if let first = events.first, first.startTime > 1e-6 {
            maskIntervals.append(MaskInterval(startTime: 0, endTime: first.startTime, startX: 0, width: 0))
            appendLinear(time: 0, strength: 0, centerX: 0)
        }

        for (idx, event) in events.enumerated() {
            let startX = CGFloat(event.startFraction) * exactWidth
            let endX = CGFloat(event.endFraction) * exactWidth
            let wordWidth = max(0, endX - startX)
            let centerX = (startX + endX) / 2

            let nextStartsImmediately = (idx + 1 < events.count) && abs(events[idx + 1].startTime - event.endTime) <= 1e-5
            let popStart = (idx == 0 && event.startTime <= 1e-6) ? 0.0 : event.startTime
            let popEnd = nextStartsImmediately ? events[idx + 1].startTime : event.endTime
            maskIntervals.append(MaskInterval(startTime: popStart, endTime: popEnd, startX: startX, width: wordWidth))

            appendLinear(time: event.startTime, strength: event.initialStrength, centerX: centerX)

            if event.peakTime > event.startTime + 1e-6, event.peakTime < event.endTime - 1e-6 {
                appendLinear(time: event.peakTime, strength: event.peakStrength, centerX: centerX)
            }

            if event.finalStrength > 1e-4, nextStartsImmediately {
                // Keep final strength up to the instant before the next word resets pivot/span.
                let preEnd = max(event.startTime, event.endTime - 1e-5)
                appendLinear(time: preEnd, strength: event.finalStrength, centerX: centerX)
            } else {
                appendLinear(time: event.endTime, strength: event.finalStrength, centerX: centerX)
                if idx + 1 < events.count, !nextStartsImmediately {
                    maskIntervals.append(MaskInterval(
                        startTime: event.endTime,
                        endTime: events[idx + 1].startTime,
                        startX: 0,
                        width: 0
                    ))
                }
            }
        }

        // Terminal cleared interval so forwards fill restores the resting mask after the final pop.
        maskIntervals.append(MaskInterval(startTime: totalDuration, endTime: totalDuration, startX: 0, width: 0))

        func normalizedTime(_ time: Double) -> NSNumber {
            NSNumber(value: min(1.0, max(0.0, time / totalDuration)))
        }
        var maskTimes = maskIntervals.map { normalizedTime($0.startTime) }
        maskTimes.append(normalizedTime(maskIntervals.last?.endTime ?? totalDuration))
        let maskXValues = maskIntervals.map { NSNumber(value: Double($0.startX)) }
        let maskWValues = maskIntervals.map { NSNumber(value: Double($0.width)) }
        let cutoutPaths: [CGPath] = maskIntervals.map {
            $0.width > 0 ? cutoutPath(startX: $0.startX, width: $0.width) : fullOuterPath
        }

        let maskHeight = height + 16
        pop.spanMask.bounds = CGRect(x: 0, y: 0, width: 0, height: maskHeight)
        pop.spanMask.position = CGPoint(x: 0, y: -8)

        let maskXAnim = CAKeyframeAnimation(keyPath: "position.x")
        maskXAnim.values = maskXValues
        maskXAnim.keyTimes = maskTimes
        maskXAnim.duration = totalDuration
        maskXAnim.beginTime = beginTime
        maskXAnim.calculationMode = .discrete
        maskXAnim.isRemovedOnCompletion = false
        maskXAnim.fillMode = .forwards
        pop.spanMask.add(maskXAnim, forKey: "popSpanX")

        let maskWAnim = CAKeyframeAnimation(keyPath: "bounds.size.width")
        maskWAnim.values = maskWValues
        maskWAnim.keyTimes = maskTimes
        maskWAnim.duration = totalDuration
        maskWAnim.beginTime = beginTime
        maskWAnim.calculationMode = .discrete
        maskWAnim.isRemovedOnCompletion = false
        maskWAnim.fillMode = .forwards
        pop.spanMask.add(maskWAnim, forKey: "popSpanW")

        pop.baseCutoutMask.path = fullOuterPath
        let cutoutAnim = CAKeyframeAnimation(keyPath: "path")
        cutoutAnim.values = cutoutPaths
        cutoutAnim.keyTimes = maskTimes
        cutoutAnim.duration = totalDuration
        cutoutAnim.beginTime = beginTime
        cutoutAnim.calculationMode = .discrete
        cutoutAnim.isRemovedOnCompletion = false
        cutoutAnim.fillMode = .forwards
        pop.baseCutoutMask.add(cutoutAnim, forKey: "baseCutout")

        func addLinearAnim(
            to target: CALayer,
            keyPath: String,
            values: [Any],
            key: String
        ) {
            let anim = CAKeyframeAnimation(keyPath: keyPath)
            anim.values = values
            anim.keyTimes = linTimes
            anim.duration = totalDuration
            anim.beginTime = beginTime
            anim.calculationMode = .linear
            anim.isRemovedOnCompletion = false
            anim.fillMode = .forwards
            anim.preferredFrameRateRange = frameRange
            target.add(anim, forKey: key)
        }

        pop.transformLayer.transform = CATransform3DIdentity
        pop.transformLayer.shadowOpacity = 0
        pop.transformLayer.shadowRadius = 0
        pop.brightnessLayer.opacity = 0

        // Reduce Motion keeps the brighten and glow but not the lift and scale.
        if currentScheduleKey?.reduceMotion != true {
            addLinearAnim(to: pop.transformLayer, keyPath: "transform", values: transforms, key: "popTransform")
        }
        addLinearAnim(to: pop.transformLayer, keyPath: "shadowOpacity", values: shadowOpacities, key: "popShadowOpacity")
        addLinearAnim(to: pop.transformLayer, keyPath: "shadowRadius", values: shadowRadii, key: "popShadowRadius")
        addLinearAnim(to: pop.brightnessLayer, keyPath: "opacity", values: brightnessOpacities, key: "popBrightness")
    }
}
