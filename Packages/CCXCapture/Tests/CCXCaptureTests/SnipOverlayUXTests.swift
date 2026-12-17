import AppKit
@testable import CCXAnnotate
import CCXCore
import CoreGraphics
import Testing
@testable import CCXCapture

@Suite("SnipOverlayUX")
@MainActor
struct SnipOverlayUXTests {
    private func makeSnapshot(
        displayID: CGDirectDisplayID = 1,
        origin: CGPoint = .zero,
        size: CGSize = CGSize(width: 900, height: 600),
        scale: CGFloat = 2
    ) throws -> DisplaySnapshot {
        let width = Int(size.width * scale)
        let height = Int(size.height * scale)
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        return DisplaySnapshot(
            displayID: displayID,
            screenFrame: CGRect(origin: origin, size: size),
            backingScaleFactor: scale,
            image: image
        )
    }

    private func makeKeyEvent(
        characters: String,
        modifiers: NSEvent.ModifierFlags,
        keyCode: UInt16
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private func makeFlagsEvent(_ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 56
        ))
    }

    private func makeMouseEvent(
        type: NSEvent.EventType,
        at point: CGPoint,
        clickCount: Int = 1,
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: clickCount,
            pressure: 1
        ))
    }

    private func selectRect(_ rect: CGRect, on view: SnipOverlayView) throws {
        view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: rect.origin))
        let end = CGPoint(x: rect.maxX, y: rect.maxY)
        view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: end))
        view.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, at: end))
    }

    private func findDelayedSnipButton(in view: NSView) -> DelayedSnipToolbarButton? {
        if let button = view as? DelayedSnipToolbarButton {
            return button
        }
        for subview in view.subviews {
            if let found = findDelayedSnipButton(in: subview) {
                return found
            }
        }
        return nil
    }

    // MARK: - 1. Re-editing Existing Text Annotation Style Sync

    @Test func reEditingExistingTextAnnotationSyncsToolbarStyleHUDAndScrollSize() throws {
        let view = SnipOverlayView(
            snapshot: try makeSnapshot(size: CGSize(width: 900, height: 600), scale: 1),
            topInset: 0,
            initialStyle: AnnotationStyle(color: .red, size: .medium)
        )
        let selection = CGRect(x: 80, y: 120, width: 520, height: 340)
        try selectRect(selection, on: view)
        view.layoutSubtreeIfNeeded()

        // Create and commit a red medium text annotation.
        view.keyDown(with: try makeKeyEvent(characters: "7", modifiers: [], keyCode: 26)) // .text
        view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 140, y: 300)))
        let initialField = try #require(view.inlineEditorFieldForTesting)
        initialField.stringValue = "Hello"
        #expect(view.performKeyEquivalent(with: try makeKeyEvent(characters: "\r", modifiers: [.command], keyCode: 36)))
        #expect(!view.isEditingTextForTesting)

        let committed = try #require(view.annotations.items.first)
        #expect(committed.style == AnnotationStyle(color: .red, size: .medium))

        // Switch to Select tool, then double-click the committed text annotation to re-edit it.
        view.keyDown(with: try makeKeyEvent(characters: "v", modifiers: [], keyCode: 9)) // .select
        let textBox = committed.boundingBox
        view.mouseDown(with: try makeMouseEvent(
            type: .leftMouseDown,
            at: CGPoint(x: textBox.midX, y: textBox.midY),
            clickCount: 2
        ))
        #expect(view.isEditingTextForTesting)
        #expect(view.annotations.selectedID == committed.id)
        #expect(view.activeTool == .select)

        // While re-editing, toolbar color swatch must update to blue (not snap back to stale red selectedItem.style).
        let blueButton = try #require(view.toolbar.colorButtonForTesting(.blue))
        let redButton = try #require(view.toolbar.colorButtonForTesting(.red))
        blueButton.performClick(nil)
        #expect(view.currentStyle.color == .blue)
        #expect(blueButton.isChosen)
        #expect(!redButton.isChosen)
        #expect(view.inlineEditorFieldForTesting?.textColor == AnnotationColor.blue.nsColor)

        // Repeated scroll ticks accumulate from currentStyle.size instead of resetting to stale committed medium size.
        let initialSize = view.currentStyle.size
        #expect(view.handleScrollThickness(deltaY: 40, isPrecise: true, timestamp: 1.0))
        let afterFirstScroll = view.currentStyle.size
        #expect(afterFirstScroll.progress > initialSize.progress)
        #expect(view.sizeHUDText.contains("pt"))
        #expect(view.toolbar.sizeSliderForTesting.size == afterFirstScroll)

        #expect(view.handleScrollThickness(deltaY: 40, isPrecise: true, timestamp: 1.05))
        let afterSecondScroll = view.currentStyle.size
        #expect(afterSecondScroll.progress > afterFirstScroll.progress)
        #expect(view.toolbar.sizeSliderForTesting.size == afterSecondScroll)

        // Clicking another color swatch preserves the updated scroll size rather than reverting to stale selectedItem.style.
        let greenButton = try #require(view.toolbar.colorButtonForTesting(.green))
        greenButton.performClick(nil)
        #expect(view.currentStyle.color == .green)
        #expect(view.currentStyle.size == afterSecondScroll)
        #expect(greenButton.isChosen)
        #expect(view.toolbar.sizeSliderForTesting.size == afterSecondScroll)

        // Commit saves both updated color and scrolled size onto the existing annotation.
        #expect(view.performKeyEquivalent(with: try makeKeyEvent(characters: "\r", modifiers: [.command], keyCode: 36)))
        let updated = try #require(view.annotations.items.first)
        #expect(updated.style.color == .green)
        #expect(updated.style.size == afterSecondScroll)
    }

    // MARK: - 2. Cmd+A Full-Screen Selection in Both .hovering and .selected

    @Test func commandASelectsFullScreenInHoveringAndSelectedWhileKeepingAnnotationsAndRespectingDrags() throws {
        let size = CGSize(width: 800, height: 500)
        let view = SnipOverlayView(snapshot: try makeSnapshot(size: size, scale: 1), topInset: 0)

        // 1. In .hovering, Cmd+A selects full bounds.
        view.primeWithMouseLocation(CGPoint(x: 200, y: 200))
        let cmdA = try makeKeyEvent(characters: "a", modifiers: [.command], keyCode: 0)
        #expect(view.performKeyEquivalent(with: cmdA))
        #expect(view.machine.selectionRect == view.bounds)

        // 2. Reset, select a smaller rect, commit an annotation, and press Cmd+A in .selected.
        view.resetSelection()
        let partial = CGRect(x: 100, y: 80, width: 280, height: 180)
        try selectRect(partial, on: view)
        let annotation = AnnotationItem(
            kind: .rectangle(CGRect(x: 120, y: 100, width: 90, height: 60)),
            style: AnnotationStyle(color: .red, size: .medium)
        )
        view.annotations.commit(annotation)
        view.mouseMoved(with: try makeMouseEvent(type: .mouseMoved, at: CGPoint(x: 240, y: 180)))

        #expect(view.performKeyEquivalent(with: cmdA))
        #expect(view.machine.selectionRect == view.bounds)
        #expect(view.toolbarAnchorPoint == CGPoint(x: 240, y: 180))
        #expect(view.annotations.items.count == 1)
        #expect(view.annotations.items[0].id == annotation.id)
        #expect(view.annotationCanvasFrameForTesting == view.bounds)

        // 3. Mid-drag drawing (activeDrag != .none) must reject Cmd+A so in-flight drags stay intact.
        view.resetSelection()
        try selectRect(partial, on: view)
        view.keyDown(with: try makeKeyEvent(characters: "1", modifiers: [], keyCode: 18)) // .rectangle
        view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 120, y: 100)))
        view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: CGPoint(x: 200, y: 160)))
        #expect(!view.performKeyEquivalent(with: cmdA))
        #expect(view.machine.selectionRect == partial)
        view.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, at: CGPoint(x: 200, y: 160)))

        // 4. While editing inline text, Cmd+A must not expand selection bounds.
        view.keyDown(with: try makeKeyEvent(characters: "7", modifiers: [], keyCode: 26)) // .text
        view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 140, y: 150)))
        #expect(view.isEditingTextForTesting)
        _ = view.performKeyEquivalent(with: cmdA)
        #expect(view.machine.selectionRect == partial)
    }

    // MARK: - 3. Discard-Annotations Guard for Scroll, Record, and Delayed Snip

    @Test func discardAnnotationsConfirmationGuardsScrollRecordAndDelayedSnipTransitions() throws {
        let snapshot = try makeSnapshot(size: CGSize(width: 800, height: 500), scale: 1)
        let selection = CGRect(x: 60, y: 60, width: 300, height: 200)

        // 1. Unannotated transitions to Record and Delayed Snip proceed immediately without prompting.
        for trigger in ["r", "d"] {
            var confirmCalls = 0
            var outcomes: [SnipOutcome] = []
            let controller = SnipOverlayController(
                snapshots: [snapshot],
                detector: SmartElementDetector(enableAccessibility: false),
                onFinish: { outcomes.append($0) }
            )
            controller.confirmDiscardAnnotationsHandler = { _, _ in
                confirmCalls += 1
                return false
            }
            let view = SnipOverlayView(snapshot: snapshot, topInset: 0)
            controller.attachViewForTesting(view)
            try selectRect(selection, on: view)
            let keyCode: UInt16 = trigger == "r" ? 15 : 2
            view.keyDown(with: try makeKeyEvent(characters: trigger, modifiers: [], keyCode: keyCode))
            #expect(confirmCalls == 0)
            #expect(outcomes.count == 1)
            if trigger == "r" {
                guard case let .record(req)? = outcomes.first else {
                    Issue.record("Expected .record outcome, got \(outcomes)")
                    return
                }
                #expect(req.localRect == selection)
            } else {
                guard case let .delayedSnip(req)? = outcomes.first else {
                    Issue.record("Expected .delayedSnip outcome, got \(outcomes)")
                    return
                }
                #expect(req.localRect == selection)
            }
        }

        // 2. Annotated transitions to Record, Delayed Snip, and Scroll prompt first; declining keeps annotations.
        let destinations: [(
            destination: SnipOverlayController.DiscardAnnotationsDestination,
            key: String,
            keyCode: UInt16
        )] = [
            (.record, "r", 15),
            (.delayedSnip, "d", 2),
            (.scroll, "l", 37),
        ]

        for entry in destinations {
            var prompts: [(SnipOverlayController.DiscardAnnotationsDestination, Int)] = []
            var scrollRequests: [ScrollCaptureRequest] = []
            var outcomes: [SnipOutcome] = []
            let controller = SnipOverlayController(
                snapshots: [snapshot],
                detector: SmartElementDetector(enableAccessibility: false),
                onRequestScrollCapture: { scrollRequests.append($0) },
                onFinish: { outcomes.append($0) }
            )
            let view = SnipOverlayView(snapshot: snapshot, topInset: 0)
            controller.attachViewForTesting(view)
            try selectRect(selection, on: view)
            view.annotations.commit(AnnotationItem(
                kind: .rectangle(CGRect(x: 80, y: 80, width: 90, height: 60)),
                style: AnnotationStyle(color: .red, size: .medium)
            ))
            view.annotations.commit(AnnotationItem(
                kind: .counter(center: CGPoint(x: 150, y: 150), number: 1),
                style: AnnotationStyle(color: .blue, size: .medium)
            ))

            // Decline -> preserves annotations and keeps overlay open.
            controller.confirmDiscardAnnotationsHandler = { dest, count in
                prompts.append((dest, count))
                return false
            }
            view.keyDown(with: try makeKeyEvent(characters: entry.key, modifiers: [], keyCode: entry.keyCode))
            #expect(prompts.count == 1)
            #expect(prompts[0].0 == entry.destination && prompts[0].1 == 2)
            #expect(!controller.isClosed)
            #expect(view.annotations.items.count == 2)
            #expect(outcomes.isEmpty)
            #expect(scrollRequests.isEmpty)

            // Confirm -> closes overlay and completes transition.
            controller.confirmDiscardAnnotationsHandler = { dest, count in
                prompts.append((dest, count))
                return true
            }
            view.keyDown(with: try makeKeyEvent(characters: entry.key, modifiers: [], keyCode: entry.keyCode))
            #expect(prompts.count == 2)
            #expect(prompts[1].0 == entry.destination && prompts[1].1 == 2)
            #expect(controller.isClosed)
            switch entry.destination {
            case .scroll:
                #expect(scrollRequests.count == 1)
                #expect(scrollRequests[0].localRect == selection)
            case .record:
                guard case let .record(req)? = outcomes.first else {
                    Issue.record("Expected .record outcome after confirm, got \(outcomes)")
                    return
                }
                #expect(req.localRect == selection)
            case .delayedSnip:
                guard case let .delayedSnip(req)? = outcomes.first else {
                    Issue.record("Expected .delayedSnip outcome after confirm, got \(outcomes)")
                    return
                }
                #expect(req.localRect == selection)
            }
        }

        // 3. Alert metadata & full-screen safe collectionBehavior verified across all destinations and locales.
        for language in CCXLanguage.allCases {
            CCXL10n.withLanguageForTesting(language) {
                let recordAlert = SnipOverlayController.makeDiscardAnnotationsAlert(for: .record)
                let delayedAlert = SnipOverlayController.makeDiscardAnnotationsAlert(for: .delayedSnip)
                let scrollAlert = SnipOverlayController.makeDiscardAnnotationsAlert(for: .scroll)
                for alert in [recordAlert, delayedAlert, scrollAlert] {
                    #expect(alert.alertStyle == .warning)
                    #expect(!alert.messageText.isEmpty)
                    #expect(!alert.informativeText.isEmpty)
                    #expect(alert.buttons.count == 2)
                    #expect(alert.buttons[1].hasDestructiveAction)
                    #expect(alert.window.collectionBehavior == [.canJoinAllSpaces, .fullScreenAuxiliary])
                    #expect(!alert.window.collectionBehavior.contains(.moveToActiveSpace))
                    #expect(alert.window.level.rawValue == NSWindow.Level.screenSaver.rawValue + 1)
                }
                #expect(recordAlert.messageText != scrollAlert.messageText)
                #expect(delayedAlert.messageText != scrollAlert.messageText)
                #expect(recordAlert.messageText != delayedAlert.messageText)
            }
        }
    }

    // MARK: - 4. Cheat Sheet Click-Through Guard & Toolbar Right-Click Safety

    @Test func cheatSheetHitTestBlocksToolbarClicksAndRightClickOnToolbarPreservesSelectionAndAnnotations() throws {
        let snapshot = try makeSnapshot(size: CGSize(width: 1100, height: 700), scale: 1)
        let panel = SnipOverlayPanel(
            contentRect: snapshot.screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        SnipOverlayController.configurePanel(panel, frame: snapshot.screenFrame)
        let view = SnipOverlayView(snapshot: snapshot, topInset: 0)
        panel.contentView = view
        defer {
            view.tearDown()
            panel.contentView = nil
            panel.close()
        }

        let selection = CGRect(x: 120, y: 180, width: 640, height: 340)
        try selectRect(selection, on: view)
        view.annotations.commit(AnnotationItem(
            kind: .rectangle(CGRect(x: 160, y: 220, width: 120, height: 80)),
            style: AnnotationStyle(color: .red, size: .medium)
        ))
        view.keyDown(with: try makeKeyEvent(characters: "1", modifiers: [], keyCode: 18)) // Show style bar too.
        view.layoutSubtreeIfNeeded()

        var actions: [OverlayAction] = []
        view.onFinish = { actions.append($0) }

        let toolButton = try #require(view.toolbar.toolButtonForTesting(.arrow))
        let grip = view.toolbar.dragHandleView
        let slider = view.toolbar.sizeSliderView

        // 1. Without cheat sheet, right-clicking any toolbar control or chrome in .select must NOT reset selection/annotations.
        view.setActiveTool(.select)
        view.layoutSubtreeIfNeeded()
        let selectToolButtonInSuperview = toolButton.convert(
            CGPoint(x: toolButton.bounds.midX, y: toolButton.bounds.midY),
            to: view.superview
        )
        let selectGripInSuperview = grip.convert(CGPoint(x: grip.bounds.midX, y: grip.bounds.midY), to: view.superview)
        let selectChromeInSuperview = view.toolbar.convert(
            CGPoint(x: view.toolbar.primarySurfaceBounds.minX + 3, y: view.toolbar.primarySurfaceBounds.midY),
            to: view.superview
        )
        for targetPoint in [selectToolButtonInSuperview, selectGripInSuperview, selectChromeInSuperview] {
            let hit = try #require(view.hitTest(targetPoint))
            #expect(hit !== view)
            let rightClick = try makeMouseEvent(type: .rightMouseDown, at: targetPoint, windowNumber: panel.windowNumber)
            hit.rightMouseDown(with: rightClick)
            #expect(view.machine.selectionRect == selection)
            #expect(view.annotations.items.count == 1)
            #expect(actions.isEmpty)
        }

        // Also test right-click on the style bar slider while expanded.
        view.setActiveTool(.rectangle)
        view.layoutSubtreeIfNeeded()
        let toolButtonInSuperview = toolButton.convert(
            CGPoint(x: toolButton.bounds.midX, y: toolButton.bounds.midY),
            to: view.superview
        )
        let gripInSuperview = grip.convert(CGPoint(x: grip.bounds.midX, y: grip.bounds.midY), to: view.superview)
        let sliderInSuperview = slider.convert(CGPoint(x: slider.bounds.midX, y: slider.bounds.midY), to: view.superview)
        let sliderHit = try #require(view.hitTest(sliderInSuperview))
        #expect(sliderHit === slider)
        sliderHit.rightMouseDown(with: try makeMouseEvent(type: .rightMouseDown, at: sliderInSuperview, windowNumber: panel.windowNumber))
        #expect(view.machine.selectionRect == selection)
        #expect(view.annotations.items.count == 1)
        #expect(view.activeTool == .rectangle)

        // 2. While modal cheat sheet is open, hitTest over toolbar buttons returns `view` (blocking click-through).
        view.keyDown(with: try makeKeyEvent(characters: "?", modifiers: [.shift], keyCode: 44))
        #expect(view.isCheatSheetVisibleForTesting)
        #expect(view.hitTest(toolButtonInSuperview) === view)
        #expect(view.hitTest(gripInSuperview) === view)
        #expect(view.hitTest(CGPoint(x: -10, y: -10)) == nil)

        // Clicking where the toolbar button sits dismisses the cheat sheet without switching tools or triggering actions.
        let hitWhileModal = try #require(view.hitTest(toolButtonInSuperview))
        hitWhileModal.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: toolButtonInSuperview, windowNumber: panel.windowNumber))
        #expect(!view.isCheatSheetVisibleForTesting)
        #expect(view.activeTool == .rectangle)
        #expect(actions.isEmpty)

        // 3. After dismissing cheat sheet, toolbar buttons receive hit-tests normally again.
        #expect(view.hitTest(toolButtonInSuperview) === toolButton)
    }

    // MARK: - 5. Delayed Snip Duration Sync Across Displays & Coordinator

    @Test func delayedSnipDurationSyncsAcrossSiblingDisplaysAndReachesCoordinator() async throws {
        let originalSaved = DelayedSnipDuration.load()
        DelayedSnipDuration.threeSeconds.save()
        defer { originalSaved.save() }

        let snapA = try makeSnapshot(displayID: 1, origin: .zero, size: CGSize(width: 900, height: 600), scale: 1)
        let snapB = try makeSnapshot(displayID: 2, origin: CGPoint(x: 900, y: 0), size: CGSize(width: 900, height: 600), scale: 1)

        // 1. Multi-display SnipOverlayController syncs sibling toolbar badges and invokes callback.
        var controllerNotified: [DelayedSnipDuration] = []
        let controller = SnipOverlayController(
            snapshots: [snapA, snapB],
            detector: SmartElementDetector(enableAccessibility: false),
            onDelayedSnipDurationChanged: { controllerNotified.append($0) },
            onFinish: { _ in }
        )
        defer { controller.close() }

        let viewA = SnipOverlayView(snapshot: snapA, topInset: 0)
        let viewB = SnipOverlayView(snapshot: snapB, topInset: 0)
        controller.attachViewForTesting(viewA)
        controller.attachViewForTesting(viewB)

        let selection = CGRect(x: 80, y: 120, width: 520, height: 320)
        try selectRect(selection, on: viewA)
        viewA.annotations.commit(AnnotationItem(
            kind: .rectangle(CGRect(x: 100, y: 140, width: 100, height: 70)),
            style: AnnotationStyle(color: .red, size: .medium)
        ))
        viewA.layoutSubtreeIfNeeded()

        let delayButton = try #require(findDelayedSnipButton(in: viewA.toolbar))
        #expect(viewA.toolbar.delayedSnipDuration == .threeSeconds)
        #expect(viewB.toolbar.delayedSnipDuration == .threeSeconds)

        // Right-clicking ⏱ cycles 3s -> 5s, syncs sibling display, notifies controller, and preserves selection/annotations.
        let rightClick = try makeMouseEvent(type: .rightMouseDown, at: .zero)
        delayButton.rightMouseDown(with: rightClick)
        #expect(viewA.toolbar.delayedSnipDuration == .fiveSeconds)
        #expect(viewB.toolbar.delayedSnipDuration == .fiveSeconds)
        #expect(controllerNotified == [.fiveSeconds])
        #expect(viewA.machine.selectionRect == selection)
        #expect(viewA.annotations.items.count == 1)

        // 2. SnipCoordinator exposes public onDelayedSnipDurationChanged wired from active overlay.
        let coordinator = SnipCoordinator()
        coordinator.presentOverlayPanelsForTesting = false
        var coordinatorNotified: [DelayedSnipDuration] = []
        coordinator.onDelayedSnipDurationChanged = { coordinatorNotified.append($0) }
        coordinator.sessionCapturerForTesting = {
            ScreenSnapshotEngine.DisplayCaptureSession(snapshots: [snapA, snapB], shareableWindows: [:])
        }
        coordinator.overlayPrepRunnerForTesting = { _ in }

        coordinator.startSnip { _ in }
        for _ in 0..<40 where coordinator.overlayForTesting == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        defer { coordinator.cancelActiveSnip() }

        let activeViews = try #require(coordinator.overlayForTesting?.viewsForTesting)
        #expect(activeViews.count == 2)
        let activeDelayButton = try #require(findDelayedSnipButton(in: activeViews[0].toolbar))
        activeDelayButton.rightMouseDown(with: rightClick)
        #expect(activeViews[0].toolbar.delayedSnipDuration == .tenSeconds)
        #expect(activeViews[1].toolbar.delayedSnipDuration == .tenSeconds)
        #expect(coordinatorNotified == [.tenSeconds])
    }

    // MARK: - 6. Cross-Display & Cross-Session Magnifier ColorFormat Persistence

    @Test func magnifierColorFormatSyncsAcrossSiblingDisplaysAndPersistsAcrossSessions() async throws {
        let snapA = try makeSnapshot(displayID: 1, origin: .zero, size: CGSize(width: 400, height: 300), scale: 1)
        let snapB = try makeSnapshot(displayID: 2, origin: CGPoint(x: 400, y: 0), size: CGSize(width: 400, height: 300), scale: 1)
        let shiftDown = try makeFlagsEvent([.shift])
        let shiftUp = try makeFlagsEvent([])

        // 1. Multi-display controller syncs colorFormat to unhovered sibling without cursor IPC storm.
        var controllerFormats: [ColorFormat] = []
        let controller = SnipOverlayController(
            snapshots: [snapA, snapB],
            detector: SmartElementDetector(enableAccessibility: false),
            onColorFormatChanged: { controllerFormats.append($0) },
            onFinish: { _ in }
        )
        defer { controller.close() }

        let viewA = SnipOverlayView(snapshot: snapA, topInset: 0, initialShiftDown: false)
        let viewB = SnipOverlayView(snapshot: snapB, topInset: 0, initialShiftDown: false)
        controller.attachViewForTesting(viewA)
        controller.attachViewForTesting(viewB)

        viewA.primeWithMouseLocation(CGPoint(x: 100, y: 100))
        let siblingRefreshBefore = viewB.refreshCountForTesting
        viewA.flagsChanged(with: shiftDown)
        viewA.flagsChanged(with: shiftUp)

        #expect(viewA.colorFormatForTesting == .rgb)
        #expect(viewB.colorFormatForTesting == .rgb)
        #expect(controllerFormats == [.rgb])
        #expect(viewB.refreshCountForTesting == siblingRefreshBefore)

        // 2. SnipCoordinator persists lastColorFormat across snip sessions.
        let coordinator = SnipCoordinator()
        coordinator.presentOverlayPanelsForTesting = false
        #expect(coordinator.lastColorFormat == .hex)
        coordinator.sessionCapturerForTesting = {
            ScreenSnapshotEngine.DisplayCaptureSession(snapshots: [snapA, snapB], shareableWindows: [:])
        }
        coordinator.overlayPrepRunnerForTesting = { _ in }

        // Session 1: cycle .hex -> .rgb, then cancel.
        coordinator.startSnip { _ in }
        for _ in 0..<40 where coordinator.overlayForTesting == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let session1Views = try #require(coordinator.overlayForTesting?.viewsForTesting)
        #expect(session1Views.count == 2)
        #expect(session1Views[0].colorFormatForTesting == .hex)
        #expect(session1Views[1].colorFormatForTesting == .hex)

        session1Views[0].isShiftDown = false
        session1Views[0].flagsChanged(with: shiftDown)
        session1Views[0].flagsChanged(with: shiftUp)
        #expect(session1Views[0].colorFormatForTesting == .rgb)
        #expect(session1Views[1].colorFormatForTesting == .rgb)
        #expect(coordinator.lastColorFormat == .rgb)
        coordinator.cancelActiveSnip()

        // Session 2: restores .rgb on all displays, cycles .rgb -> .hsl, cancels.
        coordinator.startSnip { _ in }
        for _ in 0..<40 where coordinator.overlayForTesting == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let session2Views = try #require(coordinator.overlayForTesting?.viewsForTesting)
        #expect(session2Views[0].colorFormatForTesting == .rgb)
        #expect(session2Views[1].colorFormatForTesting == .rgb)

        session2Views[1].isShiftDown = false
        session2Views[1].flagsChanged(with: shiftDown)
        session2Views[1].flagsChanged(with: shiftUp)
        #expect(session2Views[0].colorFormatForTesting == .hsl)
        #expect(session2Views[1].colorFormatForTesting == .hsl)
        #expect(coordinator.lastColorFormat == .hsl)
        coordinator.cancelActiveSnip()

        // Session 3: restores .hsl cleanly.
        coordinator.startSnip { _ in }
        for _ in 0..<40 where coordinator.overlayForTesting == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        defer { coordinator.cancelActiveSnip() }
        let session3Views = try #require(coordinator.overlayForTesting?.viewsForTesting)
        #expect(session3Views[0].colorFormatForTesting == .hsl)
        #expect(session3Views[1].colorFormatForTesting == .hsl)
    }

    @Test func preferredDisplayIDResolvesInclusiveMaxEdgesAndRespectsSharedBorderAndInitialDisplay() {
        let primary = ScreenSnapshotEngine.ScreenGeometry(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            scale: 2
        )
        let secondary = ScreenSnapshotEngine.ScreenGeometry(
            displayID: 2,
            frame: CGRect(x: -1920, y: -200, width: 1920, height: 1080),
            scale: 1
        )
        let geometries: [CGDirectDisplayID: ScreenSnapshotEngine.ScreenGeometry] = [
            primary.displayID: primary,
            secondary.displayID: secondary,
        ]

        // Outer maxX / maxY edges (right edge & top menu bar) resolve inclusively instead of nil.
        #expect(SnipCoordinator.preferredDisplayID(for: CGPoint(x: 1512, y: 500), in: geometries) == 1)
        #expect(SnipCoordinator.preferredDisplayID(for: CGPoint(x: 500, y: 982), in: geometries) == 1)
        #expect(SnipCoordinator.preferredDisplayID(for: CGPoint(x: 1512, y: 982), in: geometries) == 1)
        #expect(SnipCoordinator.preferredDisplayID(for: CGPoint(x: -500, y: 880), in: geometries) == 2)

        // Shared border x == 0 belongs strictly to primary (half-open containment wins over inclusive fallback).
        #expect(SnipCoordinator.preferredDisplayID(for: CGPoint(x: 0, y: 500), in: geometries) == 1)
        #expect(SnipCoordinator.preferredDisplayID(for: CGPoint(x: -500, y: 200), in: geometries) == 2)

        // Explicit initialSelection displayID takes precedence, and off-display points return nil.
        #expect(SnipCoordinator.preferredDisplayID(for: CGPoint(x: 1512, y: 982), in: geometries, initialDisplayID: 2) == 2)
        #expect(SnipCoordinator.preferredDisplayID(for: CGPoint(x: 2000, y: 500), in: geometries) == nil)
    }

    @Test func switchingToolMidDragCancelsActiveDrawingMovingAndResizingDrags() throws {
        let view = SnipOverlayView(snapshot: try makeSnapshot(size: CGSize(width: 600, height: 400), scale: 1), topInset: 0)
        try selectRect(CGRect(x: 40, y: 40, width: 420, height: 300), on: view)

        // 1. Mid-drawing tool switch discards in-flight draft and clears activeDrag.
        view.setActiveTool(.rectangle)
        view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 80, y: 80)))
        view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: CGPoint(x: 180, y: 160)))
        #expect(view.annotations.draft != nil)

        view.setActiveTool(.ellipse)
        #expect(view.activeTool == .ellipse)
        #expect(view.annotations.draft == nil)
        guard case .none = view.activeDrag else {
            Issue.record("Expected activeDrag == .none after mid-draw tool switch")
            return
        }
        view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: CGPoint(x: 220, y: 200)))
        view.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, at: CGPoint(x: 220, y: 200)))
        #expect(view.annotations.items.isEmpty)
        #expect(view.annotations.draft == nil)

        // 2. Mid-move tool switch reverts in-progress move and clears activeDrag.
        let initialRect = CGRect(x: 100, y: 100, width: 100, height: 80)
        let rectItem = AnnotationItem(kind: .rectangle(initialRect), style: AnnotationStyle())
        view.annotations.commit(rectItem)
        view.setActiveTool(.select)

        // Grab left border away from corner/midpoint handles at (100, 120) and drag +30pt right, then switch tool before mouseUp.
        view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 100, y: 120)))
        view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: CGPoint(x: 130, y: 120)))
        #expect(view.annotations.items.first?.boundingBox == initialRect.offsetBy(dx: 30, dy: 0))

        view.setActiveTool(.arrow)
        #expect(view.activeTool == .arrow)
        #expect(view.annotations.items.first?.boundingBox == initialRect)
        guard case .none = view.activeDrag else {
            Issue.record("Expected activeDrag == .none after mid-move tool switch")
            return
        }
        view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: CGPoint(x: 170, y: 120)))
        view.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, at: CGPoint(x: 170, y: 120)))
        #expect(view.annotations.items.first?.boundingBox == initialRect)

        // 3. Mid-resize tool switch reverts in-progress resize and clears activeDrag.
        view.setActiveTool(.select)
        view.setSelectedAnnotationID(rectItem.id)
        view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, at: CGPoint(x: 200, y: 180))) // topRight handle
        view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: CGPoint(x: 260, y: 240)))
        #expect(view.annotations.items.first?.boundingBox == CGRect(x: 100, y: 100, width: 160, height: 140))

        view.setActiveTool(.pen)
        #expect(view.activeTool == .pen)
        #expect(view.annotations.items.first?.boundingBox == initialRect)
        guard case .none = view.activeDrag else {
            Issue.record("Expected activeDrag == .none after mid-resize tool switch")
            return
        }
        view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, at: CGPoint(x: 290, y: 260)))
        view.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, at: CGPoint(x: 290, y: 260)))
        #expect(view.annotations.items.first?.boundingBox == initialRect)
    }
}
