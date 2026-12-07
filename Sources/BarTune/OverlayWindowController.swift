import AppKit
import SwiftUI
import Combine

@MainActor
final class OverlayWindowController {
    private let state: LyricsState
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
    private var cachedHiddenByFullscreen = false
    private var requestedAlpha: CGFloat = 0
    private var unhoverWorkItem: DispatchWorkItem?

    /// Cached rect of the left-of-notch menu bar region (including Apple logo for smooth hover detection).
    private var hoverTriggerRect: NSRect = .zero

    init(state: LyricsState) {
        self.state = state
        setupPanel()
        observeState()
        observeScreens()
        updateHoverMonitoringState()
    }

    deinit {
        hoverCheckTimer?.invalidate()
        unhoverWorkItem?.cancel()
        if let m = mouseMoveMonitor { NSEvent.removeMonitor(m) }
        if let m = localMouseMoveMonitor { NSEvent.removeMonitor(m) }
        if let m = mouseDownMonitor { NSEvent.removeMonitor(m) }
        if let m = localMouseDownMonitor { NSEvent.removeMonitor(m) }
        if let m = keyDownMonitor { NSEvent.removeMonitor(m) }
        if let observer = screenObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        if let observer = workspaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        presentationOptionsObservation?.invalidate()
    }

    private func setupPanel() {
        let frame = computeOverlayFrame()
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        // Sit directly above the macOS menu bar items without ever stealing focus or clicks
        let menuLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        panel.level = NSWindow.Level(rawValue: menuLevel + 1)
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .stationary,
            .ignoresCycle,
            .fullScreenAuxiliary
        ]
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

        if state.shouldShowOverlay {
            panel.orderFrontRegardless()
        }
        self.panel = panel
        self.hostingView = view
        recomputeHiddenByFullscreen()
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
                self?.refreshVisibility()
            }
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.recomputeHiddenByFullscreen()
                self?.refreshVisibility()
            }
        }
        presentationOptionsObservation = NSApplication.shared.observe(
            \.currentSystemPresentationOptions,
            options: [.new]
        ) { [weak self] _, _ in
            Self.runOnMainActor {
                guard let self else { return }
                self.recomputeHiddenByFullscreen()
                self.refreshVisibility()
            }
        }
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
        guard let screen = Self.overlayScreen(preference: state.overlayDisplayPreference) else {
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
    }

    private func recomputeHiddenByFullscreen() {
        guard state.hideInFullscreen,
              let screen = Self.overlayScreen(preference: state.overlayDisplayPreference)
        else {
            cachedHiddenByFullscreen = false
            return
        }
        cachedHiddenByFullscreen = screen.auxiliaryTopLeftArea == nil && (screen.frame.maxY - screen.visibleFrame.maxY) < 1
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
        if #available(macOS 14, *) {
            MainActor.assumeIsolated {
                work()
            }
        } else {
            Task { @MainActor in
                work()
            }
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

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Self.runOnMainActor {
                guard let self else { return }
                self.recomputeHiddenByFullscreen()
                if self.isMenuLikelyOpen {
                    self.setMenuLikelyOpen(false)
                    self.evaluateMouseLocation()
                } else {
                    self.refreshVisibility()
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
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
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

    private func handleGlobalMouseDown() {
        let loc = NSEvent.mouseLocation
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
        let loc = NSEvent.mouseLocation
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
                    if !self.hoverTriggerRect.contains(NSEvent.mouseLocation) && !self.isMenuLikelyOpen {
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

    private func refreshVisibility() {
        guard let panel else { return }
        let hiddenByHover = (state.hoverMode == .hideAll) && isHovered
        let hiddenByFullscreen = cachedHiddenByFullscreen
        let visible = state.shouldShowOverlay && !hiddenByHover && !isMenuLikelyOpen && !hiddenByFullscreen
        state.setOverlayHidden(!visible)
        let targetAlpha: CGFloat = visible ? 1.0 : 0.0

        if visible, !panel.isVisible {
            panel.orderFrontRegardless()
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
}
