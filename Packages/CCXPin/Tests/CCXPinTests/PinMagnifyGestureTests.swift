import AppKit
import CCXCore
@testable import CCXPin
import XCTest

@MainActor
final class PinMagnifyGestureTests: XCTestCase {
    private func makeSolidImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(PinLayout.makeRGBContext(
            width: width,
            height: height,
            preferredColorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        ))
        context.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.85, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func makeStore() -> ClipboardStore {
        ClipboardStore(pasteboard: InMemoryClipboardPasteboard())
    }

    private func makeScrollEvent(
        deltaY: Int32,
        deltaX: Int32 = 0,
        momentumPhase: Int64 = 0,
        flags: CGEventFlags = []
    ) -> NSEvent? {
        guard let cgEvent = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ) else { return nil }
        cgEvent.flags = flags
        cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cgEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        return NSEvent(cgEvent: cgEvent)
    }

    func testRouterRoutesToTopmostUnobstructedPinAndSkipsIPCWhenOutsideFrames() throws {
        let image = try makeSolidImage(width: 240, height: 160)
        let panelA = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 240, height: 160)
        )
        let panelB = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 140, y: 120, width: 240, height: 160)
        )
        panelA.orderFrontRegardless()
        panelB.orderFrontRegardless()
        defer {
            panelA.close()
            panelB.close()
        }

        var topmostWindowNumber = panelB.windowNumber
        var topmostLookupCount = 0
        let router = PinMagnifyGestureRouter(
            topmostWindowNumberProvider: { _ in
                topmostLookupCount += 1
                return topmostWindowNumber
            },
            installSystemHooks: false
        )

        // Pinch completely outside all pin frames: rejected without touching WindowServer hit-testing.
        let outsideHandled = router.routeMagnify(
            phase: .began,
            magnification: 0.2,
            timestamp: 10.0,
            location: CGPoint(x: 10, y: 10),
            panels: [panelA, panelB]
        )
        XCTAssertFalse(outsideHandled)
        XCTAssertEqual(topmostLookupCount, 0)
        XCTAssertEqual(panelA.state.zoom, 1.0, accuracy: 0.0001)
        XCTAssertEqual(panelB.state.zoom, 1.0, accuracy: 0.0001)

        // Pin covered by another app's window: must pass through untouched.
        topmostWindowNumber = 999_999
        let obscuredHandled = router.routeMagnify(
            phase: .began,
            magnification: 0.2,
            timestamp: 11.0,
            location: CGPoint(x: 200, y: 180),
            panels: [panelA, panelB]
        )
        XCTAssertFalse(obscuredHandled)
        XCTAssertEqual(topmostLookupCount, 1)
        XCTAssertEqual(panelA.state.zoom, 1.0, accuracy: 0.0001)
        XCTAssertEqual(panelB.state.zoom, 1.0, accuracy: 0.0001)

        // Overlapping pins where panelB is topmost: only panelB zooms and gesture is consumed.
        topmostWindowNumber = panelB.windowNumber
        XCTAssertTrue(router.routeMagnify(
            phase: .began,
            magnification: 0,
            timestamp: 12.0,
            location: CGPoint(x: 200, y: 180),
            panels: [panelA, panelB]
        ))
        XCTAssertTrue(router.lockedPanelForTesting === panelB)
        XCTAssertTrue(router.routeMagnify(
            phase: .changed,
            magnification: 0.25,
            timestamp: 12.01,
            location: CGPoint(x: 200, y: 180),
            panels: [panelA, panelB]
        ))
        XCTAssertTrue(router.routeMagnify(
            phase: .ended,
            magnification: 0,
            timestamp: 12.02,
            location: CGPoint(x: 200, y: 180),
            panels: [panelA, panelB]
        ))
        XCTAssertNil(router.lockedPanelForTesting)
        XCTAssertEqual(panelA.state.zoom, 1.0, accuracy: 0.0001)
        XCTAssertEqual(panelB.state.zoom, 1.25, accuracy: 0.001)
    }

    func testRouterRejectsClickThroughThumbnailAndHiddenPins() throws {
        let image = try makeSolidImage(width: 200, height: 140)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 120, y: 120, width: 200, height: 140)
        )
        panel.orderFrontRegardless()
        defer { panel.close() }

        let router = PinMagnifyGestureRouter(
            topmostWindowNumberProvider: { _ in panel.windowNumber },
            installSystemHooks: false
        )
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)

        panel.setClickThrough(true)
        XCTAssertFalse(router.routeMagnify(phase: .changed, magnification: 0.2, timestamp: 1.0, location: center, panels: [panel]))
        XCTAssertEqual(panel.state.zoom, 1.0, accuracy: 0.0001)
        panel.setClickThrough(false)

        panel.toggleThumbnail()
        XCTAssertFalse(router.routeMagnify(phase: .changed, magnification: 0.2, timestamp: 2.0, location: CGPoint(x: panel.frame.midX, y: panel.frame.midY), panels: [panel]))
        panel.toggleThumbnail()

        panel.orderOut(nil)
        XCTAssertFalse(router.routeMagnify(phase: .changed, magnification: 0.2, timestamp: 3.0, location: center, panels: [panel]))
        XCTAssertEqual(panel.state.zoom, 1.0, accuracy: 0.0001)
    }

    func testRouterKeepsSessionLockedWhenPinShrinksAwayFromCursorAndResetsAfterStaleGap() throws {
        let image = try makeSolidImage(width: 300, height: 200)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 300, height: 200)
        )
        panel.orderFrontRegardless()
        defer { panel.close() }

        var fakeUptime: TimeInterval = 50.0
        var topmostWindowNumber = panel.windowNumber
        let router = PinMagnifyGestureRouter(
            topmostWindowNumberProvider: { _ in topmostWindowNumber },
            uptimeProvider: { fakeUptime },
            installSystemHooks: false
        )

        let edgeCursor = CGPoint(x: panel.frame.maxX - 4, y: panel.frame.midY)
        XCTAssertTrue(router.routeMagnify(
            phase: .began,
            magnification: 0,
            timestamp: 50.0,
            location: edgeCursor,
            panels: [panel]
        ))

        // Simulate cursor drifting outside the shrunk frame over another app while fingers stay pinched.
        let outsideCursor = CGPoint(x: panel.frame.maxX + 80, y: panel.frame.midY)
        topmostWindowNumber = 888_888
        fakeUptime = 50.05
        XCTAssertTrue(router.routeMagnify(
            phase: .changed,
            magnification: -0.3,
            timestamp: 50.05,
            location: outsideCursor,
            panels: [panel]
        ))
        XCTAssertEqual(panel.state.zoom, 0.7, accuracy: 0.001)

        fakeUptime = 50.10
        XCTAssertTrue(router.routeMagnify(
            phase: .changed,
            magnification: -0.2,
            timestamp: 50.10,
            location: outsideCursor,
            panels: [panel]
        ))
        XCTAssertEqual(panel.state.zoom, 0.56, accuracy: 0.002)

        // End gesture -> releases lock cleanly; next outside pinch passes through.
        fakeUptime = 50.15
        XCTAssertTrue(router.routeMagnify(
            phase: .ended,
            magnification: 0,
            timestamp: 50.15,
            location: outsideCursor,
            panels: [panel]
        ))
        XCTAssertNil(router.lockedPanelForTesting)
        XCTAssertFalse(router.routeMagnify(
            phase: .changed,
            magnification: 0.2,
            timestamp: 50.20,
            location: outsideCursor,
            panels: [panel]
        ))

        // Start a gesture and abandon it without `.ended`: stale timeout (>1.5s) must auto-unlock.
        topmostWindowNumber = panel.windowNumber
        fakeUptime = 60.0
        XCTAssertTrue(router.routeMagnify(
            phase: .began,
            magnification: 0,
            timestamp: 60.0,
            location: CGPoint(x: panel.frame.midX, y: panel.frame.midY),
            panels: [panel]
        ))
        XCTAssertTrue(router.lockedPanelForTesting === panel)

        topmostWindowNumber = 888_888
        fakeUptime = 62.0
        XCTAssertFalse(router.routeMagnify(
            phase: .changed,
            magnification: 0.2,
            timestamp: 62.0,
            location: outsideCursor,
            panels: [panel]
        ))
        XCTAssertNil(router.lockedPanelForTesting)
    }

    func testRouterDeduplicatesEventsAndIgnoresZeroDeltaMayBegin() throws {
        let image = try makeSolidImage(width: 200, height: 140)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 200, height: 140)
        )
        panel.orderFrontRegardless()
        defer { panel.close() }

        let router = PinMagnifyGestureRouter(
            topmostWindowNumberProvider: { _ in panel.windowNumber },
            installSystemHooks: false
        )
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)

        // Zero-delta `.mayBegin` must not lock or intercept before trackpad decides scroll vs pinch.
        XCTAssertFalse(router.routeMagnify(
            phase: .mayBegin,
            magnification: 0,
            timestamp: 20.0,
            location: center,
            panels: [panel]
        ))
        XCTAssertNil(router.lockedPanelForTesting)
        XCTAssertFalse(panel.isMagnifySessionActive)

        // Same timestamp + phase + magnification delivered twice (e.g. tap + monitor): zoom only once.
        XCTAssertTrue(router.routeMagnify(
            phase: .changed,
            magnification: 0.25,
            timestamp: 20.1,
            location: center,
            panels: [panel]
        ))
        XCTAssertTrue(router.routeMagnify(
            phase: .changed,
            magnification: 0.25,
            timestamp: 20.1,
            location: center,
            panels: [panel]
        ))
        XCTAssertEqual(panel.state.zoom, 1.25, accuracy: 0.001)
    }

    func testRouterActivationUpgradeAndZeroIdleTeardown() {
        var axTrusted = false
        let router = PinMagnifyGestureRouter(
            accessibilityTrustedProvider: { axTrusted },
            installSystemHooks: false
        )

        XCTAssertFalse(router.isActive)
        XCTAssertFalse(router.hasEventTap)
        XCTAssertFalse(router.hasGlobalMonitor)
        XCTAssertFalse(router.hasLocalMonitor)

        // Tier 2 without Accessibility.
        router.setActive(true)
        XCTAssertTrue(router.isActive)
        XCTAssertTrue(router.hasGlobalMonitor)
        XCTAssertTrue(router.hasLocalMonitor)
        XCTAssertFalse(router.hasEventTap)

        // Grant Accessibility later -> upgrades to include Tier 1 event tap.
        axTrusted = true
        router.setActive(true)
        XCTAssertTrue(router.hasEventTap)

        // Deactivate -> zero active taps or monitors.
        router.setActive(false)
        XCTAssertFalse(router.isActive)
        XCTAssertFalse(router.hasEventTap)
        XCTAssertFalse(router.hasGlobalMonitor)
        XCTAssertFalse(router.hasLocalMonitor)
    }

    func testPinManagerActivatesMagnifyRouterOnlyWhileInteractiveVisiblePinsExist() throws {
        let store = makeStore()
        let manager = PinManager(clipboardStore: store)
        defer { manager.closeAllPins() }

        XCTAssertFalse(manager.isMagnifyRouterActiveForTesting)

        let image = try makeSolidImage(width: 160, height: 100)
        XCTAssertTrue(manager.pin(content: .image(image, scale: 2), at: CGRect(x: 100, y: 100, width: 80, height: 50)))
        XCTAssertTrue(manager.isMagnifyRouterActiveForTesting)

        let panel = try XCTUnwrap(manager.panels.first)
        panel.setClickThrough(true)
        XCTAssertFalse(manager.isMagnifyRouterActiveForTesting)

        manager.disableClickThroughForAllPins()
        XCTAssertTrue(manager.isMagnifyRouterActiveForTesting)

        manager.toggleVisibilityOfAllPins()
        XCTAssertFalse(manager.isMagnifyRouterActiveForTesting)

        manager.toggleVisibilityOfAllPins()
        XCTAssertTrue(manager.isMagnifyRouterActiveForTesting)

        manager.closeAllPins()
        XCTAssertFalse(manager.isMagnifyRouterActiveForTesting)
    }

    func testPinManagerDeactivatesMagnifyRouterForThumbnailsAndReleasesLockedSessionWithoutPinsChanged() throws {
        let store = makeStore()
        let manager = PinManager(clipboardStore: store)
        defer { manager.closeAllPins() }

        var pinsChangedCount = 0
        manager.onPinsChanged = { pinsChangedCount += 1 }

        let imageA = try makeSolidImage(width: 160, height: 100)
        XCTAssertTrue(manager.pin(
            content: .image(imageA, scale: 2),
            at: CGRect(x: 100, y: 100, width: 80, height: 50),
            contentIdentity: .text("pin-thumb-a")
        ))
        let panelA = try XCTUnwrap(manager.panels.first)
        XCTAssertTrue(manager.isMagnifyRouterActiveForTesting)

        // Collapsing the sole visible pin to a thumbnail tears down the magnify router without firing onPinsChanged.
        pinsChangedCount = 0
        panelA.toggleThumbnail()
        XCTAssertTrue(panelA.state.isThumbnail)
        XCTAssertFalse(manager.isMagnifyRouterActiveForTesting)
        XCTAssertEqual(pinsChangedCount, 0)

        // Restoring from thumbnail re-activates the magnify router without firing onPinsChanged.
        panelA.toggleThumbnail()
        XCTAssertFalse(panelA.state.isThumbnail)
        XCTAssertTrue(manager.isMagnifyRouterActiveForTesting)
        XCTAssertEqual(pinsChangedCount, 0)

        // Resetting all transforms from thumbnail mode also re-activates the router.
        panelA.toggleThumbnail()
        XCTAssertFalse(manager.isMagnifyRouterActiveForTesting)
        panelA.resetAllTransforms()
        XCTAssertFalse(panelA.state.isThumbnail)
        XCTAssertTrue(manager.isMagnifyRouterActiveForTesting)
        XCTAssertEqual(pinsChangedCount, 0)

        // With a second interactive pin present, collapsing a locked pin releases its session while keeping router active.
        let imageB = try makeSolidImage(width: 140, height: 120)
        XCTAssertTrue(manager.pin(
            content: .image(imageB, scale: 2),
            at: CGRect(x: 240, y: 100, width: 70, height: 60),
            contentIdentity: .text("pin-thumb-b")
        ))
        let panelB = try XCTUnwrap(manager.panels.last)
        pinsChangedCount = 0

        manager.magnifyRouterForTesting.lockPanelForTesting(panelA)
        XCTAssertTrue(manager.magnifyRouterForTesting.lockedPanelForTesting === panelA)
        panelA.toggleThumbnail()
        XCTAssertNil(manager.magnifyRouterForTesting.lockedPanelForTesting)
        XCTAssertTrue(manager.isMagnifyRouterActiveForTesting)
        XCTAssertEqual(pinsChangedCount, 0)

        // Making the remaining non-thumbnail pin click-through leaves zero interactive non-thumbnail pins -> router inactive.
        panelB.setClickThrough(true)
        XCTAssertFalse(manager.isMagnifyRouterActiveForTesting)

        // Unlocking click-through restores router; collapsing B to thumbnail deactivates router again.
        panelB.setClickThrough(false)
        XCTAssertTrue(manager.isMagnifyRouterActiveForTesting)
        pinsChangedCount = 0
        panelB.toggleThumbnail()
        XCTAssertFalse(manager.isMagnifyRouterActiveForTesting)
        XCTAssertEqual(pinsChangedCount, 0)

        // Reopening a closed thumbnail pin keeps the magnify router inactive until it is expanded.
        manager.closeAllPins()
        XCTAssertNil(panelA.onThumbnailStateChanged)
        XCTAssertNil(panelB.onThumbnailStateChanged)
        XCTAssertTrue(manager.reopenLastClosedPin())
        let reopened = try XCTUnwrap(manager.panels.first)
        XCTAssertTrue(reopened.state.isThumbnail)
        XCTAssertFalse(manager.isMagnifyRouterActiveForTesting)

        reopened.toggleThumbnail()
        XCTAssertTrue(manager.isMagnifyRouterActiveForTesting)
    }

    func testPinPanelPinchDedupAndScrollSuppressionWithCooldown() throws {
        let image = try makeSolidImage(width: 200, height: 140)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 200, height: 140)
        )
        defer { panel.close() }

        var fakeUptime: TimeInterval = 100.0
        panel.gestureUptimeProvider = { fakeUptime }

        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        panel.handleMagnify(phase: .began, magnification: 0, timestamp: 100.0, screenLocation: center)
        XCTAssertTrue(panel.isMagnifySessionActive)

        // Active pinch suppresses stray non-opacity scrollWheel zoom, while Option+scroll opacity still works.
        let scrollZoom = try XCTUnwrap(makeScrollEvent(deltaY: 30))
        panel.scrollWheel(with: scrollZoom)
        XCTAssertEqual(panel.state.zoom, 1.0, accuracy: 0.0001)

        let optScroll = try XCTUnwrap(makeScrollEvent(deltaY: -40, flags: .maskAlternate))
        panel.scrollWheel(with: optScroll)
        XCTAssertLessThan(panel.state.opacity, 0.95)
        panel.setOpacity(1.0)

        // Duplicate hardware timestamp/phase/magnification on the panel itself is deduplicated.
        fakeUptime = 100.05
        panel.handleMagnify(phase: .changed, magnification: 0.2, timestamp: 100.05, screenLocation: center)
        panel.handleMagnify(phase: .changed, magnification: 0.2, timestamp: 100.05, screenLocation: center)
        XCTAssertEqual(panel.state.zoom, 1.2, accuracy: 0.001)

        // End pinch: scrollWheel inside post-pinch cooldown is ignored, then resumes after cooldown.
        fakeUptime = 100.10
        panel.handleMagnify(phase: .ended, magnification: 0, timestamp: 100.10, screenLocation: center)
        XCTAssertFalse(panel.isMagnifySessionActive)

        fakeUptime = 100.14
        panel.scrollWheel(with: scrollZoom)
        XCTAssertEqual(panel.state.zoom, 1.2, accuracy: 0.001)

        fakeUptime = 100.25
        panel.scrollWheel(with: scrollZoom)
        XCTAssertGreaterThan(panel.state.zoom, 1.3)
    }

    func testPinPanelScrollWheelToleratesNaturalDiagonalTrackpadDrift() throws {
        let image = try makeSolidImage(width: 200, height: 140)
        let panel = PinPanel(
            content: .image(image, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 200, height: 140)
        )
        defer { panel.close() }

        // Slight diagonal drift during two-finger vertical trackpad scroll (|dY| = 10 >= 0.5 * |dX| = 7) must zoom.
        let diagonalVertical = try XCTUnwrap(makeScrollEvent(deltaY: 10, deltaX: 14))
        panel.scrollWheel(with: diagonalVertical)
        XCTAssertGreaterThan(panel.state.zoom, 1.05)

        // Deliberate horizontal swipe (|dY| = 2 < 0.5 * |dX| = 15) must remain ignored.
        let zoomBeforeHorizontal = panel.state.zoom
        let horizontalSwipe = try XCTUnwrap(makeScrollEvent(deltaY: 2, deltaX: 30))
        panel.scrollWheel(with: horizontalSwipe)
        XCTAssertEqual(panel.state.zoom, zoomBeforeHorizontal, accuracy: 0.0001)
    }

    func testTextSelectionViewsWireMagnifyForwardingAndZoomSmoothly() throws {
        let panel = PinPanel(
            content: .text("Pinned text sample\nSecond line for trackpad pinch testing."),
            frame: CGRect(x: 120, y: 120, width: 260, height: 90)
        )
        defer { panel.close() }

        panel.setTextSelectionActive(true)
        XCTAssertTrue(panel.isTextSelectionActive)

        let scrollView = try XCTUnwrap(panel.textSelectionScrollViewForTesting as? PinTextScrollView)
        let textView = try XCTUnwrap(panel.textSelectionViewForTesting as? PinSelectableTextView)
        XCTAssertFalse(scrollView.allowsMagnification)
        XCTAssertTrue(scrollView.hostPanel === panel)
        XCTAssertTrue(textView.hostPanel === panel)

        let widthBefore = panel.frame.width
        panel.handleMagnify(
            phase: .changed,
            magnification: 0.3,
            timestamp: 77.0,
            screenLocation: CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        )
        XCTAssertEqual(panel.state.zoom, 1.3, accuracy: 0.001)
        XCTAssertGreaterThan(panel.frame.width, widthBefore)
        XCTAssertEqual(scrollView.frame.size.width, panel.frame.width, accuracy: 1.0)
    }
}
