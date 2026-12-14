import AppKit
import CCXAnnotate
import CCXCore
import os
import ScreenCaptureKit

/// Borderless, non-activating overlay panel that can still become key for keyboard shortcuts.
final class SnipOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Owns one `SnipOverlayPanel` per display for the duration of a snip session.
@MainActor
final class SnipOverlayController {
    static let silhouetteCommitTimeoutNanoseconds: UInt64 = 120_000_000
    static let maxCachedSilhouettes = 8
    static let maxCachedSilhouetteBytes = 64 * 1024 * 1024

    private struct ObserverBox: Sendable {
        let center: UncheckedSendableBox<NotificationCenter>
        let token: UncheckedSendableBox<NSObjectProtocol>
    }

    private struct TeardownState: Sendable {
        var screenParametersObserver: ObserverBox?
        var finishTask: Task<Void, Never>?
        var previewUpdateTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        var silhouetteTasks: [CGWindowID: Task<CapturedWindowSilhouette?, Never>] = [:]
        var panels: [UncheckedSendableBox<SnipOverlayPanel>] = []
        var views: [UncheckedSendableBox<SnipOverlayView>] = []
        var detector: UncheckedSendableBox<SmartElementDetector>?

        mutating func takeAll() -> TeardownState {
            let current = self
            self = TeardownState()
            return current
        }
    }

    internal enum DiscardAnnotationsDestination: Equatable, Sendable {
        case scroll
        case record
        case delayedSnip
    }

    var snapshots: [DisplaySnapshot]
    let detector: SmartElementDetector
    var shareableWindows: [CGWindowID: UncheckedSendableBox<SCWindow>]
    let silhouetteProvider: (@Sendable (CGWindowID, CGFloat) async -> CapturedWindowSilhouette?)?
    let selectionMode: SnipSelectionMode
    private let initialStyle: AnnotationStyle
    private let initialColorFormat: ColorFormat
    private let previousSelections: [CGDirectDisplayID: CGRect]
    private let initialSelection: (displayID: CGDirectDisplayID, localRect: CGRect)?
    private let notificationCenter: NotificationCenter
    private let onStyleUpdated: ((AnnotationStyle) -> Void)?
    private let onColorFormatChanged: ((ColorFormat) -> Void)?
    var onCopyText: ((String) -> Bool)?
    private let onDelayedSnipDurationChanged: ((DelayedSnipDuration) -> Void)?
    let onSelectionCommitted: ((CGDirectDisplayID, CGRect) -> Void)?
    private let onRequestScrollCapture: ((ScrollCaptureRequest) -> Void)?
    let onFinish: (SnipOutcome) -> Void
    private let teardownState = OSAllocatedUnfairLock<TeardownState>(initialState: TeardownState())
    private let teardownBag = TeardownBag()
    var resolvedSilhouettes: [CGWindowID: CapturedWindowSilhouette?] = [:]
    var resolvedSilhouetteBytes: [CGWindowID: Int] = [:]
    var totalCachedSilhouetteBytes = 0
    var resolvedSilhouetteOrder: [CGWindowID] = []
    var isFinishing = false
    private(set) var isDiscardConfirmationInFlight = false
    var isClosed = false
    internal var confirmDiscardAnnotationsHandler: ((DiscardAnnotationsDestination, Int) -> Bool)?
    internal var cursorResetHandlerForTesting: (@MainActor @Sendable () -> Void)?
    internal var viewsForTesting: [SnipOverlayView] { views }

    var panels: [SnipOverlayPanel] {
        get { teardownState.withLock { $0.panels.map(\.value) } }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.panels = boxed }
        }
    }

    private var views: [SnipOverlayView] {
        get { teardownState.withLock { $0.views.map(\.value) } }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.views = boxed }
        }
    }

    var silhouetteTasks: [CGWindowID: Task<CapturedWindowSilhouette?, Never>] {
        get { teardownState.withLock { $0.silhouetteTasks } }
        set { teardownState.withLock { $0.silhouetteTasks = newValue } }
    }

    var previewUpdateTasks: [ObjectIdentifier: Task<Void, Never>] {
        get { teardownState.withLock { $0.previewUpdateTasks } }
        set { teardownState.withLock { $0.previewUpdateTasks = newValue } }
    }

    var finishTask: Task<Void, Never>? {
        get { teardownState.withLock { $0.finishTask } }
        set { teardownState.withLock { $0.finishTask = newValue } }
    }

    init(
        snapshots: [DisplaySnapshot],
        detector: SmartElementDetector,
        shareableWindows: [CGWindowID: UncheckedSendableBox<SCWindow>] = [:],
        silhouetteProvider: (@Sendable (CGWindowID, CGFloat) async -> CapturedWindowSilhouette?)? = nil,
        selectionMode: SnipSelectionMode = .snip,
        initialStyle: AnnotationStyle = AnnotationStyle(),
        initialColorFormat: ColorFormat = .hex,
        previousSelections: [CGDirectDisplayID: CGRect] = [:],
        initialSelection: (displayID: CGDirectDisplayID, localRect: CGRect)? = nil,
        notificationCenter: NotificationCenter = .default,
        onStyleUpdated: ((AnnotationStyle) -> Void)? = nil,
        onColorFormatChanged: ((ColorFormat) -> Void)? = nil,
        onDelayedSnipDurationChanged: ((DelayedSnipDuration) -> Void)? = nil,
        onSelectionCommitted: ((CGDirectDisplayID, CGRect) -> Void)? = nil,
        onRequestScrollCapture: ((ScrollCaptureRequest) -> Void)? = nil,
        onFinish: @escaping (SnipOutcome) -> Void
    ) {
        self.snapshots = snapshots
        self.detector = detector
        self.shareableWindows = shareableWindows
        self.silhouetteProvider = silhouetteProvider
        self.selectionMode = selectionMode
        self.initialStyle = initialStyle
        self.initialColorFormat = initialColorFormat
        self.previousSelections = previousSelections
        self.initialSelection = initialSelection
        self.notificationCenter = notificationCenter
        self.onStyleUpdated = onStyleUpdated
        self.onColorFormatChanged = onColorFormatChanged
        self.onDelayedSnipDurationChanged = onDelayedSnipDurationChanged
        self.onSelectionCommitted = onSelectionCommitted
        self.onRequestScrollCapture = onRequestScrollCapture
        self.onFinish = onFinish
        let detectorBox = UncheckedSendableBox(detector)
        teardownState.withLock { $0.detector = detectorBox }
        let stateLock = self.teardownState
        teardownBag.register {
            Self.drainTeardownState(stateLock, cursorReset: nil)
        }
    }

    deinit {
        teardownBag.drain()
    }

    func show(presentPanels: Bool = true) {
        let screensByID = Dictionary(
            NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, NSScreen)? in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return nil
                }
                return (CGDirectDisplayID(number.uint32Value), screen)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let mouse = NSEvent.mouseLocation
        let activeIndex = Self.matchingSnapshotIndex(for: mouse, in: snapshots.map(\.screenFrame))
        var keyPanel: SnipOverlayPanel?

        var initialSelectionIndex: Int?
        if let initialSelection, selectionMode == .snip {
            initialSelectionIndex = snapshots.firstIndex(where: { $0.displayID == initialSelection.displayID })
        }
        let targetKeyIndex = initialSelectionIndex ?? activeIndex

        for (index, snapshot) in snapshots.enumerated() {
            let screen = screensByID[snapshot.displayID]
            let topInset = screen?.safeAreaInsets.top ?? 0
            let panel = SnipOverlayPanel(
                contentRect: snapshot.screenFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            Self.configurePanel(panel, frame: snapshot.screenFrame)

            let view = SnipOverlayView(
                snapshot: snapshot,
                topInset: topInset,
                selectionMode: selectionMode,
                initialStyle: initialStyle,
                initialColorFormat: initialColorFormat,
                previousSelectionRect: previousSelections[snapshot.displayID]
            )
            view.onCopyText = onCopyText
            wireViewCallbacks(view)
            panel.contentView = view
            panel.initialFirstResponder = view
            panel.makeFirstResponder(view)
            panels.append(panel)
            views.append(view)
            if index == targetKeyIndex { keyPanel = panel }
        }

        if let initialSelection, let selectedIndex = initialSelectionIndex {
            views[selectedIndex].selectInitialRect(initialSelection.localRect)
            for (index, view) in views.enumerated() where index != selectedIndex {
                view.clearHover()
            }
        } else {
            for (index, view) in views.enumerated() {
                view.primeWithMouseLocation(mouse, allowClosedEdge: index == activeIndex)
            }
        }
        if presentPanels {
            for panel in panels { panel.orderFrontRegardless() }
            let key = keyPanel ?? panels.first
            key?.makeKeyAndOrderFront(nil)
            if let key, let view = key.contentView {
                key.makeFirstResponder(view)
                (view as? SnipOverlayView)?.invalidateCursor()
            }
        }

        installScreenParametersObserver()
    }

    internal func installScreenParametersObserver() {
        removeScreenParametersObserver()
        let observer = notificationCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenParametersChanged()
            }
        }
        let box = ObserverBox(
            center: UncheckedSendableBox(notificationCenter),
            token: UncheckedSendableBox(observer)
        )
        teardownState.withLock { $0.screenParametersObserver = box }
    }

    private nonisolated func removeScreenParametersObserver() {
        let existing = teardownState.withLock { state -> ObserverBox? in
            let current = state.screenParametersObserver
            state.screenParametersObserver = nil
            return current
        }
        if let existing {
            existing.center.value.removeObserver(existing.token.value)
        }
    }

    private func wireViewCallbacks(_ view: SnipOverlayView) {
        view.hoverTargetProvider = { [weak self] global in
            self?.detector.hoverLookup(at: global) ?? (nil, false)
        }
        view.hoverRectProvider = { [weak self] global in self?.detector.windowRect(at: global) }
        view.shouldQueryElementRect = { [weak self] global in
            self?.detector.shouldRequestElementRect(at: global) ?? false
        }
        view.elementRectRequester = { [weak self, weak view] global in
            guard let self, let view else { return }
            let epoch = view.axEpoch
            // Capture `view` weakly inside the AX completion so closing the overlay mid-IPC can
            // never retain or deallocate `SnipOverlayView` (and its snapshot) on AXQueryWorker's queue.
            self.detector.requestElementRect(at: global) { [weak view] rect, point, isOverlay in
                view?.applyRefinedElementRect(
                    rect,
                    forGlobalPoint: point,
                    isOverlayElement: isOverlay,
                    epoch: epoch
                )
            }
        }
        view.cancelElementRectRequests = { [weak self] in
            self?.detector.cancelPendingRequests()
        }
        view.onStyleUpdated = { [weak self] style in
            self?.onStyleUpdated?(style)
        }
        view.onColorFormatChanged = { [weak self, weak view] format in
            guard let self, let view else { return }
            for other in self.views where other !== view {
                other.setColorFormat(format)
            }
            self.onColorFormatChanged?(format)
        }
        view.onDelayedSnipDurationChanged = { [weak self, weak view] duration in
            guard let self, let view else { return }
            for other in self.views where other !== view {
                other.setDelayedSnipDuration(duration)
            }
            self.onDelayedSnipDurationChanged?(duration)
        }
        view.onHoverActive = { [weak self, weak view] in
            guard let self, let view else { return }
            for other in self.views where other !== view && other.machine.isHovering && other.hasActiveHoverState {
                other.clearHover()
            }
        }
        view.hasSiblingSelection = { [weak self, weak view] in
            guard let self, let view else { return false }
            return self.views.contains { $0 !== view && !$0.machine.isHovering }
        }
        view.onBeginInteraction = { [weak self, weak view] in
            guard let self, let view else { return }
            for other in self.views where other !== view { other.resetSelection() }
        }
        view.shouldBecomeKeyOnHover = { [weak self] in
            guard let self else { return true }
            return !self.isDiscardConfirmationInFlight && !self.views.contains { !$0.machine.isHovering }
        }
        view.onSelectionChanged = { [weak self, weak view] localRect in
            guard let self, let view else { return }
            self.handleSelectionChanged(localRect, on: view)
        }
        view.onFinish = { [weak self, weak view] action in
            guard let self, let view else { return }
            self.finish(action, from: view)
        }
    }

    private func handleScreenParametersChanged() {
        guard !isClosed, !isFinishing else { return }
        close()
        onFinish(.cancelled)
    }

    /// Finds the display index containing `globalPoint`, preferring strict half-open containment
    /// and falling back to inclusive edges so top Menu Bar / right-edge points still match.
    nonisolated static func matchingSnapshotIndex(for globalPoint: CGPoint, in frames: [CGRect]) -> Int? {
        if let strict = frames.firstIndex(where: { $0.contains(globalPoint) }) {
            return strict
        }
        return frames.firstIndex { frame in
            globalPoint.x >= frame.minX && globalPoint.x <= frame.maxX &&
            globalPoint.y >= frame.minY && globalPoint.y <= frame.maxY
        }
    }

    static func configurePanel(_ panel: SnipOverlayPanel, frame: CGRect) {
        // Setting `isFloatingPanel` resets `level` to `.floating`, so assign `.screenSaver` afterward.
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.becomesKeyOnlyIfNeeded = false
        panel.worksWhenModal = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = true
        panel.backgroundColor = .black
        panel.hasShadow = false
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.animationBehavior = .none
        panel.setFrame(frame, display: false)
    }

    /// Wires a view directly to this controller without ordering screen-covering panels on screen.
    internal func attachViewForTesting(_ view: SnipOverlayView) {
        wireViewCallbacks(view)
        views.append(view)
    }

    /// Tears down all panels without reporting an outcome.
    func close() {
        isClosed = true
        isFinishing = true
        resolvedSilhouettes.removeAll()
        resolvedSilhouetteBytes.removeAll()
        totalCachedSilhouetteBytes = 0
        resolvedSilhouetteOrder.removeAll()
        shareableWindows.removeAll()
        snapshots.removeAll()
        confirmDiscardAnnotationsHandler = nil

        let resetCursor: @MainActor @Sendable () -> Void = cursorResetHandlerForTesting ?? { NSCursor.arrow.set() }
        Self.drainTeardownState(teardownState, cursorReset: resetCursor, clearGPUCaches: false)
        teardownBag.drain()
        MosaicImageCache.clearSharedGPUCaches()
    }

    private nonisolated static func drainTeardownState(
        _ lock: OSAllocatedUnfairLock<TeardownState>,
        cursorReset: (@MainActor @Sendable () -> Void)?,
        clearGPUCaches: Bool = true
    ) {
        let state = lock.withLock { $0.takeAll() }
        state.finishTask?.cancel()
        for task in state.previewUpdateTasks.values { task.cancel() }
        for task in state.silhouetteTasks.values { task.cancel() }
        if let observer = state.screenParametersObserver {
            observer.center.value.removeObserver(observer.token.value)
        }

        let hasMainResources = state.detector != nil || !state.views.isEmpty || !state.panels.isEmpty
        guard hasMainResources else { return }

        let cleanupMain: @Sendable () -> Void = {
            MainActor.assumeIsolated {
                state.detector?.value.cancelPendingRequests()
                let shouldRestoreCursor = state.views.contains {
                    let view = $0.value
                    return view.didSetSystemCursor && view.lastAppliedCursor !== NSCursor.arrow
                }
                for boxedView in state.views {
                    let view = boxedView.value
                    view.tearDown()
                    view.onFinish = nil
                    view.onSelectionChanged = nil
                    view.onBeginInteraction = nil
                    view.onHoverActive = nil
                    view.hasSiblingSelection = nil
                    view.shouldBecomeKeyOnHover = nil
                    view.hoverTargetProvider = nil
                    view.hoverRectProvider = nil
                    view.shouldQueryElementRect = nil
                    view.elementRectRequester = nil
                    view.cancelElementRectRequests = nil
                    view.onStyleUpdated = nil
                    view.onColorFormatChanged = nil
                    view.onDelayedSnipDurationChanged = nil
                }
                if shouldRestoreCursor {
                    if let cursorReset {
                        cursorReset()
                    } else {
                        NSCursor.arrow.set()
                    }
                }
                for boxedPanel in state.panels {
                    let panel = boxedPanel.value
                    if let sheet = panel.attachedSheet {
                        panel.endSheet(sheet, returnCode: .cancel)
                    }
                    panel.makeFirstResponder(nil)
                    panel.orderOut(nil)
                    panel.contentView = nil
                    panel.close()
                }
                if clearGPUCaches && !state.views.isEmpty {
                    MosaicImageCache.clearSharedGPUCaches()
                }
            }
        }
        if Thread.isMainThread {
            cleanupMain()
        } else {
            DispatchQueue.main.async(execute: cleanupMain)
        }
    }

    // MARK: - Action Dispatch

    private func finish(_ action: OverlayAction, from view: SnipOverlayView) {
        guard !isClosed, !isFinishing, !isDiscardConfirmationInFlight else { return }

        let destination: DiscardAnnotationsDestination? = switch action {
        case .scroll: .scroll
        case .record: .record
        case .delayedSnip: .delayedSnip
        default: nil
        }
        if let destination, !view.annotations.items.isEmpty {
            confirmDiscardAnnotations(for: destination, action: action, from: view)
        } else {
            complete(action, from: view)
        }
    }

    private func complete(_ action: OverlayAction, from view: SnipOverlayView) {
        let renderError = CCXL10n.text("Could not render selected region", zh: "无法渲染选区图像")

        switch action {
        case let .pin(rect):
            finishImageExport(rect: rect, from: view, renderError: renderError, buildOutcome: SnipOutcome.pin)
        case let .copy(rect):
            finishImageExport(rect: rect, from: view, renderError: renderError, buildOutcome: SnipOutcome.copy)
        case let .save(rect):
            finishImageExport(rect: rect, from: view, renderError: renderError, buildOutcome: SnipOutcome.save)
        case let .quickSave(rect):
            finishImageExport(rect: rect, from: view, renderError: renderError, buildOutcome: SnipOutcome.quickSave)
        case let .scroll(rect):
            let initialResult = Self.makeResult(localRect: rect, snapshot: view.snapshot, detachFromSnapshot: true)
            if initialResult != nil {
                onSelectionCommitted?(view.snapshot.displayID, rect)
            }
            close()
            if let initialResult, let onRequestScrollCapture {
                let request = ScrollCaptureRequest(
                    displayID: view.snapshot.displayID,
                    displayFrame: view.snapshot.screenFrame,
                    localRect: rect,
                    screenRect: initialResult.screenRect,
                    scale: initialResult.scale,
                    initialImage: initialResult.image
                )
                onRequestScrollCapture(request)
            } else {
                onFinish(.failed(renderError))
            }
        case let .ocr(rect):
            let result = Self.makeResult(
                localRect: rect,
                snapshot: view.snapshot,
                document: view.annotations,
                mosaicCache: view.mosaicCache
            )
            if result != nil {
                onSelectionCommitted?(view.snapshot.displayID, rect)
            }
            let outcome = result.map(SnipOutcome.ocr) ?? .failed(renderError)
            close()
            onFinish(outcome)
        case let .record(rect):
            let standardized = rect.standardized
            let localBounds = CGRect(origin: .zero, size: view.snapshot.screenFrame.size)
            let clipped = standardized.intersection(localBounds)
            let effectiveLocal = (!clipped.isNull && clipped.width >= 1 && clipped.height >= 1) ? clipped : standardized
            let scale = view.snapshot.screenFrame.width > 0
                ? CGFloat(view.snapshot.image.width) / view.snapshot.screenFrame.width
                : view.snapshot.backingScaleFactor
            let screenRect = effectiveLocal.offsetBy(dx: view.snapshot.screenFrame.minX, dy: view.snapshot.screenFrame.minY)
            onSelectionCommitted?(view.snapshot.displayID, effectiveLocal)
            close()
            onFinish(.record(RecordRegionRequest(
                displayID: view.snapshot.displayID,
                displayFrame: view.snapshot.screenFrame,
                localRect: effectiveLocal,
                screenRect: screenRect,
                scale: scale
            )))
        case let .delayedSnip(rect, duration):
            let standardized = rect.standardized
            let localBounds = CGRect(origin: .zero, size: view.snapshot.screenFrame.size)
            let clipped = standardized.intersection(localBounds)
            let effectiveLocal = (!clipped.isNull && clipped.width >= 1 && clipped.height >= 1) ? clipped : standardized
            onSelectionCommitted?(view.snapshot.displayID, effectiveLocal)
            close()
            onFinish(.delayedSnip(DelayedSnipRegionRequest(
                displayID: view.snapshot.displayID,
                localRect: effectiveLocal,
                duration: duration
            )))
        case let .copyColor(sample, format):
            close()
            onFinish(.copiedColor(sample, format))
        case .cancel:
            close()
            onFinish(.cancelled)
        }
    }

    private func confirmDiscardAnnotations(
        for destination: DiscardAnnotationsDestination,
        action: OverlayAction,
        from view: SnipOverlayView
    ) {
        if let handler = confirmDiscardAnnotationsHandler {
            isDiscardConfirmationInFlight = true
            let confirmed = handler(destination, view.annotations.items.count)
            isDiscardConfirmationInFlight = false
            if confirmed, !isClosed, !isFinishing { complete(action, from: view) }
            return
        }
        guard let parent = view.window else { return }
        isDiscardConfirmationInFlight = true

        // A sheet blocks its parent only. Hide the other displays' overlays so a click there
        // cannot reset the selection or steal keyboard focus while the user is deciding.
        let siblings = panels.filter { $0 !== parent && $0.isVisible }
        for panel in siblings { panel.orderOut(nil) }

        let previousApp = NSWorkspace.shared.frontmostApplication
        NSApp.activate()
        let alert = Self.makeDiscardAnnotationsAlert(for: destination)
        alert.beginSheetModal(for: parent) { [weak self, weak view] response in
            if let previousApp, previousApp.processIdentifier != ProcessInfo.processInfo.processIdentifier,
               NSApp.isActive, !previousApp.isTerminated {
                previousApp.activate()
            }
            guard let self, let view, !self.isClosed, !self.isFinishing else { return }
            self.isDiscardConfirmationInFlight = false
            if response == .alertSecondButtonReturn {
                self.complete(action, from: view)
            } else {
                for panel in siblings { panel.orderFrontRegardless() }
                view.window?.makeKeyAndOrderFront(nil)
                view.window?.makeFirstResponder(view)
                view.invalidateCursor()
            }
        }
    }

    internal static func makeDiscardAnnotationsAlert(for destination: DiscardAnnotationsDestination) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch destination {
        case .scroll:
            alert.messageText = CCXL10n.text(
                "Discard Annotations for Scroll Capture?",
                zh: "进入长截屏并丢弃标注？"
            )
            alert.informativeText = CCXL10n.text(
                "Scroll Capture stitches live scrolling frames without existing overlay annotations.",
                zh: "长截屏会拼接实时滚动画面，当前选区上的标注将被丢弃。"
            )
        case .record:
            alert.messageText = CCXL10n.text(
                "Discard Annotations for Screen Recording?",
                zh: "进入录屏并丢弃标注？"
            )
            alert.informativeText = CCXL10n.text(
                "Switching to Screen Recording starts a live recording of this region without existing overlay annotations.",
                zh: "切换到录屏会开始录制当前区域的实时画面，当前选区上的标注将被丢弃。"
            )
        case .delayedSnip:
            alert.messageText = CCXL10n.text(
                "Discard Annotations for Delayed Snip?",
                zh: "进入延时截屏并丢弃标注？"
            )
            alert.informativeText = CCXL10n.text(
                "Delayed Snip captures a fresh frame after the countdown without existing overlay annotations.",
                zh: "延时截屏会在倒计时结束后重新截取当前区域，当前选区上的标注将被丢弃。"
            )
        }
        let cancelButton = alert.addButton(withTitle: CCXL10n.text("Cancel", zh: "取消"))
        cancelButton.keyEquivalent = "\u{1b}"
        let continueButton = alert.addButton(withTitle: CCXL10n.text("Continue", zh: "继续"))
        continueButton.hasDestructiveAction = true
        alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        return alert
    }
}
