import AppKit
import CCXAnnotate
import CCXCore
import OSLog
import ScreenCaptureKit

/// Entry point for an interactive snip session (freeze screens -> select -> act).
@MainActor
public final class SnipCoordinator {
    private static let logger = Logger(subsystem: "com.lizhichaox.ccx", category: "SnipCoordinator")

    private var overlay: SnipOverlayController?
    private var scrollController: ScrollCaptureController?
    private var captureTask: Task<Void, Never>?
    private var overlayPrepTask: Task<Void, Never>?
    private var completion: (@MainActor (SnipOutcome) -> Void)?
    private var lastAnnotationStyle = AnnotationStyle()
    private var lastSelectionByDisplay: [CGDirectDisplayID: CGRect] = [:]
    private var isScrollCaptureActive = false

    /// Last magnifier color format chosen by the user (restored across snip sessions).
    public private(set) var lastColorFormat: ColorFormat = .hex
    /// Copies plain text through the host's clipboard policy.
    public var onCopyText: ((String) -> Bool)?
    /// Invoked whenever Scroll Capture starts (`true`) or ends/cancels (`false`).
    public var onScrollCaptureStateChanged: ((Bool) -> Void)?
    /// Invoked whenever the user cycles the Delayed Snip countdown preset from the Snip toolbar.
    public var onDelayedSnipDurationChanged: ((DelayedSnipDuration) -> Void)?
    /// Recheck the host's dialog state after the asynchronous snapshot and before ordering panels.
    public var canPresentOverlay: @MainActor () -> Bool = { true }
    var snapshotTimeout: Duration = .seconds(20)
    internal var overlayForTesting: SnipOverlayController? { overlay }
    internal var presentOverlayPanelsForTesting = true
    internal var scrollCaptureStarterForTesting: ((ScrollCaptureRequest, @escaping @MainActor (SnipOutcome) -> Void) -> Void)?
    internal var sessionCapturerForTesting: (@Sendable () async throws -> ScreenSnapshotEngine.DisplayCaptureSession)?
    internal var overlayPrepRunnerForTesting: (@MainActor (SmartElementDetector) async -> Void)?
    internal var overlayPrepTaskForTesting: Task<Void, Never>? { overlayPrepTask }
    internal var lastSelectionCountForTesting: Int { lastSelectionByDisplay.count }

    /// Whether a snip session is currently capturing or showing its overlay.
    public private(set) var isSessionActive = false

    public init() {}

    /// Freezes all displays and presents the selection overlay.
    ///
    /// `completion` is called exactly once on the main actor. Calling this while a session is
    /// active is ignored.
    public func startSnip(
        mode: SnipSelectionMode = .snip,
        initialSelection: (displayID: CGDirectDisplayID, localRect: CGRect)? = nil,
        completion: @escaping @MainActor (SnipOutcome) -> Void
    ) {
        guard !isSessionActive else { return }
        isSessionActive = true
        self.completion = completion

        // Capture screen geometry once on @MainActor so ScreenSnapshotEngine and SmartElementDetector
        // share identical display frames and primaryScreenHeight, before overlays appear.
        let geometries = ScreenSnapshotEngine.currentScreenGeometries()
        let mouse = NSEvent.mouseLocation
        let preferredDisplayID = Self.preferredDisplayID(
            for: mouse,
            in: geometries,
            initialDisplayID: initialSelection?.displayID
        )
        let detector = SmartElementDetector()
        detector.refreshWindowList(screenFrames: geometries.values.map(\.frame))

        let prepRunner = overlayPrepRunnerForTesting
        let prepTask = Task { @MainActor in
            if let prepRunner {
                await prepRunner(detector)
            } else {
                await detector.prepareOverlayElements()
            }
        }
        overlayPrepTask = prepTask

        let customCapturer = sessionCapturerForTesting
        let timeout = snapshotTimeout
        captureTask = Task { [weak self] in
            defer {
                prepTask.cancel()
                if let self, self.overlayPrepTask == prepTask {
                    self.overlayPrepTask = nil
                }
            }
            do {
                let result: Result<ScreenSnapshotEngine.DisplayCaptureSession, Error>? = await withTimeoutRace(timeout: timeout) {
                    do {
                        if let customCapturer { return .success(try await customCapturer()) }
                        return .success(try await ScreenSnapshotEngine.captureSession(
                            geometries: geometries,
                            includeShareableWindows: mode == .snip,
                            preferredDisplayID: preferredDisplayID
                        ))
                    } catch {
                        return .failure(error)
                    }
                }
                guard !Task.isCancelled else { return }
                guard let result else {
                    self?.finish(.failed(CCXL10n.text("Screen capture timed out. Please try again.", zh: "截屏超时，请重试。")))
                    return
                }
                let session = try result.get()
                // Bound waiting on overlay AX pre-capture so a hung WidgetKit XPC can never stall snip launch.
                let prepCompleted = await Self.awaitTask(prepTask, timeoutNanoseconds: 160_000_000)
                if !prepCompleted {
                    detector.finalizePendingOverlayFallbackIfNeeded()
                }
                guard let self, self.isSessionActive, !Task.isCancelled else { return }
                guard self.canPresentOverlay() else {
                    self.finish(.cancelled)
                    return
                }
                PermissionManager.setScreenRecordingVerified(true)
                self.presentOverlay(
                    snapshots: session.snapshots,
                    detector: detector,
                    shareableWindows: session.shareableWindows,
                    selectionMode: mode,
                    initialSelection: initialSelection
                )
            } catch {
                guard let self, !Task.isCancelled else { return }
                if ScreenSnapshotEngine.isPermissionDeniedError(error) {
                    PermissionManager.setScreenRecordingVerified(false)
                    Self.logger.error("ScreenCaptureKit permission denied")
                    self.finish(.permissionDenied)
                } else {
                    Self.logger.error("Snapshot failed")
                    self.finish(.failed(ScreenSnapshotEngine.userFacingErrorMessage(for: error)))
                }
            }
        }
    }

    /// Resolves the preferred display for `pointerLocation`, preferring strict half-open containment
    /// and falling back to inclusive edges (matching `SnipOverlayController.matchingSnapshotIndex`).
    internal nonisolated static func preferredDisplayID(
        for pointerLocation: CGPoint,
        in geometries: [CGDirectDisplayID: ScreenSnapshotEngine.ScreenGeometry],
        initialDisplayID: CGDirectDisplayID? = nil
    ) -> CGDirectDisplayID? {
        if let initialDisplayID {
            return initialDisplayID
        }
        let ordered = geometries.values.sorted { $0.displayID < $1.displayID }
        guard let index = SnipOverlayController.matchingSnapshotIndex(
            for: pointerLocation,
            in: ordered.map(\.frame)
        ) else {
            return nil
        }
        return ordered[index].displayID
    }

    /// Races an unstructured `Task` against a wall-clock timeout and caller cancellation.
    /// Returns `true` if `task` finished before timeout; otherwise cancels `task` and returns `false` promptly.
    internal nonisolated static func awaitTask(
        _ task: Task<Void, Never>,
        timeoutNanoseconds: UInt64
    ) async -> Bool {
        let completed = await withTimeoutRace(timeout: .nanoseconds(Int64(clamping: timeoutNanoseconds))) {
            await task.value
            return true
        } ?? false
        if !completed {
            task.cancel()
        }
        return completed
    }

    /// Cancels the active session (if any) and reports `.cancelled`.
    public func cancelActiveSnip() {
        guard isSessionActive else { return }
        finish(.cancelled)
    }

    /// Repeating the global Snip shortcut lets the user exit even if a panel lost key focus.
    /// Leave pending snapshots and exports alone so a repeated key cannot interrupt them.
    public func cancelInteractiveCapture() {
        if let overlay, !overlay.isClosed, !overlay.isFinishing {
            cancelActiveSnip()
        } else if let scrollController {
            scrollController.handleGlobalEscapeKeyDown(modifiers: [])
        }
    }

    /// Clears remembered per-display selection bounds so prior regions cannot be recalled.
    public func clearLastSelections() {
        lastSelectionByDisplay.removeAll()
    }

    /// Purges remembered selection regions and shared annotation/GPU caches (e.g., on Clear History).
    public func purgeCachedResources() {
        lastSelectionByDisplay.removeAll()
        releaseRenderingCaches()
    }

    /// Drop rebuildable data on memory pressure without losing the user's last selection.
    public func releaseRenderingCaches() {
        AnnotationItem.clearTextMeasureCache()
        BrushCursorCache.shared.clear()
        MosaicImageCache.clearSharedGPUCaches()
    }

    internal func recordSelectionForTesting(displayID: CGDirectDisplayID, rect: CGRect) {
        lastSelectionByDisplay[displayID] = rect
    }

    private func presentOverlay(
        snapshots: [DisplaySnapshot],
        detector: SmartElementDetector,
        shareableWindows: [CGWindowID: UncheckedSendableBox<SCWindow>],
        selectionMode: SnipSelectionMode,
        initialSelection: (displayID: CGDirectDisplayID, localRect: CGRect)? = nil
    ) {
        captureTask = nil
        let controller = SnipOverlayController(
            snapshots: snapshots,
            detector: detector,
            shareableWindows: shareableWindows,
            selectionMode: selectionMode,
            initialStyle: lastAnnotationStyle,
            initialColorFormat: lastColorFormat,
            previousSelections: lastSelectionByDisplay,
            initialSelection: initialSelection,
            onStyleUpdated: { [weak self] style in
                self?.lastAnnotationStyle = style
            },
            onColorFormatChanged: { [weak self] format in
                self?.lastColorFormat = format
            },
            onDelayedSnipDurationChanged: { [weak self] duration in
                self?.onDelayedSnipDurationChanged?(duration)
            },
            onSelectionCommitted: { [weak self] displayID, rect in
                self?.lastSelectionByDisplay[displayID] = rect
            },
            onRequestScrollCapture: { [weak self] request in
                self?.beginScrollCapture(request)
            },
            onFinish: { [weak self] outcome in
                self?.finish(outcome)
            }
        )
        overlay = controller
        controller.onCopyText = onCopyText
        controller.show(presentPanels: presentOverlayPanelsForTesting)
    }

    internal func beginScrollCaptureForTesting(
        _ request: ScrollCaptureRequest,
        completion: @escaping @MainActor (SnipOutcome) -> Void
    ) {
        guard !isSessionActive else { return }
        isSessionActive = true
        self.completion = completion
        beginScrollCapture(request)
    }

    private func setScrollCaptureActive(_ active: Bool) {
        guard isScrollCaptureActive != active else { return }
        isScrollCaptureActive = active
        onScrollCaptureStateChanged?(active)
    }

    private func beginScrollCapture(_ request: ScrollCaptureRequest) {
        guard isSessionActive else { return }
        overlay = nil
        setScrollCaptureActive(true)
        if let starter = scrollCaptureStarterForTesting {
            starter(request) { [weak self] outcome in
                self?.finish(outcome)
            }
            return
        }
        let controller = ScrollCaptureController(request: request) { [weak self] outcome in
            self?.finish(outcome)
        }
        scrollController = controller
        controller.start()
    }

    private func finish(_ outcome: SnipOutcome) {
        guard isSessionActive else { return }
        isSessionActive = false
        captureTask?.cancel()
        captureTask = nil
        overlayPrepTask?.cancel()
        overlayPrepTask = nil
        overlay?.close()
        overlay = nil
        scrollController?.cancel()
        scrollController = nil
        setScrollCaptureActive(false)
        let completion = self.completion
        self.completion = nil
        completion?(outcome)
    }
}
