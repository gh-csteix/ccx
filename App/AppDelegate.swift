import AppKit
import CCXCapture
import CCXCore
import CCXPin
import CCXRecord
import os

enum AppTerminationDecision: Equatable, Sendable {
    case allowNow
    case blockWithToast
    case promptActiveRecording
    case promptUnsavedRecording
}

enum AppRelaunchGuardResult: Equatable, Sendable {
    case allowed
    case missingValidBundle
    case blockedByActiveWork
}

/// Owns the app-wide services and routes hotkeys, menu commands, and snip
/// outcomes between the capture, pin, record, and clipboard modules.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let hasCompletedOnboardingKey = "CCXHasCompletedOnboarding"

    let clipboardStore: ClipboardStore
    let pinManager: PinManager
    let snipCoordinator: SnipCoordinator
    let recordingCoordinator: RecordingCoordinator
    let delayedSnipController = DelayedSnipController()
    let hotKeyCoordinator: AppHotKeyCoordinator
    let fileSaveCoordinator: AppFileSaveCoordinator
    let toast: ToastHUD
    let permissionStatusModel = PermissionStatusModel()
    let updateManager = AppUpdateManager()
    let activityArbiter = ActivityArbiter()

    var menuBarController: MenuBarController?
    var onboardingController: OnboardingWindowController?
    var settingsController: SettingsWindowController?
    var releaseNotesController: ReleaseNotesWindowController?
    private var hadClickThroughPins = false
    private var pendingLaunchTask: Task<Void, Never>?
    private var scheduledUpdateCheckTask: Task<Void, Never>?
    private var ocrTask: Task<Void, Never>?
    private var ocrTaskID = UUID()
    var isRelaunching = false
    private let didBecomeActiveObserverLock = OSAllocatedUnfairLock<UncheckedSendableBox<NSObjectProtocol>?>(initialState: nil)
    private let teardownBag = TeardownBag()

    override init() {
        let clipboardStore = ClipboardStore(
            historyDirectoryURL: ClipboardStore.defaultHistoryDirectoryURL(),
            userDefaults: .standard
        )
        self.clipboardStore = clipboardStore
        self.pinManager = PinManager(clipboardStore: clipboardStore)
        self.snipCoordinator = SnipCoordinator()
        self.recordingCoordinator = RecordingCoordinator()
        self.hotKeyCoordinator = AppHotKeyCoordinator()
        self.fileSaveCoordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: activityArbiter
        )
        self.toast = ToastHUD()
        super.init()

        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.snipCoordinator.releaseRenderingCaches() }
        }
        pressure.activate()
        let pressureBox = UncheckedSendableBox(pressure)
        teardownBag.register { pressureBox.value.cancel() }

        snipCoordinator.canPresentOverlay = { [weak self] in self?.canPresentCaptureOverDialogs() ?? false }

        let observerLock = self.didBecomeActiveObserverLock
        teardownBag.register {
            let observer = observerLock.withLock { box -> UncheckedSendableBox<NSObjectProtocol>? in
                let current = box
                box = nil
                return current
            }
            if let observer {
                NotificationCenter.default.removeObserver(observer.value)
            }
        }
    }

    // MARK: - Pure Policy Evaluators

    static func evaluateTerminationDecision(
        activityArbiter: ActivityArbiter,
        isPresentingSavePanel: Bool,
        hasPendingRecordingSaves: Bool,
        recordingPhase: RecordingPhase?
    ) -> AppTerminationDecision {
        if activityArbiter.isActive(.savePanel)
            || isPresentingSavePanel
            || hasPendingRecordingSaves
            || activityArbiter.isActive(.backgroundExport)
            || activityArbiter.isActive(.scrollCapture)
            || recordingPhase == .finalizing
        {
            return .blockWithToast
        }

        if let recordingPhase {
            switch recordingPhase {
            case .recording, .paused:
                return .promptActiveRecording
            case .completed:
                return .promptUnsavedRecording
            case .ready, .countdown, .finalizing:
                break
            }
        }

        if hasNonRecordingTerminationBlocker(
            activityArbiter: activityArbiter,
            isPresentingSavePanel: isPresentingSavePanel,
            hasPendingRecordingSaves: hasPendingRecordingSaves
        ) {
            return .blockWithToast
        }

        return .allowNow
    }

    static func hasNonRecordingTerminationBlocker(
        activityArbiter: ActivityArbiter,
        isPresentingSavePanel: Bool,
        hasPendingRecordingSaves: Bool
    ) -> Bool {
        if isPresentingSavePanel || hasPendingRecordingSaves {
            return true
        }
        guard !activityArbiter.canTerminateNow else { return false }
        return activityArbiter.activeKinds.contains {
            $0.blocksTermination && $0 != .recordingSession
        }
    }

    static func evaluateRelaunchGuard(
        validatedBundlePath: String?,
        activityArbiter: ActivityArbiter,
        isPresentingSavePanel: Bool,
        hasPendingRecordingSaves: Bool
    ) -> AppRelaunchGuardResult {
        guard validatedBundlePath != nil else {
            return .missingValidBundle
        }
        guard activityArbiter.canTerminateNow,
              !isPresentingSavePanel,
              !hasPendingRecordingSaves
        else {
            return .blockedByActiveWork
        }
        return .allowed
    }

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        fileSaveCoordinator.onNotice = { [weak self] message, symbol in
            self?.toast.show(message, symbolName: symbol)
        }
        fileSaveCoordinator.onClipboardOrHistoryUpdated = { [weak self] in
            guard let self else { return }
            self.menuBarController?.refresh()
            self.settingsController?.updateHasClearableHistory(self.hasClearableCCXHistory)
            self.settingsController?.refreshResourceUsage(scheduleFollowUp: true)
        }
        fileSaveCoordinator.onRecordingsFolderUpdated = { [weak self] path, isCustom in
            self?.settingsController?.updateRecordingsFolder(path, isCustom: isCustom)
        }

        pinManager.onPinsChanged = { [weak self] in
            guard let self else { return }
            let hasClickThrough = self.pinManager.hasClickThroughPins
            if hasClickThrough && !self.hadClickThroughPins {
                self.toast.show(
                    CCXL10n.text("Click-Through On — Unlock in Menu Bar", zh: "已开启穿透，可在菜单栏解除"),
                    symbolName: "cursorarrow.click"
                )
            }
            self.hadClickThroughPins = hasClickThrough
            self.menuBarController?.refresh()
            self.settingsController?.refreshResourceUsage()
            self.activityArbiter.setCondition(.pin, active: self.pinManager.pinCount > 0)
        }
        pinManager.onClosedPinHistoryChanged = { [weak self] in
            guard let self else { return }
            self.menuBarController?.refresh()
            self.settingsController?.updateHasClearableHistory(self.hasClearableCCXHistory)
        }
        pinManager.onRequestSavePNG = { [weak self] image in
            self?.fileSaveCoordinator.presentSavePanel(for: image)
        }
        pinManager.onRequestQuickSavePNG = { [weak self] image in
            self?.fileSaveCoordinator.quickSavePNG(image)
        }
        pinManager.onCopyFailed = { [weak self] in self?.showCopyIssue(.failed) }
        pinManager.onCopied = { [weak self] message in
            self?.toast.show(message)
        }
        pinManager.onRequestRecognizeText = { [weak self] image in
            self?.recognizeAndCopyText(from: image)
        }

        hotKeyCoordinator.onAction = { [weak self] action in
            self?.perform(action)
        }
        hotKeyCoordinator.onStateChanged = { [weak self] in
            self?.syncHotKeyState()
        }
        hotKeyCoordinator.onNotice = { [weak self] message, symbol in
            self?.toast.show(message, symbolName: symbol)
        }
        let snipHotKeyRegistered = hotKeyCoordinator.registerInitialBindings()

        RecordingCoordinator.cleanupTemporaryRecordings()
        if AppFileSaveCoordinator.shouldClearPasteboardRecordings(for: clipboardStore.retentionPolicy) {
            fileSaveCoordinator.scheduleClearPasteboardRecordings()
        } else {
            fileSaveCoordinator.scheduleStartupPasteboardCleanup()
        }
        DispatchQueue.global(qos: .utility).async {
            AppUpdateInstaller.cleanupStaleStagingDirectories()
        }

        activityArbiter.onStateChanged = { [weak self] in
            self?.updateManager.notifyActivityStateChanged()
        }
        updateManager.canTerminateNow = { [weak self] in
            self?.activityArbiter.canTerminateNow ?? false
        }
        updateManager.canInstallSilentlyNow = { [weak self] in
            self?.activityArbiter.canInstallSilentlyNow ?? false
        }
        updateManager.onBlockedByActiveSession = { [weak self] in
            self?.showTerminationBlockedToast()
        }
        updateManager.onUserFacingError = { [weak self] message in
            self?.toast.show(message, symbolName: "exclamationmark.triangle")
        }
        updateManager.terminateHandler = {
            NSApp.terminate(nil)
        }

        let menuBarController = MenuBarController(
            pinManager: pinManager,
            clipboardStore: clipboardStore,
            updateManager: updateManager
        )
        menuBarController.delegate = self
        menuBarController.onPanelVisibilityChanged = { [weak self] visible in
            self?.activityArbiter.setCondition(.menuBarPopover, active: visible)
            if visible {
                self?.clipboardStore.pruneExpiredHistoryIfNeeded()
            }
        }
        menuBarController.updateSnipHotKey(
            combo: hotKeyCoordinator.currentSnipCombo,
            isRegistered: snipHotKeyRegistered
        )
        menuBarController.updateDelayedSnipState(
            remainingSeconds: nil,
            defaultDuration: delayedSnipController.defaultDuration
        )
        self.menuBarController = menuBarController
        delayedSnipController.onStateChanged = { [weak self] remaining in
            guard let self else { return }
            self.activityArbiter.setCondition(.delayedSnipCountdown, active: remaining != nil)
            self.menuBarController?.updateDelayedSnipState(
                remainingSeconds: remaining,
                defaultDuration: self.delayedSnipController.defaultDuration
            )
        }
        delayedSnipController.onReadyToSnip = { [weak self] in
            guard let self else { return }
            self.startSnip(initialSelection: self.delayedSnipController.consumePendingInitialSelection())
        }
        clipboardStore.onDeferredCopyFailed = { [weak self] in self?.showCopyIssue(.failed) }
        clipboardStore.onHistoryChanged = { [weak self] in
            guard let self else { return }
            self.menuBarController?.handleHistoryChanged()
            self.settingsController?.updateHasClearableHistory(self.hasClearableCCXHistory)
            self.settingsController?.refreshResourceUsage(scheduleFollowUp: true)
        }
        clipboardStore.onExpiredEntriesPruned = { [weak self] in
            guard let self else { return }
            self.fileSaveCoordinator.schedulePruneExpiredPasteboardRecordings()
            self.settingsController?.refreshResourceUsage(scheduleFollowUp: true)
        }

        recordingCoordinator.onStatusChanged = { [weak self] status in
            self?.menuBarController?.updateRecordingStatus(status)
        }
        recordingCoordinator.onNotice = { [weak self] message, symbol in
            self?.toast.show(message, symbolName: symbol)
        }
        recordingCoordinator.onRequestSavePanel = { [weak self] result, onComplete in
            self?.fileSaveCoordinator.presentSavePanel(for: result, onComplete: onComplete)
        }
        snipCoordinator.onCopyText = { [weak self] text in
            guard let self else { return false }
            if self.clipboardStore.copyText(text) { return true }
            self.showCopyIssue(.failed)
            return false
        }
        snipCoordinator.onScrollCaptureStateChanged = { [weak self] active in
            self?.activityArbiter.setCondition(.scrollCapture, active: active)
        }
        snipCoordinator.onDelayedSnipDurationChanged = { [weak self] duration in
            self?.applyDelayedSnipDuration(duration)
        }

        let observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hotKeyCoordinator.retryUnregisteredSilentlyIfNeeded()
                self.settingsController?.updateHasClearableHistory(self.hasClearableCCXHistory)
            }
        }
        let boxedObserver = UncheckedSendableBox(observer)
        didBecomeActiveObserverLock.withLock { $0 = boxedObserver }

        if !snipHotKeyRegistered {
            let comboDisplay = hotKeyCoordinator.currentSnipCombo.displayString
            toast.show(
                CCXL10n.text(
                    "\(comboDisplay) In Use by Another App",
                    zh: "\(comboDisplay) 已被其他应用占用"
                ),
                symbolName: "exclamationmark.triangle"
            )
        }

        let returnedFromPermissionRelaunch = PermissionStatusModel.consumePendingScreenRecordingRelaunch()
        if !PermissionManager.currentStatus().screenRecording {
            if returnedFromPermissionRelaunch {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let liveGranted = await PermissionManager.verifyScreenRecordingLive()
                    self.permissionStatusModel.refresh()
                    if liveGranted {
                        self.menuBarController?.refresh()
                        if !UserDefaults.standard.bool(forKey: Self.hasCompletedOnboardingKey) {
                            self.showOnboarding(startingAt: .ready, anchor: .centeredOnActiveScreen)
                        }
                    } else {
                        self.showOnboarding(
                            startingAt: .permissions,
                            anchor: .centeredOnActiveScreen,
                            detectedStaleScreenRecording: true
                        )
                    }
                }
            } else {
                showOnboarding(startingAt: .welcome, anchor: .centeredOnActiveScreen)
            }
        } else if !UserDefaults.standard.bool(forKey: Self.hasCompletedOnboardingKey) {
            showOnboarding(startingAt: .ready, anchor: .centeredOnActiveScreen)
        }

        scheduledUpdateCheckTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(15))
            } catch {
                return
            }
            while !Task.isCancelled {
                guard let self else { return }
                self.updateManager.checkForUpdatesInBackgroundIfDue()
                do {
                    try await Task.sleep(for: .seconds(86_400))
                } catch {
                    return
                }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        func cancelTermination(showBlockedToast: Bool = false) -> NSApplication.TerminateReply {
            isRelaunching = false
            updateManager.notifyTerminationCancelled()
            if showBlockedToast {
                showTerminationBlockedToast()
            }
            return .terminateCancel
        }

        let decision = Self.evaluateTerminationDecision(
            activityArbiter: activityArbiter,
            isPresentingSavePanel: fileSaveCoordinator.isPresentingSavePanel,
            hasPendingRecordingSaves: fileSaveCoordinator.hasPendingSaves,
            recordingPhase: recordingCoordinator.phase
        )

        switch decision {
        case .blockWithToast:
            return cancelTermination(showBlockedToast: true)

        case .promptActiveRecording:
            NSApp.activate()
            let alert = Self.makeTerminationRecordingAlert(isActiveRecording: true)
            if alert.runModal() != .alertSecondButtonReturn {
                return cancelTermination()
            }

        case .promptUnsavedRecording:
            NSApp.activate()
            let alert = Self.makeTerminationRecordingAlert(isActiveRecording: false)
            if alert.runModal() != .alertSecondButtonReturn {
                return cancelTermination()
            }

        case .allowNow:
            return .terminateNow
        }

        if Self.hasNonRecordingTerminationBlocker(
            activityArbiter: activityArbiter,
            isPresentingSavePanel: fileSaveCoordinator.isPresentingSavePanel,
            hasPendingRecordingSaves: fileSaveCoordinator.hasPendingSaves
        ) {
            return cancelTermination(showBlockedToast: true)
        }

        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        pendingLaunchTask?.cancel()
        pendingLaunchTask = nil
        scheduledUpdateCheckTask?.cancel()
        scheduledUpdateCheckTask = nil
        ocrTask?.cancel()
        ocrTask = nil
        teardownBag.drain()
        fileSaveCoordinator.cleanupPendingRecordingSavesOnTerminate()
        delayedSnipController.cancel(notify: false)
        snipCoordinator.cancelActiveSnip()
        recordingCoordinator.cancelActiveSession()
        hotKeyCoordinator.unregisterAll()
        clipboardStore.handleApplicationWillTerminate()
        fileSaveCoordinator.clearPasteboardRecordingsIfNeededOnTerminate()
        Self.finalizeUpdateOnTerminate(
            isRelaunching: isRelaunching,
            applyPreparedUpdate: { relaunch in
                updateManager.applyPreparedUpdateOnQuitIfReady(relaunch: relaunch)
            },
            cleanupUninstalledStaging: {
                updateManager.cleanupUninstalledStagingOnTerminate()
            },
            spawnRelaunchHelper: {
                _ = AppRelauncher.spawnRelaunchHelper()
            }
        )
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !snipCoordinator.isSessionActive, !recordingCoordinator.isSessionActive else {
            return false
        }
        if !PermissionManager.currentStatus().screenRecording {
            let step: OnboardingStep = UserDefaults.standard.bool(forKey: Self.hasCompletedOnboardingKey)
                ? .permissions
                : .welcome
            let anchor: OnboardingAnchor = menuBarController?.popoverAnchorScreenFrame.map { .belowMenuBar($0) }
                ?? .centeredOnActiveScreen
            showOnboarding(startingAt: step, anchor: anchor)
            return false
        }
        if menuBarController?.openPanelIfStatusButtonVisible() != true {
            showSettings(anchoredTo: nil)
        }
        return false
    }

    // MARK: - Commands & Shared State

    private func perform(_ action: CCXHotKeyAction) {
        switch action {
        case .snip:
            if delayedSnipController.isCountingDown {
                delayedSnipController.triggerNow()
            } else if snipCoordinator.isSessionActive {
                snipCoordinator.cancelInteractiveCapture()
            } else if recordingCoordinator.isSessionActive, recordingCoordinator.phase == .ready {
                recordingCoordinator.switchToSnip()
            } else {
                startSnip()
            }
        case .quickOCR:
            startQuickOCR()
        case .pinClipboard:
            pinFromClipboard()
        case .record:
            if recordingCoordinator.isRecordingOrPaused {
                recordingCoordinator.stopActiveRecording()
            } else if case .countdown = recordingCoordinator.phase {
                recordingCoordinator.cancelActiveSession()
            } else if recordingCoordinator.isSessionActive, recordingCoordinator.phase == .ready {
                recordingCoordinator.startRecordingIfReady()
            } else {
                startRecordSelection()
            }
        case .togglePins:
            toggleAllPins()
        case .unlockClickThrough:
            unlockClickThroughPins()
        case .delayedSnip:
            if delayedSnipController.isCountingDown {
                delayedSnipController.cancel(notify: true)
            } else {
                startDelayedSnip(duration: nil)
            }
        }
    }

    private func syncHotKeyState() {
        let combo = hotKeyCoordinator.currentSnipCombo
        let snipRegistered = hotKeyCoordinator.isSnipRegistered
        let optionalBindings = hotKeyCoordinator.currentOptionalBindings()
        let unregisteredOptional = hotKeyCoordinator.currentUnregisteredOptionalActions()
        menuBarController?.updateSnipHotKey(combo: combo, isRegistered: snipRegistered)
        settingsController?.updateAllHotKeys(
            snipCombo: combo,
            isSnipRegistered: snipRegistered,
            optionalBindings: optionalBindings,
            unregisteredOptionalActions: unregisteredOptional
        )
        onboardingController?.updateSnipCombo(combo)
    }

    func scheduleDelayedLaunch(milliseconds: Int, action: @escaping @MainActor () -> Void) {
        pendingLaunchTask?.cancel()
        pendingLaunchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(milliseconds))
            guard !Task.isCancelled, let self else { return }
            self.pendingLaunchTask = nil
            action()
        }
    }

    var hasClearableCCXHistory: Bool {
        !clipboardStore.history.isEmpty
            || clipboardStore.ownsCurrentPasteboardContent
            || pinManager.canReopenClosedPin
    }

    private func canPresentCaptureOverDialogs() -> Bool {
        if let dialog = NSApp.modalWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.attachedSheet != nil })?.attachedSheet {
            NSApp.activate()
            dialog.makeKeyAndOrderFront(nil)
            return false
        }
        if fileSaveCoordinator.isPresentingSavePanel {
            if !fileSaveCoordinator.focusActiveSavePanelIfPresent() {
                toast.show(
                    CCXL10n.text("Saving File — Please Wait", zh: "正在保存文件，请稍候"),
                    symbolName: "square.and.arrow.down"
                )
            }
            return false
        }
        return true
    }

    func prepareForCaptureSession() -> Bool {
        pendingLaunchTask?.cancel()
        pendingLaunchTask = nil

        guard canPresentCaptureOverDialogs() else { return false }
        if activityArbiter.isActive(.scrollCapture) {
            toast.show(
                CCXL10n.text("Finish Scroll Capture First", zh: "请先完成当前长截屏"),
                symbolName: "scroll"
            )
            return false
        }
        if snipCoordinator.isSessionActive {
            return false
        }
        recordingCoordinator.cancelIfInReadyPhase()
        if recordingCoordinator.isSessionActive {
            notifyBlockedByRecordingSession()
            return false
        }

        if delayedSnipController.isCountingDown {
            delayedSnipController.cancel(notify: false)
        }
        toast.hide()
        pinManager.closeAllToolbars(commit: true)
        return true
    }

    func startSnip(initialSelection: (displayID: CGDirectDisplayID, localRect: CGRect)? = nil) {
        guard prepareForCaptureSession() else { return }
        let snipToken = activityArbiter.begin(.snipSession)
        snipCoordinator.startSnip(mode: .snip, initialSelection: initialSelection) { [weak self] outcome in
            self?.handle(outcome, snipToken: snipToken)
        }
    }

    private func startQuickOCR() {
        guard prepareForCaptureSession() else { return }
        let snipToken = activityArbiter.begin(.snipSession)
        snipCoordinator.startSnip(mode: .ocr) { [weak self] outcome in
            self?.handle(outcome, snipToken: snipToken)
        }
    }

    func startRecordSelection() {
        guard prepareForCaptureSession() else { return }
        let snipToken = activityArbiter.begin(.snipSession)
        snipCoordinator.startSnip(mode: .record) { [weak self] outcome in
            self?.handle(outcome, snipToken: snipToken)
        }
    }

    // MARK: - Snip & Recording Outcomes

    private func handle(_ outcome: SnipOutcome, snipToken: ActivityToken) {
        defer {
            snipToken.end()
            fileSaveCoordinator.drainPendingSavesIfIdle()
        }
        switch outcome {
        case .pin(let result):
            let entry = record(result)
            let identity = entry?.pinIdentity ?? .image(ImageFingerprint(image: result.image))
            pinImageOrNotify(result.image, scale: result.scale, at: result.screenRect, contentIdentity: identity)
        case .copy(let result):
            guard clipboardStore.recordAndCopyImageWithResult(
                result.image, scale: result.scale, screenRect: result.screenRect
            ).copied else { return showCopyIssue(.failed) }
            toast.show(CCXL10n.text("Copied to Clipboard", zh: "已拷贝到剪贴板"))
        case .save(let result):
            record(result)
            fileSaveCoordinator.presentSavePanel(for: result.image)
        case .quickSave(let result):
            record(result)
            fileSaveCoordinator.quickSavePNG(result.image)
        case .ocr(let result):
            recognizeAndCopyText(from: result.image)
            record(result)
        case .record(let req):
            let region = RecordingRegion(
                displayID: req.displayID,
                displayFrame: req.displayFrame,
                localRect: req.localRect,
                screenRect: req.screenRect,
                scale: req.scale
            )
            startRecordingSession(region: region)
        case .delayedSnip(let req):
            startDelayedSnip(
                duration: req.duration,
                initialSelection: (displayID: req.displayID, localRect: req.localRect)
            )
        case .copiedColor(let sample, let format):
            let text = sample.formatted(as: format)
            guard clipboardStore.copyText(text) else { return showCopyIssue(.failed) }
            settingsController?.updateHasClearableHistory(hasClearableCCXHistory)
            toast.show(CCXL10n.text("Copied \(text)", zh: "已拷贝 \(text)"), symbolName: "eyedropper")
        case .permissionDenied:
            menuBarController?.refresh()
            toast.show(CCXL10n.text("Screen Recording Needed", zh: "需要屏幕录制权限"), symbolName: "exclamationmark.triangle")
            showOnboarding(startingAt: .permissions)
        case .failed(let message):
            let notice = AppFileSaveCoordinator.userFriendlyNotice(message)
            toast.show(
                CCXL10n.text("Capture Failed: \(notice)", zh: "截屏失败：\(notice)"),
                symbolName: "exclamationmark.triangle"
            )
        case .cancelled:
            break
        }
        menuBarController?.refresh()
    }

    @discardableResult
    private func record(_ result: SnipResult) -> SnipHistoryEntry? {
        clipboardStore.recordSnip(image: result.image, scale: result.scale, screenRect: result.screenRect)
    }

    nonisolated static func ocrCopiedToastMessage(for result: TextRecognitionResult) -> String {
        switch result.kind {
        case .qrCode:
            CCXL10n.text("QR Copied", zh: "已拷贝二维码")
        case .text:
            CCXL10n.text("Copied to Clipboard", zh: "已拷贝到剪贴板")
        }
    }

    func recognizeAndCopyText(from image: CGImage) {
        ocrTask?.cancel()
        let taskID = UUID()
        ocrTaskID = taskID
        let revision = clipboardStore.clipboardRevision
        let ocrToken = activityArbiter.begin(.ocrTask)
        ocrTask = Task { @MainActor [weak self] in
            let progressTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, let self, self.ocrTaskID == taskID else { return }
                self.toast.showProgress(CCXL10n.text("Recognizing Text…", zh: "正在识别文字…"))
            }
            defer {
                progressTask.cancel()
                if let self, self.ocrTaskID == taskID {
                    self.ocrTask = nil
                }
                ocrToken.end()
            }
            guard let self else { return }

            do {
                let result = try await TextRecognizer.recognize(in: image)
                guard !Task.isCancelled, self.ocrTaskID == taskID else { return }
                progressTask.cancel()
                if result.text.isEmpty {
                    self.toast.show(CCXL10n.text("No Text Found", zh: "未识别到文字"), symbolName: "exclamationmark.circle")
                } else {
                    let outcome = self.clipboardStore.copyText(result.text, ifUnchangedSince: revision)
                    guard outcome == .copied else { return self.showCopyIssue(outcome) }
                    self.settingsController?.updateHasClearableHistory(self.hasClearableCCXHistory)
                    let symbolName = result.kind == .qrCode ? "qrcode.viewfinder" : "text.viewfinder"
                    self.toast.show(Self.ocrCopiedToastMessage(for: result), symbolName: symbolName)
                    self.menuBarController?.refresh()
                }
            } catch is CancellationError {
                if self.ocrTaskID == taskID {
                    self.toast.hide()
                }
                return
            } catch {
                guard !Task.isCancelled, self.ocrTaskID == taskID else { return }
                progressTask.cancel()
                self.toast.show(CCXL10n.text("OCR Failed", zh: "文字识别失败"), symbolName: "exclamationmark.triangle")
            }
        }
    }

    private func startRecordingSession(region: RecordingRegion) {
        let recordingToken = activityArbiter.begin(.recordingSession)
        recordingCoordinator.startSession(region: region) { [weak self] outcome in
            defer { recordingToken.end() }
            self?.handleRecordingOutcome(outcome)
        }
    }

    private func handleRecordingOutcome(_ outcome: RecordingOutcome) {
        switch outcome {
        case .copy(let result):
            fileSaveCoordinator.copyRecordingToPasteboard(result)
        case .save(let result):
            fileSaveCoordinator.presentSavePanel(for: result)
        case .quickSave(let result):
            fileSaveCoordinator.quickSaveRecording(result, revealInFinder: false)
        case .reveal(let result):
            fileSaveCoordinator.quickSaveRecording(result, revealInFinder: true)
        case .switchToSnip(let region):
            startSnip(initialSelection: (displayID: region.displayID, localRect: region.localRect))
        case .permissionDenied:
            menuBarController?.refresh()
            toast.show(CCXL10n.text("Screen Recording Needed", zh: "需要屏幕录制权限"), symbolName: "exclamationmark.triangle")
            showOnboarding(startingAt: .permissions)
        case .failed(let message):
            let notice = AppFileSaveCoordinator.userFriendlyNotice(message)
            toast.show(
                CCXL10n.text("Recording Failed: \(notice)", zh: "录屏失败：\(notice)"),
                symbolName: "exclamationmark.triangle"
            )
        case .cancelled:
            break
        }
        menuBarController?.refresh()
    }
}
