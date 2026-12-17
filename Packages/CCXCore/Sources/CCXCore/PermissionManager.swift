import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import os
import ScreenCaptureKit

/// Snapshot of the TCC permissions CCX relies on.
public struct CCXPermissionStatus: Equatable, Sendable {
    public var screenRecording: Bool
    public var accessibility: Bool
    public var microphone: Bool

    public init(screenRecording: Bool, accessibility: Bool, microphone: Bool = false) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.microphone = microphone
    }
}

/// TCC service categories that CCX can reset for its own bundle ID when macOS retains a stale
/// code-signature requirement across builds or system updates.
public enum CCXTCCService: String, CaseIterable, Equatable, Sendable {
    case screenCapture = "ScreenCapture"
    case accessibility = "Accessibility"
}

/// Queries and requests Screen Recording, Accessibility, and Microphone permissions.
@MainActor
public enum PermissionManager {
    /// Localized single-line copy for Screen Recording permission guidance and stale-TCC recovery
    /// shared across Onboarding and Settings (verified by `NSFont` pixel-width unit tests).
    public enum ScreenRecordingCopy {
        public static var guideHintDefault: String {
            CCXL10n.text("Enable CCX in Settings, then relaunch.", zh: "请在系统设置中启用 CCX 后重启")
        }

        public static var guideHintStale: String {
            CCXL10n.text("Stuck on? Reset stale entry.", zh: "已开启仍无效？重置旧权限")
        }

        public static var settingsHintDefault: String {
            CCXL10n.text("Already enabled?", zh: "已开启权限？")
        }

        public static var settingsHintRelaunch: String {
            CCXL10n.text("Relaunch after enabling.", zh: "授权后请重启 CCX")
        }

        public static var settingsHintStale: String {
            CCXL10n.text("Stuck on?", zh: "已开仍无效？")
        }

        public static var resetButtonTitle: String {
            CCXL10n.text("Reset", zh: "重置")
        }

        public static var resettingButtonTitle: String {
            CCXL10n.text("Resetting…", zh: "重置中…")
        }

        public static var resetTooltip: String {
            CCXL10n.text(
                "Reset stale macOS permission record and re-open System Settings",
                zh: "清理 macOS 旧签名权限记录并重新打开系统设置"
            )
        }
    }

    /// Tri-state override from live ScreenCaptureKit results:
    /// - `nil`: defer to `CGPreflightScreenCaptureAccess()`.
    /// - `true`: live ScreenCaptureKit access succeeded (overrides stale-false preflight).
    /// - `false`: live ScreenCaptureKit access failed with permission denied (overrides stale-true preflight after revocation).
    private static var liveScreenRecordingOverride: Bool?

    public static func setScreenRecordingVerified(_ granted: Bool) {
        liveScreenRecordingOverride = granted
    }

    static var liveScreenRecordingOverrideForTesting: Bool? {
        liveScreenRecordingOverride
    }

    static func resetScreenRecordingOverrideForTesting() {
        liveScreenRecordingOverride = nil
    }

    /// Validates a macOS reverse-DNS bundle identifier before passing it to `/usr/bin/tccutil`.
    public nonisolated static func isValidBundleIdentifier(_ bundleID: String) -> Bool {
        guard !bundleID.isEmpty,
              bundleID.count <= 255,
              !bundleID.hasPrefix("-"),
              !bundleID.hasPrefix("."),
              !bundleID.hasSuffix("."),
              !bundleID.contains(".."),
              bundleID.contains(".")
        else { return false }
        return bundleID.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) // 0-9
                || (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || byte == 0x2E // .
                || byte == 0x2D // -
        }
    }

    /// Resets macOS TCC approval for CCX's own bundle identifier via `/usr/bin/tccutil reset`,
    /// clearing stale code-signature records that cause the System Settings toggle to appear enabled
    /// while `ScreenCaptureKit` continues denying access after relaunch.
    @discardableResult
    public static func resetTCCPermission(_ service: CCXTCCService) async -> Bool {
        await resetTCCPermission(service, bundleIdentifier: Bundle.main.bundleIdentifier)
    }

    /// Testable overload allowing unit tests to supply an explicit bundle identifier while keeping
    /// the public API strictly scoped to `Bundle.main.bundleIdentifier`.
    @discardableResult
    internal static func resetTCCPermission(
        _ service: CCXTCCService,
        bundleIdentifier: String?
    ) async -> Bool {
        guard let bundleIdentifier, isValidBundleIdentifier(bundleIdentifier) else {
            return false
        }
        let succeeded = await runTCCUtilReset(service: service.rawValue, bundleIdentifier: bundleIdentifier)
        if service == .screenCapture {
            liveScreenRecordingOverride = nil
        }
        return succeeded
    }

    /// Minimal sanitized environment passed to `/usr/bin/tccutil` and child helper processes.
    internal nonisolated static let sanitizedProcessEnvironment: [String: String] = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "LC_ALL": "C",
    ]

    private struct ProcessRunState: Sendable {
        var hasResumed = false
        var isLaunched = false
        var hasExited = false
        var cancelRequested = false
        var didTriggerTerminate = false
        var continuation: CheckedContinuation<Bool, Never>?
        var timeoutTask: Task<Void, Never>?
        var process: UncheckedSendableBox<Process>?
    }

    private nonisolated static func runTCCUtilReset(service: String, bundleIdentifier: String) async -> Bool {
        await runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/tccutil"),
            arguments: ["reset", service, bundleIdentifier],
            timeout: .seconds(5)
        )
    }

    /// Sends `SIGTERM` strictly outside any unfair lock and escalates to `SIGKILL` after
    /// `gracePeriod` if the child still has not exited.
    private nonisolated static func terminateProcessWithKillEscalation(
        _ processBox: UncheckedSendableBox<Process>,
        state: OSAllocatedUnfairLock<ProcessRunState>,
        gracePeriod: Duration
    ) {
        let proc = processBox.value
        guard proc.isRunning else { return }
        let pid = proc.processIdentifier
        proc.terminate()
        guard pid > 0 else { return }
        Task.detached(priority: .utility) {
            if gracePeriod > .zero {
                do {
                    try await Task.sleep(for: gracePeriod)
                } catch {
                    return
                }
            }
            let stillAlive = state.withLock { s -> Bool in
                s.isLaunched && !s.hasExited
            }
            if stillAlive && proc.isRunning && proc.processIdentifier == pid {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }

    /// Runs a short-lived helper process with lock-synchronized state transitions and
    /// `terminationHandler`, terminating the child strictly outside `OSAllocatedUnfairLock`
    /// (with bounded `SIGKILL` escalation) on timeout or caller task cancellation.
    internal nonisolated static func runProcess(
        executableURL: URL,
        arguments: [String],
        timeout: Duration = .seconds(5),
        killGracePeriod: Duration = .milliseconds(500)
    ) async -> Bool {
        if Task.isCancelled || timeout <= .zero {
            return false
        }

        let state = OSAllocatedUnfairLock(initialState: ProcessRunState())

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let process = Process()
                process.executableURL = executableURL
                process.arguments = arguments
                process.environment = Self.sanitizedProcessEnvironment
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice

                let alreadyCancelled = state.withLock { s -> Bool in
                    if s.hasResumed || s.cancelRequested {
                        s.hasResumed = true
                        return true
                    }
                    s.continuation = continuation
                    s.process = UncheckedSendableBox(process)
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(returning: false)
                    return
                }

                process.terminationHandler = { finishedProcess in
                    let succeeded = finishedProcess.terminationReason == .exit
                        && finishedProcess.terminationStatus == 0
                    let pending = state.withLock { s -> (
                        continuation: CheckedContinuation<Bool, Never>?,
                        timeoutTask: Task<Void, Never>?
                    ) in
                        s.hasExited = true
                        s.process = nil
                        guard !s.hasResumed else { return (nil, nil) }
                        s.hasResumed = true
                        let cont = s.continuation
                        let timer = s.timeoutTask
                        s.continuation = nil
                        s.timeoutTask = nil
                        return (cont, timer)
                    }
                    pending.timeoutTask?.cancel()
                    pending.continuation?.resume(returning: succeeded)
                }

                let timeoutTask = Task.detached(priority: .utility) {
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    let action = state.withLock { s -> (
                        continuation: CheckedContinuation<Bool, Never>?,
                        processToTerminate: UncheckedSendableBox<Process>?
                    ) in
                        s.cancelRequested = true
                        let procBox: UncheckedSendableBox<Process>?
                        if s.isLaunched, !s.hasExited, !s.didTriggerTerminate, let box = s.process {
                            s.didTriggerTerminate = true
                            procBox = box
                        } else {
                            procBox = nil
                        }
                        guard !s.hasResumed else { return (nil, procBox) }
                        s.hasResumed = true
                        let c = s.continuation
                        s.continuation = nil
                        s.timeoutTask = nil
                        return (c, procBox)
                    }
                    if let procBox = action.processToTerminate {
                        Self.terminateProcessWithKillEscalation(procBox, state: state, gracePeriod: killGracePeriod)
                    }
                    action.continuation?.resume(returning: false)
                }

                let cancelBeforeRun = state.withLock { s -> (
                    cancelled: Bool,
                    continuation: CheckedContinuation<Bool, Never>?
                ) in
                    if s.hasResumed || s.cancelRequested {
                        s.hasResumed = true
                        s.process = nil
                        let c = s.continuation
                        s.continuation = nil
                        s.timeoutTask = nil
                        return (true, c)
                    }
                    s.timeoutTask = timeoutTask
                    return (false, nil)
                }
                if cancelBeforeRun.cancelled {
                    process.terminationHandler = nil
                    timeoutTask.cancel()
                    cancelBeforeRun.continuation?.resume(returning: false)
                    return
                }

                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    let pending = state.withLock { s -> (
                        continuation: CheckedContinuation<Bool, Never>?,
                        timeoutTask: Task<Void, Never>?
                    ) in
                        s.hasExited = true
                        s.process = nil
                        guard !s.hasResumed else { return (nil, nil) }
                        s.hasResumed = true
                        let c = s.continuation
                        let t = s.timeoutTask
                        s.continuation = nil
                        s.timeoutTask = nil
                        return (c, t)
                    }
                    pending.timeoutTask?.cancel()
                    pending.continuation?.resume(returning: false)
                    return
                }

                let cancelDuringRun = state.withLock { s -> (
                    continuation: CheckedContinuation<Bool, Never>?,
                    timeoutTask: Task<Void, Never>?,
                    processToTerminate: UncheckedSendableBox<Process>?
                ) in
                    s.isLaunched = true
                    if s.cancelRequested, !s.hasExited {
                        let procBox: UncheckedSendableBox<Process>?
                        if !s.didTriggerTerminate, let box = s.process {
                            s.didTriggerTerminate = true
                            procBox = box
                        } else {
                            procBox = nil
                        }
                        guard !s.hasResumed else { return (nil, nil, procBox) }
                        s.hasResumed = true
                        let c = s.continuation
                        let t = s.timeoutTask
                        s.continuation = nil
                        s.timeoutTask = nil
                        return (c, t, procBox)
                    }
                    return (nil, nil, nil)
                }
                if let procBox = cancelDuringRun.processToTerminate {
                    Self.terminateProcessWithKillEscalation(procBox, state: state, gracePeriod: killGracePeriod)
                }
                cancelDuringRun.timeoutTask?.cancel()
                cancelDuringRun.continuation?.resume(returning: false)
            }
        } onCancel: {
            let pending = state.withLock { s -> (
                continuation: CheckedContinuation<Bool, Never>?,
                timeoutTask: Task<Void, Never>?,
                processToTerminate: UncheckedSendableBox<Process>?
            ) in
                s.cancelRequested = true
                let procBox: UncheckedSendableBox<Process>?
                if s.isLaunched, !s.hasExited, !s.didTriggerTerminate, let box = s.process {
                    s.didTriggerTerminate = true
                    procBox = box
                } else {
                    procBox = nil
                }
                guard !s.hasResumed else { return (nil, nil, procBox) }
                s.hasResumed = true
                let c = s.continuation
                let t = s.timeoutTask
                s.continuation = nil
                s.timeoutTask = nil
                return (c, t, procBox)
            }
            if let procBox = pending.processToTerminate {
                Self.terminateProcessWithKillEscalation(procBox, state: state, gracePeriod: killGracePeriod)
            }
            pending.timeoutTask?.cancel()
            pending.continuation?.resume(returning: false)
        }
    }

    public static func currentStatus() -> CCXPermissionStatus {
        let screenRecording = liveScreenRecordingOverride ?? CGPreflightScreenCaptureAccess()
        return CCXPermissionStatus(
            screenRecording: screenRecording,
            accessibility: AXIsProcessTrusted(),
            microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        )
    }

    /// Probes ScreenCaptureKit directly (bounded by a 5-second wall-clock timeout) so both fresh
    /// macOS 15+ grants (stale-false preflight) and mid-session revocations (stale-true preflight)
    /// are detected accurately without hanging on an unresponsive WindowServer.
    /// Timeouts and cancellations leave any prior `liveScreenRecordingOverride` intact.
    public static func verifyScreenRecordingLive() async -> Bool {
        await verifyScreenRecordingLive(timeout: .seconds(5), probe: nil)
    }

    internal static func verifyScreenRecordingLive(
        timeout: Duration,
        probe: (@Sendable () async -> Bool)? = nil
    ) async -> Bool {
        if !Task.isCancelled,
           let granted = await probeLiveShareableDisplays(timeout: timeout, probe: probe),
           !Task.isCancelled
        {
            liveScreenRecordingOverride = granted
            return granted
        }
        return currentStatus().screenRecording
    }

    /// Triggers the system Screen Recording prompt (first call only). Returns the current
    /// grant state; macOS only applies a new grant after the app relaunches.
    @discardableResult
    public static func requestScreenRecording() -> Bool {
        if liveScreenRecordingOverride == true
            || (liveScreenRecordingOverride == nil && CGPreflightScreenCaptureAccess()) {
            liveScreenRecordingOverride = true
            return true
        }
        let granted = CGRequestScreenCaptureAccess()
        if granted {
            liveScreenRecordingOverride = true
        }
        return granted
    }

    /// Checks Accessibility trust, optionally showing the system prompt.
    @discardableResult
    public static func requestAccessibility(prompt: Bool = true) -> Bool {
        // Literal value of `kAXTrustedCheckOptionPrompt` (avoids a non-Sendable global).
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public static func openScreenRecordingSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    public static func openAccessibilitySettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    public static func microphoneAuthorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public static func requestMicrophoneAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    public static func openMicrophoneSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    nonisolated internal static func probeLiveShareableDisplays(
        timeout: Duration = .seconds(5),
        probe: (@Sendable () async -> Bool)? = nil
    ) async -> Bool? {
        await withTimeoutRace(timeout: timeout) {
            if let probe {
                return await probe()
            }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                return !content.displays.isEmpty
            } catch {
                if error is CancellationError || Task.isCancelled {
                    return nil
                }
                return false
            }
        }
    }

    nonisolated internal static func hasLiveShareableDisplays(
        timeout: Duration = .seconds(5),
        probe: (@Sendable () async -> Bool)? = nil
    ) async -> Bool {
        await probeLiveShareableDisplays(timeout: timeout, probe: probe) ?? false
    }

    private static func open(_ string: String) {
        guard let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }
}
