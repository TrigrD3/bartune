import AppKit
import Combine
import QuartzCore
import SwiftUI

@MainActor
final class MenuBarPetHostView: NSView {
    private struct SpriteCacheKey: Hashable {
        let character: MenuBarPetCharacter
        let pose: MenuBarPetPose
        let facingLeft: Bool
        let isDark: Bool
    }

    private struct ParticleCacheKey: Hashable {
        let character: MenuBarPetCharacter
        let kind: MenuBarPetParticleKind
        let isDark: Bool
    }

    let spriteLayer = CALayer()
    let particleLayers: [CALayer] = (0..<MenuBarPetParticles.capacity).map { _ in CALayer() }
    var spriteScale: CGFloat = 1.0
    var isDarkAppearanceProvider: (() -> Bool)?
    private(set) var engine = MenuBarPetEngine()
    private(set) var lastRenderState: MenuBarPetRenderState?
    private(set) var currentCharacter: MenuBarPetCharacter = .cat
    private var imageCache: [SpriteCacheKey: CGImage] = [:]
    private var particleImageCache: [ParticleCacheKey: CGImage] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for layer in [spriteLayer] + particleLayers {
            layer.magnificationFilter = .nearest
            layer.minificationFilter = .nearest
            self.layer?.addSublayer(layer)
        }
        for layer in particleLayers {
            layer.isHidden = true
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var resolvedIsDarkAppearance: Bool {
        if let isDarkAppearanceProvider {
            return isDarkAppearanceProvider()
        }
        return effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let lastRenderState {
            apply(character: currentCharacter, renderState: lastRenderState)
        }
    }

    @discardableResult
    func tick(dt: Double, input: MenuBarPetInput) -> MenuBarPetRenderState {
        var scaledInput = input
        scaledInput.spriteScale = spriteScale
        let renderState = engine.advance(dt: dt, input: scaledInput)
        apply(character: input.character, renderState: renderState)
        return renderState
    }

    func apply(character: MenuBarPetCharacter, renderState: MenuBarPetRenderState) {
        currentCharacter = character
        lastRenderState = renderState
        let isDark = resolvedIsDarkAppearance

        let width = CGFloat(MenuBarPetSprites.pixelWidth) * spriteScale
        let height = CGFloat(MenuBarPetSprites.pixelHeight) * spriteScale
        let image = cachedImage(
            character: character,
            pose: renderState.pose,
            facingLeft: renderState.facingLeft,
            isDark: isDark
        )
        let frame = renderState.spriteFrame
        let particleSize = CGFloat(MenuBarPetSprites.particlePixelSize) * spriteScale

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spriteLayer.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        spriteLayer.position = CGPoint(x: frame.midX, y: frame.midY)
        spriteLayer.transform = CATransform3DConcat(
            CATransform3DMakeScale(renderState.scaleX, renderState.scaleY, 1),
            CATransform3DMakeRotation(renderState.rotationZ, 0, 0, 1)
        )
        spriteLayer.opacity = Float(renderState.opacity)
        spriteLayer.contents = image
        for (slot, layer) in particleLayers.enumerated() {
            guard let particle = renderState.particles[slot] else {
                layer.isHidden = true
                continue
            }
            layer.isHidden = false
            layer.frame = CGRect(x: particle.x, y: particle.y, width: particleSize, height: particleSize)
            layer.opacity = Float(particle.opacity)
            layer.contents = cachedParticleImage(character: character, kind: particle.kind, isDark: isDark)
        }
        CATransaction.commit()
    }

    private func cachedImage(
        character: MenuBarPetCharacter,
        pose: MenuBarPetPose,
        facingLeft: Bool,
        isDark: Bool
    ) -> CGImage? {
        let key = SpriteCacheKey(character: character, pose: pose, facingLeft: facingLeft, isDark: isDark)
        if let existing = imageCache[key] {
            return existing
        }
        let image = MenuBarPetSprites.renderImage(
            character: character,
            pose: pose,
            facingLeft: facingLeft,
            isDarkAppearance: isDark
        )
        imageCache[key] = image
        return image
    }

    private func cachedParticleImage(character: MenuBarPetCharacter, kind: MenuBarPetParticleKind, isDark: Bool) -> CGImage? {
        let key = ParticleCacheKey(character: character, kind: kind, isDark: isDark)
        if let existing = particleImageCache[key] {
            return existing
        }
        let image = MenuBarPetSprites.renderParticleImage(kind: kind, character: character, isDarkAppearance: isDark)
        particleImageCache[key] = image
        return image
    }
}

@MainActor
final class MenuBarPetWindowController {
    struct PetScreenMetrics: Equatable {
        let frame: NSRect
        let visibleFrame: NSRect
        let auxiliaryTopLeftArea: NSRect?
        let auxiliaryTopRightArea: NSRect?
        let isFullscreenSpace: Bool

        init(
            frame: NSRect,
            visibleFrame: NSRect,
            auxiliaryTopLeftArea: NSRect? = nil,
            auxiliaryTopRightArea: NSRect? = nil,
            isFullscreenSpace: Bool = false
        ) {
            self.frame = frame
            self.visibleFrame = visibleFrame
            self.auxiliaryTopLeftArea = auxiliaryTopLeftArea
            self.auxiliaryTopRightArea = auxiliaryTopRightArea
            self.isFullscreenSpace = isFullscreenSpace
        }

        init(screen: NSScreen) {
            frame = screen.frame
            visibleFrame = screen.visibleFrame
            auxiliaryTopLeftArea = screen.auxiliaryTopLeftArea
            auxiliaryTopRightArea = screen.auxiliaryTopRightArea
            isFullscreenSpace = FullscreenSpaceDetection.isActive(on: screen)
        }
    }

    static let petWindowLevel = OverlayWindowController.overlayWindowLevel
    static let petCollectionBehavior = OverlayWindowController.overlayCollectionBehavior

    private let state: LyricsState
    private weak var overlayController: OverlayWindowController?
    private let screenMetricsProvider: (OverlayDisplayPreference) -> PetScreenMetrics?
    private let workspaceNotificationCenter: NotificationCenter
    private let notificationCenter: NotificationCenter
    private let reduceMotionProvider: () -> Bool

    private(set) var panel: NSPanel?
    private(set) var hostView: MenuBarPetHostView?
    private(set) var currentTrack: MenuBarWalkTrack
    private(set) var blockedLyricsFrame: NSRect?
    private var cancellables = Set<AnyCancellable>()
    private var presentationOptionsObservation: NSKeyValueObservation?
    private var animationTimer: Timer?
    private var lastTickUptime: Double?
    private var cachedHiddenByFullscreen = false

    var isTimerRunning: Bool { animationTimer != nil }

    init(
        state: LyricsState,
        overlayController: OverlayWindowController? = nil,
        panelFactory: ((NSRect) -> NSPanel)? = nil,
        screenMetricsProvider: ((OverlayDisplayPreference) -> PetScreenMetrics?)? = nil,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        notificationCenter: NotificationCenter = .default,
        reduceMotionProvider: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    ) {
        self.state = state
        self.overlayController = overlayController
        self.screenMetricsProvider = screenMetricsProvider ?? { preference in
            OverlayWindowController.overlayScreen(preference: preference).map(PetScreenMetrics.init(screen:))
        }
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.notificationCenter = notificationCenter
        self.reduceMotionProvider = reduceMotionProvider
        blockedLyricsFrame = overlayController?.visibleOverlayFrame
        currentTrack = Self.computeTrack(
            screen: self.screenMetricsProvider(state.overlayDisplayPreference),
            blockedLyricsFrame: blockedLyricsFrame,
            statusAreaWidth: state.menuBarPetStatusAreaWidth
        )

        setupPanel(panelFactory: panelFactory)
        observeState()
        observeSystem()
        overlayController?.onVisibleOverlayFrameChange = { [weak self] frame in
            self?.updateBlockedLyricsFrame(frame)
        }
        refreshVisibilityAndTimer()
    }

    deinit {
        animationTimer?.invalidate()
        presentationOptionsObservation?.invalidate()
    }

    static func shouldDisplayPet(
        showMenuBarPet: Bool,
        isHiddenByFullscreen: Bool,
        hasWalkableSpace: Bool = true
    ) -> Bool {
        showMenuBarPet && !isHiddenByFullscreen && hasWalkableSpace
    }

    static func isFullscreenHidden(hideInFullscreen: Bool, screen: PetScreenMetrics?) -> Bool {
        guard hideInFullscreen, let screen else { return false }
        return screen.auxiliaryTopLeftArea == nil
            && ((screen.frame.maxY - screen.visibleFrame.maxY) < 1 || screen.isFullscreenSpace)
    }

    static func statusAreaFrame(screen: PetScreenMetrics, width: CGFloat) -> NSRect {
        NSRect(
            x: screen.frame.maxX - width,
            y: screen.frame.minY,
            width: width,
            height: screen.frame.height
        )
    }

    static func computeTrack(
        screen: PetScreenMetrics?,
        blockedLyricsFrame: NSRect? = nil,
        statusAreaWidth: CGFloat
    ) -> MenuBarWalkTrack {
        var blockedFrames = blockedLyricsFrame.map { [$0] } ?? []
        guard let screen else {
            return MenuBarWalkTrack.make(
                screenFrame: NSRect(x: 0, y: 0, width: 1200, height: 24),
                visibleFrame: NSRect(x: 0, y: 0, width: 1200, height: 0),
                auxiliaryTopLeftArea: nil,
                auxiliaryTopRightArea: nil,
                blockedFrames: blockedFrames
            )
        }
        blockedFrames.append(statusAreaFrame(screen: screen, width: statusAreaWidth))
        return MenuBarWalkTrack.make(
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            auxiliaryTopLeftArea: screen.auxiliaryTopLeftArea,
            auxiliaryTopRightArea: screen.auxiliaryTopRightArea,
            blockedFrames: blockedFrames
        )
    }

    private func setupPanel(panelFactory: ((NSRect) -> NSPanel)?) {
        let frame = currentTrack.windowFrame
        let panel = panelFactory?(frame) ?? NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = Self.petWindowLevel
        panel.collectionBehavior = Self.petCollectionBehavior
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false

        let view = MenuBarPetHostView(frame: NSRect(origin: .zero, size: frame.size))
        view.autoresizingMask = [.width, .height]
        panel.contentView = view

        self.panel = panel
        hostView = view
    }

    private func observeState() {
        let refreshTriggers: [AnyPublisher<Void, Never>] = [
            state.$showMenuBarPet.map { _ in () }.eraseToAnyPublisher(),
            state.$menuBarPetCharacter.map { _ in () }.eraseToAnyPublisher(),
            state.$isPlaying.map { _ in () }.eraseToAnyPublisher(),
            state.$lowCPUMode.map { _ in () }.eraseToAnyPublisher(),
            state.$visualizerMotion.map { _ in () }.eraseToAnyPublisher(),
            state.$visualizerAudioStatus.map { _ in () }.eraseToAnyPublisher(),
            state.$hideInFullscreen.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(refreshTriggers)
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] in
                self?.refreshVisibilityAndTimer()
            }
            .store(in: &cancellables)

        state.$menuBarPetStatusAreaWidth
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                self?.repositionPanel()
                self?.refreshVisibilityAndTimer()
            }
            .store(in: &cancellables)

        state.$overlayDisplayPreference
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                self?.repositionPanel()
                self?.refreshVisibilityAndTimer()
            }
            .store(in: &cancellables)
    }

    private func observeSystem() {
        notificationCenter.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                self?.repositionPanel()
                self?.refreshVisibilityAndTimer()
            }
            .store(in: &cancellables)

        workspaceNotificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                self?.repositionPanel()
                self?.refreshVisibilityAndTimer()
            }
            .store(in: &cancellables)

        workspaceNotificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                self?.refreshVisibilityAndTimer()
            }
            .store(in: &cancellables)

        presentationOptionsObservation = NSApplication.shared.observe(
            \.currentSystemPresentationOptions,
            options: [.new]
        ) { [weak self] _, _ in
            Task { @MainActor in
                self?.refreshVisibilityAndTimer()
            }
        }
    }

    func updateBlockedLyricsFrame(_ frame: NSRect?) {
        guard frame != blockedLyricsFrame else { return }
        blockedLyricsFrame = frame
        repositionPanel()
        refreshVisibilityAndTimer()
    }

    func repositionPanel() {
        let screen = screenMetricsProvider(state.overlayDisplayPreference)
        currentTrack = Self.computeTrack(
            screen: screen,
            blockedLyricsFrame: blockedLyricsFrame,
            statusAreaWidth: state.menuBarPetStatusAreaWidth
        )
        panel?.setFrame(currentTrack.windowFrame, display: true)
    }

    func refreshVisibilityAndTimer() {
        let screen = screenMetricsProvider(state.overlayDisplayPreference)
        cachedHiddenByFullscreen = Self.isFullscreenHidden(hideInFullscreen: state.hideInFullscreen, screen: screen)
        let visible = Self.shouldDisplayPet(
            showMenuBarPet: state.showMenuBarPet,
            isHiddenByFullscreen: cachedHiddenByFullscreen,
            hasWalkableSpace: !currentTrack.segments.isEmpty
        )
        guard let panel else { return }

        if visible {
            panel.level = Self.petWindowLevel
            panel.collectionBehavior = Self.petCollectionBehavior
            panel.orderFrontRegardless()
            stepAnimation(dt: 0)
            let shouldRunTimer = state.isPlaying && !reduceMotionProvider()
            if shouldRunTimer {
                restartTimer()
            } else {
                stopTimer()
            }
        } else {
            stopTimer()
            panel.orderOut(nil)
        }
    }

    func tearDown() {
        stopTimer()
        cancellables.removeAll()
        presentationOptionsObservation?.invalidate()
        presentationOptionsObservation = nil
        overlayController?.onVisibleOverlayFrameChange = nil
        panel?.orderOut(nil)
    }

    private func restartTimer() {
        stopTimer()
        lastTickUptime = ProcessInfo.processInfo.systemUptime
        let interval = state.lowCPUMode ? (1.0 / 15.0) : (1.0 / 30.0)
        animationTimer = MainModeScheduling.scheduledTimer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleTimerTick()
            }
        }
    }

    private func stopTimer() {
        animationTimer?.invalidate()
        animationTimer = nil
        lastTickUptime = nil
    }

    private func handleTimerTick() {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = lastTickUptime.map { now - $0 } ?? (1.0 / 30.0)
        lastTickUptime = now
        stepAnimation(dt: dt)
    }

    func stepAnimation(dt: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        let usesLiveAudio = state.visualizerDrawsLiveLevels
        let levels = usesLiveAudio
            ? (state.visualizerLevels.levels(at: now - state.outputLatencySeconds) ?? .silent)
            : .silent
        let baselineY = max(2, (currentTrack.windowFrame.height - MenuBarWalkTrack.spriteSize.height) * 0.25)
        hostView?.tick(
            dt: dt,
            input: MenuBarPetInput(
                isPlaying: state.isPlaying,
                levels: levels,
                usesLiveAudio: usesLiveAudio,
                reduceMotion: reduceMotionProvider(),
                track: currentTrack,
                character: state.menuBarPetCharacter,
                baselineY: baselineY
            )
        )
    }
}

struct MenuBarPetPreviewView: NSViewRepresentable {
    let character: MenuBarPetCharacter
    let isAnimating: Bool
    let usesLiveAudio: Bool
    let liveLevels: VisualizerLevelStore
    let outputLatency: Double
    let reduceMotion: Bool
    let lowCPUMode: Bool

    func makeNSView(context _: Context) -> MenuBarPetPreviewHostView {
        let view = MenuBarPetPreviewHostView()
        view.update(self)
        return view
    }

    func updateNSView(_ nsView: MenuBarPetPreviewHostView, context _: Context) {
        nsView.update(self)
    }

    static func dismantleNSView(_ nsView: MenuBarPetPreviewHostView, coordinator _: ()) {
        nsView.tearDown()
    }
}

@MainActor
final class MenuBarPetPreviewHostView: NSView {
    private let petView = MenuBarPetHostView()
    private var props: MenuBarPetPreviewView?
    private(set) var timer: Timer?
    private var lastTickUptime: Double?

    static let stripHeight: CGFloat = 54

    var isTimerRunning: Bool { timer != nil }
    var frameInterval: Double { props?.lowCPUMode == true ? 1.0 / 15.0 : 1.0 / 30.0 }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        petView.spriteScale = 2.0
        petView.autoresizingMask = [.width, .height]
        addSubview(petView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        petView.frame = bounds
        step(dt: 0)
    }

    func update(_ newProps: MenuBarPetPreviewView) {
        let frameRateChanged = props?.lowCPUMode != newProps.lowCPUMode
        props = newProps
        step(dt: 0)
        if newProps.isAnimating, !newProps.reduceMotion {
            if frameRateChanged {
                stopTimer()
            }
            startTimerIfNeeded()
        } else {
            stopTimer()
        }
    }

    func tearDown() {
        stopTimer()
        props = nil
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        lastTickUptime = ProcessInfo.processInfo.systemUptime
        timer = MainModeScheduling.scheduledTimer(timeInterval: frameInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tickTimer()
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        lastTickUptime = nil
    }

    private func tickTimer() {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = lastTickUptime.map { now - $0 } ?? frameInterval
        lastTickUptime = now
        step(dt: dt)
    }

    private func step(dt: Double) {
        guard let props else { return }
        let width = max(120, bounds.width)
        let height = max(36, bounds.height)
        let scaledWidth = CGFloat(MenuBarPetSprites.pixelWidth) * petView.spriteScale
        let track = MenuBarWalkTrack.previewTrack(width: width, height: height, petWidth: scaledWidth)
        let now = ProcessInfo.processInfo.systemUptime
        let levels = props.usesLiveAudio
            ? (props.liveLevels.levels(at: now - props.outputLatency) ?? .silent)
            : .silent
        petView.tick(
            dt: dt,
            input: MenuBarPetInput(
                isPlaying: props.isAnimating,
                levels: levels,
                usesLiveAudio: props.usesLiveAudio,
                reduceMotion: props.reduceMotion,
                track: track,
                character: props.character
            )
        )
    }
}
