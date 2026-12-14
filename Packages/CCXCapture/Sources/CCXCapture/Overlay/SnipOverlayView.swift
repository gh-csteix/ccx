import AppKit
import CCXAnnotate
import CCXCore
import QuartzCore

/// What an overlay view asks its controller to do when the session ends.
enum OverlayAction: Equatable {
    case pin(CGRect)
    case copy(CGRect)
    case save(CGRect)
    case quickSave(CGRect)
    case scroll(CGRect)
    case record(CGRect)
    case delayedSnip(CGRect, DelayedSnipDuration)
    case ocr(CGRect)
    case copyColor(CCXColorSample, ColorFormat)
    case cancel
}

/// Full-screen snip overlay for one display: frozen image, dim mask, selection chrome,
/// live annotation canvas, pixel magnifier, and floating two-tier toolbar.
/// Coordinates are view-local AppKit points.
@MainActor
final class SnipOverlayView: NSView, NSTextFieldDelegate {
    let snapshot: DisplaySnapshot
    var machine: SelectionStateMachine
    let annotations = AnnotationDocument()
    let mosaicCache: MosaicImageCache
    let topInset: CGFloat
    let selectionMode: SnipSelectionMode
    let previousSelectionRect: CGRect?

    /// Combined Tier 1 + Tier 2 hover lookup (preferred on 120 Hz path to avoid duplicate hit-tests).
    var hoverTargetProvider: ((CGPoint) -> (windowRect: CGRect?, shouldQueryAX: Bool))?
    /// Tier 1 hover lookup: global AppKit point -> global window rect.
    var hoverRectProvider: ((CGPoint) -> CGRect?)?
    /// Returns whether Tier 2 AX element refinement should be queried at a global AppKit point.
    var shouldQueryElementRect: ((CGPoint) -> Bool)?
    /// Tier 2 AX request for a global AppKit point; results come back via `applyRefinedElementRect`.
    var elementRectRequester: ((CGPoint) -> Void)?
    /// Cancels any pending Tier 2 AX element queries when hover moves to a non-AX target or ends.
    var cancelElementRectRequests: (() -> Void)?
    /// Called when this view receives hover input so hovering sibling displays clear stale highlights.
    var onHoverActive: (() -> Void)?
    /// Returns whether any sibling display currently holds an active selection.
    var hasSiblingSelection: (() -> Bool)?
    /// Called when this view starts a new interaction (so sibling screens can reset).
    var onBeginInteraction: (() -> Void)?
    /// Returns whether hovering into this view should transfer key focus (false when a sibling has a selection).
    var shouldBecomeKeyOnHover: (() -> Bool)?
    var onCopyText: ((String) -> Bool)?
    /// Called once when the user finishes the session from this view.
    var onFinish: ((OverlayAction) -> Void)?
    /// Called whenever the locked `.selected` rectangle changes or clears (never fires while hovering).
    var onSelectionChanged: ((CGRect?) -> Void)?
    /// Called whenever the active annotation style changes so the next session restores it.
    var onStyleUpdated: ((AnnotationStyle) -> Void)?
    /// Called whenever the user cycles the Delayed Snip countdown preset from the floating toolbar.
    var onDelayedSnipDurationChanged: ((DelayedSnipDuration) -> Void)?
    /// Called whenever the user cycles the magnifier color format so sibling displays and future sessions stay in sync.
    var onColorFormatChanged: ((ColorFormat) -> Void)?

    static let axGapBridgeMargin: CGFloat = 24
    static let axRequeryDistance: CGFloat = 2

    enum CursorKind: Equatable {
        case crosshair, openHand, closedHand, arrow, iBeam
        case brush(Int, BrushCursorCache.Kind)
        case resize(ResizeHandle), annotationResize(AnnotationHandle)
    }

    enum DragInteraction {
        case none
        case selectionMachine
        case drawing(AnnotationTool, origin: CGPoint)
        case movingAnnotation(initial: AnnotationItem, startPoint: CGPoint, didPushUndo: Bool)
        case resizingAnnotation(initial: AnnotationItem, handle: AnnotationHandle, didPushUndo: Bool)
    }

    enum DraftUpdateResult {
        case unchanged
        case incremental(CGRect)
        case full(CGRect?)
    }

    var colorFormat: ColorFormat = .hex
    var lastMousePoint: CGPoint?
    var lastSampledPixel: (x: Int, y: Int)?
    var currentSample: CCXColorSample?
    var isShiftDown = false
    var pendingShiftColorCycle = false
    var isSpaceDown = false
    var lastSizeLabelText: String?
    var cachedHighlightSizeText = ""

    var activeTool: AnnotationTool = .select
    var currentStyle = AnnotationStyle()
    var activeDrag: DragInteraction = .none
    var undoCoalescer = AnnotationUndoCoalescer()

    var inlineEditor: NSTextField?
    var editingTextOrigin: CGPoint?
    var editingOriginalItem: AnnotationItem?
    var editingOriginalStyle: AnnotationStyle?
    var cheatSheetView: ShortcutCheatSheetView?
    var lastAppliedCursor: NSCursor?
    var didSetSystemCursor = false

    internal var isCheatSheetVisibleForTesting: Bool { cheatSheetView != nil }
    internal var cheatSheetEntriesForTesting: [ShortcutCheatSheetEntry]? { cheatSheetView?.entries }
    internal var currentCursorForTesting: NSCursor? { lastAppliedCursor }
    internal var systemCursorSetCountForTesting = 0
    internal var colorFormatForTesting: ColorFormat { colorFormat }
    internal var refreshCountForTesting = 0

    var lastTier1LocalRect: CGRect?
    var lastRefinedLocalRect: CGRect?
    var lastRefinedIsOverlayElement = false
    var lastAXQueryPoint: CGPoint?
    var hasInFlightAXQuery = false
    /// Monotonic epoch incremented on window changes, hover exits, and interaction starts to drop stale AX replies.
    var axEpoch: UInt64 = 0

    var renderedHighlightValid = false
    var renderedHighlightRect: CGRect?
    var renderedIsHovering = true
    var renderedCornerRadii: AdaptiveCornerRadii = .zero
    var renderedHandlesRect: CGRect?
    var renderedSizeLabelRect: CGRect?
    var renderedSizeLabelToolbarFrame: CGRect?
    var hasRenderedAnnotations = false
    var lastCursorKind: CursorKind?
    var adaptiveCornerRadii: AdaptiveCornerRadii = .zero
    var lastNotifiedSelectedRect: CGRect?
    var isRefreshing = false

    let imageLayer = CALayer()
    let dimLayer = CAShapeLayer()
    let borderLayer = CAShapeLayer()
    let handleLayer = CAShapeLayer()
    let annotationView: AnnotationCanvasView
    let sizeLabel = NonInteractiveLabel(labelWithString: "")
    let magnifier: PixelMagnifierView
    let sizeHUD = StrokeSizeHUDView(frame: .zero)
    let toolbar = AnnotationActionToolbar(frame: CGRect(origin: .zero, size: AnnotationActionToolbar.preferredSize))
    var customToolbarTopLeft: CGPoint?
    var toolbarAnchorPoint: CGPoint?
    var selectionBeforeMachineDrag: CGRect?
    private var trackingArea: NSTrackingArea?

    var sizeLabelFrame: CGRect { sizeLabel.frame }
    var sizeLabelTextForTesting: String { sizeLabel.stringValue }
    var isSizeLabelHidden: Bool { sizeLabel.isHidden }
    var isMagnifierHidden: Bool { magnifier.isHidden }
    var isSizeHUDHidden: Bool { sizeHUD.isHidden }
    var sizeHUDText: String { sizeHUD.displayText }
    var sizeHUDFrame: CGRect { sizeHUD.frame }
    var borderLayerPath: CGPath? { borderLayer.path }
    var borderStrokeColorForTesting: CGColor? { borderLayer.strokeColor }
    var dimLayerPath: CGPath? { dimLayer.path }
    var annotationClipCornerRadiiForTesting: AdaptiveCornerRadii { annotationView.clipCornerRadii }
    var isEditingTextForTesting: Bool { isEditingText }
    var inlineEditorFrameForTesting: CGRect? { inlineEditor?.frame }
    var inlineEditorFieldForTesting: NSTextField? { inlineEditor }
    var magnifierViewForTesting: PixelMagnifierView { magnifier }
    var isAnnotationCanvasHiddenForTesting: Bool { annotationView.isHidden }
    var annotationCanvasFrameForTesting: CGRect { annotationView.frame }
    var annotationCanvasViewForTesting: AnnotationCanvasView { annotationView }
    var isBorderLayerHiddenForTesting: Bool { borderLayer.isHidden }
    var isHandleLayerHiddenForTesting: Bool { handleLayer.isHidden }

    init(
        snapshot: DisplaySnapshot,
        topInset: CGFloat,
        selectionMode: SnipSelectionMode = .snip,
        initialStyle: AnnotationStyle = AnnotationStyle(),
        initialColorFormat: ColorFormat = .hex,
        previousSelectionRect: CGRect? = nil,
        initialShiftDown: Bool = NSEvent.modifierFlags.contains(.shift)
    ) {
        self.snapshot = snapshot
        self.topInset = topInset
        self.selectionMode = selectionMode
        self.currentStyle = initialStyle
        self.colorFormat = initialColorFormat
        self.previousSelectionRect = previousSelectionRect
        self.isShiftDown = initialShiftDown
        let localBounds = CGRect(origin: .zero, size: snapshot.screenFrame.size)
        self.machine = SelectionStateMachine(bounds: localBounds)
        let cache = MosaicImageCache(baseImage: snapshot.image, knownOpaque: true)
        self.mosaicCache = cache
        self.magnifier = PixelMagnifierView(
            frame: CGRect(origin: .zero, size: PixelMagnifierView.preferredSize),
            selectionMode: selectionMode
        )
        self.annotationView = AnnotationCanvasView(
            frame: .zero,
            screenBounds: localBounds,
            document: annotations,
            mosaicCache: cache,
            backingScale: snapshot.backingScaleFactor
        )
        super.init(frame: localBounds)
        wantsLayer = true
        setUpLayers()
        setUpSubviews()
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        if cheatSheetView != nil {
            let local = convert(point, from: superview)
            return bounds.contains(local) ? self : nil
        }
        return super.hitTest(point)
    }

    // MARK: - Setup

    private var modeAccentColor: NSColor {
        switch selectionMode {
        case .snip: .systemBlue
        case .ocr: .systemTeal
        case .record: .systemRed
        }
    }

    private func setUpLayers() {
        guard let root = layer else { return }
        imageLayer.contents = snapshot.image
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .nearest
        imageLayer.frame = bounds
        imageLayer.zPosition = 0
        root.addSublayer(imageLayer)

        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.45).cgColor
        dimLayer.frame = bounds
        dimLayer.zPosition = 1
        root.addSublayer(dimLayer)

        borderLayer.fillColor = nil
        borderLayer.strokeColor = modeAccentColor.cgColor
        borderLayer.lineWidth = 1.5
        borderLayer.frame = bounds
        borderLayer.zPosition = 2
        borderLayer.isHidden = true
        root.addSublayer(borderLayer)

        handleLayer.fillColor = NSColor.white.cgColor
        handleLayer.strokeColor = modeAccentColor.cgColor
        handleLayer.lineWidth = 1
        handleLayer.frame = bounds
        handleLayer.zPosition = 3
        handleLayer.isHidden = true
        root.addSublayer(handleLayer)

        updateLayerContentsScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerContentsScale()
    }

    private func updateLayerContentsScale() {
        let scale = window?.backingScaleFactor ?? snapshot.backingScaleFactor
        layer?.contentsScale = scale
        imageLayer.contentsScale = scale
        dimLayer.contentsScale = scale
        borderLayer.contentsScale = scale
        handleLayer.contentsScale = scale
        annotationView.backingScale = scale
    }

    private func setUpSubviews() {
        annotationView.layer?.zPosition = 1.5
        annotationView.isHidden = true
        addSubview(annotationView)

        sizeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        sizeLabel.textColor = .white
        sizeLabel.drawsBackground = true
        sizeLabel.backgroundColor = NSColor.black.withAlphaComponent(0.76)
        sizeLabel.wantsLayer = true
        sizeLabel.layer?.cornerRadius = 5
        sizeLabel.layer?.cornerCurve = .continuous
        sizeLabel.layer?.borderWidth = 0.5
        sizeLabel.layer?.borderColor = (selectionMode == .snip
            ? NSColor.white.withAlphaComponent(0.18)
            : modeAccentColor.withAlphaComponent(0.55)).cgColor
        sizeLabel.layer?.masksToBounds = true
        sizeLabel.layer?.zPosition = 10
        sizeLabel.isHidden = true
        addSubview(sizeLabel)

        magnifier.isHidden = true
        magnifier.layer?.zPosition = 20
        addSubview(magnifier)

        sizeHUD.isHidden = true
        sizeHUD.wantsLayer = true
        sizeHUD.layer?.zPosition = 28
        addSubview(sizeHUD)

        toolbar.isHidden = true
        toolbar.wantsLayer = true
        toolbar.layer?.zPosition = 30
        toolbar.onAction = { [weak self] action in self?.handleToolbar(action) }
        toolbar.onToolSelected = { [weak self] tool in self?.selectOrToggleTool(tool) }
        toolbar.onStyleChanged = { [weak self] style in self?.applyStyle(style) }
        toolbar.onSizeChanged = { [weak self] size in self?.handleToolbarSizeChanged(size) }
        toolbar.onSizeEditingStateChanged = { [weak self] editing in self?.handleSliderSizeEditingStateChanged(editing) }
        toolbar.onDelayedSnipDurationChanged = { [weak self] duration in
            self?.onDelayedSnipDurationChanged?(duration)
        }
        toolbar.onDragMoved = { [weak self] topLeft in self?.moveToolbar(toProposedTopLeft: topLeft) }
        toolbar.onDragStateChanged = { [weak self] dragging, point in
            self?.handleToolbarDragStateChanged(isDragging: dragging, at: point)
        }
        toolbar.onResetPosition = { [weak self] in self?.resetToolbarPosition() }
        addSubview(toolbar)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if containsPoint(local, allowClosedEdge: true) {
            lastMousePoint = local
        }
        invalidateCursor()
    }

    /// Forces a fresh cursor application once the non-activating overlay panel is visible and key.
    func invalidateCursor() {
        lastCursorKind = nil
        updateCursor()
    }

    // MARK: - External & Programmatic Control

    /// Releases all snapshot references, mosaic caches, active editors, timers, and callbacks.
    func tearDown() {
        dismissCheatSheet()
        cancelInlineTextEditor()
        sizeHUD.hideImmediately()
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        lastCursorKind = nil
        lastAppliedCursor = nil
        didSetSystemCursor = false
        toolbar.cancelDragging()
        toolbar.onAction = nil
        toolbar.onToolSelected = nil
        toolbar.onStyleChanged = nil
        toolbar.onSizeChanged = nil
        toolbar.onSizeEditingStateChanged = nil
        toolbar.onDelayedSnipDurationChanged = nil
        toolbar.onDragMoved = nil
        toolbar.onDragStateChanged = nil
        toolbar.onResetPosition = nil
        customToolbarTopLeft = nil
        toolbarAnchorPoint = nil
        selectionBeforeMachineDrag = nil
        onSelectionChanged = nil
        onCopyText = nil
        onDelayedSnipDurationChanged = nil
        onColorFormatChanged = nil
        adaptiveCornerRadii = .zero
        lastNotifiedSelectedRect = nil
        pendingShiftColorCycle = false
        bumpAXEpoch(cancelPending: true)
        annotations.clear()
        mosaicCache.clear()
        magnifier.clear()
        annotationView.resetCanvasLayout()
        annotationView.isHidden = true
        annotationView.layer?.contents = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = nil
        dimLayer.path = nil
        borderLayer.path = nil
        borderLayer.isHidden = true
        handleLayer.path = nil
        handleLayer.isHidden = true
        CATransaction.commit()
    }

    /// Resets to hovering (used when the user starts interacting on another screen).
    func resetSelection() {
        dismissCheatSheet()
        cancelInlineTextEditor()
        toolbar.cancelDragging()
        let hadAnnotations = !annotations.items.isEmpty || annotations.draft != nil || hasRenderedAnnotations
        annotations.clear()
        mosaicCache.clear()
        if hadAnnotations {
            annotationView.invalidateActiveRegion()
            hasRenderedAnnotations = false
        }
        syncAnnotationCanvasVisibility()
        bumpAXEpoch(cancelPending: hasInFlightAXQuery)
        activeTool = .select
        activeDrag = .none
        undoCoalescer.resetAll()
        sizeHUD.hideImmediately()
        customToolbarTopLeft = nil
        toolbarAnchorPoint = nil
        selectionBeforeMachineDrag = nil
        lastMousePoint = nil
        lastTier1LocalRect = nil
        lastRefinedLocalRect = nil
        lastRefinedIsOverlayElement = false
        lastAXQueryPoint = nil
        lastSampledPixel = nil
        lastCursorKind = nil
        pendingShiftColorCycle = false
        isSpaceDown = false
        lastSizeLabelText = nil
        renderedSizeLabelRect = nil
        renderedSizeLabelToolbarFrame = nil
        adaptiveCornerRadii = .zero
        annotationView.resetCanvasLayout()
        machine.reset()
        refresh()
    }

    /// Pre-selects a local rect when entering Smart Snip from another workflow (e.g. Recording ready).
    func selectInitialRect(_ localRect: CGRect) {
        let clamped = localRect.standardized.intersection(bounds)
        guard !clamped.isNull, clamped.width >= 2, clamped.height >= 2 else { return }
        bumpAXEpoch(cancelPending: hasInFlightAXQuery)
        onBeginInteraction?()
        machine.select(clamped)
        toolbarAnchorPoint = nil
        customToolbarTopLeft = nil
        lastRefinedLocalRect = nil
        lastRefinedIsOverlayElement = false
        lastAXQueryPoint = nil
        refresh()
    }

    /// Syncs the Delayed Snip countdown badge from a sibling display without re-emitting change events.
    func setDelayedSnipDuration(_ duration: DelayedSnipDuration) {
        toolbar.delayedSnipDuration = duration
    }

    /// Syncs the magnifier color format from a sibling display without re-emitting change events.
    func setColorFormat(_ format: ColorFormat) {
        guard colorFormat != format else { return }
        colorFormat = format
        if !magnifier.isHidden {
            refresh()
        }
    }

    /// Updates live adaptive corner preview radii for the current `.selected` rect,
    /// dropping stale async responses whose `expectedRect` no longer matches.
    func setAdaptiveCornerRadii(_ radii: AdaptiveCornerRadii, forLocalRect expectedRect: CGRect) {
        guard let current = selectedRect, rectsNearlyEqual(current, expectedRect) else { return }
        guard adaptiveCornerRadii != radii else { return }
        adaptiveCornerRadii = radii
        if !isRefreshing {
            refresh()
        }
    }

    // MARK: - Shared Geometry Helpers

    var selectedRect: CGRect? {
        if case let .selected(rect) = machine.state { return rect }
        return nil
    }

    static func unionRect(_ lhs: CGRect?, _ rhs: CGRect?) -> CGRect? {
        switch (lhs, rhs) {
        case let (.some(a), .some(b)): a.union(b)
        case let (.some(a), .none): a
        case let (.none, .some(b)): b
        case (.none, .none): nil
        }
    }

    func rectsNearlyEqual(_ lhs: CGRect?, _ rhs: CGRect?) -> Bool {
        switch (lhs, rhs) {
        case (.none, .none):
            return true
        case let (.some(a), .some(b)):
            return abs(a.minX - b.minX) < 0.25 &&
                   abs(a.minY - b.minY) < 0.25 &&
                   abs(a.width - b.width) < 0.25 &&
                   abs(a.height - b.height) < 0.25
        default:
            return false
        }
    }

    func containsPoint(_ local: CGPoint, allowClosedEdge: Bool) -> Bool {
        if bounds.contains(local) { return true }
        guard allowClosedEdge else { return false }
        return local.x >= bounds.minX && local.x <= bounds.maxX &&
               local.y >= bounds.minY && local.y <= bounds.maxY
    }

    func clampedLocalPoint(_ local: CGPoint) -> CGPoint {
        let maxX = max(bounds.minX, bounds.maxX - 0.001)
        let maxY = max(bounds.minY, bounds.maxY - 0.001)
        return CGPoint(
            x: min(max(local.x, bounds.minX), maxX),
            y: min(max(local.y, bounds.minY), maxY)
        )
    }

    func toGlobal(_ local: CGPoint) -> CGPoint {
        CGPoint(x: local.x + snapshot.screenFrame.minX, y: local.y + snapshot.screenFrame.minY)
    }

    func toLocal(_ global: CGPoint) -> CGPoint {
        CGPoint(x: global.x - snapshot.screenFrame.minX, y: global.y - snapshot.screenFrame.minY)
    }
}
