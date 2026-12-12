import AppKit
@testable import BarTune
import XCTest

private final class TestOverlayPanel: NSPanel {
    enum BoolOverride {
        case passthrough
        case value(Bool)
    }

    var visibilityOverride: BoolOverride = .passthrough
    var activeSpaceOverride: BoolOverride = .passthrough
    private(set) var orderFrontRegardlessCount = 0
    private(set) var orderOutCount = 0
    private(set) var collectionBehaviorAssignments: [NSWindow.CollectionBehavior] = []

    override var isVisible: Bool {
        switch visibilityOverride {
        case .passthrough:
            return super.isVisible
        case let .value(flag):
            return flag
        }
    }

    override var isOnActiveSpace: Bool {
        switch activeSpaceOverride {
        case .passthrough:
            return super.isOnActiveSpace
        case let .value(flag):
            return flag
        }
    }

    override var collectionBehavior: NSWindow.CollectionBehavior {
        get { super.collectionBehavior }
        set {
            collectionBehaviorAssignments.append(newValue)
            super.collectionBehavior = newValue
        }
    }

    override func orderFrontRegardless() {
        orderFrontRegardlessCount += 1
        if case .value = visibilityOverride {
            visibilityOverride = .value(true)
        }
        if case .value = activeSpaceOverride {
            activeSpaceOverride = .value(true)
        }
        super.orderFrontRegardless()
    }

    override func orderOut(_ sender: Any?) {
        orderOutCount += 1
        if case .value = visibilityOverride {
            visibilityOverride = .value(false)
        }
        super.orderOut(sender)
    }

    func resetCounters() {
        orderFrontRegardlessCount = 0
        orderOutCount = 0
        collectionBehaviorAssignments.removeAll()
    }
}

@MainActor
final class OverlayVisibilityTests: XCTestCase {
    private static let nonNotchedPrimary = OverlayWindowController.OverlayScreenMetrics(
        frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 875),
        auxiliaryTopLeftArea: nil
    )

    private static let nonNotchedFullscreen = OverlayWindowController.OverlayScreenMetrics(
        frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: NSRect(x: 0, y: 0, width: 1440, height: 900),
        auxiliaryTopLeftArea: nil
    )

    private static let nonNotchedSecondary = OverlayWindowController.OverlayScreenMetrics(
        frame: NSRect(x: 1440, y: 0, width: 1920, height: 1080),
        visibleFrame: NSRect(x: 1440, y: 0, width: 1920, height: 1055),
        auxiliaryTopLeftArea: nil
    )

    private func makePlayingState(hoverMode: HoverMode = .hideAll, hideInFullscreen: Bool = true) -> LyricsState {
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.isEnabled = true
        state.isPlaying = true
        state.hoverMode = hoverMode
        state.hideInFullscreen = hideInFullscreen
        state.currentText = "singing along"
        return state
    }

    private func makeTestPanel(_ frame: NSRect) -> TestOverlayPanel {
        TestOverlayPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
    }

    func testLyricsReturnWhenTheyComeBackWhileFadingOut() async throws {
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        state.isEnabled = true
        state.isPlaying = true
        state.currentText = "first song's last line"
        let controller = OverlayWindowController(
            state: state,
            workspaceNotificationCenter: NotificationCenter(),
            menuNotificationCenter: NotificationCenter()
        )
        let panel = try XCTUnwrap(controller.panel)
        await waitUntil { panel.alphaValue > 0.99 || state.visibilityState.isOverlayHidden }
        // The controller follows the real screen and mouse: a click near the menu bar or a hidden menu bar hides it.
        try XCTSkipUnless(panel.alphaValue > 0.99, "the overlay was hidden by this Mac's screen or mouse before the test began")

        // A song change: no line for a moment, then the next song's first line.
        state.currentText = ""
        await waitUntil { state.visibilityState.isOverlayHidden }
        state.currentText = "next song's first line"
        await waitUntil { !state.visibilityState.isOverlayHidden }
        // Mid-fade, alphaValue still reads 1, so hold past both fades (0.05 s out, 0.08 s in) before reading it.
        await assertStaysTrue(for: .milliseconds(300)) { !state.visibilityState.isOverlayHidden }

        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01, "lyrics stayed transparent after the fade-out")
        XCTAssertTrue(panel.isVisible)
    }

    func testPanelUsesAboveStatusLevelAndAllApplicationsCollectionBehavior() throws {
        let state = makePlayingState(hideInFullscreen: false)
        let controller = OverlayWindowController(
            state: state,
            screenMetricsProvider: { _ in Self.nonNotchedPrimary },
            mouseLocationProvider: { NSPoint(x: 700, y: 400) },
            workspaceNotificationCenter: NotificationCenter()
        )
        let panel = try XCTUnwrap(controller.panel)

        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        let popUpMenuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        XCTAssertEqual(panel.level.rawValue, statusLevel + 1)
        XCTAssertGreaterThan(panel.level.rawValue, statusLevel)
        XCTAssertLessThan(panel.level.rawValue, popUpMenuLevel)

        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllApplications))
        XCTAssertTrue(panel.collectionBehavior.contains(.stationary))
        XCTAssertTrue(panel.collectionBehavior.contains(.ignoresCycle))
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    func testRefreshVisibilityReordersAndReassertsBehaviorWhenVisiblePanelLeavesActiveSpace() async throws {
        let state = makePlayingState(hideInFullscreen: false)
        var createdPanel: TestOverlayPanel?
        let controller = OverlayWindowController(
            state: state,
            panelFactory: { frame in
                let panel = self.makeTestPanel(frame)
                createdPanel = panel
                return panel
            },
            screenMetricsProvider: { _ in Self.nonNotchedPrimary },
            mouseLocationProvider: { NSPoint(x: 700, y: 400) },
            workspaceNotificationCenter: NotificationCenter()
        )
        let panel = try XCTUnwrap(createdPanel)
        await waitUntil { panel.alphaValue > 0.99 }
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01)

        // Simulate macOS stranding a still-visible panel on a previous Space after an earlier orderOut(nil).
        panel.visibilityOverride = .value(true)
        panel.activeSpaceOverride = .value(false)
        panel.collectionBehavior = []
        panel.resetCounters()

        controller.refreshVisibility()

        XCTAssertEqual(panel.orderFrontRegardlessCount, 1)
        XCTAssertEqual(panel.collectionBehaviorAssignments.last, OverlayWindowController.overlayCollectionBehavior)
        XCTAssertTrue(panel.isOnActiveSpace)
    }

    func testActiveSpaceDidChangeReordersVisiblePanelAndReassertsBehavior() async throws {
        let state = makePlayingState(hideInFullscreen: false)
        let workspaceCenter = NotificationCenter()
        var createdPanel: TestOverlayPanel?
        let controller = OverlayWindowController(
            state: state,
            panelFactory: { frame in
                let panel = self.makeTestPanel(frame)
                createdPanel = panel
                return panel
            },
            screenMetricsProvider: { _ in Self.nonNotchedPrimary },
            mouseLocationProvider: { NSPoint(x: 700, y: 400) },
            workspaceNotificationCenter: workspaceCenter,
            spaceChangeRecheckDelay: 0.03
        )
        let panel = try XCTUnwrap(createdPanel)
        await waitUntil { panel.alphaValue > 0.99 }
        panel.visibilityOverride = .value(true)
        panel.activeSpaceOverride = .value(true)
        panel.resetCounters()

        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        XCTAssertEqual(panel.orderFrontRegardlessCount, 1)
        XCTAssertEqual(panel.collectionBehaviorAssignments.last, OverlayWindowController.overlayCollectionBehavior)
        _ = controller
    }

    func testActiveSpaceDidChangeClearsMenuLikelyOpenLatchAndRestoresOverlay() async throws {
        let state = makePlayingState(hoverMode: .hideAll, hideInFullscreen: false)
        let workspaceCenter = NotificationCenter()
        var mouseLocation = NSPoint(x: 700, y: 400)
        var createdPanel: TestOverlayPanel?
        let controller = OverlayWindowController(
            state: state,
            panelFactory: { frame in
                let panel = self.makeTestPanel(frame)
                createdPanel = panel
                return panel
            },
            screenMetricsProvider: { _ in Self.nonNotchedPrimary },
            mouseLocationProvider: { mouseLocation },
            workspaceNotificationCenter: workspaceCenter,
            spaceChangeRecheckDelay: 0.03
        )
        let panel = try XCTUnwrap(createdPanel)
        await waitUntil { !state.visibilityState.isOverlayHidden && panel.alphaValue > 0.99 }
        XCTAssertFalse(state.visibilityState.isOverlayHidden)

        // Simulate clicking a Desktop thumbnail in Mission Control's top bar, which hits hoverTriggerRect.
        mouseLocation = NSPoint(x: controller.hoverTriggerRect.midX, y: controller.hoverTriggerRect.midY)
        controller.handleGlobalMouseDown()
        XCTAssertTrue(state.visibilityState.isOverlayHidden)

        // Cursor leaves top bar as the Space transition finishes.
        mouseLocation = NSPoint(x: 700, y: 400)
        panel.resetCounters()
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { !state.visibilityState.isOverlayHidden && panel.alphaValue > 0.99 }

        XCTAssertFalse(state.visibilityState.isOverlayHidden)
        XCTAssertGreaterThanOrEqual(panel.orderFrontRegardlessCount, 1)
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01)

        // In spotlight mode, switching Spaces clears the menu latch even if the cursor remains in the top bar.
        state.hoverMode = .spotlight
        mouseLocation = NSPoint(x: controller.hoverTriggerRect.midX, y: controller.hoverTriggerRect.midY)
        controller.handleGlobalMouseDown()
        XCTAssertTrue(state.visibilityState.isOverlayHidden)

        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertFalse(state.visibilityState.isOverlayHidden)
    }

    func testActiveSpaceDidChangeRechecksFullscreenAfterVisibleFrameSettles() async throws {
        let state = makePlayingState(hideInFullscreen: true)
        let workspaceCenter = NotificationCenter()
        var currentMetrics = Self.nonNotchedFullscreen
        var createdPanel: TestOverlayPanel?
        let controller = OverlayWindowController(
            state: state,
            panelFactory: { frame in
                let panel = self.makeTestPanel(frame)
                createdPanel = panel
                return panel
            },
            screenMetricsProvider: { _ in currentMetrics },
            mouseLocationProvider: { NSPoint(x: 700, y: 400) },
            workspaceNotificationCenter: workspaceCenter,
            spaceChangeRecheckDelay: 0.03
        )
        let panel = try XCTUnwrap(createdPanel)
        await waitUntil { state.visibilityState.isOverlayHidden }
        XCTAssertTrue(state.visibilityState.isOverlayHidden)

        // Space change fires before macOS restores visibleFrame (menu bar height still 0 at notification time).
        panel.resetCounters()
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertTrue(state.visibilityState.isOverlayHidden)

        // visibleFrame settles shortly afterward.
        currentMetrics = Self.nonNotchedPrimary
        await waitUntil { !state.visibilityState.isOverlayHidden && panel.orderFrontRegardlessCount >= 1 && panel.alphaValue > 0.99 }

        XCTAssertFalse(state.visibilityState.isOverlayHidden)
        XCTAssertGreaterThanOrEqual(panel.orderFrontRegardlessCount, 1)
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01)
        _ = controller
    }

    func testActiveSpaceDidChangeAndAppActivationRepositionPanelOnScreenSwitch() async throws {
        let state = makePlayingState(hideInFullscreen: false)
        let workspaceCenter = NotificationCenter()
        var currentMetrics = Self.nonNotchedPrimary
        var createdPanel: TestOverlayPanel?
        let controller = OverlayWindowController(
            state: state,
            panelFactory: { frame in
                let panel = self.makeTestPanel(frame)
                createdPanel = panel
                return panel
            },
            screenMetricsProvider: { _ in currentMetrics },
            mouseLocationProvider: { NSPoint(x: 700, y: 400) },
            workspaceNotificationCenter: workspaceCenter,
            spaceChangeRecheckDelay: 0.05
        )
        let panel = try XCTUnwrap(createdPanel)
        await waitUntil { panel.alphaValue > 0.99 }
        XCTAssertEqual(panel.frame.minX, 38, accuracy: 0.5)

        currentMetrics = Self.nonNotchedSecondary
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertEqual(panel.frame.minX, 1440 + 38, accuracy: 0.5)

        currentMetrics = Self.nonNotchedPrimary
        workspaceCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        XCTAssertEqual(panel.frame.minX, 38, accuracy: 0.5)
        _ = controller
    }

    func testActiveSpaceDidChangeDoesNotOrderFrontWhenOverlayIsDisabled() async throws {
        let state = makePlayingState(hideInFullscreen: false)
        state.isPlaying = false
        let workspaceCenter = NotificationCenter()
        var createdPanel: TestOverlayPanel?
        let controller = OverlayWindowController(
            state: state,
            panelFactory: { frame in
                let panel = self.makeTestPanel(frame)
                createdPanel = panel
                return panel
            },
            screenMetricsProvider: { _ in Self.nonNotchedPrimary },
            mouseLocationProvider: { NSPoint(x: 700, y: 400) },
            workspaceNotificationCenter: workspaceCenter,
            spaceChangeRecheckDelay: 0.02
        )
        let panel = try XCTUnwrap(createdPanel)
        await waitUntil { state.visibilityState.isOverlayHidden }
        panel.resetCounters()

        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await assertStaysTrue(for: .milliseconds(150)) { panel.orderFrontRegardlessCount == 0 }

        XCTAssertTrue(state.visibilityState.isOverlayHidden)
        _ = controller
    }

    func testDeinitAndSupersededSpaceChangesCancelPendingRechecks() async throws {
        let state = makePlayingState(hideInFullscreen: false)
        let workspaceCenter = NotificationCenter()
        var createdPanel: TestOverlayPanel?
        var controller: OverlayWindowController? = OverlayWindowController(
            state: state,
            panelFactory: { frame in
                let panel = self.makeTestPanel(frame)
                createdPanel = panel
                return panel
            },
            screenMetricsProvider: { _ in Self.nonNotchedPrimary },
            mouseLocationProvider: { NSPoint(x: 700, y: 400) },
            workspaceNotificationCenter: workspaceCenter,
            spaceChangeRecheckDelay: 0.05
        )
        let panel = try XCTUnwrap(createdPanel)
        await waitUntil { panel.alphaValue > 0.99 }
        panel.resetCounters()

        // Two rapid Space switches cancel the first pending recheck so only one delayed recheck fires.
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertEqual(panel.orderFrontRegardlessCount, 2)
        await waitUntil { panel.orderFrontRegardlessCount >= 3 }
        await assertStaysTrue(for: .milliseconds(120)) { panel.orderFrontRegardlessCount == 3 }

        // Release controller before a new delayed recheck fires.
        panel.resetCounters()
        workspaceCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertEqual(panel.orderFrontRegardlessCount, 1)

        controller = nil
        _ = controller
        await assertStaysTrue(for: .milliseconds(150)) { panel.orderFrontRegardlessCount == 1 }
    }

    func testShouldDisplayOverlayHidesWhenMenuIsOpen() {
        XCTAssertTrue(
            OverlayWindowController.shouldDisplayOverlay(
                .init(
                    shouldShowOverlay: true,
                    hoverMode: .spotlight,
                    isHovered: true,
                    isMenuLikelyOpen: false,
                    isMenuOpen: false,
                    isHiddenByFullscreen: false
                )
            )
        )
        XCTAssertFalse(
            OverlayWindowController.shouldDisplayOverlay(
                .init(
                    shouldShowOverlay: true,
                    hoverMode: .spotlight,
                    isHovered: false,
                    isMenuLikelyOpen: false,
                    isMenuOpen: true,
                    isHiddenByFullscreen: false
                )
            )
        )
        XCTAssertFalse(
            OverlayWindowController.shouldDisplayOverlay(
                .init(
                    shouldShowOverlay: true,
                    hoverMode: .hideAll,
                    isHovered: true,
                    isMenuLikelyOpen: false,
                    isMenuOpen: false,
                    isHiddenByFullscreen: false
                )
            )
        )
        XCTAssertFalse(
            OverlayWindowController.shouldDisplayOverlay(
                .init(
                    shouldShowOverlay: true,
                    hoverMode: .spotlight,
                    isHovered: false,
                    isMenuLikelyOpen: true,
                    isMenuOpen: false,
                    isHiddenByFullscreen: false
                )
            )
        )
        XCTAssertFalse(
            OverlayWindowController.shouldDisplayOverlay(
                .init(
                    shouldShowOverlay: true,
                    hoverMode: .spotlight,
                    isHovered: false,
                    isMenuLikelyOpen: false,
                    isMenuOpen: false,
                    isHiddenByFullscreen: true
                )
            )
        )
        XCTAssertFalse(
            OverlayWindowController.shouldDisplayOverlay(
                .init(
                    shouldShowOverlay: false,
                    hoverMode: .spotlight,
                    isHovered: false,
                    isMenuLikelyOpen: false,
                    isMenuOpen: false,
                    isHiddenByFullscreen: false
                )
            )
        )
    }

    func testMenuTrackingHidesOverlayDuringEventTrackingAndRestoresOnClose() throws {
        let state = makePlayingState(hoverMode: .spotlight, hideInFullscreen: false)
        let menuCenter = NotificationCenter()
        var createdPanel: TestOverlayPanel?
        let controller = OverlayWindowController(
            state: state,
            panelFactory: { frame in
                let panel = self.makeTestPanel(frame)
                createdPanel = panel
                return panel
            },
            screenMetricsProvider: { _ in Self.nonNotchedPrimary },
            mouseLocationProvider: { NSPoint(x: 700, y: 400) },
            workspaceNotificationCenter: NotificationCenter(),
            menuNotificationCenter: menuCenter
        )
        let panel = try XCTUnwrap(createdPanel)
        let initialVisible = expectation(description: "overlay initially visible")
        var didFulfillInitial = false
        let initialTimer = MainModeScheduling.scheduledTimer(timeInterval: 0.01, repeats: true) { timer in
            Task { @MainActor in
                guard !didFulfillInitial, !state.visibilityState.isOverlayHidden, panel.alphaValue > 0.99 else { return }
                didFulfillInitial = true
                timer.invalidate()
                initialVisible.fulfill()
            }
        }
        defer { initialTimer.invalidate() }
        wait(for: [initialVisible], timeout: 2.0)
        XCTAssertFalse(state.visibilityState.isOverlayHidden)

        // Opening an NSMenu runs the main run loop in .eventTracking; the panel itself must fade out and order out even while tracking.
        menuCenter.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        let deadline = Date().addingTimeInterval(1.0)
        while panel.alphaValue > 0.01 || panel.isVisible, Date() < deadline {
            RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(state.visibilityState.isOverlayHidden)
        XCTAssertEqual(panel.alphaValue, 0, accuracy: 0.01)
        XCTAssertFalse(panel.isVisible)

        menuCenter.post(name: NSMenu.didEndTrackingNotification, object: nil)
        let restoredVisible = expectation(description: "overlay restored after menu closes")
        var didFulfillRestored = false
        let restoreTimer = MainModeScheduling.scheduledTimer(timeInterval: 0.01, repeats: true) { timer in
            Task { @MainActor in
                guard !didFulfillRestored, !state.visibilityState.isOverlayHidden, panel.alphaValue > 0.99 else { return }
                didFulfillRestored = true
                timer.invalidate()
                restoredVisible.fulfill()
            }
        }
        defer { restoreTimer.invalidate() }
        wait(for: [restoredVisible], timeout: 2.0)
        XCTAssertFalse(state.visibilityState.isOverlayHidden)
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01)
        _ = controller
    }

    func testNestedMenuTrackingBalancesAndClampsAtZero() async throws {
        let state = makePlayingState(hoverMode: .spotlight, hideInFullscreen: false)
        let menuCenter = NotificationCenter()
        var createdPanel: TestOverlayPanel?
        let controller = OverlayWindowController(
            state: state,
            panelFactory: { frame in
                let panel = self.makeTestPanel(frame)
                createdPanel = panel
                return panel
            },
            screenMetricsProvider: { _ in Self.nonNotchedPrimary },
            mouseLocationProvider: { NSPoint(x: 700, y: 400) },
            workspaceNotificationCenter: NotificationCenter(),
            menuNotificationCenter: menuCenter
        )
        let panel = try XCTUnwrap(createdPanel)
        await waitUntil { !state.visibilityState.isOverlayHidden && panel.alphaValue > 0.99 }

        // An unpaired end notification must clamp at 0 so the next open still hides immediately.
        menuCenter.post(name: NSMenu.didEndTrackingNotification, object: nil)
        await assertStaysTrue(for: .milliseconds(50)) { !state.visibilityState.isOverlayHidden }

        // Two unbalanced begins must need two ends to restore visibility.
        menuCenter.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        menuCenter.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        await waitUntil { state.visibilityState.isOverlayHidden }
        XCTAssertTrue(state.visibilityState.isOverlayHidden)

        // The first of those ends must keep the overlay hidden while the second menu is still open.
        menuCenter.post(name: NSMenu.didEndTrackingNotification, object: nil)
        await assertStaysTrue(for: .milliseconds(50)) { state.visibilityState.isOverlayHidden }

        // Closing the outer menu restores visibility.
        menuCenter.post(name: NSMenu.didEndTrackingNotification, object: nil)
        await waitUntil { !state.visibilityState.isOverlayHidden && panel.alphaValue > 0.99 }
        XCTAssertFalse(state.visibilityState.isOverlayHidden)
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01)
        _ = controller
    }

    func testUntrackedMenuLeavesOverlayVisibleWhileTrackedMenuHidesIt() async throws {
        let state = makePlayingState(hoverMode: .spotlight, hideInFullscreen: false)
        let menuCenter = NotificationCenter()
        let statusMenu = NSMenu()
        let popupMenu = NSMenu()
        var createdPanel: TestOverlayPanel?
        let controller = OverlayWindowController(
            state: state,
            panelFactory: { frame in
                let panel = self.makeTestPanel(frame)
                createdPanel = panel
                return panel
            },
            screenMetricsProvider: { _ in Self.nonNotchedPrimary },
            mouseLocationProvider: { NSPoint(x: 700, y: 400) },
            workspaceNotificationCenter: NotificationCenter(),
            menuNotificationCenter: menuCenter,
            trackedMenu: statusMenu
        )
        let panel = try XCTUnwrap(createdPanel)
        await waitUntil { !state.visibilityState.isOverlayHidden && panel.alphaValue > 0.99 }

        // A pop-up menu's tracking notifications must leave the overlay drawn.
        menuCenter.post(name: NSMenu.didBeginTrackingNotification, object: popupMenu)
        await assertStaysTrue(for: .milliseconds(200)) { !state.visibilityState.isOverlayHidden }
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01)

        // The tracked status menu still hides the overlay.
        menuCenter.post(name: NSMenu.didBeginTrackingNotification, object: statusMenu)
        await waitUntil { state.visibilityState.isOverlayHidden }
        XCTAssertTrue(state.visibilityState.isOverlayHidden)

        // Its end notification restores visibility.
        menuCenter.post(name: NSMenu.didEndTrackingNotification, object: statusMenu)
        await waitUntil { !state.visibilityState.isOverlayHidden && panel.alphaValue > 0.99 }
        XCTAssertFalse(state.visibilityState.isOverlayHidden)
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01)
        _ = controller
    }

    func testDeinitCancelsMenuTrackingObservers() async {
        let state = makePlayingState(hoverMode: .spotlight, hideInFullscreen: false)
        let menuCenter = NotificationCenter()
        var controller: OverlayWindowController? = OverlayWindowController(
            state: state,
            panelFactory: { frame in self.makeTestPanel(frame) },
            screenMetricsProvider: { _ in Self.nonNotchedPrimary },
            mouseLocationProvider: { NSPoint(x: 700, y: 400) },
            workspaceNotificationCenter: NotificationCenter(),
            menuNotificationCenter: menuCenter
        )
        await waitUntil { !state.visibilityState.isOverlayHidden }
        XCTAssertFalse(state.visibilityState.isOverlayHidden)

        controller = nil
        _ = controller

        menuCenter.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        await assertStaysTrue(for: .milliseconds(50)) { !state.visibilityState.isOverlayHidden }
    }
}
