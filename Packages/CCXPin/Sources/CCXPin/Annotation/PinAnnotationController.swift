import AppKit
import CCXAnnotate
import CCXCore
import ImageIO

/// Hosts `AnnotationActionToolbar` as a non-activating floating child panel attached to a `PinPanel`.
@MainActor
final class PinToolbarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init(frame: CGRect, toolbar: AnnotationActionToolbar) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        sharingType = .none
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        appearance = NSAppearance(named: .darkAqua)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        toolbar.frame = CGRect(origin: .zero, size: frame.size)
        toolbar.autoresizingMask = [.width, .height]
        contentView = toolbar
        initialFirstResponder = nil
    }
}

/// Manages live non-destructive annotation editing, inline text entry, mosaic caching, and the
/// floating `AnnotationActionToolbar` attached to an `.image` `PinPanel`.
@MainActor
final class PinAnnotationController: NSObject {
    enum MouseDownOutcome {
        case handled
        case passThroughDragPin
        case doubleClickedEmptyToCommit
    }

    enum DragInteraction {
        case none
        case drawing(AnnotationTool, origin: CGPoint)
        case movingAnnotation(initial: AnnotationItem, startPoint: CGPoint, didPushUndo: Bool)
        case resizingAnnotation(initial: AnnotationItem, handle: AnnotationHandle, didPushUndo: Bool)
    }

    let document = AnnotationDocument()
    private var liveBaseImage: CGImage?
    private var compressedBaseImagePNG: Data?
    private var pendingCompaction: PinImageCompression?
    private var baseImageScale: CGFloat
    var baseImage: CGImage? { liveBaseImage }
    private(set) var isToolbarVisible = false
    private(set) var activeTool: AnnotationTool = .select
    private(set) var isCursorOverridePaused = false
    var currentStyle: AnnotationStyle

    var onStyleUpdated: ((AnnotationStyle) -> Void)?
    var onNeedRedraw: ((CGRect?) -> Void)?
    var onShowHUD: ((String) -> Void)?
    var onToolbarAction: ((AnnotationToolbarAction) -> Void)?

    private var mosaicCache: MosaicImageCache?
    private var sessionEntrySnapshot: (items: [AnnotationItem], selectedID: UUID?)?
    var toolbarPanel: PinToolbarPanel?
    var toolbarView: AnnotationActionToolbar?
    private var customToolbarOffsetFromTopLeft: CGSize?

    weak var hostPanel: PinPanel?
    weak var hostContentView: NSView?

    var activeDrag: DragInteraction = .none
    var lastMouseCanvasPoint: CGPoint?
    var lastCursor: NSCursor?

    var inlineEditor: NSTextField?
    var editingTextOrigin: CGPoint?
    var editingOriginalItem: AnnotationItem?
    var preEditStyle: AnnotationStyle?
    var lastSyncedInlineFontSize: CGFloat?
    var lastSyncedInlineColor: AnnotationColor?
    var isEndingInlineEdit = false

    var undoCoalescer = AnnotationUndoCoalescer()

    internal var confirmDiscardAnnotationsHandler: (() -> Bool)?
    internal var encodeBaseImagePNGForTesting: ((CGImage, CGFloat) -> Data?)?
    private var isDiscardConfirmationInFlight = false
    internal private(set) var bakeCountForTesting = 0

    var isEditingText: Bool { inlineEditor != nil }
    var hasSelectedAnnotation: Bool { document.selectedItem != nil }
    var hasUncommittedSessionEdits: Bool {
        sessionEntrySnapshot.map { $0.items != document.items } ?? !document.items.isEmpty
    }
    var shouldShowStyleBar: Bool {
        activeTool.showsStyleBar || document.selectedItem != nil || isEditingText
    }
    var toolbarPanelForTesting: NSPanel? { toolbarPanel }
    var toolbarViewForTesting: AnnotationActionToolbar? { toolbarView }
    var inlineEditorForTesting: NSTextField? { inlineEditor }
    var mosaicCacheForTesting: MosaicImageCache? { mosaicCache }
    internal var lastCursorForTesting: NSCursor? { lastCursor }
    internal var hasUncompressedBaseImageForTesting: Bool { liveBaseImage != nil }
    internal var compressedBaseImageBytesForTesting: Int { compressedBaseImagePNG?.count ?? 0 }

    init(baseImage: CGImage, scale: CGFloat = 1, initialStyle: AnnotationStyle) {
        self.liveBaseImage = baseImage
        self.baseImageScale = PinLayout.sanitizedScale(scale)
        self.currentStyle = initialStyle
        super.init()
    }

    // MARK: - Session Lifecycle

    func replaceBaseImage(_ newBaseImage: CGImage, scale: CGFloat? = nil) {
        pendingCompaction = nil
        liveBaseImage = newBaseImage
        compressedBaseImagePNG = nil
        if let scale {
            baseImageScale = PinLayout.sanitizedScale(scale)
        }
        mosaicCache?.clear()
        mosaicCache = nil
        document.clear()
        activeDrag = .none
    }

    func openToolbar(
        on panel: PinPanel,
        in contentView: NSView,
        initialStyle: AnnotationStyle,
        initialTool: AnnotationTool = .select,
        fallbackBaseImage: CGImage? = nil
    ) {
        pendingCompaction = nil
        _ = ensureLiveBaseImage(fallback: fallbackBaseImage)
        hostPanel = panel
        hostContentView = contentView
        currentStyle = initialStyle
        activeTool = initialTool
        activeDrag = .none
        isCursorOverridePaused = false
        isDiscardConfirmationInFlight = false
        customToolbarOffsetFromTopLeft = nil
        undoCoalescer.resetAll()
        sessionEntrySnapshot = (items: document.items, selectedID: document.selectedID)
        if initialTool.isDrawingTool {
            document.selectedID = nil
        }
        isToolbarVisible = true

        let toolbar = AnnotationActionToolbar(preset: .pin)
        toolbar.useScreenCoordinatesForDrag = true
        toolbar.onAction = { [weak self, weak panel] action in
            self?.handleToolbar(action, on: panel)
        }
        toolbar.onToolSelected = { [weak self, weak panel] tool in
            self?.selectOrToggleTool(tool, on: panel)
        }
        toolbar.onStyleChanged = { [weak self, weak panel] style in
            self?.applyStyle(style, on: panel)
        }
        toolbar.onSizeChanged = { [weak self, weak panel] size in
            self?.handleToolbarSizeChanged(size, on: panel)
        }
        toolbar.onSizeEditingStateChanged = { [weak self] editing in
            self?.handleSliderSizeEditingStateChanged(editing)
        }
        toolbar.onScrollWheel = { [weak self, weak panel] event in
            guard let self, let panel else { return }
            let isOpacityModifier = event.modifierFlags.contains(.option) || event.modifierFlags.contains(.control)
            guard !isOpacityModifier, !panel.shouldSuppressScrollDuringMagnify() else { return }
            _ = self.handleScrollThickness(event, on: panel)
        }
        toolbar.onDragMoved = { [weak self, weak panel] topLeft in
            guard let self, let panel else { return }
            self.moveToolbar(toProposedTopLeft: topLeft, relativeTo: panel)
        }
        toolbar.onResetPosition = { [weak self, weak panel] in
            guard let self, let panel else { return }
            self.customToolbarOffsetFromTopLeft = nil
            self.repositionToolbar(for: panel)
        }

        let visible = Self.visibleFrame(for: panel)
        let initialFrame = AnnotationActionToolbar.frame(
            for: panel.frame,
            in: visible,
            topInset: 0,
            showsStyleBar: shouldShowStyleBar,
            preset: .pin
        )
        let floating = PinToolbarPanel(frame: initialFrame, toolbar: toolbar)
        toolbarView = toolbar
        toolbarPanel = floating

        panel.addChildWindow(floating, ordered: .above)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reduceMotion {
            floating.alphaValue = 0
        }
        floating.orderFrontRegardless()
        syncToolbar(on: panel)
        repositionToolbar(for: panel)
        if !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                floating.animator().alphaValue = 1
            }
        }
    }

    func closeToolbar(on panel: PinPanel, commit: Bool) -> CGImage? {
        if isEditingText {
            if commit, let hostContentView {
                commitInlineTextEditor(in: hostContentView, baseSize: panel.baseSize, on: panel)
            } else {
                cancelInlineTextEditor(in: hostContentView)
            }
        }

        let didMutate = sessionEntrySnapshot.map { $0.items != document.items } ?? !document.items.isEmpty
        if !commit, let snapshot = sessionEntrySnapshot {
            document.replaceAll(items: snapshot.items, selectedID: snapshot.selectedID)
        }
        let shouldResetCursor = !isCursorOverridePaused && lastCursor != nil
        sessionEntrySnapshot = nil
        isToolbarVisible = false
        isCursorOverridePaused = false
        isDiscardConfirmationInFlight = false
        activeTool = .select
        activeDrag = .none
        document.draft = nil
        lastMouseCanvasPoint = nil
        lastCursor = nil
        undoCoalescer.resetAll()
        document.selectedID = nil

        detachAndCloseToolbarPanel(from: panel)
        if shouldResetCursor {
            NSCursor.arrow.set()
        }

        let result: CGImage? = (commit && didMutate) ? bakedImage(baseSize: panel.baseSize) : nil
        mosaicCache?.clear()
        mosaicCache = nil
        MosaicImageCache.clearSharedGPUCaches()
        if document.items.isEmpty {
            document.clear()
            liveBaseImage = nil
            compressedBaseImagePNG = nil
        } else {
            // Trim intermediate undo/redo snapshots while preserving committed items for re-editing,
            // and compact the uncompressed base bitmap to PNG data while idle.
            document.replaceAll(items: document.items, selectedID: nil)
            compactBaseImage()
        }
        onNeedRedraw?(nil)
        return result
    }

    /// Lightweight teardown when the owning `PinPanel` is closing (no wasted full-res bake).
    func teardownForClose(on panel: PinPanel) {
        pendingCompaction = nil
        let shouldResetCursor = !isCursorOverridePaused && lastCursor != nil
        if isEditingText {
            cancelInlineTextEditor(in: hostContentView)
        }
        sessionEntrySnapshot = nil
        isToolbarVisible = false
        isCursorOverridePaused = false
        isDiscardConfirmationInFlight = false
        confirmDiscardAnnotationsHandler = nil
        encodeBaseImagePNGForTesting = nil
        activeTool = .select
        activeDrag = .none
        document.clear()
        lastMouseCanvasPoint = nil
        lastCursor = nil
        undoCoalescer.resetAll()
        detachAndCloseToolbarPanel(from: panel)
        mosaicCache?.clear()
        mosaicCache = nil
        MosaicImageCache.clearSharedGPUCaches()
        liveBaseImage = nil
        compressedBaseImagePNG = nil
        hostPanel = nil
        hostContentView = nil
        onStyleUpdated = nil
        onNeedRedraw = nil
        onShowHUD = nil
        onToolbarAction = nil
        if shouldResetCursor {
            NSCursor.arrow.set()
        }
    }

    private func detachAndCloseToolbarPanel(from panel: PinPanel) {
        if let toolbar = toolbarView {
            toolbar.cancelDragging()
            toolbar.onAction = nil
            toolbar.onToolSelected = nil
            toolbar.onStyleChanged = nil
            toolbar.onSizeChanged = nil
            toolbar.onSizeEditingStateChanged = nil
            toolbar.onScrollWheel = nil
            toolbar.onDragMoved = nil
            toolbar.onDragStateChanged = nil
            toolbar.onResetPosition = nil
        }
        if let floating = toolbarPanel {
            if panel.childWindows?.contains(floating) == true {
                panel.removeChildWindow(floating)
            }
            floating.contentView = nil
            floating.close()
        }
        toolbarPanel = nil
        toolbarView = nil
        customToolbarOffsetFromTopLeft = nil
    }

    func handleParentWindowDidMove(for panel: PinPanel) {
        guard isToolbarVisible, !(toolbarView?.isDragging ?? false) else { return }
        repositionToolbar(for: panel)
    }

    func handleParentFrameDidChange(for panel: PinPanel) {
        guard isToolbarVisible else { return }
        repositionToolbar(for: panel)
        refreshCursorAtLastMousePoint(for: panel)
        if let field = inlineEditor, let hostContentView {
            syncInlineEditorAppearance(field, in: hostContentView, baseSize: panel.baseSize)
        }
    }

    func handleParentWindowDidResignKey(for panel: PinPanel) {
        if let cache = mosaicCache {
            cache.clear()
            mosaicCache = nil
            MosaicImageCache.clearSharedGPUCaches()
        }
        guard isToolbarVisible else { return }
        isCursorOverridePaused = true
        lastMouseCanvasPoint = nil
        lastCursor = nil
        panel.acceptsMouseMovedEvents = false
        panel.pinView.updateTrackingAreas()
        if case .none = activeDrag {
            return
        }
        activeDrag = .none
        if document.draft != nil {
            document.draft = nil
            onNeedRedraw?(nil)
        }
    }

    func handleParentWindowDidBecomeKey(for panel: PinPanel) {
        guard isToolbarVisible else { return }
        isCursorOverridePaused = false
        panel.acceptsMouseMovedEvents = true
        panel.pinView.updateTrackingAreas()
    }

    func resumeCursorTrackingIfPaused(on panel: PinPanel) {
        guard isToolbarVisible, isCursorOverridePaused else { return }
        isCursorOverridePaused = false
        panel.acceptsMouseMovedEvents = true
        panel.pinView.updateTrackingAreas()
    }

    func repositionToolbar(for panel: PinPanel) {
        guard isToolbarVisible, let floating = toolbarPanel, let toolbar = toolbarView else { return }
        syncToolbar(on: panel)
        let showStyleBar = shouldShowStyleBar
        let size = showStyleBar
            ? AnnotationActionToolbar.expandedSize(for: .pin)
            : AnnotationActionToolbar.preferredSize(for: .pin)
        let visible = Self.visibleFrame(for: panel)

        let nextFrame: CGRect
        if let offset = customToolbarOffsetFromTopLeft {
            let anchor = CGPoint(x: panel.frame.minX + offset.width, y: panel.frame.maxY + offset.height)
            nextFrame = AnnotationActionToolbar.clampedFrame(
                anchoredAtTopLeft: anchor,
                size: size,
                in: visible,
                topInset: 0
            )
        } else {
            nextFrame = AnnotationActionToolbar.frame(
                for: panel.frame,
                in: visible,
                topInset: 0,
                showsStyleBar: showStyleBar,
                preset: .pin
            )
        }

        if floating.frame != nextFrame {
            let sizeChanged = floating.frame.size != nextFrame.size
            floating.setFrame(nextFrame, display: true)
            toolbar.frame = CGRect(origin: .zero, size: nextFrame.size)
            toolbar.layoutSubtreeIfNeeded()
            if sizeChanged {
                floating.invalidateShadow()
            }
        }
    }

    private func moveToolbar(toProposedTopLeft topLeft: CGPoint, relativeTo panel: PinPanel) {
        guard isToolbarVisible, let floating = toolbarPanel, let toolbar = toolbarView else { return }
        let size = toolbar.isStyleBarVisible
            ? AnnotationActionToolbar.expandedSize(for: .pin)
            : AnnotationActionToolbar.preferredSize(for: .pin)
        let proposedRect = CGRect(
            x: topLeft.x,
            y: topLeft.y - size.height,
            width: size.width,
            height: size.height
        )
        let visible = Self.visibleFrame(for: proposedRect) ?? Self.visibleFrame(for: panel)
        let clamped = AnnotationActionToolbar.clampedFrame(
            anchoredAtTopLeft: topLeft,
            size: size,
            in: visible,
            topInset: 0
        )
        customToolbarOffsetFromTopLeft = CGSize(
            width: clamped.minX - panel.frame.minX,
            height: clamped.maxY - panel.frame.maxY
        )
        floating.setFrame(clamped, display: true)
    }

    // MARK: - Rendering & Baking

    func drawLiveAnnotations(in context: CGContext, dirtyRect: CGRect? = nil, baseSize: CGSize) {
        guard baseSize.width.isFinite, baseSize.height.isFinite, baseSize.width > 0, baseSize.height > 0 else { return }
        let canvasBounds = CGRect(origin: .zero, size: baseSize)
        let cullPadding: CGFloat = 48
        context.saveGState()
        context.clip(to: canvasBounds)

        let scale = backingScale(for: baseSize)
        let mosaicProvider: ((MosaicMode, StrokeSize) -> MosaicFilteredSurface?)? =
            activeMosaicRegion(within: canvasBounds).flatMap { region in
                guard let cache = ensureMosaicCache() else { return nil }
                cache.setActiveRegion(localRect: region, screenSize: baseSize)
                return { mode, size in
                    cache.filteredSurface(mode: mode, size: size, backingScale: scale)
                }
            }

        for item in document.items where item.id != editingOriginalItem?.id {
            if let dirtyRect, !item.boundingBox.insetBy(dx: -cullPadding, dy: -cullPadding).intersects(dirtyRect) {
                continue
            }
            AnnotationRenderer.draw(item, in: context, screenBounds: canvasBounds, mosaicSurface: mosaicProvider)
        }
        if let draft = document.draft {
            AnnotationRenderer.draw(draft, in: context, screenBounds: canvasBounds, mosaicSurface: mosaicProvider)
        }
        for item in document.items where item.id != editingOriginalItem?.id && item.id != document.selectedID {
            if case let .mosaic(raw, _) = item.kind {
                if let dirtyRect, !item.boundingBox.insetBy(dx: -cullPadding, dy: -cullPadding).intersects(dirtyRect) {
                    continue
                }
                AnnotationRenderer.drawMosaicGuide(for: raw, isDraft: false, in: context)
            }
        }
        if let draft = document.draft, case let .mosaic(raw, _) = draft.kind {
            AnnotationRenderer.drawMosaicGuide(for: raw, isDraft: true, in: context)
        }
        context.restoreGState()

        if let selected = document.selectedItem, selected.id != editingOriginalItem?.id {
            let shouldDrawChrome = dirtyRect.map {
                selected.boundingBox.insetBy(dx: -cullPadding, dy: -cullPadding).intersects($0)
            } ?? true
            if shouldDrawChrome {
                AnnotationRenderer.drawSelectionChrome(for: selected, in: context)
            }
        }
    }

    func bakedImage(baseSize: CGSize) -> CGImage? {
        if isEditingText, let hostContentView {
            commitInlineTextEditor(in: hostContentView, baseSize: baseSize, on: hostPanel)
            if let hostPanel {
                repositionToolbar(for: hostPanel)
            }
        }
        guard let image = ensureLiveBaseImage() else { return nil }
        guard !document.items.isEmpty else { return image }
        bakeCountForTesting += 1
        let canvasBounds = CGRect(origin: .zero, size: baseSize)
        let mosaicRegion = activeMosaicRegion(within: canvasBounds)
        return AnnotationRenderer.bake(
            baseImage: image,
            localSelectionRect: mosaicRegion ?? canvasBounds,
            pixelCropRect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
            screenSize: baseSize,
            document: document,
            mosaicCache: mosaicRegion != nil ? ensureMosaicCache() : nil
        ) ?? image
    }

    private func activeMosaicRegion(within canvasBounds: CGRect) -> CGRect? {
        guard PinLayout.isFiniteRect(canvasBounds), !canvasBounds.isEmpty else { return nil }
        var union: CGRect = .null
        for item in document.items where item.id != editingOriginalItem?.id {
            if case let .mosaic(raw, _) = item.kind, PinLayout.isFiniteRect(raw) {
                let rect = raw.standardized.intersection(canvasBounds)
                if !rect.isNull, !rect.isEmpty {
                    union = union.isNull ? rect : union.union(rect)
                }
            }
        }
        if let draft = document.draft, case let .mosaic(raw, _) = draft.kind, PinLayout.isFiniteRect(raw) {
            let rect = raw.standardized.intersection(canvasBounds)
            if !rect.isNull, !rect.isEmpty {
                union = union.isNull ? rect : union.union(rect)
            }
        }
        return union.isNull || union.isEmpty ? nil : union
    }

    private func ensureMosaicCache() -> MosaicImageCache? {
        if let mosaicCache { return mosaicCache }
        guard let image = ensureLiveBaseImage() else { return nil }
        let knownOpaque: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            knownOpaque = true
        default:
            knownOpaque = false
        }
        let created = MosaicImageCache(baseImage: image, knownOpaque: knownOpaque)
        mosaicCache = created
        return created
    }

    private func backingScale(for baseSize: CGSize) -> CGFloat {
        guard baseSize.width.isFinite, baseSize.width > 0, let image = liveBaseImage else { return 1 }
        return max(1, CGFloat(image.width) / baseSize.width)
    }

    private func compactBaseImage() {
        guard let image = liveBaseImage else { return }
        let job = PinImageCompression(image, scale: baseImageScale)
        if job.shouldDefer, encodeBaseImagePNGForTesting == nil {
            pendingCompaction = job
            job.start { [weak self] job, data in
                guard let self, self.pendingCompaction === job else { return }
                self.pendingCompaction = nil
                guard !self.isToolbarVisible, self.liveBaseImage === job.image, let data, !data.isEmpty else { return }
                self.compressedBaseImagePNG = data
                self.liveBaseImage = nil
            }
            return
        }
        let encoder = encodeBaseImagePNGForTesting ?? ClipboardStore.encodePNG
        if let pngData = encoder(image, baseImageScale), !pngData.isEmpty {
            compressedBaseImagePNG = pngData
            liveBaseImage = nil
        }
    }

    @discardableResult
    private func ensureLiveBaseImage(fallback: CGImage? = nil) -> CGImage? {
        if let liveBaseImage { return liveBaseImage }
        if let pngData = compressedBaseImagePNG, let decoded = Self.decodeBaseImagePNG(pngData) {
            liveBaseImage = decoded
            compressedBaseImagePNG = nil
            return decoded
        }
        if let fallback {
            liveBaseImage = fallback
            compressedBaseImagePNG = nil
            return fallback
        }
        return nil
    }

    private static func decodeBaseImagePNG(_ data: Data) -> CGImage? {
        guard !data.isEmpty else { return nil }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              isSafeBaseImageSize(width: width, height: height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              isSafeBaseImageSize(width: image.width, height: image.height)
        else { return nil }
        return image
    }

    private static func isSafeBaseImageSize(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0,
              width <= PinLayout.maxImagePixelDimension,
              height <= PinLayout.maxImagePixelDimension
        else { return false }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && pixels <= PinLayout.maxImagePixelCount
    }

    // MARK: - Tool, Style & Discard Coordination

    func requestCancelSession(on panel: PinPanel?) {
        guard isToolbarVisible, !isDiscardConfirmationInFlight else { return }
        if hasUncommittedSessionEdits || hasUnsavedInlineTextDraft {
            let confirmed: Bool
            do {
                let previousWorksWhenModal = panel?.worksWhenModal
                panel?.worksWhenModal = false
                isDiscardConfirmationInFlight = true
                defer {
                    isDiscardConfirmationInFlight = false
                    if let previousWorksWhenModal {
                        panel?.worksWhenModal = previousWorksWhenModal
                    }
                }
                confirmed = confirmDiscardAnnotationsHandler?() ?? Self.presentDiscardConfirmationAlert()
            }
            guard isToolbarVisible else { return }
            guard confirmed else {
                panel?.makeKey()
                if let panel {
                    resumeCursorTrackingIfPaused(on: panel)
                }
                return
            }
        }
        onToolbarAction?(.cancel)
    }

    internal static func makeDiscardConfirmationAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = CCXL10n.text("Discard Annotations?", zh: "丢弃标注？")
        alert.informativeText = CCXL10n.text(
            "Your unsaved annotations in this editing session will be discarded.",
            zh: "本次编辑中尚未提交的标注将被丢弃。"
        )
        _ = alert.addButton(withTitle: CCXL10n.text("Keep Editing", zh: "继续编辑"))
        let discardButton = alert.addButton(withTitle: CCXL10n.text("Discard", zh: "丢弃"))
        discardButton.hasDestructiveAction = true
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        // `.canJoinAllSpaces` and `.moveToActiveSpace` are mutually exclusive in AppKit;
        // `.canJoinAllSpaces` + `.fullScreenAuxiliary` keeps the alert on full-screen Spaces.
        alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return alert
    }

    internal static func externalFrontmostApplication(
        from frontmost: NSRunningApplication? = NSWorkspace.shared.frontmostApplication,
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> NSRunningApplication? {
        guard let frontmost, frontmost.processIdentifier != selfPID else { return nil }
        return frontmost
    }

    internal static func presentDiscardConfirmationAlert(
        frontmostAppProvider: () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication },
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        activateSelf: () -> Void = { NSApp.activate() },
        runModal: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
        reactivateApp: (NSRunningApplication) -> Void = { _ = $0.activate() }
    ) -> Bool {
        let previousApp = externalFrontmostApplication(from: frontmostAppProvider(), selfPID: selfPID)
        let alert = makeDiscardConfirmationAlert()
        activateSelf()
        let confirmed = runModal(alert) == .alertSecondButtonReturn
        if let previousApp {
            reactivateApp(previousApp)
        }
        return confirmed
    }

    private func handleToolbar(_ action: AnnotationToolbarAction, on panel: PinPanel?) {
        switch action {
        case .undo:
            performUndo(on: panel)
        case .redo:
            performRedo(on: panel)
        case .delayedSnip, .scroll, .record, .pin:
            break
        case .cancel:
            requestCancelSession(on: panel)
        case .closePin:
            guard !isDiscardConfirmationInFlight else { return }
            onToolbarAction?(.closePin)
        case .ocr, .done, .copy, .save:
            onToolbarAction?(action)
        }
    }

    func syncToolbar(on panel: PinPanel?) {
        guard let toolbar = toolbarView else { return }
        let selectedItem = document.selectedItem
        let effectiveStyleTool = isEditingText ? .text : (selectedItem?.kind.tool ?? activeTool)
        let effectiveStyle = isEditingText ? currentStyle : (selectedItem?.style ?? currentStyle)
        toolbar.update(
            activeTool: activeTool,
            styleTool: effectiveStyleTool,
            style: effectiveStyle,
            showStyleBar: shouldShowStyleBar,
            canUndo: document.canUndo,
            canRedo: document.canRedo
        )
    }

    func setActiveTool(_ tool: AnnotationTool, on panel: PinPanel?) {
        guard activeTool != tool else { return }
        activeTool = tool
        if tool.isDrawingTool {
            document.selectedID = nil
        }
        undoCoalescer.resetAll()
        onNeedRedraw?(nil)
        if let panel {
            repositionToolbar(for: panel)
            refreshCursorAtLastMousePoint(for: panel)
        }
    }

    private static func visibleFrame(for panel: PinPanel) -> CGRect {
        visibleFrame(for: panel.frame)
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private static func visibleFrame(for rect: CGRect) -> CGRect? {
        let screens = NSScreen.screens.map { ($0.frame, $0.visibleFrame) }
        return PinLayout.bestScreenFrame(for: rect, in: screens)
    }
}
