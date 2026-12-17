import AppKit
import CCXCore
import Foundation

extension RecordingCoordinator {
    // MARK: - Discard Confirmation & Countdown Skip

    var requiresDiscardConfirmation: Bool {
        switch phase {
        case .completed, .finalizing:
            true
        case .recording, .paused:
            currentElapsedSeconds() >= Self.discardConfirmationThresholdSeconds
        case .ready, .countdown:
            false
        }
    }

    func requestUserDiscard() {
        guard isSessionActive, !isSavePanelInFlight, !isDiscardConfirmationInFlight else { return }
        if requiresDiscardConfirmation {
            let generation = sessionGeneration
            let originalPhase = phase
            let previousApp = Self.frontmostExternalApplication()
            let pausedForDiscardPrompt: Bool
            if case .recording = originalPhase {
                pauseActiveRecording()
                pausedForDiscardPrompt = true
            } else {
                pausedForDiscardPrompt = false
            }

            isDiscardConfirmationInFlight = true
            let confirmed = confirmDiscardHandler?() ?? Self.presentDiscardConfirmationAlert(for: originalPhase)
            if sessionGeneration == generation {
                isDiscardConfirmationInFlight = false
            }
            guard isSessionActive, sessionGeneration == generation else { return }
            guard confirmed else {
                if pausedForDiscardPrompt, case .paused = phase {
                    resumePausedRecording()
                }
                switch phase {
                case .recording, .paused, .finalizing:
                    controlPanel?.resignKeyFocusIfNeeded()
                    reactivatePreviousApplication(previousApp)
                case .ready, .countdown, .completed:
                    controlPanel?.makeKeyAndOrderFront(nil)
                }
                return
            }
            tearDown(outcome: .cancelled, deleteStagedFile: true)
            reactivatePreviousApplication(previousApp)
            return
        }
        tearDown(outcome: .cancelled, deleteStagedFile: true)
    }

    private static func frontmostExternalApplication() -> NSRunningApplication? {
        guard let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else {
            return nil
        }
        return frontmost
    }

    private func reactivatePreviousApplication(_ app: NSRunningApplication?) {
        if let handler = reactivatePreviousAppHandlerForTesting {
            handler(app)
            return
        }
        _ = app?.activate(options: [])
    }

    static func makeDiscardConfirmationAlert(for phase: RecordingPhase) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = CCXL10n.text("Discard Recording?", zh: "丢弃录屏？")
        switch phase {
        case .completed:
            alert.informativeText = CCXL10n.text(
                "This unsaved recording will be permanently deleted.",
                zh: "这段尚未保存的录屏将被永久删除。"
            )
        case .finalizing:
            alert.informativeText = CCXL10n.text(
                "This recording is still finalizing. Discarding now will permanently delete it.",
                zh: "这段录屏仍在生成中，丢弃后将被永久删除。"
            )
        case .ready, .countdown, .recording, .paused:
            alert.informativeText = CCXL10n.text(
                "Discarding now will permanently delete the recording in progress.",
                zh: "现在丢弃将永久删除正在录制的内容。"
            )
        }
        _ = alert.addButton(withTitle: CCXL10n.text("Keep", zh: "保留"))
        let discardButton = alert.addButton(withTitle: CCXL10n.text("Discard", zh: "丢弃"))
        discardButton.hasDestructiveAction = true
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return alert
    }

    private static func presentDiscardConfirmationAlert(for phase: RecordingPhase) -> Bool {
        let alert = makeDiscardConfirmationAlert(for: phase)
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }

    func skipCountdownAndStartRecording() {
        guard isSessionActive, case .countdown = phase, !hasLaunchedCaptureForCurrentStart, let region else {
            return
        }
        let runSettings = pendingCountdownSettings ?? effectiveSettings ?? resolveSyncMicrophoneSettings(from: settings)
        launchCaptureFromStart(region: region, settings: runSettings, generation: sessionGeneration)
    }

    // MARK: - Display Reconfiguration & Screen Lookup

    func installScreenParametersObserver() {
        removeScreenParametersObserver()
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenParametersChanged()
            }
        }
    }

    func removeScreenParametersObserver() {
        let observer = teardownState.withLock { state -> UncheckedSendableBox<NSObjectProtocol>? in
            let existing = state.screenParametersObserver
            state.screenParametersObserver = nil
            return existing
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer.value)
        }
    }

    func handleScreenParametersChanged() {
        guard isSessionActive, let currentRegion = region else { return }
        let matchedScreen = screenLookupForTesting?(currentRegion.displayID) ?? Self.exactScreen(for: currentRegion.displayID)
        guard let matchedScreen else {
            let isInCountdown: Bool
            if case .countdown = phase { isInCountdown = true } else { isInCountdown = false }
            if phase == .ready || isInCountdown {
                onNotice?(
                    CCXL10n.text("Display Disconnected", zh: "显示器已断开"),
                    "display.trianglebadge.exclamationmark"
                )
                cancelActiveSession()
            } else if isRecordingOrPaused {
                isBorderHiddenForDisconnectedDisplay = true
                borderPanel?.orderOut(nil)
                if let fallbackScreen = NSScreen.main {
                    controlPanel?.updateVisibleFrame(fallbackScreen.visibleFrame)
                }
                onNotice?(
                    CCXL10n.text("Display Disconnected — Saving Recording…", zh: "显示器已断开，正在保存录屏…"),
                    "display.trianglebadge.exclamationmark"
                )
                stopActiveRecording()
            } else {
                isBorderHiddenForDisconnectedDisplay = true
                borderPanel?.orderOut(nil)
                if let fallbackScreen = NSScreen.main {
                    controlPanel?.updateVisibleFrame(fallbackScreen.visibleFrame)
                }
            }
            return
        }

        if phase == .ready && !isStartingRecording {
            let refreshed = RecordingRegion(
                displayID: currentRegion.displayID,
                displayFrame: matchedScreen.frame,
                localRect: currentRegion.localRect,
                screenRect: currentRegion.screenRect,
                scale: matchedScreen.backingScaleFactor
            ).updating(localRect: currentRegion.localRect)
            region = refreshed
            borderPanel?.updateDisplayBounds(
                region: refreshed,
                topInset: matchedScreen.safeAreaInsets.top,
                settings: settings
            )
            if let synced = borderPanel?.currentRegion {
                region = synced
                controlPanel?.updateVisibleFrame(matchedScreen.visibleFrame)
                controlPanel?.updateCaptureRect(synced.screenRect)
                borderPanel?.updateHUDFrame(controlPanel?.visibleHUDFrameInScreen)
            }
        } else {
            controlPanel?.updateVisibleFrame(matchedScreen.visibleFrame)
        }
    }

    static func exactScreen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return CGDirectDisplayID(number.uint32Value) == displayID
        }
    }

    static func screen(for region: RecordingRegion) -> NSScreen? {
        if let matched = exactScreen(for: region.displayID) {
            return matched
        }
        return NSScreen.screens.first { $0.frame.intersects(region.screenRect) } ?? NSScreen.main
    }

    // MARK: - Keyboard Routing & Event Monitors

    /// Returns `true` only when a global `Esc` key press should cancel the session
    /// (limited to unmodified `Esc` in `.ready` or `.countdown` phase when no menu is open).
    func shouldHandleGlobalEscape(modifiers: NSEvent.ModifierFlags) -> Bool {
        let normalizedMods = modifiers
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        guard normalizedMods.isEmpty else { return false }
        guard isSessionActive else { return false }
        switch phase {
        case .ready:
            guard !isStartingRecording else { return false }
        case .countdown:
            break
        case .recording, .paused, .finalizing, .completed:
            return false
        }
        guard controlPanel?.isPopupMenuOpen != true else { return false }
        return true
    }

    /// Evaluates whether a local key-down event belongs to the recording HUD/border and handles it.
    func handleLocalKeyDown(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        chars: String,
        windowNumber: Int,
        isEditingText: Bool
    ) -> Bool {
        guard isSessionActive else { return false }
        guard !isSavePanelInFlight, !isDiscardConfirmationInFlight else { return false }
        guard !isEditingText else { return false }
        guard controlPanel?.isPopupMenuOpen != true else { return false }

        let borderWinNum = borderPanel?.windowNumber ?? 0
        let controlWinNum = controlPanel?.windowNumber ?? 0
        guard windowNumber > 0,
              (borderWinNum > 0 && windowNumber == borderWinNum) ||
              (controlWinNum > 0 && windowNumber == controlWinNum)
        else {
            return false
        }

        let mods = modifiers
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])

        if keyCode == 53 && mods.isEmpty { // Escape
            switch phase {
            case .ready:
                if borderPanel?.isActivelyAdjusting == true {
                    if let restored = borderPanel?.cancelActiveAdjustment() {
                        region = restored
                    }
                    return true
                }
                requestUserDiscard()
                return true
            case .countdown, .recording, .paused, .completed:
                requestUserDiscard()
                return true
            case .finalizing:
                // Never abort active finalization on accidental Escape.
                return false
            }
        }

        switch phase {
        case .ready:
            if isStartingRecording {
                return false
            }
            if borderPanel?.isActivelyAdjusting == true {
                if keyCode == 49 {
                    // Let `RecordingBorderView` handle Space to move the redraw origin.
                    return false
                }
                if keyCode == 36 || keyCode == 76 || (123...126).contains(keyCode)
                    || (mods == .command && chars == "a")
                    || (mods.isEmpty && chars == "s") {
                    return true
                }
                return false
            }
            if (keyCode == 36 || keyCode == 76 || keyCode == 49) && mods.isEmpty {
                beginRecording()
                return true
            }
            if mods.isEmpty && chars == "s" {
                switchToSnip()
                return true
            }
            if (123...126).contains(keyCode), mods.isSubset(of: [.shift, .option]) {
                let step: CGFloat = mods.contains(.shift) ? 10 : 1
                let updated: RecordingRegion?
                if mods.contains(.option) {
                    let (dw, dh): (CGFloat, CGFloat) = switch keyCode {
                    case 123: (-step, 0)
                    case 124: (step, 0)
                    case 125: (0, -step)
                    case 126: (0, step)
                    default: (0, 0)
                    }
                    updated = borderPanel?.resizeBy(dw: dw, dh: dh)
                } else {
                    let (dx, dy): (CGFloat, CGFloat) = switch keyCode {
                    case 123: (-step, 0)
                    case 124: (step, 0)
                    case 125: (0, -step)
                    case 126: (0, step)
                    default: (0, 0)
                    }
                    updated = borderPanel?.nudge(dx: dx, dy: dy)
                }
                if let updated {
                    region = updated
                    controlPanel?.updateCaptureRect(updated.screenRect)
                    borderPanel?.updateHUDFrame(controlPanel?.visibleHUDFrameInScreen)
                }
                return true
            }
            if mods == .command && chars == "a" {
                if let updated = borderPanel?.selectAll() {
                    region = updated
                    controlPanel?.updateCaptureRect(updated.screenRect)
                    borderPanel?.updateHUDFrame(controlPanel?.visibleHUDFrameInScreen)
                }
                return true
            }
            if mods == .command && chars == "w" {
                requestUserDiscard()
                return true
            }

        case .recording, .paused:
            if keyCode == 49 && mods.isEmpty {
                togglePause()
                return true
            }
            if (keyCode == 36 || keyCode == 76) && mods.isEmpty {
                stopActiveRecording()
                return true
            }
            if mods == .command && chars == "w" {
                requestUserDiscard()
                return true
            }

        case .countdown:
            if (keyCode == 36 || keyCode == 76 || keyCode == 49) && mods.isEmpty {
                skipCountdownAndStartRecording()
                return true
            }
            if mods == .command && chars == "w" {
                requestUserDiscard()
                return true
            }
            return false

        case .finalizing:
            return false

        case .completed:
            if (keyCode == 36 || keyCode == 76) && mods.isEmpty {
                emitCompleted(.quickSave)
                return true
            }
            if mods == [.command, .shift] && chars == "s" {
                emitCompleted(.quickSave)
                return true
            }
            if mods == .command {
                switch chars {
                case "c":
                    emitCompleted(.copy)
                    return true
                case "s":
                    emitCompleted(.save)
                    return true
                case "r":
                    emitCompleted(.reveal)
                    return true
                case "w":
                    requestUserDiscard()
                    return true
                default:
                    break
                }
            }
        }
        return false
    }

    func installMonitors() {
        removeMonitors()

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            let mods = event.modifierFlags
            Task { @MainActor [weak self] in
                guard let self, self.shouldHandleGlobalEscape(modifiers: mods) else { return }
                if self.borderPanel?.isActivelyAdjusting == true {
                    if let restored = self.borderPanel?.cancelActiveAdjustment() {
                        self.region = restored
                    }
                } else {
                    self.cancelActiveSession()
                }
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let mods = event.modifierFlags
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            let windowNumber = event.windowNumber

            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                let isEditingText = NSApp.keyWindow?.firstResponder is NSTextView
                return self.handleLocalKeyDown(
                    keyCode: keyCode,
                    modifiers: mods,
                    chars: chars,
                    windowNumber: windowNumber,
                    isEditingText: isEditingText
                )
            }
            return consumed ? nil : event
        }
    }

    func removeGlobalKeyMonitor() {
        let monitor = teardownState.withLock { state -> UncheckedSendableBox<Any>? in
            let existing = state.globalKeyMonitor
            state.globalKeyMonitor = nil
            return existing
        }
        if let monitor {
            NSEvent.removeMonitor(monitor.value)
        }
    }

    func removeMonitors() {
        let monitors = teardownState.withLock { state -> (UncheckedSendableBox<Any>?, UncheckedSendableBox<Any>?) in
            let existing = (state.globalKeyMonitor, state.localKeyMonitor)
            state.globalKeyMonitor = nil
            state.localKeyMonitor = nil
            return existing
        }
        if let global = monitors.0 { NSEvent.removeMonitor(global.value) }
        if let local = monitors.1 { NSEvent.removeMonitor(local.value) }
    }
}
