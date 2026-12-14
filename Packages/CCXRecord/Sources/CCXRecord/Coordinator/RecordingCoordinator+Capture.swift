import AppKit
import AVFoundation
import CCXCore
import Foundation
import ScreenCaptureKit

extension RecordingCoordinator {
    // MARK: - Capture Start & Countdown Orchestration

    func beginRecording() {
        guard isSessionActive,
              phase == .ready,
              !isStartingRecording,
              !(borderPanel?.isActivelyAdjusting ?? false),
              let region
        else { return }
        let generation = sessionGeneration
        isStartingRecording = true
        hasLaunchedCaptureForCurrentStart = false
        pendingCountdownSettings = nil
        borderPanel?.prepareForCapture(region: region)
        controlPanel?.setTemporarilyHidden(false)
        NSCursor.arrow.set()

        let delaySeconds = settings.countdownSeconds
        let needsAsyncMicPrompt = settings.effectiveMicrophone
            && PermissionManager.microphoneAuthorizationStatus() == .notDetermined

        if delaySeconds > 0 || needsAsyncMicPrompt {
            countdownTask?.cancel()
            let stepDuration = countdownStepDurationForTesting
            countdownTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, self.isSessionActive, self.sessionGeneration == generation else {
                    return
                }
                let runSettings = await self.resolveMicrophoneSettings(from: self.settings, generation: generation)
                guard let runSettings, !Task.isCancelled, self.isSessionActive, self.sessionGeneration == generation else {
                    return
                }

                if delaySeconds > 0 {
                    self.pendingCountdownSettings = runSettings
                    self.controlPanel?.makeKeyAndOrderFront(nil)
                    for remaining in stride(from: delaySeconds, through: 1, by: -1) {
                        guard !Task.isCancelled, self.isSessionActive, self.sessionGeneration == generation else {
                            return
                        }
                        self.phase = .countdown(remaining: remaining)
                        self.refreshChrome()
                        self.emitMenuBarStatus()
                        do {
                            try await Task.sleep(for: stepDuration)
                        } catch {
                            return
                        }
                    }
                    guard !Task.isCancelled, self.isSessionActive, self.sessionGeneration == generation else {
                        return
                    }
                }
                self.launchCaptureFromStart(region: region, settings: runSettings, generation: generation)
            }
            return
        }

        let runSettings = resolveSyncMicrophoneSettings(from: settings)
        launchCaptureFromStart(region: region, settings: runSettings, generation: generation)
    }

    func launchCaptureFromStart(
        region: RecordingRegion,
        settings runSettings: RecordingSettings,
        generation: UInt64
    ) {
        guard isSessionActive, sessionGeneration == generation, !hasLaunchedCaptureForCurrentStart else {
            return
        }
        hasLaunchedCaptureForCurrentStart = true
        countdownTask?.cancel()
        countdownTask = nil
        pendingCountdownSettings = nil
        removeGlobalKeyMonitor()
        startRecordingCaptureFlow(region: region, settings: runSettings, generation: generation)
    }

    func resolveSyncMicrophoneSettings(from baseSettings: RecordingSettings) -> RecordingSettings {
        var runSettings = baseSettings
        guard runSettings.effectiveMicrophone else { return runSettings }
        switch PermissionManager.microphoneAuthorizationStatus() {
        case .authorized, .notDetermined:
            break
        case .denied, .restricted:
            runSettings.capturesMicrophone = false
            onNotice?(
                CCXL10n.text("Mic Off in Settings — No Mic Audio", zh: "系统设置已禁用麦克风，将无麦录制"),
                "mic.slash"
            )
        @unknown default:
            runSettings.capturesMicrophone = false
        }
        return runSettings
    }

    private func resolveMicrophoneSettings(
        from baseSettings: RecordingSettings,
        generation: UInt64
    ) async -> RecordingSettings? {
        var runSettings = baseSettings
        guard runSettings.effectiveMicrophone else { return runSettings }
        switch PermissionManager.microphoneAuthorizationStatus() {
        case .authorized:
            break
        case .notDetermined:
            let granted = await PermissionManager.requestMicrophoneAccess()
            guard isSessionActive, sessionGeneration == generation else {
                return nil
            }
            if !granted {
                runSettings.capturesMicrophone = false
                onNotice?(
                    CCXL10n.text("Mic Denied — Recording No Mic", zh: "未授权麦克风，将无麦录制"),
                    "mic.slash"
                )
            }
        case .denied, .restricted:
            runSettings.capturesMicrophone = false
            onNotice?(
                CCXL10n.text("Mic Off in Settings — No Mic Audio", zh: "系统设置已禁用麦克风，将无麦录制"),
                "mic.slash"
            )
        @unknown default:
            runSettings.capturesMicrophone = false
        }
        return runSettings
    }

    private func startRecordingCaptureFlow(
        region: RecordingRegion,
        settings runSettings: RecordingSettings,
        generation: UInt64
    ) {
        if let startCaptureHandlerForTesting {
            startCaptureHandlerForTesting(region, runSettings)
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.isSessionActive, self.sessionGeneration == generation else { return }
            switch self.phase {
            case .ready, .countdown:
                break
            case .recording, .paused, .finalizing, .completed:
                return
            }

            let stageDir = Self.stagingDirectoryURL()
            do {
                try RecordingFileSecurity.ensureSecureStagingDirectory(at: stageDir)
            } catch {
                guard self.isSessionActive, self.sessionGeneration == generation else { return }
                self.isStartingRecording = false
                self.tearDown(outcome: .failed(Self.userFacingErrorMessage(for: error)), deleteStagedFile: true)
                return
            }

            let stageURL = stageDir.appendingPathComponent(
                "\(RecordingFileSecurity.stagedFilePrefix)\(UUID().uuidString).\(runSettings.format.fileExtension)"
            )
            self.registerActiveStagedURL(stageURL)
            self.stagedFileURL = stageURL
            self.effectiveSettings = runSettings

            let newEngine = ScreenRecordingEngine(region: region, settings: runSettings, outputURL: stageURL)
            newEngine.onNotice = { [weak self, weak newEngine] message, symbol in
                guard let self, self.isSessionActive, self.sessionGeneration == generation else { return }
                if let newEngine {
                    self.effectiveSettings = newEngine.effectiveSettings
                }
                self.onNotice?(message, symbol)
                if self.phase != .ready {
                    self.refreshChrome()
                }
            }
            newEngine.onMicrophoneLevel = { [weak self] level in
                guard let self, self.isSessionActive, self.sessionGeneration == generation else { return }
                self.controlPanel?.updateMicrophoneLevel(self.phase == .recording ? level : 0)
            }
            newEngine.onFinalizeProgress = { [weak self] progress in
                guard let self, self.isSessionActive, self.sessionGeneration == generation, case .finalizing = self.phase else {
                    return
                }
                self.controlPanel?.updateFinalizingProgress(progress)
            }
            newEngine.onLimitReached = { [weak self] in
                guard let self, self.isSessionActive, self.sessionGeneration == generation, self.isRecordingOrPaused else { return }
                self.onNotice?(
                    CCXL10n.text("GIF Frame Limit — Finalizing…", zh: "GIF 已达帧数上限，正在生成…"),
                    "film"
                )
                self.stopActiveRecording()
            }
            newEngine.onWriterError = { [weak self] error in
                guard let self, self.isSessionActive, self.sessionGeneration == generation else { return }
                Self.logger.error("Recording writer error")
                self.tearDown(outcome: .failed(Self.userFacingErrorMessage(for: error)), deleteStagedFile: true)
            }
            newEngine.onUnexpectedStop = { [weak self] error in
                guard let self, self.isSessionActive, self.sessionGeneration == generation else { return }
                if case .finalizing = self.phase { return }
                if case .completed = self.phase { return }
                Self.logger.error("Recording stream error")
                if Self.isPermissionDeniedError(error) {
                    PermissionManager.setScreenRecordingVerified(false)
                    self.tearDown(outcome: .permissionDenied, deleteStagedFile: true)
                } else if self.isRecordingOrPaused {
                    if !Self.isUserStoppedStreamError(error) {
                        self.onNotice?(
                            CCXL10n.text("Recording Interrupted — Saving…", zh: "录屏意外中断，正在保存已录片段…"),
                            "exclamationmark.triangle"
                        )
                    }
                    self.stopActiveRecording()
                } else {
                    self.tearDown(outcome: .failed(Self.userFacingErrorMessage(for: error)), deleteStagedFile: true)
                }
            }

            var excludedIDs: Set<CGWindowID> = []
            for windowNumber in [self.borderPanel?.windowNumber ?? 0, self.controlPanel?.windowNumber ?? 0] where windowNumber > 0 {
                excludedIDs.insert(CGWindowID(windowNumber))
            }

            self.pendingEngine = newEngine
            do {
                try await newEngine.start(excludingWindowIDs: excludedIDs)
                guard self.isSessionActive, self.sessionGeneration == generation else {
                    newEngine.cancel()
                    return
                }
                self.pendingEngine = nil
                self.engine = newEngine
                self.effectiveSettings = newEngine.effectiveSettings
                self.isStartingRecording = false
                self.accumulatedElapsed = 0
                self.activeSegmentStartTime = ProcessInfo.processInfo.systemUptime
                self.lastEmittedElapsedSecond = 0
                self.phase = .recording
                self.refreshChrome()
                self.borderPanel?.resignKeyFocusIfNeeded()
                self.controlPanel?.resignKeyFocusIfNeeded()
                self.startElapsedTimer()
                self.emitMenuBarStatus(elapsed: 0)
            } catch {
                newEngine.cancel()
                guard self.isSessionActive, self.sessionGeneration == generation else { return }
                self.pendingEngine = nil
                self.isStartingRecording = false
                if error is CancellationError {
                    self.tearDown(outcome: .cancelled, deleteStagedFile: true)
                } else if Self.isPermissionDeniedError(error) {
                    PermissionManager.setScreenRecordingVerified(false)
                    self.tearDown(outcome: .permissionDenied, deleteStagedFile: true)
                } else {
                    self.tearDown(outcome: .failed(Self.userFacingErrorMessage(for: error)), deleteStagedFile: true)
                }
            }
        }
    }

    // MARK: - Error Classification & User-Facing Copy

    static func isPermissionDeniedError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == SCStreamError.errorDomain &&
            nsError.code == SCStreamError.Code.userDeclined.rawValue
    }

    static func isUserStoppedStreamError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == SCStreamError.errorDomain &&
            nsError.code == SCStreamError.Code.systemStoppedStream.rawValue
    }

    /// Maps technical ScreenCaptureKit, AVFoundation, and filesystem errors to clear user-facing copy.
    static func userFacingErrorMessage(for error: Error) -> String {
        userFacingErrorMessage(for: error, depth: 0)
    }

    private static func userFacingErrorMessage(for error: Error, depth: Int) -> String {
        if let recordingError = error as? RecordingError,
           let description = recordingError.errorDescription {
            return description
        }

        let nsError = error as NSError
        if nsError.domain == SCStreamError.errorDomain,
           let code = SCStreamError.Code(rawValue: nsError.code) {
            switch code {
            case .userDeclined:
                return CCXL10n.text("Screen Recording permission is required.", zh: "需要屏幕录制权限。")
            case .missingEntitlements:
                return CCXL10n.text(
                    "Recording permission is unavailable. Try relaunching CCX.",
                    zh: "录屏权限不可用，请重新打开 CCX。"
                )
            case .failedToStartAudioCapture, .failedToStartMicrophoneCapture:
                return CCXL10n.text(
                    "Could not start audio capture. Check your audio device or record without audio.",
                    zh: "无法采集音频，请检查音频设备或静音录制。"
                )
            case .noDisplayList, .noWindowList, .noCaptureSource:
                return CCXL10n.text("The selected display is no longer available.", zh: "所选显示器已不可用。")
            case .systemStoppedStream:
                return CCXL10n.text("Recording was stopped by macOS.", zh: "录屏已被 macOS 停止。")
            case .failedToStart, .attemptToStartStreamState:
                return CCXL10n.text("Could not start screen recording. Please try again.", zh: "无法开始录屏，请重试。")
            default:
                return CCXL10n.text("Screen recording was interrupted by macOS.", zh: "录屏被 macOS 中断。")
            }
        }

        if nsError.domain == NSCocoaErrorDomain {
            if nsError.code == NSFileWriteOutOfSpaceError {
                return CCXL10n.text("Not enough disk space to save the recording.", zh: "磁盘空间不足，无法保存录屏。")
            }
            if nsError.code == NSFileWriteNoPermissionError || nsError.code == NSFileReadNoPermissionError {
                return CCXL10n.text("CCX does not have permission to write the recording file.", zh: "CCX 没有权限写入录屏文件。")
            }
        }

        if nsError.domain == NSPOSIXErrorDomain {
            if nsError.code == Int(ENOSPC) {
                return CCXL10n.text("Not enough disk space to save the recording.", zh: "磁盘空间不足，无法保存录屏。")
            }
            if nsError.code == Int(EACCES) || nsError.code == Int(EPERM) {
                return CCXL10n.text("CCX does not have permission to write the recording file.", zh: "CCX 没有权限写入录屏文件。")
            }
        }

        if nsError.domain == AVFoundationErrorDomain {
            if nsError.code == AVError.Code.diskFull.rawValue {
                return CCXL10n.text("Not enough disk space to save the recording.", zh: "磁盘空间不足，无法保存录屏。")
            }
            if nsError.code == AVError.Code.deviceWasDisconnected.rawValue || nsError.code == AVError.Code.deviceNotConnected.rawValue {
                return CCXL10n.text("A recording device was disconnected. Please try again.", zh: "录制设备已断开，请重试。")
            }
            if nsError.code == AVError.Code.maximumFileSizeReached.rawValue || nsError.code == AVError.Code.maximumDurationReached.rawValue {
                return CCXL10n.text("Recording reached the maximum file size limit.", zh: "录屏已达到文件大小上限。")
            }
        }

        if depth < 3, let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            let mapped = userFacingErrorMessage(for: underlying, depth: depth + 1)
            if mapped != underlying.localizedDescription {
                return mapped
            }
        }

        if nsError.domain == AVFoundationErrorDomain {
            return CCXL10n.text("Could not encode the video recording. Please try again.", zh: "无法编码录屏视频，请重试。")
        }

        return error.localizedDescription
    }
}
