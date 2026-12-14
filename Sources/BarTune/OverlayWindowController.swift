import AppKit
import SwiftUI
import Combine

@MainActor
final class OverlayWindowController {
    struct OverlayScreenMetrics: Equatable {
        let frame: NSRect
        let visibleFrame: NSRect
        let auxiliaryTopLeftArea: NSRect?

        init(frame: NSRect, visibleFrame: NSRect, auxiliaryTopLeftArea: NSRect? = nil) {
            self.frame = frame
            self.visibleFrame = visibleFrame
            self.auxiliaryTopLeftArea = auxiliaryTopLeftArea
        }

        init(screen: NSScreen) {
            self.frame = screen.frame
            self.visibleFrame = screen.visibleFrame
            self.auxiliaryTopLeftArea = screen.auxiliaryTopLeftArea
        }
    }

    // Sit strictly above macOS's level-25 MenuBarAgent window without ever covering pop-up menus (101)
    static let overlayWindowLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
    static let overlayCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .canJoinAllApplications,
        .stationary,
        .ignoresCycle,
        .fullScreenAuxiliary,
    ]

    private let state: LyricsState
    private let screenMetricsProvider: (OverlayDisplayPreference) -> OverlayScreenMetrics?
    private let mouseLocationProvider: () -> NSPoint
    private let workspaceNotificationCenter: NotificationCenter
    private let menuNotificationCenter: NotificationCenter
    private let spaceChangeRecheckDelay: TimeInterval
    /// The only menu whose tracking hides the overlay (the status item menu); nil tracks every menu.
    private let trackedMenu: NSMenu?
    private(set) var panel: NSPanel?
    private var hostingView: NSHostingView<LyricsOverlayView>?
    private var cancellables = Set<AnyCancellable>()

    private var mouseMoveMonitor: Any?
    private var localMouseMoveMonitor: Any?
    private var mouseDownMonitor: Any?
    private var localMouseDownMonitor: Any?
    private var keyDownMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var workspaceObserver: NSObjectProtocol?
    private var presentationOptionsObservation: NSKeyValueObservation?
    private var hoverCheckTimer: Timer?

    private var isHovered = false
    private var isMenuLikelyOpen = false
    private var menuTrackingDepth = 0
    private var isMenuOpen: Bool { menuTrackingDepth > 0 }
    private var cachedHiddenByFullscreen = false
    private var requestedAlpha: CGFloat = 0
    private var unhoverWorkItem: DispatchWorkItem?
    private var spaceChangeRecheckWorkItem: DispatchWorkItem?

    /// Cached rect of the left-of-notch menu bar region (including Apple logo for smooth hover detection).
    private(set) var hoverTriggerRect: NSRect = .zero
    /// Invoked whenever the visible lyrics overlay's screen-coordinate frame shows, hides, moves, or resizes.
    var onVisibleOverlayFrameChange: ((NSRect?) -> Void)?
    private var lastPublishedVisibleOverlayFrame: NSRect?

    /// Screen-coordinate frame of the visible lyrics pill, or `nil` when hidden.
    var visibleOverlayFrame: NSRect? {
        guard let panel else { return nil }
        let visible = Self.shouldDisplayOverlay(
            VisibilityInputs(
                shouldShowOverlay: state.shouldShowOverlay,
                hoverMode: state.hoverMode,
                isHovered: isHovered,
                isMenuLikelyOpen: isMenuLikelyOpen,
                isMenuOpen: isMenuOpen,
                isHiddenByFullscreen: cachedHiddenByFullscreen
            )
        )
        return visible ? panel.frame : nil
    }

    init(
        state: LyricsState,
        panelFactory: ((NSRect) -> NSPanel)? = nil,
        screenMetricsProvider: ((OverlayDisplayPreference) -> OverlayScreenMetrics?)? = nil,
        mouseLocationProvider: (() -> NSPoint)? = nil,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        menuNotificationCenter: NotificationCenter = .default,
        spaceChangeRecheckDelay: TimeInterval = 0.2,
        trackedMenu: NSMenu? = nil
    ) {
        self.state = state
        self.screenMetricsProvider = screenMetricsProvider ?? { preference in
            Self.overlayScreen(preference: preference).map(OverlayScreenMetrics.init(screen:))
        }
        self.mouseLocationProvider = mouseLocationProvider ?? { NSEvent.mouseLocation }
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.menuNotificationCenter = menuNotificationCenter
        self.spaceChangeRecheckDelay = spaceChangeRecheckDelay
        self.trackedMenu = trackedMenu
        setupPanel(panelFactory: panelFactory)
        observeState()
        observeScreens()
        observeMenus()
        updateHoverMonitoringState()
    }

    deinit {
        hoverCheckTimer?.invalidate()
        unhoverWorkItem?.cancel()
        spaceChangeRecheckWorkItem?.cancel()
        if let m = mouseMoveMonitor { NSEvent.removeMonitor(m) }
        if let m = localMouseMoveMonitor { NSEvent.removeMonitor(m) }
        if let m = mouseDownMonitor { NSEvent.removeMonitor(m) }
        if let m = localMouseDownMonitor { NSEvent.removeMonitor(m) }
        if let m = keyDownMonitor { NSEvent.removeMonitor(m) }
        if let observer = screenObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = spaceObserver { workspaceNotificationCenter.removeObserver(observer) }
        if let observer = workspaceObserver { workspaceNotificationCenter.removeObserver(observer) }
        presentationOptionsObservation?.invalidate()
    }

    private func setupPanel(panelFactory: ((NSRect) -> NSPanel)?) {
        let frame = computeOverlayFrame()
        let panel = panelFactory?(frame) ?? NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        // Sit directly above the macOS menu bar items without ever stealing focus or clicks
        panel.level = Self.overlayWindowLevel
        panel.collectionBehavior = Self.overlayCollectionBehavior
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.alphaValue = 0

        let view = NSHostingView(rootView: LyricsOverlayView(state: state))
        view.frame = NSRect(origin: .zero, size: frame.size)
        view.autoresizingMask = [.width, .height]
        panel.contentView = view

        self.panel = panel
        self.hostingView = view
        recomputeHiddenByFullscreen()
        lastPublishedVisibleOverlayFrame = visibleOverlayFrame
        if state.shouldShowOverlay && !cachedHiddenByFullscreen {
            orderPanelFront(panel)
        }
    }

    private func observeState() {
        let hasText = state.$currentText
            .map { !$0.isEmpty }
            .removeDuplicates()

        Publishers.CombineLatest4(state.$isEnabled, state.$isPlaying, hasText, state.$hoverMode)
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _, _, _, _ in
                self?.updateHoverMonitoringState()
                self?.refreshVisibility()
            }
            .store(in: &cancellables)

        state.$overlayDisplayPreference
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                self?.repositionPanel()
                self?.refreshVisibility()
            }
            .store(in: &cancellables)

        state.$hideInFullscreen
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] _ in
                self?.recomputeHiddenByFullscreen()
                self?.refreshVisibility()
            }
            .store(in: &cancellables)
    }

    private func observeScreens() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.repositionPanel()
                self?.refreshVisibility(forceOrderFront: true)
            }
        }
        spaceObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let controller = self
            Self.runOnMainActor {
                controller?.handleActiveSpaceDidChange()
            }
        }
        presentationOptionsObservation = NSApplication.shared.observe(
            \.currentSystemPresentationOptions,
            options: [.new]
        ) { [weak self] _, _ in
            guard let controller = self else { return }
            Self.runOnMainActor {
                controller.recomputeHiddenByFullscreen()
                controller.refreshVisibility()
            }
        }
    }

    private func observeMenus() {
        menuNotificationCenter.publisher(for: NSMenu.didBeginTrackingNotification)
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] note in
                self?.handleMenuDidBeginTracking(object: note.object as? NSMenu)
            }
            .store(in: &cancellables)

        menuNotificationCenter.publisher(for: NSMenu.didEndTrackingNotification)
            .receive(on: MainModeScheduling.scheduler)
            .sink { [weak self] note in
                self?.handleMenuDidEndTracking(object: note.object as? NSMenu)
            }
            .store(in: &cancellables)
    }

    /// True when this notification comes from the tracked menu, or when no menu is tracked (track all).
    private func isTrackedMenu(_ menu: NSMenu?) -> Bool {
        guard let trackedMenu else { return true }
        return menu === trackedMenu
    }

    private func handleMenuDidBeginTracking(object: NSMenu?) {
        guard isTrackedMenu(object) else { return }
        menuTrackingDepth += 1
        refreshVisibility()
    }

    private func handleMenuDidEndTracking(object: NSMenu?) {
        guard isTrackedMenu(object) else { return }
        menuTrackingDepth = max(0, menuTrackingDepth - 1)
        refreshVisibility()
    }

    struct VisibilityInputs {
        let shouldShowOverlay: Bool
        let hoverMode: HoverMode
        let isHovered: Bool
        let isMenuLikelyOpen: Bool
        let isMenuOpen: Bool
        let isHiddenByFullscreen: Bool
    }

    static func shouldDisplayOverlay(_ inputs: VisibilityInputs) -> Bool {
        let hiddenByHover = (inputs.hoverMode == .hideAll) && inputs.isHovered
        return inputs.shouldShowOverlay
            && !hiddenByHover
            && !inputs.isMenuLikelyOpen
            && !inputs.isMenuOpen
            && !inputs.isHiddenByFullscreen
    }

    static func overlayScreen(preference: OverlayDisplayPreference = .automatic) -> NSScreen? {
        switch preference {
        case .automatic, .builtInNotched:
            if let notched = NSScreen.screens.first(where: { $0.auxiliaryTopLeftArea != nil }) {
                return notched
            }
            return NSScreen.main ?? NSScreen.screens.first
        case .primary:
            return NSScreen.screens.first ?? NSScreen.main
        }
    }

    static func overlayDisplayMaxFPS(screen: NSScreen? = nil) -> Int {
        let fps = (screen ?? overlayScreen())?.maximumFramesPerSecond ?? 0
        return fps > 0 ? fps : SweepFrameRate.unknownDisplayFallbackFPS
    }

    private func computeOverlayFrame() -> NSRect {
        guard let screen = screenMetricsProvider(state.overlayDisplayPreference) else {
            hoverTriggerRect = .zero
            return NSRect(x: 40, y: 0, width: 400, height: 24)
        }

        if let leftArea = screen.auxiliaryTopLeftArea {
            // Keep the Apple logo (~38pt) visible on the far left; fill up to just before the notch.
            let appleLogoWidth: CGFloat = 38
            let rightPadding: CGFloat = 6
            let verticalInset: CGFloat = 2

            let overlayX = leftArea.minX + appleLogoWidth
            let overlayWidth = max(120, leftArea.width - appleLogoWidth - rightPadding)
            let overlayHeight = max(20, leftArea.height - verticalInset * 2)
            let overlayY = leftArea.minY + verticalInset

            // Hover trigger covers the entire left-of-notch menu bar (including the Apple logo).
            hoverTriggerRect = NSRect(
                x: leftArea.minX,
                y: leftArea.minY - 4,
                width: leftArea.width + 4,
                height: leftArea.height + 8
            )

            return NSRect(x: overlayX, y: overlayY, width: overlayWidth, height: overlayHeight)
        } else {
            // Non-notched screen fallback: top-left 45% of menu bar, strictly inside menu bar height.
            let menuBarHeight = max(24, screen.frame.maxY - screen.visibleFrame.maxY)
            let appleLogoWidth: CGFloat = 38
            let width = max(200, screen.frame.width * 0.42 - appleLogoWidth)
            let y = screen.frame.maxY - menuBarHeight + 1

            hoverTriggerRect = NSRect(
                x: screen.frame.minX,
                y: screen.frame.maxY - menuBarHeight - 4,
                width: width + appleLogoWidth,
                height: menuBarHeight + 8
            )

            return NSRect(
                x: screen.frame.minX + appleLogoWidth,
                y: y,
                width: width,
                height: menuBarHeight - 2
            )
        }
    }

    func repositionPanel() {
        let frame = computeOverlayFrame()
        panel?.setFrame(frame, display: true)
        recomputeHiddenByFullscreen()
        publishVisibleOverlayFrameIfNeeded()
    }

    private func repositionPanelIfNeeded() {
        let frame = computeOverlayFrame()
        if let panel, panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
        recomputeHiddenByFullscreen()
    }

    private func recomputeHiddenByFullscreen() {
        guard state.hideInFullscreen,
              let screen = screenMetricsProvider(state.overlayDisplayPreference)
        else {
            cachedHiddenByFullscreen = false
            return
        }
        cachedHiddenByFullscreen = screen.auxiliaryTopLeftArea == nil && (screen.frame.maxY - screen.visibleFrame.maxY) < 1
    }

    private func handleActiveSpaceDidChange() {
        // Clicking a Desktop thumbnail in Mission Control's top bar hits hoverTriggerRect and latches isMenuLikelyOpen.
        if isMenuLikelyOpen {
            setMenuLikelyOpen(false)
        }
        repositionPanelIfNeeded()
        reevaluateHoverAfterSpaceChange()
        refreshVisibility(forceOrderFront: true)
        scheduleSpaceChangeRecheck()
    }

    private func reevaluateHoverAfterSpaceChange() {
        guard state.shouldShowOverlay else { return }
        let loc = mouseLocationProvider()
        unhoverWorkItem?.cancel()
        unhoverWorkItem = nil
        if hoverTriggerRect.contains(loc) {
            isHovered = true
            ensureHoverCheckTimer(true)
            if state.hoverMode == .spotlight, let panel {
                state.cursorLocalX = loc.x - panel.frame.minX
            } else {
                state.cursorLocalX = nil
            }
        } else {
            isHovered = false
            state.cursorLocalX = nil
            ensureHoverCheckTimer(false)
        }
    }

    private func scheduleSpaceChangeRecheck() {
        spaceChangeRecheckWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.spaceChangeRecheckWorkItem = nil
            self.repositionPanelIfNeeded()
            self.refreshVisibility(forceOrderFront: true)
        }
        spaceChangeRecheckWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + spaceChangeRecheckDelay, execute: work)
    }

    private func updateHoverMonitoringState() {
        if state.shouldShowOverlay {
            recomputeHiddenByFullscreen()
            startHoverMonitoring()
        } else {
            stopHoverMonitoring()
        }
    }

    private nonisolated static func runOnMainActor(_ work: @MainActor @Sendable @escaping () -> Void) {
        MainActor.assumeIsolated {
            work()
        }
    }

    private func setMenuLikelyOpen(_ open: Bool) {
        isMenuLikelyOpen = open
        if open {
            if keyDownMonitor == nil {
                keyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
                    Self.runOnMainActor {
                        guard let self, self.isMenuLikelyOpen else { return }
                        self.setMenuLikelyOpen(false)
                        self.evaluateMouseLocation()
                    }
                }
            }
        } else if let m = keyDownMonitor {
            NSEvent.removeMonitor(m)
            keyDownMonitor = nil
        }
    }

    private func startHoverMonitoring() {
        guard mouseMoveMonitor == nil else { return }
        mouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            Self.runOnMainActor {
                self?.evaluateMouseLocation()
            }
        }
        localMouseMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            self?.evaluateMouseLocation()
            return event
        }

        mouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Self.runOnMainActor {
                self?.handleGlobalMouseDown()
            }
        }
        localMouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.handleGlobalMouseDown()
            return event
        }

        workspaceObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let controller = self else { return }
            Self.runOnMainActor {
                controller.repositionPanelIfNeeded()
                if controller.isMenuLikelyOpen {
                    controller.setMenuLikelyOpen(false)
                    controller.evaluateMouseLocation()
                } else {
                    controller.refreshVisibility()
                }
            }
        }

        // Only run the periodic hover check while hovered (0 CPU wakeups otherwise).
    }

    private func stopHoverMonitoring() {
        ensureHoverCheckTimer(false)
        unhoverWorkItem?.cancel()
        unhoverWorkItem = nil
        if let m = mouseMoveMonitor { NSEvent.removeMonitor(m); mouseMoveMonitor = nil }
        if let m = localMouseMoveMonitor { NSEvent.removeMonitor(m); localMouseMoveMonitor = nil }
        if let m = mouseDownMonitor { NSEvent.removeMonitor(m); mouseDownMonitor = nil }
        if let m = localMouseDownMonitor { NSEvent.removeMonitor(m); localMouseDownMonitor = nil }
        if let observer = workspaceObserver {
            workspaceNotificationCenter.removeObserver(observer)
            workspaceObserver = nil
        }
        isHovered = false
        setMenuLikelyOpen(false)
        state.cursorLocalX = nil
    }

    private func ensureHoverCheckTimer(_ active: Bool) {
        if active {
            guard hoverCheckTimer == nil else { return }
            hoverCheckTimer = MainModeScheduling.scheduledTimer(
                timeInterval: 0.08,
                repeats: true,
                tolerance: 0.02
            ) { [weak self] _ in
                Self.runOnMainActor {
                    self?.evaluateMouseLocation()
                }
            }
        } else {
            hoverCheckTimer?.invalidate()
            hoverCheckTimer = nil
        }
    }

    func handleGlobalMouseDown() {
        let loc = mouseLocationProvider()
        if hoverTriggerRect.contains(loc) {
            // User clicked a menu item (File, Edit, View, etc.) — keep lyrics hidden while menu is open.
            setMenuLikelyOpen(true)
            isHovered = true
            unhoverWorkItem?.cancel()
            refreshVisibility()
        } else if isMenuLikelyOpen {
            // User clicked outside the menu bar (closing or selecting from the menu).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                guard let self else { return }
                self.setMenuLikelyOpen(false)
                self.evaluateMouseLocation()
            }
        }
    }

    private func evaluateMouseLocation() {
        let loc = mouseLocationProvider()
        let inside = hoverTriggerRect.contains(loc)

        if inside {
            unhoverWorkItem?.cancel()
            unhoverWorkItem = nil
            isHovered = true
            ensureHoverCheckTimer(true)
            if state.hoverMode == .spotlight, let panel {
                state.cursorLocalX = loc.x - panel.frame.minX
            } else {
                state.cursorLocalX = nil
            }
            refreshVisibility()
        } else if isHovered && !isMenuLikelyOpen {
            if unhoverWorkItem == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.unhoverWorkItem = nil
                    if !self.hoverTriggerRect.contains(self.mouseLocationProvider()) && !self.isMenuLikelyOpen {
                        self.isHovered = false
                        self.state.cursorLocalX = nil
                        self.ensureHoverCheckTimer(false)
                        self.refreshVisibility()
                    }
                }
                unhoverWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
            }
        } else if !isHovered {
            ensureHoverCheckTimer(false)
        }
    }

    private func orderPanelFront(_ panel: NSPanel) {
        if panel.level != Self.overlayWindowLevel {
            panel.level = Self.overlayWindowLevel
        }
        // Re-assert all-spaces / all-applications membership before ordering front: orderOut(nil)
        // on macOS can drop WindowServer space-joining state on an NSPanel.
        panel.collectionBehavior = Self.overlayCollectionBehavior
        panel.orderFrontRegardless()
    }

    func refreshVisibility(forceOrderFront: Bool = false) {
        guard let panel else { return }
        let visible = Self.shouldDisplayOverlay(
            VisibilityInputs(
                shouldShowOverlay: state.shouldShowOverlay,
                hoverMode: state.hoverMode,
                isHovered: isHovered,
                isMenuLikelyOpen: isMenuLikelyOpen,
                isMenuOpen: isMenuOpen,
                isHiddenByFullscreen: cachedHiddenByFullscreen
            )
        )
        state.setOverlayHidden(!visible)
        publishVisibleOverlayFrameIfNeeded()
        let targetAlpha: CGFloat = visible ? 1.0 : 0.0

        if visible, forceOrderFront || !panel.isVisible || !panel.isOnActiveSpace {
            orderPanelFront(panel)
        }

        // Compare with the last requested alpha too: mid-fade, alphaValue still reads the old value.
        let isNewTarget = requestedAlpha != targetAlpha
        requestedAlpha = targetAlpha
        guard isNewTarget || abs(panel.alphaValue - targetAlpha) > 0.01 else {
            if !visible, panel.isVisible {
                panel.orderOut(nil)
            }
            return
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = visible ? 0.08 : 0.05
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = targetAlpha
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, let panel = self.panel, self.state.visibilityState.isOverlayHidden else { return }
                if panel.alphaValue <= 0.01 {
                    panel.orderOut(nil)
                }
            }
        }
    }

    private func publishVisibleOverlayFrameIfNeeded() {
        let current = visibleOverlayFrame
        guard current != lastPublishedVisibleOverlayFrame else { return }
        lastPublishedVisibleOverlayFrame = current
        onVisibleOverlayFrameChange?(current)
    }
}
