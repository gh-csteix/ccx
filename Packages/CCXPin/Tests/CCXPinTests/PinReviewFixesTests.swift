import AppKit
import CCXAnnotate
import CCXCore
@testable import CCXPin
import XCTest

@MainActor
final class PinReviewFixesTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            _ = NSApplication.shared
        }
    }

    nonisolated override func setUp() {
        super.setUp()
        CCXL10n.setLanguageOverrideForTesting(.en)
    }

    nonisolated override func tearDown() {
        CCXL10n.setLanguageOverrideForTesting(nil)
        super.tearDown()
    }

    private func makeStore() -> (ClipboardStore, InMemoryClipboardPasteboard) {
        let pb = InMemoryClipboardPasteboard()
        return (ClipboardStore(pasteboard: pb), pb)
    }

    private func makePatternImage(
        width: Int,
        height: Int,
        seed: UInt8 = 0
    ) throws -> CGImage {
        let context = try XCTUnwrap(PinLayout.makeRGBContext(
            width: width,
            height: height,
            preferredColorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        ))
        context.setFillColor(CGColor(
            srgbRed: CGFloat((Int(seed) * 37 + 40) % 220) / 255.0,
            green: CGFloat((Int(seed) * 73 + 60) % 220) / 255.0,
            blue: CGFloat((Int(seed) * 113 + 80) % 220) / 255.0,
            alpha: 1
        ))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func containsGlassSubview(in root: NSView) -> Bool {
        for subview in root.subviews {
            if #available(macOS 26.0, *) {
                if subview is NSGlassEffectView { return true }
            }
            if subview is NSVisualEffectView { return true }
            if containsGlassSubview(in: subview) { return true }
        }
        return false
    }

    // MARK: - P0: Discard Alert Full-Screen Space & Focus Non-Interference

    func testDiscardConfirmationAlertFullScreenBehaviorAndPreviousAppReactivation() {
        let alert = PinAnnotationController.makeDiscardConfirmationAlert()
        XCTAssertTrue(alert.window.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(alert.window.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertFalse(
            alert.window.collectionBehavior.contains(.moveToActiveSpace),
            "AppKit rejects combining .canJoinAllSpaces with .moveToActiveSpace"
        )
        XCTAssertGreaterThan(alert.window.level.rawValue, NSWindow.Level.statusBar.rawValue)

        let currentApp = NSRunningApplication.current
        XCTAssertNil(
            PinAnnotationController.externalFrontmostApplication(
                from: currentApp,
                selfPID: currentApp.processIdentifier
            ),
            "Self process must be ignored as previous frontmost application"
        )
        XCTAssertEqual(
            PinAnnotationController.externalFrontmostApplication(
                from: currentApp,
                selfPID: currentApp.processIdentifier + 1
            ),
            currentApp
        )
        XCTAssertNil(PinAnnotationController.externalFrontmostApplication(from: nil))

        // Verify capture -> activateSelf -> runModal -> reactivateApp ordering for both Discard and Keep Editing.
        for (response, expectedConfirmed) in [
            (NSApplication.ModalResponse.alertSecondButtonReturn, true),
            (NSApplication.ModalResponse.alertFirstButtonReturn, false),
        ] {
            var events: [String] = []
            var reactivatedPID: pid_t?
            let confirmed = PinAnnotationController.presentDiscardConfirmationAlert(
                frontmostAppProvider: {
                    events.append("frontmost")
                    return currentApp
                },
                selfPID: currentApp.processIdentifier + 99,
                activateSelf: { events.append("activateSelf") },
                runModal: { modalAlert in
                    XCTAssertTrue(modalAlert.window.collectionBehavior.contains(.canJoinAllSpaces))
                    XCTAssertTrue(modalAlert.window.collectionBehavior.contains(.fullScreenAuxiliary))
                    events.append("runModal")
                    return response
                },
                reactivateApp: { app in
                    reactivatedPID = app.processIdentifier
                    events.append("reactivateApp")
                }
            )
            XCTAssertEqual(confirmed, expectedConfirmed)
            XCTAssertEqual(events, ["frontmost", "activateSelf", "runModal", "reactivateApp"])
            XCTAssertEqual(reactivatedPID, currentApp.processIdentifier)
        }

        // When self is already frontmost, reactivateApp must not be called.
        var reactivateCalls = 0
        let confirmedSelf = PinAnnotationController.presentDiscardConfirmationAlert(
            frontmostAppProvider: { currentApp },
            selfPID: currentApp.processIdentifier,
            activateSelf: {},
            runModal: { _ in .alertSecondButtonReturn },
            reactivateApp: { _ in reactivateCalls += 1 }
        )
        XCTAssertTrue(confirmedSelf)
        XCTAssertEqual(reactivateCalls, 0)
    }

    func testDiscardAnnotationsModalDisablesAndRestoresWorksWhenModal() throws {
        let img = try makePatternImage(width: 240, height: 160, seed: 11)
        let panel = PinPanel(
            content: .image(img, scale: 1),
            frame: CGRect(x: 100, y: 100, width: 240, height: 160)
        )
        defer { panel.close() }

        XCTAssertTrue(panel.worksWhenModal)
        panel.showAnnotationToolbar(initialTool: .rectangle)
        let doc = try XCTUnwrap(panel.annotationDocumentForTesting)
        doc.commit(AnnotationItem(
            kind: .rectangle(CGRect(x: 20, y: 20, width: 80, height: 50)),
            style: AnnotationStyle(color: .red, size: .medium, mosaicMode: .pixelate)
        ))

        // 1. Keep Editing: worksWhenModal is false during modal and restored to true immediately afterward.
        var worksWhenModalDuringKeep: Bool?
        var nestedCancelCalls = 0
        panel.confirmDiscardAnnotationsHandler = { [weak panel] in
            worksWhenModalDuringKeep = panel?.worksWhenModal
            // Re-entrant cancel while confirmation is in flight must be ignored.
            nestedCancelCalls += 1
            if nestedCancelCalls == 1 {
                panel?.toolbarViewForTesting?.onAction?(.cancel)
            }
            return false
        }
        panel.toolbarViewForTesting?.onAction?(.cancel)
        XCTAssertEqual(worksWhenModalDuringKeep, false)
        XCTAssertEqual(nestedCancelCalls, 1)
        XCTAssertTrue(panel.worksWhenModal)
        XCTAssertTrue(panel.isToolbarVisible)

        // 2. Preserves an existing false value instead of unconditionally forcing true.
        panel.worksWhenModal = false
        var worksWhenModalWhenInitiallyFalse: Bool?
        panel.confirmDiscardAnnotationsHandler = { [weak panel] in
            worksWhenModalWhenInitiallyFalse = panel?.worksWhenModal
            return false
        }
        panel.toolbarViewForTesting?.onAction?(.cancel)
        XCTAssertEqual(worksWhenModalWhenInitiallyFalse, false)
        XCTAssertFalse(panel.worksWhenModal)

        // 3. Discard: disables worksWhenModal during modal and restores true before closing toolbar.
        panel.worksWhenModal = true
        var worksWhenModalDuringDiscard: Bool?
        panel.confirmDiscardAnnotationsHandler = { [weak panel] in
            worksWhenModalDuringDiscard = panel?.worksWhenModal
            return true
        }
        panel.toolbarViewForTesting?.onAction?(.cancel)
        XCTAssertEqual(worksWhenModalDuringDiscard, false)
        XCTAssertTrue(panel.worksWhenModal)
        XCTAssertFalse(panel.isToolbarVisible)

        // 4. Toolbar closed mid-modal still restores worksWhenModal via defer.
        panel.showAnnotationToolbar(initialTool: .rectangle)
        let doc2 = try XCTUnwrap(panel.annotationDocumentForTesting)
        doc2.commit(AnnotationItem(
            kind: .rectangle(CGRect(x: 30, y: 30, width: 60, height: 40)),
            style: AnnotationStyle(color: .blue, size: .medium, mosaicMode: .pixelate)
        ))
        var worksWhenModalBeforeMidModalClose: Bool?
        panel.confirmDiscardAnnotationsHandler = { [weak panel] in
            worksWhenModalBeforeMidModalClose = panel?.worksWhenModal
            panel?.closeToolbar(commit: false)
            return false
        }
        panel.toolbarViewForTesting?.onAction?(.cancel)
        XCTAssertEqual(worksWhenModalBeforeMidModalClose, false)
        XCTAssertTrue(panel.worksWhenModal)
        XCTAssertFalse(panel.isToolbarVisible)
    }

    // MARK: - P1/P2: PinManager Slicing, Text Cap, CheatSheet SharingType & Rescue

    func testCloseAllPinsSlicesHistoryBeforePNGEncodeAndCapsTextAndRescuesCheatSheet() throws {
        let (store, _) = makeStore()
        let manager = PinManager(clipboardStore: store)
        defer { manager.closeAllPins() }

        // 1. Closing 12 image pins must PNG-encode ONLY the newest maxClosedPinHistory (5) pins.
        var expectedIdentities: [PinContentIdentity] = []
        for idx in 0..<12 {
            let img = try makePatternImage(width: 120, height: 80, seed: UInt8(idx + 1))
            let id = PinContentIdentity.image(ImageFingerprint(image: img))
            expectedIdentities.append(id)
            XCTAssertTrue(manager.pin(
                content: .image(img, scale: 2),
                at: CGRect(x: CGFloat(60 + idx * 10), y: 120, width: 60, height: 40),
                contentIdentity: id
            ))
        }
        XCTAssertEqual(manager.pinCount, 12)
        XCTAssertEqual(manager.closedImageSnapshotEncodeCountForTesting, 0)

        manager.closeAllPins()
        XCTAssertEqual(manager.pinCount, 0)
        XCTAssertEqual(manager.closedPinCount, PinManager.maxClosedPinHistory)
        XCTAssertEqual(
            manager.closedImageSnapshotEncodeCountForTesting,
            PinManager.maxClosedPinHistory,
            "closeAllPins must slice suffix before PNG-encoding closed snapshots"
        )

        // LIFO reopen must restore pins 11, 10, 9, 8, 7 (the newest 5).
        for expected in expectedIdentities.suffix(PinManager.maxClosedPinHistory).reversed() {
            XCTAssertTrue(manager.reopenLastClosedPin())
            XCTAssertTrue(manager.panels.last?.contentIdentity.matches(expected) == true)
        }
        XCTAssertFalse(manager.reopenLastClosedPin())
        manager.closeAllPins()
        manager.clearClosedPinHistory()

        // 2. PinManager.sanitize caps oversized text length to maxPinTextLength and rejects whitespace blobs.
        let oversizedText = String(repeating: "X", count: PinManager.maxPinTextLength + 25_000)
        XCTAssertTrue(manager.pin(content: .text(oversizedText), at: CGRect(x: 100, y: 100, width: 200, height: 80)))
        if case let .text(stored)? = manager.panels.last?.content {
            XCTAssertEqual(stored.count, PinManager.maxPinTextLength)
        } else {
            XCTFail("Expected bounded text pin")
        }
        let oversizedWhitespace = String(repeating: " ", count: PinManager.maxPinTextLength + 10_000)
        XCTAssertFalse(manager.pin(content: .text(oversizedWhitespace), at: nil))

        // 3. Cheat sheet panel sets sharingType = .none and is re-clamped on rescueOffScreenPanels.
        let panel = try XCTUnwrap(manager.panels.first)
        panel.toggleCheatSheet()
        let cheatSheet = try XCTUnwrap(panel.cheatSheetPanelForTesting)
        XCTAssertEqual(cheatSheet.sharingType, .none)

        let narrowScreen = CGRect(x: 0, y: 0, width: 1024, height: 700)
        panel.setFrameOrigin(CGPoint(x: 3600, y: 2100))
        cheatSheet.setFrameOrigin(CGPoint(x: 3500, y: 2000))
        manager.rescueOffScreenPanels(visibleScreens: [narrowScreen])

        XCTAssertTrue(narrowScreen.intersection(panel.frame).width >= PinLayout.minVisibleMargin)
        XCTAssertGreaterThanOrEqual(cheatSheet.frame.minX, narrowScreen.minX)
        XCTAssertLessThanOrEqual(cheatSheet.frame.maxX, narrowScreen.maxX)
        XCTAssertGreaterThanOrEqual(cheatSheet.frame.minY, narrowScreen.minY)
        XCTAssertLessThanOrEqual(cheatSheet.frame.maxY, narrowScreen.maxY)
    }

    /// Drain the serial queue and its main-thread completions without relying on timing.
    private func finishPendingCompression() async throws {
        let sentinel = PinImageCompression(try makePatternImage(width: 8, height: 8), scale: 1)
        await withCheckedContinuation { continuation in
            sentinel.start { _, _ in continuation.resume() }
        }
        withExtendedLifetime(sentinel) {}
    }

    func testLargeClosedPinsReopenInOrderBeforeAndAfterCompression() async throws {
        let manager = PinManager(clipboardStore: makeStore().0)
        defer { manager.closeAllPins() }
        var identities: [PinContentIdentity] = []
        for index in 0..<3 {
            let image = try makePatternImage(width: 1200, height: 800, seed: UInt8(index))
            let id = PinContentIdentity.image(ImageFingerprint(image: image))
            identities.append(id)
            XCTAssertTrue(manager.pin(
                content: .image(image, scale: 2),
                at: CGRect(x: 100, y: 100, width: 600, height: 400),
                contentIdentity: id
            ))
        }
        manager.closeAllPins()
        XCTAssertGreaterThan(manager.closedPins.pendingBytes, 0)
        XCTAssertEqual(manager.closedPinCompressedBytes, 0)
        XCTAssertTrue(manager.reopenLastClosedPin())
        XCTAssertTrue(manager.panels.last?.contentIdentity.matches(identities[2]) == true)
        try await finishPendingCompression()
        XCTAssertEqual(manager.closedPins.pendingBytes, 0)
        XCTAssertEqual(manager.closedPinCount, 2)
        XCTAssertGreaterThan(manager.closedPinCompressedBytes, 0)
        XCTAssertTrue(manager.reopenLastClosedPin())
        XCTAssertTrue(manager.panels.last?.contentIdentity.matches(identities[1]) == true)

        manager.closeAllPins()
        XCTAssertGreaterThan(manager.closedPins.pendingBytes, 0)
        manager.clearClosedPinHistory()
        try await finishPendingCompression()
        XCTAssertEqual(manager.closedPinCount, 0)
        XCTAssertEqual(manager.closedPins.pendingBytes, 0)
        XCTAssertFalse(manager.reopenLastClosedPin())
    }

    func testPendingCompressionBudgetAndOversizedResultsKeepTextPins() async throws {
        let manager = PinManager(clipboardStore: makeStore().0)
        defer { manager.closeAllPins() }
        let frame = CGRect(x: 100, y: 100, width: 600, height: 400)
        manager.closedPins.pendingLimit = 1
        manager.maxClosedPinSnapshotBytesLimit = 1
        XCTAssertTrue(manager.pin(content: .text("keep"), at: frame))
        for index in 0..<3 {
            let image = try makePatternImage(width: 1200, height: 800, seed: UInt8(index))
            XCTAssertTrue(manager.pin(content: .image(image, scale: 2), at: frame))
        }
        manager.closeAllPins()
        XCTAssertEqual(manager.closedPinCount, 2)
        var updates = 0
        manager.onClosedPinHistoryChanged = { updates += 1 }
        try await finishPendingCompression()
        XCTAssertEqual(manager.closedPinCount, 1)
        XCTAssertEqual(updates, 1)
        XCTAssertTrue(manager.reopenLastClosedPin())
        guard case let .text(text)? = manager.panels.last?.content else { return XCTFail("Expected text") }
        XCTAssertEqual(text, "keep")
    }

    func testLargeAnnotationReopeningCancelsOnlyTheOldCompaction() async throws {
        let manager = PinManager(clipboardStore: makeStore().0)
        defer { manager.closeAllPins() }
        let image = try makePatternImage(width: 1200, height: 800, seed: 7)
        XCTAssertTrue(manager.pin(content: .image(image, scale: 2), at: CGRect(x: 50, y: 50, width: 600, height: 400)))
        let panel = try XCTUnwrap(manager.panels.first)
        panel.showAnnotationToolbar()
        let document = try XCTUnwrap(panel.annotationDocumentForTesting)
        document.commit(AnnotationItem(
            kind: .counter(center: CGPoint(x: 40, y: 40), number: 1),
            style: AnnotationStyle()
        ))
        panel.closeToolbar(commit: true)
        XCTAssertTrue(panel.hasUncompressedAnnotationBaseImageForTesting)
        panel.showAnnotationToolbar()
        try await finishPendingCompression()
        XCTAssertTrue(panel.hasUncompressedAnnotationBaseImageForTesting)
        XCTAssertEqual(panel.compressedAnnotationBaseImageBytesForTesting, 0)
        XCTAssertEqual(panel.annotationDocumentForTesting?.items.count, 1)

        panel.closeToolbar(commit: true)
        try await finishPendingCompression()
        XCTAssertFalse(panel.hasUncompressedAnnotationBaseImageForTesting)
        XCTAssertGreaterThan(panel.compressedAnnotationBaseImageBytesForTesting, 0)
        panel.showAnnotationToolbar()
        XCTAssertTrue(panel.hasUncompressedAnnotationBaseImageForTesting)
        XCTAssertEqual(panel.annotationDocumentForTesting?.items.count, 1)
    }

    // MARK: - P1: Annotation Memory Reclamation, Undo Trimming & PNG Compaction

    func testAnnotationMemoryReclamationUndoTrimmingPNGCompactionAndFallback() throws {
        let (store, _) = makeStore()
        let manager = PinManager(clipboardStore: store)
        defer { manager.closeAllPins() }

        let img = try makePatternImage(width: 320, height: 200, seed: 4)
        let rawRGBABytes = img.width * img.height * 4
        XCTAssertTrue(manager.pin(content: .image(img, scale: 2), at: CGRect(x: 100, y: 100, width: 160, height: 100)))
        let panel = try XCTUnwrap(manager.panels.first)

        // 1. Closing toolbar with zero committed items releases annotationController completely.
        panel.showAnnotationToolbar()
        XCTAssertTrue(panel.hasAnnotationControllerForTesting)
        panel.closeToolbar(commit: true)
        XCTAssertFalse(panel.hasAnnotationControllerForTesting)

        // Draw -> undo to empty -> commit still releases annotationController.
        panel.showAnnotationToolbar()
        let doc0 = try XCTUnwrap(panel.annotationDocumentForTesting)
        doc0.commit(AnnotationItem(kind: .counter(center: CGPoint(x: 40, y: 40), number: 1), style: AnnotationStyle()))
        XCTAssertTrue(doc0.undo())
        XCTAssertTrue(doc0.items.isEmpty)
        XCTAssertTrue(doc0.canRedo)
        panel.closeToolbar(commit: true)
        XCTAssertFalse(panel.hasAnnotationControllerForTesting)

        // 2. Committing edits trims intermediate undo/redo snapshots and compacts baseImage to PNG Data.
        panel.showAnnotationToolbar()
        let doc = try XCTUnwrap(panel.annotationDocumentForTesting)
        for step in 1...5 {
            doc.commit(AnnotationItem(
                kind: .rectangle(CGRect(x: CGFloat(step * 10), y: 15, width: 30, height: 30)),
                style: AnnotationStyle(color: .red, size: .medium, mosaicMode: .pixelate)
            ))
        }
        XCTAssertTrue(doc.undo())
        XCTAssertTrue(doc.canUndo)
        XCTAssertTrue(doc.canRedo)
        XCTAssertEqual(doc.items.count, 4)

        panel.closeToolbar(commit: true)
        XCTAssertTrue(panel.hasAnnotationControllerForTesting)
        XCTAssertEqual(panel.annotationDocumentForTesting?.items.count, 4)
        XCTAssertEqual(panel.annotationDocumentForTesting?.canUndo, false)
        XCTAssertEqual(panel.annotationDocumentForTesting?.canRedo, false)
        XCTAssertFalse(
            panel.hasUncompressedAnnotationBaseImageForTesting,
            "Idle annotated pin must release uncompressed base CGImage after PNG compaction"
        )
        XCTAssertGreaterThan(panel.compressedAnnotationBaseImageBytesForTesting, 0)
        XCTAssertLessThan(panel.compressedAnnotationBaseImageBytesForTesting, rawRGBABytes / 4)

        // 3. Re-opening hydrates baseImage from PNG cleanly; deleting all items and committing restores original pixels and releases controller.
        panel.showAnnotationToolbar()
        XCTAssertTrue(panel.hasUncompressedAnnotationBaseImageForTesting)
        XCTAssertEqual(panel.compressedAnnotationBaseImageBytesForTesting, 0)
        XCTAssertEqual(panel.annotationDocumentForTesting?.items.count, 4)

        let reopenedDoc = try XCTUnwrap(panel.annotationDocumentForTesting)
        while let last = reopenedDoc.items.last {
            reopenedDoc.selectedID = last.id
            XCTAssertTrue(reopenedDoc.deleteSelected())
        }
        panel.closeToolbar(commit: true)
        XCTAssertFalse(panel.hasAnnotationControllerForTesting)
        let restored = try XCTUnwrap(panel.exportImage())
        let origPx = try XCTUnwrap(CCXColorSample.samplePixel(from: img, pixelX: 40, pixelY: 40))
        let restoredPx = try XCTUnwrap(CCXColorSample.samplePixel(from: restored, pixelX: 40, pixelY: 40))
        XCTAssertEqual(restoredPx.red, origPx.red)
        XCTAssertEqual(restoredPx.green, origPx.green)
        XCTAssertEqual(restoredPx.blue, origPx.blue)

        // 4. Safe fallback when PNG encoding fails: keeps uncompressed base image without losing editability.
        panel.encodeAnnotationBaseImagePNGForTesting = { _, _ in nil }
        panel.showAnnotationToolbar()
        let fallbackDoc = try XCTUnwrap(panel.annotationDocumentForTesting)
        fallbackDoc.commit(AnnotationItem(kind: .counter(center: CGPoint(x: 60, y: 50), number: 1), style: AnnotationStyle()))
        panel.closeToolbar(commit: true)
        XCTAssertTrue(panel.hasAnnotationControllerForTesting)
        XCTAssertTrue(panel.hasUncompressedAnnotationBaseImageForTesting)
        XCTAssertEqual(panel.compressedAnnotationBaseImageBytesForTesting, 0)
    }

    // MARK: - P1: ResignKey Mosaic Cache Release & Cursor Non-Interference

    func testResignKeyReleasesMosaicCacheAndPausesCursorOverridesUntilBecomeKey() throws {
        let img = try makePatternImage(width: 300, height: 200, seed: 9)
        let panel = PinPanel(content: .image(img, scale: 1), frame: CGRect(x: 100, y: 100, width: 300, height: 200))
        defer { panel.close() }

        panel.showAnnotationToolbar(initialTool: .mosaic)
        XCTAssertTrue(panel.acceptsMouseMovedEvents)

        let doc = try XCTUnwrap(panel.annotationDocumentForTesting)
        doc.commit(AnnotationItem(
            kind: .mosaic(CGRect(x: 80, y: 60, width: 80, height: 60), .pixelate),
            style: AnnotationStyle(color: .red, size: .medium, mosaicMode: .pixelate)
        ))
        let drawCtx = try XCTUnwrap(PinLayout.makeRGBContext(
            width: 300,
            height: 200,
            preferredColorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        ))
        panel.activeAnnotationController?.drawLiveAnnotations(
            in: drawCtx,
            dirtyRect: nil,
            baseSize: panel.baseSize
        )
        XCTAssertNotNil(panel.mosaicCacheForTesting)

        let moveEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved,
            location: CGPoint(x: 150, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 0,
            pressure: 0
        ))
        panel.contentView?.mouseMoved(with: moveEvent)
        XCTAssertNotNil(panel.currentAnnotationCursorForTesting)

        // Losing key focus must release mosaicCache, disable mouseMoved delivery, and pause cursor overrides.
        panel.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        XCTAssertNil(panel.mosaicCacheForTesting)
        XCTAssertFalse(panel.acceptsMouseMovedEvents)
        XCTAssertNil(panel.currentAnnotationCursorForTesting)

        panel.contentView?.mouseMoved(with: moveEvent)
        XCTAssertNil(panel.currentAnnotationCursorForTesting, "Hovering an inactive pin must not override foreground app cursor")

        // Regaining key focus restores mouseMoved delivery and cursor updates.
        panel.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        XCTAssertTrue(panel.acceptsMouseMovedEvents)
        panel.contentView?.mouseMoved(with: moveEvent)
        XCTAssertNotNil(panel.currentAnnotationCursorForTesting)
    }

    // MARK: - P1: Lazy Liquid Glass Views & Scroll-Zoom Redundancy Elimination

    func testLazyLiquidGlassViewsAndScrollZoomLayoutAccessibilityDeduplication() throws {
        let (store, _) = makeStore()
        let manager = PinManager(clipboardStore: store)
        defer { manager.closeAllPins() }

        let img = try makePatternImage(width: 240, height: 140, seed: 2)
        XCTAssertTrue(manager.pin(content: .image(img, scale: 2), at: CGRect(x: 100, y: 100, width: 120, height: 70)))
        XCTAssertTrue(manager.pin(content: .text("Lazy card"), at: CGRect(x: 260, y: 100, width: 140, height: 60)))
        XCTAssertTrue(manager.pin(
            content: .color(CCXColorSample(red: 40, green: 120, blue: 220)),
            at: CGRect(x: 440, y: 100, width: 236, height: 88)
        ))

        let imagePanel = manager.panels[0]
        let textPanel = manager.panels[1]
        let colorPanel = manager.panels[2]

        // 1. Freshly created pins must not eagerly construct any of the 3 Liquid Glass auxiliary views.
        for panel in [imagePanel, textPanel, colorPanel] {
            XCTAssertFalse(panel.hasHoverToolbarButtonForTesting)
            XCTAssertFalse(panel.hasClickThroughBadgeForTesting)
            XCTAssertFalse(panel.hasHUDViewForTesting)
            let contentView = try XCTUnwrap(panel.contentView)
            XCTAssertFalse(containsGlassSubview(in: contentView))
        }

        let enterEvent = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: CGPoint(x: 40, y: 30),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            trackingNumber: 1,
            userData: nil
        ))

        // Hovering text, color, or tiny image pins must never instantiate hoverToolbarControl.
        textPanel.contentView?.mouseEntered(with: enterEvent)
        colorPanel.contentView?.mouseEntered(with: enterEvent)
        XCTAssertFalse(textPanel.hasHoverToolbarButtonForTesting)
        XCTAssertFalse(colorPanel.hasHoverToolbarButtonForTesting)

        let tinyImg = try makePatternImage(width: 60, height: 40, seed: 3)
        let tinyPanel = PinPanel(content: .image(tinyImg, scale: 1), frame: CGRect(x: 100, y: 240, width: 60, height: 40))
        defer { tinyPanel.close() }
        tinyPanel.contentView?.mouseEntered(with: enterEvent)
        XCTAssertFalse(tinyPanel.hasHoverToolbarButtonForTesting)
        let tinyNoHUD = PinPanel(content: .image(tinyImg, scale: 1), frame: CGRect(x: 180, y: 240, width: 40, height: 20))
        defer { tinyNoHUD.close() }
        tinyNoHUD.flashHUD("Too small")
        XCTAssertFalse(tinyNoHUD.hasHUDViewForTesting)

        // First actual displays instantiate each auxiliary view on demand.
        imagePanel.contentView?.mouseEntered(with: enterEvent)
        XCTAssertTrue(imagePanel.hasHoverToolbarButtonForTesting)
        XCTAssertFalse(imagePanel.hasClickThroughBadgeForTesting)
        XCTAssertFalse(imagePanel.hasHUDViewForTesting)

        imagePanel.flashHUD("150%")
        XCTAssertTrue(imagePanel.hasHUDViewForTesting)
        XCTAssertFalse(imagePanel.hasClickThroughBadgeForTesting)

        imagePanel.setClickThrough(true)
        XCTAssertTrue(imagePanel.hasClickThroughBadgeForTesting)
        imagePanel.setClickThrough(false)

        // 2. Scroll-zoom ticks must not recompute accessibility labels when state qualifiers did not change.
        let a11yBeforeZoom = imagePanel.accessibilityUpdateCountForTesting
        for step in 1...10 {
            imagePanel.setZoom(1.0 + CGFloat(step) * 0.1)
        }
        XCTAssertEqual(imagePanel.accessibilityUpdateCountForTesting, a11yBeforeZoom)

        imagePanel.setClickThrough(true)
        XCTAssertEqual(imagePanel.accessibilityUpdateCountForTesting, a11yBeforeZoom + 1)
        imagePanel.setClickThrough(false)
        XCTAssertEqual(imagePanel.accessibilityUpdateCountForTesting, a11yBeforeZoom + 2)

        // 3. Direct layout() must sync auxiliary controls once (not twice via syncVisualState()).
        let layoutBefore = imagePanel.auxiliaryLayoutCountForTesting
        imagePanel.contentView?.layout()
        XCTAssertEqual(imagePanel.auxiliaryLayoutCountForTesting, layoutBefore + 1)
    }

    // MARK: - P1: Pixel-Bounded Backing Area for Direct-Drawn Cards

    func testDirectDrawnCardsClampPixelAreaAtRetinaWhileImagePinsKeepZoomRange() throws {
        // Large text card base size (~504 x 744 pt = 374,976 pt²).
        let tallTextBase = CGSize(width: 504, height: 744)

        // At 2x Retina, direct-drawn card must stay within 16M pixels (~64 MB) instead of ~67M pixels (~268 MB).
        let textSize2x = PinLayout.frameSize(
            baseSize: tallTextBase,
            state: PinState(zoom: 10.0),
            usesDirectDrawing: true,
            backingScaleFactor: 2.0
        )
        XCTAssertLessThanOrEqual(
            (textSize2x.width * 2.0) * (textSize2x.height * 2.0),
            PinLayout.maxDirectDrawnPixelArea
        )

        // At 3x HiDPI, direct-drawn card still stays within 16M pixels.
        let textSize3x = PinLayout.frameSize(
            baseSize: tallTextBase,
            state: PinState(zoom: 10.0),
            usesDirectDrawing: true,
            backingScaleFactor: 3.0
        )
        XCTAssertLessThanOrEqual(
            (textSize3x.width * 3.0) * (textSize3x.height * 3.0),
            PinLayout.maxDirectDrawnPixelArea
        )

        // Image pins (usesDirectDrawing == false) retain full point-space zoom range since they use imageLayer.contents.
        let imageSize2x = PinLayout.frameSize(
            baseSize: tallTextBase,
            state: PinState(zoom: 10.0),
            usesDirectDrawing: false,
            backingScaleFactor: 2.0
        )
        XCTAssertGreaterThan(imageSize2x.width, textSize2x.width * 1.5)

        // clampedWindowSize respects direct-drawn pixel budget as well.
        let clampedDirect2x = PinLayout.clampedWindowSize(
            CGSize(width: 5000, height: 5000),
            usesDirectDrawing: true,
            backingScaleFactor: 2.0
        )
        XCTAssertLessThanOrEqual(
            (clampedDirect2x.width * 2.0) * (clampedDirect2x.height * 2.0),
            PinLayout.maxDirectDrawnPixelArea
        )

        // End-to-end PinPanel verification for text, color, and image pins at 2x Retina.
        let longText = String(repeating: "Wrapped line of sample text content for Retina backing test.\n", count: 80)
        let textPanel = PinPanel(
            content: .text(longText),
            frame: CGRect(x: 100, y: 100, width: 504, height: 744)
        )
        defer { textPanel.close() }
        textPanel.backingScaleFactorOverrideForTesting = 2.0
        textPanel.setZoom(10.0)
        XCTAssertLessThanOrEqual(
            (textPanel.frame.width * 2.0) * (textPanel.frame.height * 2.0),
            PinLayout.maxDirectDrawnPixelArea
        )

        // Moving a zoomed direct-drawn pin from 1x to 2x display clamps backing area cleanly.
        textPanel.setZoom(1.0)
        textPanel.backingScaleFactorOverrideForTesting = 1.0
        textPanel.setZoom(10.0)
        let widthAt1x = textPanel.frame.width
        textPanel.backingScaleFactorOverrideForTesting = 2.0
        textPanel.windowDidChangeBackingProperties(Notification(name: NSWindow.didChangeBackingPropertiesNotification))
        XCTAssertLessThan(textPanel.frame.width, widthAt1x)
        XCTAssertLessThanOrEqual(
            (textPanel.frame.width * 2.0) * (textPanel.frame.height * 2.0),
            PinLayout.maxDirectDrawnPixelArea
        )

        // Color card stays bounded in pixels at 2x while still reaching full 10x zoom cleanly.
        let colorPanel = PinPanel(
            content: .color(CCXColorSample(red: 255, green: 128, blue: 0)),
            frame: CGRect(x: 100, y: 100, width: 236, height: 88)
        )
        defer { colorPanel.close() }
        colorPanel.backingScaleFactorOverrideForTesting = 2.0
        colorPanel.setZoom(10.0)
        XCTAssertLessThanOrEqual(
            (colorPanel.frame.width * 2.0) * (colorPanel.frame.height * 2.0),
            PinLayout.maxDirectDrawnPixelArea
        )
        XCTAssertEqual(colorPanel.frame.width, 2360, accuracy: 2)

        // Equivalent-sized image pin keeps its larger zoom range at 2x.
        let equivalentImage = try makePatternImage(width: 1008, height: 1488, seed: 5)
        let imagePanel = PinPanel(
            content: .image(equivalentImage, scale: 2),
            frame: CGRect(x: 100, y: 100, width: 504, height: 744)
        )
        defer { imagePanel.close() }
        imagePanel.backingScaleFactorOverrideForTesting = 2.0
        imagePanel.setZoom(10.0)
        XCTAssertGreaterThan(imagePanel.frame.width, textPanel.frame.width * 1.5)
    }
}
