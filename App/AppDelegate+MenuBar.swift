import AppKit
import CCXCore
import CCXPin
import CCXRecord

// MARK: - Pin Actions, Auxiliary Windows & Relaunch

extension AppDelegate {
    static func makeTerminationRecordingAlert(isActiveRecording: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        if isActiveRecording {
            alert.messageText = CCXL10n.text("Recording in Progress", zh: "正在录屏")
            alert.informativeText = CCXL10n.text(
                "Quitting CCX now will discard the active recording.",
                zh: "现在退出 CCX 将丢弃当前正在录制的内容。"
            )
            alert.addButton(withTitle: CCXL10n.text("Keep Recording", zh: "继续录制"))
        } else {
            alert.messageText = CCXL10n.text("Unsaved Recording", zh: "未保存的录屏")
            alert.informativeText = CCXL10n.text(
                "Quitting CCX now will discard the unsaved recording.",
                zh: "现在退出 CCX 将丢弃尚未保存的录屏。"
            )
            alert.addButton(withTitle: CCXL10n.text("Keep Recording", zh: "保留录屏"))
        }
        let discardButton = alert.addButton(withTitle: CCXL10n.text("Discard & Quit", zh: "丢弃并退出"))
        discardButton.hasDestructiveAction = true
        // `.canJoinAllSpaces` and `.moveToActiveSpace` are mutually exclusive in AppKit;
        // `.canJoinAllSpaces` + `.fullScreenAuxiliary` keeps the alert visible over full-screen Spaces.
        alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return alert
    }

    static func finalizeUpdateOnTerminate(
        isRelaunching: Bool,
        applyPreparedUpdate: (Bool) -> Bool,
        cleanupUninstalledStaging: () -> Void,
        spawnRelaunchHelper: () -> Void
    ) {
        if isRelaunching {
            if !applyPreparedUpdate(true) {
                cleanupUninstalledStaging()
                spawnRelaunchHelper()
            }
        } else if !applyPreparedUpdate(false) {
            cleanupUninstalledStaging()
        }
    }

    func pinFromClipboard() {
        switch pinManager.pinNextAvailable() {
        case .pinned:
            break
        case .originalUnavailable:
            showCopyIssue(.unavailable)
        case .allAlreadyPinned:
            toast.show(CCXL10n.text("All Items Already Pinned", zh: "全部内容均已贴图"), symbolName: "checkmark.circle")
        case .nothingAvailable:
            toast.show(CCXL10n.text("Nothing to Pin", zh: "剪贴板无可贴图内容"), symbolName: "exclamationmark.circle")
        }
        menuBarController?.refresh()
    }

    func toggleAllPins() {
        guard pinManager.pinCount > 0 else {
            toast.show(CCXL10n.text("No Active Pins", zh: "当前无悬浮贴图"), symbolName: "pin.slash")
            return
        }
        pinManager.toggleVisibilityOfAllPins()
    }

    func unlockClickThroughPins() {
        guard pinManager.hasClickThroughPins else {
            toast.show(
                CCXL10n.text("No Click-Through Pins", zh: "没有穿透贴图"),
                symbolName: "cursorarrow.click"
            )
            return
        }
        pinManager.disableClickThroughForAllPins()
        toast.show(CCXL10n.text("Click-Through Disabled", zh: "已解除鼠标穿透"), symbolName: "cursorarrow.click")
    }

    private func copyVersionInfo(_ version: String) {
        guard clipboardStore.copyText(version) else { return showCopyIssue(.failed) }
        settingsController?.updateHasClearableHistory(hasClearableCCXHistory)
        toast.show(CCXL10n.text("Copied \(version)", zh: "已拷贝 \(version)"), symbolName: "doc.on.doc")
        menuBarController?.refresh()
    }

    func relaunchApplication(forPermissionRetry: Bool = false) {
        switch Self.evaluateRelaunchGuard(
            validatedBundlePath: AppRelauncher.validatedBundlePath(),
            activityArbiter: activityArbiter,
            isPresentingSavePanel: fileSaveCoordinator.isPresentingSavePanel,
            hasPendingRecordingSaves: fileSaveCoordinator.hasPendingSaves
        ) {
        case .missingValidBundle:
            NSSound.beep()
            return
        case .blockedByActiveWork:
            showTerminationBlockedToast()
            return
        case .allowed:
            break
        }
        if forPermissionRetry {
            PermissionStatusModel.markPendingScreenRecordingRelaunch()
        }
        isRelaunching = true
        NSApp.terminate(nil)
    }

    private func handlePermissionResetResult(_ succeeded: Bool) {
        if succeeded {
            toast.show(
                CCXL10n.text(
                    "Old Permission Cleared — Enable CCX & Relaunch",
                    zh: "已重置旧权限，请重新勾选 CCX 并重启"
                ),
                symbolName: "arrow.counterclockwise.circle.fill"
            )
        } else {
            toast.show(
                CCXL10n.text(
                    "Remove CCX (−) in Settings, Then Re-add",
                    zh: "请在系统设置点 − 移除 CCX 后重新添加"
                ),
                symbolName: "exclamationmark.triangle"
            )
        }
    }

    func showOnboarding(
        startingAt step: OnboardingStep = .welcome,
        anchor: OnboardingAnchor = .centeredOnActiveScreen,
        detectedStaleScreenRecording: Bool = false
    ) {
        recordingCoordinator.cancelIfInReadyPhase()
        let combo = hotKeyCoordinator.currentSnipCombo
        if onboardingController == nil {
            let controller = OnboardingWindowController(
                permissions: permissionStatusModel,
                snipCombo: combo,
                onComplete: {
                    UserDefaults.standard.set(true, forKey: Self.hasCompletedOnboardingKey)
                },
                onTrySnip: { [weak self] in
                    UserDefaults.standard.set(true, forKey: Self.hasCompletedOnboardingKey)
                    self?.scheduleDelayedLaunch(milliseconds: 220) {
                        self?.startSnip()
                    }
                },
                onRelaunch: { [weak self] in
                    self?.relaunchApplication(forPermissionRetry: true)
                },
                onPermissionReset: { [weak self] succeeded in
                    self?.handlePermissionResetResult(succeeded)
                }
            )
            controller.onWindowVisibilityChanged = { [weak self] visible in
                self?.activityArbiter.setCondition(.onboardingWindow, active: visible)
            }
            onboardingController = controller
        } else {
            onboardingController?.updateSnipCombo(combo)
        }
        onboardingController?.show(
            startingAt: step,
            anchor: anchor,
            detectedStaleScreenRecording: detectedStaleScreenRecording
        )
    }

    func showReleaseNotes(anchoredToWindowFrame parentFrame: NSRect? = nil) {
        recordingCoordinator.cancelIfInReadyPhase()
        if releaseNotesController == nil {
            let controller = ReleaseNotesWindowController(
                updateManager: updateManager,
                onCopyVersion: { [weak self] version in
                    self?.copyVersionInfo(version)
                }
            )
            controller.onWindowVisibilityChanged = { [weak self] visible in
                self?.activityArbiter.setCondition(.releaseNotesWindow, active: visible)
            }
            releaseNotesController = controller
        }
        releaseNotesController?.show(anchoredToWindowFrame: parentFrame)
    }

    static func makeResourceMetricsInput(
        historyCount: Int,
        maxHistoryCount: Int,
        activePinCount: Int,
        retentionPolicy: SnipHistoryRetention,
        historyDirectoryURL: URL = ClipboardStore.defaultHistoryDirectoryURL(),
        pasteboardDirectoryURL: URL = AppFileSaveCoordinator.defaultPasteboardRecordingsDirectoryURL(),
        recordingStagingDirectoryURL: URL = RecordingCoordinator.stagingDirectoryURL(),
        updatesDirectoryURL: URL = AppUpdateInstaller.updatesRootDirectoryURL()
    ) -> SettingsResourceMetricsInput {
        SettingsResourceMetricsInput(
            historyCount: historyCount,
            maxHistoryCount: maxHistoryCount,
            activePinCount: activePinCount,
            cacheDirectories: [
                historyDirectoryURL,
                pasteboardDirectoryURL,
                recordingStagingDirectoryURL,
                updatesDirectoryURL,
            ],
            retentionPolicy: retentionPolicy,
            measureDiskCacheBytes: {
                let historyAndStagingBytes = AppResourceMonitor.totalRegularFilesByteSize(
                    in: [historyDirectoryURL, recordingStagingDirectoryURL]
                )
                let pasteboardBytes = AppFileSaveCoordinator.measurePasteboardCacheBytes(in: pasteboardDirectoryURL)
                let updatesBytes = AppResourceMonitor.totalRegularFilesByteSizeRecursive(in: [updatesDirectoryURL])
                let (subtotal, overflow1) = historyAndStagingBytes.addingReportingOverflow(pasteboardBytes)
                if overflow1 {
                    return UInt64.max
                }
                let (total, overflow2) = subtotal.addingReportingOverflow(updatesBytes)
                return overflow2 ? UInt64.max : total
            }
        )
    }

    func applyHistoryRetentionPolicy(_ policy: SnipHistoryRetention) {
        clipboardStore.retentionPolicy = policy
        fileSaveCoordinator.handleRetentionPolicyChanged(policy)
        settingsController?.updateHistoryPrivacy(
            retention: clipboardStore.retentionPolicy,
            concealClipboard: clipboardStore.concealFromClipboardManagers
        )
        settingsController?.updateHasClearableHistory(hasClearableCCXHistory)
        settingsController?.refreshResourceUsage(scheduleFollowUp: true)
    }

    func startDelayedSnip(
        duration: DelayedSnipDuration?,
        initialSelection: (displayID: CGDirectDisplayID, localRect: CGRect)? = nil
    ) {
        guard prepareForCaptureSession() else { return }
        delayedSnipController.start(duration: duration, initialSelection: initialSelection)
        settingsController?.updateDelayedSnipDuration(delayedSnipController.defaultDuration)
    }

    func applyDelayedSnipDuration(_ duration: DelayedSnipDuration) {
        delayedSnipController.setDefaultDuration(duration)
        settingsController?.updateDelayedSnipDuration(duration)
        menuBarController?.updateDelayedSnipState(
            remainingSeconds: delayedSnipController.remainingSeconds,
            defaultDuration: duration
        )
    }

    func applyLanguagePreference(_ preference: CCXLanguagePreference) {
        CCXL10n.preferredLanguage = preference
        settingsController?.updateLanguagePreference(preference)
        menuBarController?.handleLanguageChanged()
        onboardingController?.handleLanguageChanged()
        releaseNotesController?.handleLanguageChanged()
        delayedSnipController.refreshLocalization()
        pinManager.refreshLocalization()
    }

    func showTerminationBlockedToast() {
        if activityArbiter.isActive(.savePanel) || fileSaveCoordinator.isPresentingSavePanel {
            if fileSaveCoordinator.focusActiveSavePanelIfPresent() {
                toast.show(
                    CCXL10n.text("Finish Save Dialog First", zh: "请先完成当前保存窗口"),
                    symbolName: "square.and.arrow.down"
                )
            } else {
                toast.show(
                    CCXL10n.text("Saving File — Please Wait", zh: "正在保存文件，请稍候"),
                    symbolName: "square.and.arrow.down"
                )
            }
        } else if activityArbiter.isActive(.backgroundExport) {
            toast.show(
                CCXL10n.text("Saving File — Please Wait", zh: "正在保存文件，请稍候"),
                symbolName: "square.and.arrow.down"
            )
        } else if activityArbiter.isActive(.scrollCapture) {
            toast.show(
                CCXL10n.text("Finish Scroll Capture First", zh: "请先完成当前长截屏"),
                symbolName: "scroll"
            )
        } else if recordingCoordinator.phase == .finalizing {
            toast.show(
                CCXL10n.text("Finishing Recording… Try Again Soon", zh: "正在生成录屏，请稍后再试"),
                symbolName: "hourglass"
            )
        } else if activityArbiter.isActive(.recordingSession) {
            toast.show(
                CCXL10n.text("Finish Active Recording First", zh: "请先结束当前录屏"),
                symbolName: "record.circle.fill"
            )
        } else {
            toast.show(
                CCXL10n.text("Finish Active Task First", zh: "请先完成当前操作"),
                symbolName: "hourglass"
            )
        }
    }

    func notifyBlockedByRecordingSession() {
        switch recordingCoordinator.phase {
        case .completed:
            recordingCoordinator.focusCompletedHUDIfPresent()
            toast.show(
                CCXL10n.text("Save or Discard Recording First", zh: "请先保存或丢弃当前录屏"),
                symbolName: "record.circle.fill"
            )
        case .finalizing:
            toast.show(
                CCXL10n.text("Finishing Recording… Try Again Soon", zh: "正在生成录屏，请稍后再试"),
                symbolName: "hourglass"
            )
        default:
            toast.show(
                CCXL10n.text("Finish Active Recording First", zh: "请先结束当前录屏"),
                symbolName: "record.circle.fill"
            )
        }
    }

    func pinImageOrNotify(
        _ image: CGImage,
        scale: CGFloat,
        at screenRect: CGRect?,
        contentIdentity: PinContentIdentity
    ) {
        let alreadyPinned = pinManager.existingPanel(matching: contentIdentity) != nil
        if !pinManager.pin(content: .image(image, scale: scale), at: screenRect, contentIdentity: contentIdentity),
           !alreadyPinned,
           pinManager.pinCount >= PinManager.maxActivePins {
            toast.show(
                CCXL10n.text("Pin Limit Reached", zh: "贴图数量已达上限"),
                symbolName: "exclamationmark.circle"
            )
        }
    }

    func clearAllHistoryFromSettings() {
        let clearedClipboard = clipboardStore.ownsCurrentPasteboardContent
        clipboardStore.clearHistoryAndOwnedClipboard()
        pinManager.clearClosedPinHistory()
        snipCoordinator.purgeCachedResources()
        let hasActiveRecordingOrExport = activityArbiter.isActive(.recordingSession)
            || activityArbiter.isActive(.savePanel)
            || activityArbiter.isActive(.backgroundExport)
        if !recordingCoordinator.isSessionActive && !hasActiveRecordingOrExport {
            RecordingCoordinator.cleanupTemporaryRecordings(olderThan: 0)
        }
        fileSaveCoordinator.scheduleClearPasteboardRecordings()
        menuBarController?.refresh()
        settingsController?.updateHasClearableHistory(hasClearableCCXHistory)
        settingsController?.refreshResourceUsage(scheduleFollowUp: true)
        toast.show(
            clearedClipboard
                ? CCXL10n.text("History & Clipboard Cleared", zh: "已清空记录与剪贴板")
                : CCXL10n.text("Snip History Cleared", zh: "已清空截屏记录"),
            symbolName: "trash"
        )
    }

    func showSettings(anchoredTo anchorRect: NSRect? = nil) {
        recordingCoordinator.cancelIfInReadyPhase()
        _ = delayedSnipController.reloadDefaultDurationFromDefaults()
        let hasClearable = hasClearableCCXHistory
        let recordingsFolderPath = fileSaveCoordinator.currentRecordingsFolderDisplayPath()
        let isCustomRecordingsFolder = fileSaveCoordinator.isUsingCustomRecordingsFolder
        if settingsController == nil {
            let controller = SettingsWindowController(
                permissions: permissionStatusModel,
                updateManager: updateManager,
                snipCombo: hotKeyCoordinator.currentSnipCombo,
                isSnipHotKeyRegistered: hotKeyCoordinator.isSnipRegistered,
                optionalBindings: hotKeyCoordinator.currentOptionalBindings(),
                unregisteredOptionalActions: hotKeyCoordinator.currentUnregisteredOptionalActions(),
                hasClearableHistory: hasClearable,
                recordingsFolderPath: recordingsFolderPath,
                isCustomRecordingsFolder: isCustomRecordingsFolder,
                historyRetention: clipboardStore.retentionPolicy,
                concealClipboard: clipboardStore.concealFromClipboardManagers,
                languagePreference: CCXL10n.preferredLanguage,
                delayedSnipDuration: delayedSnipController.defaultDuration,
                resourceMetricsProvider: { [weak self] in
                    guard let self else { return .empty }
                    return Self.makeResourceMetricsInput(
                        historyCount: self.clipboardStore.history.count,
                        maxHistoryCount: self.clipboardStore.maxHistoryCount,
                        activePinCount: self.pinManager.pinCount,
                        retentionPolicy: self.clipboardStore.retentionPolicy,
                        pasteboardDirectoryURL: self.fileSaveCoordinator.pasteboardRecordingsDirectoryURL
                    )
                },
                onBeginShortcutRecording: { [weak self] in
                    self?.hotKeyCoordinator.beginShortcutRecording()
                },
                onEndShortcutRecording: { [weak self] in
                    self?.hotKeyCoordinator.endShortcutRecording()
                },
                onChangeHotKey: { [weak self] action, candidate in
                    self?.hotKeyCoordinator.changeHotKey(to: candidate, for: action)
                },
                onResetSnipHotKey: { [weak self] in
                    self?.hotKeyCoordinator.resetSnipHotKey()
                },
                onRetryHotKey: { [weak self] action in
                    self?.hotKeyCoordinator.retryRegistration(for: action) ?? false
                },
                onOpenRecordingsFolder: { [weak self] in
                    self?.fileSaveCoordinator.openRecordingsFolder()
                },
                onChooseRecordingsFolder: { [weak self] in
                    self?.fileSaveCoordinator.chooseRecordingsFolder()
                },
                onResetRecordingsFolder: { [weak self] in
                    self?.fileSaveCoordinator.resetRecordingsFolder()
                },
                onCopyRecordingsFolderPath: { [weak self] in
                    self?.fileSaveCoordinator.copyRecordingsFolderPath()
                },
                onCopyVersion: { [weak self] version in
                    self?.copyVersionInfo(version)
                },
                onOpenReleaseNotes: { [weak self] settingsFrame in
                    self?.showReleaseNotes(anchoredToWindowFrame: settingsFrame)
                },
                onOpenGuide: { [weak self] settingsFrame in
                    guard let self else { return }
                    let status = PermissionManager.currentStatus()
                    let allGranted = status.screenRecording && status.accessibility
                    let anchor: OnboardingAnchor = settingsFrame.map { .centeredOnWindow($0) }
                        ?? .centeredOnActiveScreen
                    self.showOnboarding(
                        startingAt: allGranted ? .welcome : .permissions,
                        anchor: anchor
                    )
                },
                onClearHistory: { [weak self] in
                    self?.clearAllHistoryFromSettings()
                },
                onChangeLanguage: { [weak self] preference in
                    self?.applyLanguagePreference(preference)
                },
                onChangeHistoryRetention: { [weak self] policy in
                    self?.applyHistoryRetentionPolicy(policy)
                },
                onToggleConcealClipboard: { [weak self] concealed in
                    self?.clipboardStore.concealFromClipboardManagers = concealed
                },
                onRelaunch: { [weak self] in
                    self?.relaunchApplication(forPermissionRetry: true)
                },
                onPermissionReset: { [weak self] succeeded in
                    self?.handlePermissionResetResult(succeeded)
                },
                onChangeDelayedSnipDuration: { [weak self] duration in
                    self?.applyDelayedSnipDuration(duration)
                }
            )
            controller.onWindowVisibilityChanged = { [weak self] visible in
                self?.activityArbiter.setCondition(.settingsWindow, active: visible)
            }
            settingsController = controller
        } else {
            settingsController?.updateAllHotKeys(
                snipCombo: hotKeyCoordinator.currentSnipCombo,
                isSnipRegistered: hotKeyCoordinator.isSnipRegistered,
                optionalBindings: hotKeyCoordinator.currentOptionalBindings(),
                unregisteredOptionalActions: hotKeyCoordinator.currentUnregisteredOptionalActions()
            )
            settingsController?.updateHasClearableHistory(hasClearable)
            settingsController?.updateRecordingsFolder(recordingsFolderPath, isCustom: isCustomRecordingsFolder)
            settingsController?.updateHistoryPrivacy(
                retention: clipboardStore.retentionPolicy,
                concealClipboard: clipboardStore.concealFromClipboardManagers
            )
            if settingsController?.hotKeyState.languagePreference != CCXL10n.preferredLanguage {
                settingsController?.updateLanguagePreference(CCXL10n.preferredLanguage)
            }
            settingsController?.updateDelayedSnipDuration(delayedSnipController.defaultDuration)
        }
        settingsController?.show(anchoredTo: anchorRect)
    }
}

// MARK: - MenuBarControllerDelegate

extension AppDelegate: MenuBarControllerDelegate {
    func menuBarRequestedSnip() {
        if recordingCoordinator.isSessionActive, recordingCoordinator.phase == .ready {
            recordingCoordinator.switchToSnip()
            return
        }
        scheduleDelayedLaunch(milliseconds: 120) { [weak self] in
            self?.startSnip()
        }
    }

    func menuBarRequestedDelayedSnip(duration: DelayedSnipDuration) {
        scheduleDelayedLaunch(milliseconds: 120) { [weak self] in
            self?.startDelayedSnip(duration: duration)
        }
    }

    func menuBarRequestedSnipNowFromCountdown() {
        delayedSnipController.triggerNow()
    }

    func menuBarRequestedCancelDelayedSnip() {
        delayedSnipController.cancel(notify: true)
    }

    func menuBarRequestedRecord() {
        scheduleDelayedLaunch(milliseconds: 120) { [weak self] in
            self?.startRecordSelection()
        }
    }

    func menuBarRequestedOpenRecordingsFolder() {
        fileSaveCoordinator.openRecordingsFolder()
    }

    func menuBarRequestedStopRecording() {
        recordingCoordinator.stopActiveRecording()
    }

    func menuBarRequestedTogglePauseRecording() {
        recordingCoordinator.togglePause()
    }

    func menuBarRequestedDiscardRecording() {
        recordingCoordinator.requestDiscardActiveSession()
    }

    func menuBarRequestedPinFromClipboard() {
        pinFromClipboard()
    }

    func menuBarRequestedClearClipboard() {
        clipboardStore.clearClipboard()
        fileSaveCoordinator.scheduleClearPasteboardRecordings()
        menuBarController?.refresh()
        settingsController?.updateHasClearableHistory(hasClearableCCXHistory)
        settingsController?.refreshResourceUsage(scheduleFollowUp: true)
        toast.show(CCXL10n.text("Clipboard Cleared", zh: "已清空剪贴板"), symbolName: "trash")
    }

    func menuBarRequestedPinHistoryEntry(_ entry: SnipHistoryEntry) {
        guard let image = clipboardStore.historyImage(for: entry) else { return showCopyIssue(.unavailable) }
        pinImageOrNotify(image, scale: entry.scale, at: nil, contentIdentity: entry.pinIdentity)
    }

    @discardableResult
    func copyHistoryEntryFromMenuBar(_ entry: SnipHistoryEntry) -> ClipboardStore.CopyResult {
        let result = clipboardStore.copyHistoryEntry(entry)
        guard result == .copied else {
            showCopyIssue(result)
            return result
        }
        menuBarController?.refresh()
        settingsController?.updateHasClearableHistory(hasClearableCCXHistory)
        toast.show(CCXL10n.text("Copied to Clipboard", zh: "已拷贝到剪贴板"))
        return result
    }

    func menuBarRequestedCopyHistoryEntry(_ entry: SnipHistoryEntry) {
        _ = copyHistoryEntryFromMenuBar(entry)
    }

    func menuBarRequestedSaveHistoryEntry(_ entry: SnipHistoryEntry) {
        guard let image = clipboardStore.historyImage(for: entry) else { return showCopyIssue(.unavailable) }
        fileSaveCoordinator.presentSavePanel(for: image)
    }

    func menuBarRequestedOCRHistoryEntry(_ entry: SnipHistoryEntry) {
        guard let image = clipboardStore.historyImage(for: entry) else { return showCopyIssue(.unavailable) }
        recognizeAndCopyText(from: image)
    }

    func menuBarRequestedClearHistory() {
        clipboardStore.clearHistory()
        snipCoordinator.purgeCachedResources()
        menuBarController?.refresh()
        settingsController?.updateHasClearableHistory(hasClearableCCXHistory)
        settingsController?.refreshResourceUsage(scheduleFollowUp: true)
        toast.show(CCXL10n.text("Recent Snips Cleared", zh: "已清空最近截屏"), symbolName: "trash")
    }

    func menuBarRequestedToggleAllPins() {
        toggleAllPins()
    }

    func menuBarRequestedUnlockClickThrough() {
        unlockClickThroughPins()
    }

    func menuBarRequestedCloseAllPins() {
        pinManager.closeAllPins()
    }

    func menuBarRequestedReopenClosedPin() {
        _ = pinManager.reopenLastClosedPin()
    }

    func menuBarRequestedPermissionsGuide() {
        let status = PermissionManager.currentStatus()
        let allGranted = status.screenRecording && status.accessibility
        let anchor: OnboardingAnchor = menuBarController?.popoverAnchorScreenFrame.map { .belowMenuBar($0) }
            ?? .centeredOnActiveScreen
        showOnboarding(
            startingAt: allGranted ? .welcome : .permissions,
            anchor: anchor
        )
    }

    func menuBarRequestedSettings() {
        showSettings(anchoredTo: menuBarController?.popoverAnchorScreenFrame)
    }
}
