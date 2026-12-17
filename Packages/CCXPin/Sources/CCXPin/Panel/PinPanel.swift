import AppKit
import CCXAnnotate
import CCXCore

/// Always-on-top, non-activating floating window showing one pinned image, text, or color.
///
/// Interactions: drag to move, scroll to zoom (0.1x-10x, around the cursor),
/// Option+scroll (or Ctrl+scroll) to change opacity, double-click an image pin to toggle its annotation toolbar
/// (or restore from a 72x72 thumbnail), Esc to close, Cmd+C to copy, Cmd+S to save,
/// right-click for the context menu.
public final class PinPanel: NSPanel, NSWindowDelegate {
    public private(set) var content: PinContent
    public private(set) var contentIdentity: PinContentIdentity
    public private(set) var state: PinState
    /// Unrotated, unzoomed content size in points.
    public private(set) var baseSize: CGSize

    var onClose: ((PinPanel) -> Void)?
    var onCopy: ((PinPanel) -> Void)?
    var onCopyText: ((String) -> Bool)?
    var onSave: ((PinPanel) -> Void)?
    var onQuickSave: ((PinPanel) -> Void)?
    var onDuplicate: ((PinPanel) -> Void)?
    var onCopyFormattedColor: ((PinPanel, ColorFormat) -> Void)?
    var onRecognizeText: ((PinPanel) -> Void)?
    var onHideAll: (() -> Void)?
    var onCloseAll: (() -> Void)?
    var onUnlockAllClickThrough: (() -> Void)?
    var clickThroughCountProvider: (() -> Int)?
    var onReopenClosedPin: (() -> Void)?
    var canReopenClosedPinProvider: (() -> Bool)?
    var onStateChanged: ((PinPanel) -> Void)?
    var onThumbnailStateChanged: ((PinPanel) -> Void)?
    var onToolbarWillOpen: ((PinPanel) -> Void)?
    var onAnnotationStyleChanged: ((AnnotationStyle) -> Void)?

    public private(set) var isTextSelectionActive = false
    public var canSelectText: Bool {
        if case .text = content { return true }
        return false
    }
    public var isToolbarVisible: Bool { annotationController?.isToolbarVisible ?? false }
    public var canShowAnnotationToolbar: Bool {
        if case .image = content { return true }
        return false
    }
    public var currentAnnotationStyle: AnnotationStyle {
        get { annotationController?.currentStyle ?? pendingAnnotationStyle }
        set {
            pendingAnnotationStyle = newValue
            annotationController?.currentStyle = newValue
        }
    }

    internal var encodeAnnotationBaseImagePNGForTesting: ((CGImage, CGFloat) -> Data?)? {
        didSet {
            annotationController?.encodeBaseImagePNGForTesting = encodeAnnotationBaseImagePNGForTesting
        }
    }
    internal var confirmDiscardAnnotationsHandler: (() -> Bool)? {
        didSet {
            annotationController?.confirmDiscardAnnotationsHandler = confirmDiscardAnnotationsHandler
        }
    }
    internal var backingScaleFactorOverrideForTesting: CGFloat?
    internal private(set) var shadowInvalidationCountForTesting = 0
    internal private(set) var makeKeyCallCountForTesting = 0

    override public func invalidateShadow() {
        shadowInvalidationCountForTesting += 1
        super.invalidateShadow()
    }

    override public func makeKey() {
        makeKeyCallCountForTesting += 1
        super.makeKey()
    }

    let pinView: PinContentView
    var annotationController: PinAnnotationController?
    var cheatSheetPanel: NSPanel?
    private var pendingAnnotationStyle = AnnotationStyle()
    private let originalHistoryEntryID: UUID?
    var isApplyingFrameProgrammatically = false
    private var shadowInvalidationTask: Task<Void, Never>?
    var didClose = false
    var isMagnifySessionActive = false
    var activeMagnifyAnchor: CGPoint?
    var lastMagnifyActivityUptime: TimeInterval = 0
    var lastMagnifyEndUptime: TimeInterval = 0
    var lastMagnifySignature: PinMagnifyGestureRouter.EventSignature?
    internal var gestureUptimeProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// - Parameters:
    ///   - frame: Initial window frame in AppKit global coordinates.
    public init(
        content: PinContent,
        frame: CGRect,
        state: PinState = PinState(),
        contentIdentity: PinContentIdentity? = nil
    ) {
        let resolvedIdentity = contentIdentity ?? content.defaultIdentity
        self.content = content
        self.contentIdentity = resolvedIdentity
        if case let .image(_, historyID) = resolvedIdentity {
            self.originalHistoryEntryID = historyID
        } else {
            self.originalHistoryEntryID = nil
        }
        self.state = state
        self.baseSize = PinLayout.baseSize(for: content)
        let isImageContent: Bool
        if case .image = content { isImageContent = true } else { isImageContent = false }
        let usesDirectDrawing = !isImageContent
        let initialScale = Self.initialBackingScaleFactor(for: frame)
        let safeFrame: CGRect
        if PinLayout.isFiniteRect(frame) {
            let clampedSize = PinLayout.clampedWindowSize(
                CGSize(width: max(1, frame.width), height: max(1, frame.height)),
                usesDirectDrawing: usesDirectDrawing,
                backingScaleFactor: initialScale
            )
            safeFrame = CGRect(origin: frame.origin, size: clampedSize)
        } else {
            safeFrame = CGRect(
                origin: .zero,
                size: PinLayout.frameSize(
                    baseSize: self.baseSize,
                    state: state,
                    usesDirectDrawing: usesDirectDrawing,
                    backingScaleFactor: initialScale
                )
            )
        }
        self.pinView = PinContentView(
            frame: CGRect(origin: .zero, size: safeFrame.size),
            usesDirectDrawing: usesDirectDrawing
        )
        super.init(
            contentRect: safeFrame,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isMovableByWindowBackground = true
        becomesKeyOnlyIfNeeded = false
        worksWhenModal = true
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        animationBehavior = .none
        title = CCXL10n.text("CCX Pin", zh: "CCX 贴图")
        delegate = self

        pinView.panel = self
        pinView.autoresizingMask = [.width, .height]
        contentView = pinView
        applyState(from: nil, resizeKeeping: nil)
    }

    override public var canBecomeKey: Bool { !state.isClickThrough }
    override public var canBecomeMain: Bool { false }

    override public func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    // MARK: - Event Forwarding

    override public func magnify(with event: NSEvent) {
        handleMagnify(with: event)
    }

    override public func scrollWheel(with event: NSEvent) {
        handleScrollWheel(with: event)
    }

    override public func keyDown(with event: NSEvent) {
        if !handleKeyDown(with: event) {
            super.keyDown(with: event)
        }
    }

    override public func flagsChanged(with event: NSEvent) {
        if !handleFlagsChanged(with: event) {
            super.flagsChanged(with: event)
        }
    }

    override public func cancelOperation(_ sender: Any?) {
        handleCancelOperation(sender)
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handlePerformKeyEquivalent(with: event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - State

    /// Replaces the whole state, resizing around `anchor` (screen point; defaults to the
    /// frame's top-left corner).
    public func updateState(_ newState: PinState, anchor: CGPoint? = nil) {
        guard newState != state else { return }
        let previous = state
        state = newState
        applyState(from: previous, resizeKeeping: anchor ?? CGPoint(x: frame.minX, y: frame.maxY))
    }

    private func mutateState(anchor: CGPoint? = nil, _ change: (inout PinState) -> Void) {
        var newState = state
        change(&newState)
        updateState(newState, anchor: anchor)
    }

    private func applyState(from previous: PinState?, resizeKeeping anchor: CGPoint?) {
        alphaValue = state.isClickThrough ? 1.0 : state.opacity
        hasShadow = state.showsShadow
        ignoresMouseEvents = state.isClickThrough
        if state.isClickThrough && isKeyWindow {
            resignKey()
        }

        let opacityChanged = previous.map { abs($0.opacity - state.opacity) > 0.0001 } ?? false
        let needsContentRedraw = previous == nil
            || previous?.isThumbnail != state.isThumbnail
            || previous?.showsBorder != state.showsBorder
            || previous?.isClickThrough != state.isClickThrough
            || (opacityChanged && state.isClickThrough)
            || previous?.rotationDegrees != state.rotationDegrees
            || previous?.isFlippedHorizontally != state.isFlippedHorizontally
            || previous?.isFlippedVertically != state.isFlippedVertically
            || previous?.zoom != state.zoom

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        var frameDidResize = false
        if let anchor {
            let size = PinLayout.frameSize(
                baseSize: baseSize,
                state: state,
                usesDirectDrawing: pinView.usesDirectDrawing,
                backingScaleFactor: effectiveBackingScaleFactor
            )
            if size != frame.size {
                var target = PinLayout.resizedFrame(frame, to: size, keeping: anchor)
                if previous != nil {
                    target = PinLayout.clampedOriginToScreens(
                        target,
                        screens: NSScreen.screens.map(\.visibleFrame),
                        keepFullyVisible: state.isThumbnail
                    )
                }
                pinView.beginProgrammaticFrameUpdate()
                isApplyingFrameProgrammatically = true
                setFrame(target, display: false)
                isApplyingFrameProgrammatically = false
                frameDidResize = true
            }
        }

        if state.isThumbnail || state.isClickThrough {
            resetMagnifySession()
            pinView.cancelPendingDragAndClicks()
        }
        if previous == nil
            || previous?.isThumbnail != state.isThumbnail
            || previous?.isClickThrough != state.isClickThrough {
            pinView.updateTrackingAreas()
        }

        if needsContentRedraw || frameDidResize {
            pinView.syncVisualState(syncAuxiliaryLayout: !pinView.consumeDidLayoutDuringProgrammaticFrame())
            if pinView.usesDirectDrawing {
                pinView.needsDisplay = true
                if frameDidResize {
                    pinView.displayIfNeeded()
                }
            }
            if activeAnnotationController != nil {
                pinView.invalidateAnnotations()
            }
        } else {
            _ = pinView.consumeDidLayoutDuringProgrammaticFrame()
        }

        CATransaction.commit()

        if frameDidResize {
            annotationController?.handleParentFrameDidChange(for: self)
        }

        let needsImmediateShadowInvalidation = previous == nil
            || previous?.showsShadow != state.showsShadow
            || previous?.showsBorder != state.showsBorder
            || previous?.isThumbnail != state.isThumbnail
            || previous?.isClickThrough != state.isClickThrough
            || previous?.rotationDegrees != state.rotationDegrees
            || previous?.isFlippedHorizontally != state.isFlippedHorizontally
            || previous?.isFlippedVertically != state.isFlippedVertically
        let shadowVisible = state.showsShadow || previous?.showsShadow == true
        if shadowVisible {
            if needsImmediateShadowInvalidation {
                shadowInvalidationTask?.cancel()
                shadowInvalidationTask = nil
                invalidateShadow()
            } else if previous?.zoom != state.zoom,
                      pinView.hasTransparentCornersForTesting || state.isThumbnail {
                scheduleCoalescedShadowInvalidation()
            }
        } else {
            shadowInvalidationTask?.cancel()
            shadowInvalidationTask = nil
        }

        if let previous {
            if state.isThumbnail {
                pinView.hideHUD()
            } else if previous.isClickThrough != state.isClickThrough {
                pinView.showHUD(
                    state.isClickThrough
                        ? CCXL10n.text("Click-Through", zh: "鼠标穿透")
                        : CCXL10n.text("Interactive", zh: "已解除穿透")
                )
            } else if abs(previous.zoom - state.zoom) > 0.0001 {
                let effective = PinLayout.effectiveZoom(
                    for: baseSize,
                    state: state,
                    usesDirectDrawing: pinView.usesDirectDrawing,
                    backingScaleFactor: effectiveBackingScaleFactor
                )
                pinView.showHUD("\(Int((effective * 100).rounded()))%")
            } else if abs(previous.opacity - state.opacity) > 0.0001 {
                let pct = Int((state.opacity * 100).rounded())
                pinView.showHUD(CCXL10n.text("Opacity \(pct)%", zh: "不透明度 \(pct)%"))
            } else if previous.rotationDegrees != state.rotationDegrees {
                pinView.showHUD("\(state.rotationDegrees)°")
            } else if previous.isFlippedHorizontally != state.isFlippedHorizontally {
                pinView.showHUD(
                    state.isFlippedHorizontally
                        ? CCXL10n.text("Flipped H", zh: "水平翻转")
                        : CCXL10n.text("Unflipped H", zh: "取消水平翻转")
                )
            } else if previous.isFlippedVertically != state.isFlippedVertically {
                pinView.showHUD(
                    state.isFlippedVertically
                        ? CCXL10n.text("Flipped V", zh: "垂直翻转")
                        : CCXL10n.text("Unflipped V", zh: "取消垂直翻转")
                )
            }
        }

        if previous?.isClickThrough != state.isClickThrough {
            onStateChanged?(self)
        }
        if previous?.isThumbnail != state.isThumbnail {
            onThumbnailStateChanged?(self)
        }
    }

    private func scheduleCoalescedShadowInvalidation() {
        shadowInvalidationTask?.cancel()
        shadowInvalidationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self, !self.didClose, self.state.showsShadow else { return }
            self.shadowInvalidationTask = nil
            self.invalidateShadow()
        }
    }

    public func windowDidMove(_ notification: Notification) {
        guard !isApplyingFrameProgrammatically else { return }
        annotationController?.handleParentWindowDidMove(for: self)
    }

    public func windowDidResignKey(_ notification: Notification) {
        dismissCheatSheet()
        pinView.cancelPendingDragAndClicks()
        annotationController?.handleParentWindowDidResignKey(for: self)
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        annotationController?.handleParentWindowDidBecomeKey(for: self)
    }

    public func windowDidChangeBackingProperties(_ notification: Notification) {
        guard pinView.usesDirectDrawing, !state.isThumbnail else { return }
        let boundedSize = PinLayout.frameSize(
            baseSize: baseSize,
            state: state,
            usesDirectDrawing: true,
            backingScaleFactor: effectiveBackingScaleFactor
        )
        if frame.width > boundedSize.width || frame.height > boundedSize.height {
            let resized = PinLayout.resizedFrame(frame, to: boundedSize, keeping: frameCenter)
            pinView.beginProgrammaticFrameUpdate()
            isApplyingFrameProgrammatically = true
            setFrame(resized, display: false)
            isApplyingFrameProgrammatically = false
            pinView.syncVisualState(syncAuxiliaryLayout: !pinView.consumeDidLayoutDuringProgrammaticFrame())
            pinView.needsDisplay = true
            pinView.displayIfNeeded()
        }
    }

    internal static func initialBackingScaleFactor(for rect: CGRect) -> CGFloat {
        if PinLayout.isFiniteRect(rect),
           let screen = NSScreen.screens.first(where: { $0.frame.intersects(rect) }) {
            let scale = screen.backingScaleFactor
            if scale.isFinite, scale > 0 { return scale }
        }
        if let mainScale = NSScreen.main?.backingScaleFactor, mainScale.isFinite, mainScale > 0 {
            return mainScale
        }
        return 2
    }

    internal var effectiveBackingScaleFactor: CGFloat {
        if let override = backingScaleFactorOverrideForTesting, override.isFinite, override > 0 {
            return override
        }
        let scale = backingScaleFactor
        if scale.isFinite, scale > 0 {
            return scale
        }
        return screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    public func windowWillClose(_ notification: Notification) {
        finalizeCloseCleanup()
    }

    internal func repositionAnnotationToolbarIfVisible() {
        annotationController?.handleParentFrameDidChange(for: self)
    }

    var frameCenter: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    var frameTopLeft: CGPoint { CGPoint(x: frame.minX, y: frame.maxY) }

    // MARK: - Annotation Toolbar

    /// Shows the two-tier Liquid Glass annotation toolbar attached to an `.image` pin.
    public func showAnnotationToolbar(initialTool: AnnotationTool = .select) {
        guard case let .image(image, scale) = content,
              !state.isThumbnail,
              !state.isClickThrough,
              !isToolbarVisible
        else { return }

        dismissCheatSheet()
        pinView.cancelPendingDragAndClicks()
        onToolbarWillOpen?(self)

        var workingBaseImage = image
        let hasVisualTransform = state.rotationDegrees != 0 || state.isFlippedHorizontally || state.isFlippedVertically
        if hasVisualTransform {
            guard let flattened = PinLayout.transformedImage(
                image,
                clockwiseDegrees: state.rotationDegrees,
                flipHorizontal: state.isFlippedHorizontally,
                flipVertical: state.isFlippedVertically
            ) else {
                flashHUD(CCXL10n.text("Cannot Annotate", zh: "无法标注"))
                return
            }
            workingBaseImage = flattened
            content = .image(flattened, scale: scale)
            baseSize = PinLayout.baseSize(for: content)
            contentIdentity = .image(ImageFingerprint(image: flattened), historyEntryID: originalHistoryEntryID)
            state.rotationDegrees = 0
            state.isFlippedHorizontally = false
            state.isFlippedVertically = false
            annotationController?.replaceBaseImage(flattened, scale: scale)
        }

        let controller: PinAnnotationController
        if let existing = annotationController {
            controller = existing
        } else {
            let created = PinAnnotationController(
                baseImage: workingBaseImage,
                scale: scale,
                initialStyle: pendingAnnotationStyle
            )
            annotationController = created
            controller = created
        }
        controller.confirmDiscardAnnotationsHandler = confirmDiscardAnnotationsHandler
        controller.encodeBaseImagePNGForTesting = encodeAnnotationBaseImagePNGForTesting

        controller.onStyleUpdated = { [weak self] style in
            guard let self else { return }
            self.pendingAnnotationStyle = style
            self.onAnnotationStyleChanged?(style)
        }
        controller.onNeedRedraw = { [weak self] canvasRect in
            self?.pinView.invalidateAnnotations(inCanvasRect: canvasRect)
        }
        controller.onShowHUD = { [weak self] text in
            self?.flashHUD(text)
        }
        controller.onToolbarAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .ocr: self.recognizeTextFromMenu(nil)
            case .copy: self.copyPin(nil)
            case .save: self.savePin(nil)
            case .done: self.closeToolbar(commit: true)
            case .closePin: self.closePin(nil)
            case .cancel: self.closeToolbar(commit: false)
            case .undo, .redo, .delayedSnip, .scroll, .record, .pin: break
            }
        }

        acceptsMouseMovedEvents = true
        controller.openToolbar(
            on: self,
            in: pinView,
            initialStyle: pendingAnnotationStyle,
            initialTool: initialTool,
            fallbackBaseImage: workingBaseImage
        )
        makeKey()
        makeFirstResponder(pinView)
        pinView.updateTrackingAreas()
        pinView.syncVisualState()
        pinView.invalidateAnnotations()
        if state.showsShadow {
            shadowInvalidationTask?.cancel()
            shadowInvalidationTask = nil
            invalidateShadow()
        }
    }

    /// Closes the annotation toolbar, either baking committed annotations or rolling back session edits.
    public func closeToolbar(commit: Bool) {
        guard isToolbarVisible, let controller = annotationController else { return }
        dismissCheatSheet()
        pinView.cancelPendingDragAndClicks()
        if commit {
            if let baked = controller.closeToolbar(on: self, commit: true) {
                content = .image(baked, scale: exportScale)
                contentIdentity = .image(ImageFingerprint(image: baked), historyEntryID: originalHistoryEntryID)
            }
        } else {
            _ = controller.closeToolbar(on: self, commit: false)
        }
        controller.onStyleUpdated = nil
        controller.onNeedRedraw = nil
        controller.onShowHUD = nil
        controller.onToolbarAction = nil
        if controller.document.items.isEmpty {
            controller.teardownForClose(on: self)
            annotationController = nil
        }
        acceptsMouseMovedEvents = false
        makeFirstResponder(pinView)
        pinView.updateTrackingAreas()
        pinView.syncVisualState()
        pinView.invalidateAnnotations()
        if state.showsShadow {
            shadowInvalidationTask?.cancel()
            shadowInvalidationTask = nil
            invalidateShadow()
        }
    }

    // MARK: - Transforms & Presentation Actions

    public func setZoom(_ zoom: CGFloat, around anchor: CGPoint? = nil) {
        mutateState(anchor: anchor ?? frameCenter) { $0.setZoom(zoom) }
    }

    public func setOpacity(_ opacity: CGFloat) {
        mutateState { $0.setOpacity(opacity) }
    }

    public func rotateClockwise() {
        if isTextSelectionActive { setTextSelectionActive(false) }
        if isToolbarVisible { closeToolbar(commit: true) }
        mutateState(anchor: frameCenter) { $0.rotateClockwise() }
    }

    public func rotateCounterClockwise() {
        if isTextSelectionActive { setTextSelectionActive(false) }
        if isToolbarVisible { closeToolbar(commit: true) }
        mutateState(anchor: frameCenter) { $0.rotateCounterClockwise() }
    }

    public func toggleFlipHorizontal() {
        if isTextSelectionActive { setTextSelectionActive(false) }
        if isToolbarVisible { closeToolbar(commit: true) }
        mutateState(anchor: frameCenter) { $0.toggleFlipHorizontal() }
    }

    public func toggleFlipVertical() {
        if isTextSelectionActive { setTextSelectionActive(false) }
        if isToolbarVisible { closeToolbar(commit: true) }
        mutateState(anchor: frameCenter) { $0.toggleFlipVertical() }
    }

    public func setShowsBorder(_ shows: Bool) {
        mutateState { $0.showsBorder = shows }
    }

    public func setShowsShadow(_ shows: Bool) {
        mutateState { $0.showsShadow = shows }
    }

    public func setClickThrough(_ enabled: Bool) {
        if enabled {
            dismissCheatSheet()
            if isTextSelectionActive { setTextSelectionActive(false) }
        }
        if enabled && isToolbarVisible { closeToolbar(commit: true) }
        mutateState { $0.isClickThrough = enabled }
    }

    /// Collapses to / restores from the 72x72 thumbnail, keeping the top-left corner fixed.
    public func toggleThumbnail() {
        dismissCheatSheet()
        if isTextSelectionActive { setTextSelectionActive(false) }
        if isToolbarVisible { closeToolbar(commit: true) }
        mutateState(anchor: frameTopLeft) { $0.toggleThumbnail() }
    }

    /// Resets zoom, opacity, rotation, flip, and thumbnail mode back to defaults.
    public func resetAllTransforms() {
        if isTextSelectionActive { setTextSelectionActive(false) }
        if isToolbarVisible { closeToolbar(commit: true) }
        mutateState(anchor: frameCenter) { $0.resetAll() }
        pinView.showHUD(CCXL10n.text("Reset", zh: "已重置"))
    }

    /// Enters or exits read-only selectable text mode on `.text` pins.
    public func setTextSelectionActive(_ active: Bool) {
        guard case let .text(text) = content else { return }
        if active {
            guard !state.isThumbnail && !state.isClickThrough else { return }
            if state.rotationDegrees != 0 || state.isFlippedHorizontally || state.isFlippedVertically {
                pinView.showHUD(CCXL10n.text("Reset transforms to select text", zh: "请先重置变换再选择文本"))
                return
            }
            guard !isTextSelectionActive else { return }
            dismissCheatSheet()
            isTextSelectionActive = true
            isMovableByWindowBackground = false
            pinView.cancelPendingDragAndClicks()
            pinView.mountTextSelectionView(text: text)
            pinView.syncVisualState()
            pinView.needsDisplay = true
            makeKey()
            if let textView = pinView.textSelectionViewForTesting {
                makeFirstResponder(textView)
            }
            pinView.showHUD(CCXL10n.text("Select Text · Esc to exit", zh: "选择文本 · Esc 退出"))
        } else {
            guard isTextSelectionActive else { return }
            dismissCheatSheet()
            isTextSelectionActive = false
            isMovableByWindowBackground = true
            pinView.unmountTextSelectionView()
            makeFirstResponder(pinView)
            pinView.syncVisualState()
            pinView.needsDisplay = true
        }
    }

    /// Displays a transient centered HUD pill over the pin (no-op in compact thumbnail mode).
    public func flashHUD(_ text: String) {
        guard !state.isThumbnail else { return }
        pinView.showHUD(text)
    }

    // MARK: - Close & Export

    override public func close() {
        let closeHandler = prepareCloseTeardown()
        super.close()
        closeHandler?(self)
    }

    private func finalizeCloseCleanup() {
        let closeHandler = prepareCloseTeardown()
        closeHandler?(self)
    }

    private func prepareCloseTeardown() -> ((PinPanel) -> Void)? {
        guard !didClose else { return nil }
        didClose = true
        resetMagnifySession()
        dismissCheatSheet()
        if isTextSelectionActive {
            isTextSelectionActive = false
        }
        shadowInvalidationTask?.cancel()
        shadowInvalidationTask = nil
        if let controller = annotationController {
            controller.teardownForClose(on: self)
            annotationController = nil
        }
        acceptsMouseMovedEvents = false
        pinView.hideHUD()
        pinView.prepareForClose()
        pinView.clearTrackingAreas()

        let closeHandler = onClose
        onClose = nil
        onCopy = nil
        onCopyText = nil
        onSave = nil
        onQuickSave = nil
        onDuplicate = nil
        onCopyFormattedColor = nil
        onRecognizeText = nil
        onHideAll = nil
        onCloseAll = nil
        onUnlockAllClickThrough = nil
        clickThroughCountProvider = nil
        onReopenClosedPin = nil
        canReopenClosedPinProvider = nil
        onStateChanged = nil
        onThumbnailStateChanged = nil
        onToolbarWillOpen = nil
        onAnnotationStyleChanged = nil
        return closeHandler
    }

    /// Image used for copy/save/OCR: the original pixels (transformed) or a rendered card.
    public func exportImage() -> CGImage? {
        if let controller = annotationController, controller.isToolbarVisible {
            return controller.bakedImage(baseSize: baseSize)
        }
        return PinRenderer.exportImage(
            for: content,
            rotationDegrees: state.rotationDegrees,
            flipHorizontal: state.isFlippedHorizontally,
            flipVertical: state.isFlippedVertically,
            appearance: effectiveAppearance
        )
    }

    /// Pixels per point of `exportImage()`.
    public var exportScale: CGFloat {
        if case let .image(_, scale) = content { return PinLayout.sanitizedScale(scale) }
        return 2
    }

    /// Updates localized titles, tooltips, badges, and accessibility descriptions on this pin.
    public func refreshLocalization() {
        title = CCXL10n.text("CCX Pin", zh: "CCX 贴图")
        pinView.refreshLocalization()
    }

    var activeAnnotationController: PinAnnotationController? {
        guard let controller = annotationController, controller.isToolbarVisible else { return nil }
        return controller
    }
}
