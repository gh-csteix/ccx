import AppKit
import CCXCore
import os
import OSLog

/// Region and initial snapshot handed from `SnipOverlayController` to begin a scroll capture.
public struct ScrollCaptureRequest: Sendable {
    public let displayID: CGDirectDisplayID
    public let displayFrame: CGRect
    public let localRect: CGRect
    public let screenRect: CGRect
    public let scale: CGFloat
    public let initialImage: CGImage

    public init(
        displayID: CGDirectDisplayID,
        displayFrame: CGRect,
        localRect: CGRect,
        screenRect: CGRect,
        scale: CGFloat,
        initialImage: CGImage
    ) {
        self.displayID = displayID
        self.displayFrame = displayFrame
        self.localRect = localRect
        self.screenRect = screenRect
        self.scale = scale
        self.initialImage = initialImage
    }
}

/// Manages the live scrolling screenshot session: click-through border frame, Liquid Glass HUD,
/// optional side preview strip, `SCStream` stitching engine, and optional Auto-Scroll.
@MainActor
final class ScrollCaptureController {
    private static let logger = Logger(subsystem: "com.lizhichaox.ccx", category: "ScrollCaptureController")

    /// Holds every resource touched by `deinit` inside an `OSAllocatedUnfairLock` so
    /// `ScrollCaptureController` tears down cleanly on macOS 15+ without unsafe actor escapes.
    private struct TeardownState: Sendable {
        var borderPanel: UncheckedSendableBox<ScrollCaptureFramePanel>?
        var hudPanel: UncheckedSendableBox<ScrollCaptureHUDPanel>?
        var previewPanel: UncheckedSendableBox<ScrollCapturePreviewPanel>?
        var engine: UncheckedSendableBox<ScrollCaptureEngine>?
        var autoScroll: UncheckedSendableBox<AutoScrollDriver>?
        var startTask: Task<Void, Never>?
        var finishTask: Task<Void, Never>?
        var globalKeyMonitor: UncheckedSendableBox<Any>?
        var localKeyMonitor: UncheckedSendableBox<Any>?
        var screenParametersObserver: UncheckedSendableBox<NSObjectProtocol>?
        var notificationCenter: UncheckedSendableBox<NotificationCenter>?

        var hasMainThreadResources: Bool {
            globalKeyMonitor != nil
                || localKeyMonitor != nil
                || screenParametersObserver != nil
                || engine != nil
                || autoScroll != nil
                || borderPanel != nil
                || hudPanel != nil
                || previewPanel != nil
        }

        mutating func takeAll() -> TeardownState {
            let snapshot = self
            self = TeardownState()
            return snapshot
        }
    }

    private enum FinishKind {
        case pin, copy, save, quickSave, ocr
    }

    private enum ScrollStatus: Equatable {
        case scrollDown
        case stitching
        case finalizing
        case scrollSlower
        case starting
        case autoScrolling
        case reachedBottom
        case maxHeight
        case needsAccessibility

        var displayText: String {
            switch self {
            case .scrollDown: CCXL10n.text("Scroll down", zh: "向下滚动")
            case .stitching: CCXL10n.text("Stitching", zh: "拼接中")
            case .finalizing: CCXL10n.text("Stitching…", zh: "正在拼接…")
            case .scrollSlower: CCXL10n.text("Scroll slower", zh: "请放慢滚动")
            case .starting: CCXL10n.text("Starting...", zh: "正在启动…")
            case .autoScrolling: CCXL10n.text("Auto-scrolling", zh: "滚动中…")
            case .reachedBottom: CCXL10n.text("Reached bottom", zh: "已到底部")
            case .maxHeight: CCXL10n.text("Max height", zh: "已达最大高度")
            case .needsAccessibility: CCXL10n.text("Needs Accessibility", zh: "需要辅助功能")
            }
        }
    }

    private let request: ScrollCaptureRequest
    private let onFinish: (SnipOutcome) -> Void
    private let engine: ScrollCaptureEngine
    private let autoScroll: AutoScrollDriver
    private let notificationCenter: NotificationCenter
    private let openAccessibilitySettings: @MainActor () -> Void
    private let engineStarterForTesting: ((Set<CGWindowID>) async throws -> Void)?
    private let engineFinisherForTesting: (() async -> CGImage?)?
    private let teardownState = OSAllocatedUnfairLock<TeardownState>(initialState: TeardownState())

    private var isFinishing = false
    private var isClosed = false
    private var isStreamReady = false
    private var pendingAutoScrollStart = false
    private var reachedHeightLimit = false
    private var initialPixelHeight: Int
    private var status: ScrollStatus = .scrollDown

    // MARK: - Lock-Backed Teardown Resource Accessors

    private var borderPanel: ScrollCaptureFramePanel? {
        get { teardownState.withLock { $0.borderPanel }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.borderPanel = boxed }
        }
    }

    private var hudPanel: ScrollCaptureHUDPanel? {
        get { teardownState.withLock { $0.hudPanel }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.hudPanel = boxed }
        }
    }

    private var previewPanel: ScrollCapturePreviewPanel? {
        get { teardownState.withLock { $0.previewPanel }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.previewPanel = boxed }
        }
    }

    private var startTask: Task<Void, Never>? {
        get { teardownState.withLock { $0.startTask } }
        set { teardownState.withLock { $0.startTask = newValue } }
    }

    private var finishTask: Task<Void, Never>? {
        get { teardownState.withLock { $0.finishTask } }
        set { teardownState.withLock { $0.finishTask = newValue } }
    }

    private var globalKeyMonitor: Any? {
        get { teardownState.withLock { $0.globalKeyMonitor }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.globalKeyMonitor = boxed }
        }
    }

    private var localKeyMonitor: Any? {
        get { teardownState.withLock { $0.localKeyMonitor }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.localKeyMonitor = boxed }
        }
    }

    private var screenParametersObserver: NSObjectProtocol? {
        get { teardownState.withLock { $0.screenParametersObserver }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.screenParametersObserver = boxed }
        }
    }

    // MARK: - Testing Inspection Accessors

    internal var borderPanelForTesting: NSPanel? { borderPanel }
    internal var hudPanelForTesting: ScrollCaptureHUDPanel? { hudPanel }
    internal var previewPanelForTesting: NSPanel? { previewPanel }
    internal var startTaskForTesting: Task<Void, Never>? { startTask }
    internal var engineForTesting: ScrollCaptureEngine { engine }
    internal var autoScrollForTesting: AutoScrollDriver { autoScroll }
    internal var hasGlobalKeyMonitorForTesting: Bool { teardownState.withLock { $0.globalKeyMonitor != nil } }
    internal var hasLocalKeyMonitorForTesting: Bool { teardownState.withLock { $0.localKeyMonitor != nil } }

    init(
        request: ScrollCaptureRequest,
        notificationCenter: NotificationCenter = .default,
        autoScroll: AutoScrollDriver = AutoScrollDriver(),
        openAccessibilitySettings: @escaping @MainActor () -> Void = { PermissionManager.openAccessibilitySettings() },
        engineStarterForTesting: ((Set<CGWindowID>) async throws -> Void)? = nil,
        engineFinisherForTesting: (() async -> CGImage?)? = nil,
        onFinish: @escaping (SnipOutcome) -> Void
    ) {
        self.request = request
        self.onFinish = onFinish
        self.notificationCenter = notificationCenter
        self.autoScroll = autoScroll
        self.openAccessibilitySettings = openAccessibilitySettings
        self.engineStarterForTesting = engineStarterForTesting
        self.engineFinisherForTesting = engineFinisherForTesting
        self.initialPixelHeight = max(1, request.initialImage.height)
        self.engine = ScrollCaptureEngine(request: request, fallbackInitialImage: request.initialImage)

        let engineBox = UncheckedSendableBox(engine)
        let autoScrollBox = UncheckedSendableBox(autoScroll)
        let centerBox = UncheckedSendableBox(notificationCenter)
        teardownState.withLock { state in
            state.engine = engineBox
            state.autoScroll = autoScrollBox
            state.notificationCenter = centerBox
        }
    }

    deinit {
        let state = teardownState.withLock { $0.takeAll() }
        state.startTask?.cancel()
        state.finishTask?.cancel()
        guard state.hasMainThreadResources else { return }
        let cleanupMain: @Sendable () -> Void = {
            MainActor.assumeIsolated {
                if let monitor = state.globalKeyMonitor {
                    NSEvent.removeMonitor(monitor.value)
                }
                if let monitor = state.localKeyMonitor {
                    NSEvent.removeMonitor(monitor.value)
                }
                if let observer = state.screenParametersObserver {
                    let center = state.notificationCenter?.value ?? .default
                    center.removeObserver(observer.value)
                }
                if let driver = state.autoScroll?.value {
                    driver.stop()
                    driver.onStateChanged = nil
                    driver.onReachedBottom = nil
                    driver.onAccessibilityRequired = nil
                }
                state.engine?.value.cancel()
                Self.closePanels(
                    borderPanel: state.borderPanel?.value,
                    hudPanel: state.hudPanel?.value,
                    previewPanel: state.previewPanel?.value
                )
            }
        }
        if Thread.isMainThread {
            cleanupMain()
        } else {
            DispatchQueue.main.async(execute: cleanupMain)
        }
    }

    func start(presentPanels: Bool = true) {
        let visibleFrame = Self.visibleFrame(for: request.displayID, captureRect: request.screenRect)
        let border = ScrollCaptureFramePanel(captureRect: request.screenRect)
        let hud = ScrollCaptureHUDPanel(captureRect: request.screenRect, visibleFrame: visibleFrame)
        let preview = ScrollCapturePreviewPanel.makeIfRoom(
            captureRect: request.screenRect,
            visibleFrame: visibleFrame,
            scale: request.scale
        )

        hud.onToggleAutoScroll = { [weak self] in self?.toggleAutoScroll() }
        hud.onOCR = { [weak self] in self?.finish(kind: .ocr) }
        hud.onPin = { [weak self] in self?.finish(kind: .pin) }
        hud.onCopy = { [weak self] in self?.finish(kind: .copy) }
        hud.onSave = { [weak self] in self?.finish(kind: .save) }
        hud.onCancel = { [weak self] in self?.cancel() }

        self.borderPanel = border
        self.hudPanel = hud
        self.previewPanel = preview
        self.engine.setGeneratesPreview(preview != nil)

        if presentPanels {
            border.orderFrontRegardless()
            preview?.orderFrontRegardless()
            // Keep keyboard focus in the target document so immediate Down Arrow / Page Down / Space
            // scrolling works without stealing focus until the user explicitly interacts with the HUD.
            hud.orderFrontRegardless()
        }

        hud.updateMetrics(
            width: request.initialImage.width,
            height: request.initialImage.height,
            status: status.displayText,
            accent: .active,
            isAutoScrolling: false
        )
        preview?.update(image: request.initialImage, heightRatio: 1.0)

        var excludedWindowIDs: Set<CGWindowID> = []
        for windowNumber in [border.windowNumber, hud.windowNumber, preview?.windowNumber ?? 0] where windowNumber > 0 {
            excludedWindowIDs.insert(CGWindowID(windowNumber))
        }

        wireCallbacks()
        installMonitors()
        installScreenParametersObserver()

        let engine = self.engine
        let starter = self.engineStarterForTesting
        startTask = Task { @MainActor [weak self] in
            do {
                if let starter {
                    try await starter(excludedWindowIDs)
                } else {
                    try await engine.start(excludingWindowIDs: excludedWindowIDs)
                }
                guard let self, !self.isClosed, !self.isFinishing, !Task.isCancelled else { return }
                self.isStreamReady = true
                if self.pendingAutoScrollStart {
                    self.pendingAutoScrollStart = false
                    self.startAutoScroll()
                }
            } catch {
                guard let self, !self.isClosed, !self.isFinishing, !Task.isCancelled else { return }
                Self.logger.error("Failed to start scroll capture")
                self.cancelWithError(error)
            }
        }
    }

    func cancel() {
        guard !isClosed else { return }
        tearDown(outcome: .cancelled)
    }

    private func cancelWithError(_ error: Error) {
        guard !isClosed, !isFinishing else { return }
        if ScreenSnapshotEngine.isPermissionDeniedError(error) {
            PermissionManager.setScreenRecordingVerified(false)
            tearDown(outcome: .permissionDenied)
        } else {
            tearDown(outcome: .failed(ScreenSnapshotEngine.userFacingErrorMessage(for: error)))
        }
    }

    private func wireCallbacks() {
        engine.onProgress = { [weak self] progress in
            guard let self, !self.isClosed, !self.isFinishing else { return }
            if progress.frameCount == 1, progress.pixelHeight > 0 {
                self.initialPixelHeight = progress.pixelHeight
            }
            self.autoScroll.notifyHeightAdvanced(progress.pixelHeight)

            let accent: ScrollCaptureVisualAccent
            let didJustReachHeightLimit: Bool
            if progress.reachedLimit || self.reachedHeightLimit {
                didJustReachHeightLimit = !self.reachedHeightLimit
                self.reachedHeightLimit = true
                self.pendingAutoScrollStart = false
                self.status = .maxHeight
                self.autoScroll.stop()
                accent = .warning
            } else if progress.guidance == .scrollSlower {
                didJustReachHeightLimit = false
                self.status = .scrollSlower
                accent = .warning
            } else if self.autoScroll.isRunning {
                didJustReachHeightLimit = false
                self.status = .autoScrolling
                accent = .autoScroll
            } else {
                didJustReachHeightLimit = false
                // Confirm active stitching and recover cleanly from prior warnings once manual scroll advances.
                if progress.frameCount > 1 {
                    self.status = .stitching
                }
                accent = .active
            }

            self.borderPanel?.setAccent(accent)
            self.hudPanel?.updateMetrics(
                width: progress.pixelWidth,
                height: progress.pixelHeight,
                status: self.status.displayText,
                accent: accent,
                isAutoScrolling: self.autoScroll.isRunning,
                isAtHeightLimit: self.reachedHeightLimit
            )
            if didJustReachHeightLimit {
                self.hudPanel?.makeKey()
            }
            if let previewImage = progress.previewImage {
                let ratio = CGFloat(progress.pixelHeight) / CGFloat(self.initialPixelHeight)
                self.previewPanel?.update(image: previewImage, heightRatio: ratio)
            }
        }

        engine.onError = { [weak self] error in
            self?.cancelWithError(error)
        }

        autoScroll.onStateChanged = { [weak self] running in
            guard let self, !self.isClosed, !self.isFinishing, !self.reachedHeightLimit else { return }
            let accent: ScrollCaptureVisualAccent = running ? .autoScroll : .active
            if running {
                self.status = .autoScrolling
            } else if self.status == .autoScrolling || self.status == .starting {
                self.status = .scrollDown
            }
            self.borderPanel?.setAccent(accent)
            self.hudPanel?.updateAutoScroll(
                isRunning: running,
                status: self.status.displayText,
                accent: accent,
                isAtHeightLimit: self.reachedHeightLimit
            )
        }

        autoScroll.onReachedBottom = { [weak self] in
            guard let self, !self.isClosed, !self.isFinishing, !self.reachedHeightLimit else { return }
            self.status = .reachedBottom
            self.borderPanel?.setAccent(.warning)
            self.hudPanel?.updateAutoScroll(
                isRunning: false,
                status: self.status.displayText,
                accent: .warning,
                isAtHeightLimit: self.reachedHeightLimit
            )
            self.hudPanel?.makeKey()
        }

        autoScroll.onAccessibilityRequired = { [weak self] in
            guard let self, !self.isClosed, !self.isFinishing, !self.reachedHeightLimit else { return }
            self.status = .needsAccessibility
            self.borderPanel?.setAccent(.warning)
            self.hudPanel?.updateAutoScroll(
                isRunning: false,
                status: self.status.displayText,
                accent: .warning,
                isAtHeightLimit: self.reachedHeightLimit
            )
        }
    }

    private func toggleAutoScroll() {
        guard !isFinishing, !isClosed, !reachedHeightLimit else { return }
        if autoScroll.isRunning {
            pendingAutoScrollStart = false
            autoScroll.stop()
            return
        }
        if status == .needsAccessibility {
            if autoScroll.isAccessibilityTrusted {
                status = .scrollDown
            } else {
                openAccessibilitySettings()
                return
            }
        }
        guard isStreamReady else {
            pendingAutoScrollStart.toggle()
            if pendingAutoScrollStart {
                status = .starting
                borderPanel?.setAccent(.autoScroll)
                hudPanel?.updateAutoScroll(isRunning: true, status: status.displayText, accent: .autoScroll)
            } else {
                status = .scrollDown
                borderPanel?.setAccent(.active)
                hudPanel?.updateAutoScroll(isRunning: false, status: status.displayText, accent: .active)
            }
            return
        }
        startAutoScroll()
    }

    private func startAutoScroll() {
        let primaryHeight = CoordinateConverter.primaryScreenHeight(screens: NSScreen.screens.map(\.frame))
        let currentHeight = max(hudPanel?.lastHeightPixels ?? initialPixelHeight, initialPixelHeight)
        autoScroll.start(
            captureScreenRect: request.screenRect,
            primaryScreenHeight: primaryHeight,
            currentPixelHeight: currentHeight,
            avoiding: hudPanel?.frame
        )
    }

    private func finish(kind: FinishKind) {
        guard !isFinishing, !isClosed else { return }
        isFinishing = true
        pendingAutoScrollStart = false
        autoScroll.stop()
        removeMonitors()

        // Keep the HUD visible with explicit finalizing feedback until stitching completes,
        // then tear down all panels together once the final stitched image is ready.
        status = .finalizing
        borderPanel?.setAccent(.active)
        hudPanel?.showFinalizing(status: status.displayText)

        let engine = self.engine
        let finisher = self.engineFinisherForTesting
        let request = self.request
        finishTask = Task { @MainActor [weak self] in
            let image: CGImage
            if let finisher {
                image = await finisher() ?? request.initialImage
            } else {
                image = await engine.finishAndBuildImage() ?? request.initialImage
            }
            guard let self, !self.isClosed, !Task.isCancelled else { return }
            let result = SnipResult(image: image, scale: request.scale, screenRect: request.screenRect)
            let outcome: SnipOutcome = switch kind {
            case .pin: .pin(result)
            case .copy: .copy(result)
            case .save: .save(result)
            case .quickSave: .quickSave(result)
            case .ocr: .ocr(result)
            }
            self.tearDown(outcome: outcome, cancelEngine: false)
        }
    }

    private func tearDown(outcome: SnipOutcome, cancelEngine: Bool = true) {
        guard !isClosed else { return }
        isClosed = true
        pendingAutoScrollStart = false

        let state = teardownState.withLock { $0.takeAll() }
        state.startTask?.cancel()
        state.finishTask?.cancel()
        if let monitor = state.globalKeyMonitor {
            NSEvent.removeMonitor(monitor.value)
        }
        if let monitor = state.localKeyMonitor {
            NSEvent.removeMonitor(monitor.value)
        }
        if let observer = state.screenParametersObserver {
            let center = state.notificationCenter?.value ?? notificationCenter
            center.removeObserver(observer.value)
        }
        autoScroll.stop()
        autoScroll.onStateChanged = nil
        autoScroll.onReachedBottom = nil
        autoScroll.onAccessibilityRequired = nil
        if cancelEngine {
            engine.cancel()
        }
        Self.closePanels(
            borderPanel: state.borderPanel?.value,
            hudPanel: state.hudPanel?.value,
            previewPanel: state.previewPanel?.value
        )
        onFinish(outcome)
    }

    private static func closePanels(
        borderPanel: ScrollCaptureFramePanel?,
        hudPanel: ScrollCaptureHUDPanel?,
        previewPanel: ScrollCapturePreviewPanel?
    ) {
        hudPanel?.delegate = nil
        hudPanel?.onToggleAutoScroll = nil
        hudPanel?.onOCR = nil
        hudPanel?.onPin = nil
        hudPanel?.onCopy = nil
        hudPanel?.onSave = nil
        hudPanel?.onCancel = nil
        previewPanel?.clearImage()
        borderPanel?.orderOut(nil)
        hudPanel?.orderOut(nil)
        previewPanel?.orderOut(nil)
        borderPanel?.contentView = nil
        hudPanel?.contentView = nil
        previewPanel?.contentView = nil
        borderPanel?.close()
        hudPanel?.close()
        previewPanel?.close()
    }

    private func ownedWindowNumbers() -> Set<Int> {
        var numbers: Set<Int> = []
        for panel in [borderPanel as NSPanel?, hudPanel, previewPanel] {
            if let num = panel?.windowNumber, num > 0 {
                numbers.insert(num)
            }
        }
        return numbers
    }

    internal nonisolated static func shouldHandleLocalKeyEvent(
        windowNumber: Int,
        ownedWindowNumbers: Set<Int>,
        isFieldEditorFirstResponder: Bool
    ) -> Bool {
        guard !isFieldEditorFirstResponder else { return false }
        return ownedWindowNumbers.contains(windowNumber)
    }

    /// Returns `true` only when a global unmodified `Esc` key press should cancel the active
    /// scroll capture session (ignored once closed or finalizing).
    internal func shouldHandleGlobalEscape(modifiers: NSEvent.ModifierFlags) -> Bool {
        let normalizedMods = modifiers
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        guard normalizedMods.isEmpty else { return false }
        return !isClosed && !isFinishing
    }

    @discardableResult
    internal func handleGlobalEscapeKeyDown(modifiers: NSEvent.ModifierFlags) -> Bool {
        guard shouldHandleGlobalEscape(modifiers: modifiers) else { return false }
        cancel()
        return true
    }

    private func installMonitors() {
        removeMonitors()

        // Allow unmodified Escape to cancel Scroll Capture while keyboard focus remains in
        // the foreground document being scrolled.
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            let mods = event.modifierFlags
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleGlobalEscapeKeyDown(modifiers: mods)
            }
        }

        // Shortcuts are strictly scoped to scroll-capture panels so keys in other foreground apps
        // or other CCX windows (Settings, Onboarding, Pins, inline text editors) are never hijacked.
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let windowNumber = event.windowNumber
            let mods = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function])
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, !self.isClosed, !self.isFinishing else { return false }
                let isFieldEditor = event.window?.firstResponder is NSTextView
                guard Self.shouldHandleLocalKeyEvent(
                    windowNumber: windowNumber,
                    ownedWindowNumbers: self.ownedWindowNumbers(),
                    isFieldEditorFirstResponder: isFieldEditor
                ) else {
                    return false
                }
                if keyCode == 53 && mods.isEmpty {
                    self.cancel()
                    return true
                }
                if keyCode == 49 && mods.isEmpty {
                    self.toggleAutoScroll()
                    return true
                }
                if (keyCode == 36 || keyCode == 76) && mods.isEmpty {
                    self.finish(kind: .pin)
                    return true
                }
                if mods.isEmpty && chars == "t" {
                    self.finish(kind: .ocr)
                    return true
                }
                if mods == [.command, .shift] && chars == "s" {
                    self.finish(kind: .quickSave)
                    return true
                }
                if mods == .command {
                    switch chars {
                    case "c":
                        self.finish(kind: .copy)
                        return true
                    case "s":
                        self.finish(kind: .save)
                        return true
                    case "w":
                        self.cancel()
                        return true
                    default:
                        break
                    }
                }
                return false
            }
            return handled ? nil : event
        }
    }

    private func removeMonitors() {
        let monitors = teardownState.withLock { state -> (UncheckedSendableBox<Any>?, UncheckedSendableBox<Any>?) in
            let existing = (state.globalKeyMonitor, state.localKeyMonitor)
            state.globalKeyMonitor = nil
            state.localKeyMonitor = nil
            return existing
        }
        if let global = monitors.0 { NSEvent.removeMonitor(global.value) }
        if let local = monitors.1 { NSEvent.removeMonitor(local.value) }
    }

    private func installScreenParametersObserver() {
        removeScreenParametersObserver()
        screenParametersObserver = notificationCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenParametersChanged()
            }
        }
    }

    private func removeScreenParametersObserver() {
        if let screenParametersObserver {
            notificationCenter.removeObserver(screenParametersObserver)
            self.screenParametersObserver = nil
        }
    }

    private func handleScreenParametersChanged() {
        guard !isClosed, !isFinishing else { return }
        let matchingScreen = NSScreen.screens.first { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return CGDirectDisplayID(num.uint32Value) == request.displayID
        }
        guard let matchingScreen,
              abs(matchingScreen.frame.minX - request.displayFrame.minX) <= 1,
              abs(matchingScreen.frame.minY - request.displayFrame.minY) <= 1,
              abs(matchingScreen.frame.width - request.displayFrame.width) <= 1,
              abs(matchingScreen.frame.height - request.displayFrame.height) <= 1
        else {
            tearDown(outcome: .failed(CCXL10n.text(
                "Display configuration changed during scroll capture",
                zh: "滚动截屏期间显示器配置发生变化"
            )))
            return
        }
    }

    internal static func visibleFrame(
        for displayID: CGDirectDisplayID,
        captureRect: CGRect,
        screens: [(displayID: CGDirectDisplayID, frame: CGRect, visibleFrame: CGRect)]
    ) -> CGRect {
        if let exact = screens.first(where: { $0.displayID == displayID }) {
            return exact.visibleFrame
        }
        var bestScreen: (displayID: CGDirectDisplayID, frame: CGRect, visibleFrame: CGRect)?
        var bestArea: CGFloat = 0
        for screen in screens {
            let overlap = screen.frame.intersection(captureRect)
            guard !overlap.isNull, !overlap.isEmpty else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestScreen = screen
            }
        }
        if let bestScreen {
            return bestScreen.visibleFrame
        }
        return screens.first?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private static func visibleFrame(for displayID: CGDirectDisplayID, captureRect: CGRect) -> CGRect {
        let descriptors: [(displayID: CGDirectDisplayID, frame: CGRect, visibleFrame: CGRect)] = NSScreen.screens.compactMap { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            return (CGDirectDisplayID(num.uint32Value), screen.frame, screen.visibleFrame)
        }
        if descriptors.isEmpty {
            return NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        }
        return visibleFrame(for: displayID, captureRect: captureRect, screens: descriptors)
    }
}
