import AppKit
import CCXCore
import Foundation
import os
import OSLog

/// Orchestrates an interactive screen recording session from pre-start options through live
/// recording, pause/resume, finalizing, and final Copy/Save/Quick Save/Reveal/Discard disposition.
@MainActor
public final class RecordingCoordinator {
    /// Holds every resource touched by `deinit` inside an `OSAllocatedUnfairLock` so
    /// `RecordingCoordinator` tears down cleanly on macOS 15+ without unsafe actor escapes.
    struct TeardownState: Sendable {
        var borderPanel: UncheckedSendableBox<RecordingBorderPanel>?
        var controlPanel: UncheckedSendableBox<RecordingControlPanel>?
        var pendingEngine: UncheckedSendableBox<ScreenRecordingEngine>?
        var engine: UncheckedSendableBox<ScreenRecordingEngine>?
        var stagedFileURL: URL?
        var countdownTask: Task<Void, Never>?
        var elapsedTimer: UncheckedSendableBox<Timer>?
        var globalKeyMonitor: UncheckedSendableBox<Any>?
        var localKeyMonitor: UncheckedSendableBox<Any>?
        var screenParametersObserver: UncheckedSendableBox<NSObjectProtocol>?

        var hasMainThreadResources: Bool {
            globalKeyMonitor != nil
                || localKeyMonitor != nil
                || screenParametersObserver != nil
                || elapsedTimer != nil
                || pendingEngine != nil
                || engine != nil
                || borderPanel != nil
                || controlPanel != nil
        }

        mutating func takeAll() -> TeardownState {
            let snapshot = self
            self = TeardownState()
            return snapshot
        }
    }

    static let logger = Logger(subsystem: "com.lizhichaox.ccx", category: "RecordingCoordinator")
    static let discardConfirmationThresholdSeconds: TimeInterval = 2.0
    private nonisolated static let activeStagedURLs = OSAllocatedUnfairLock<Set<URL>>(initialState: [])

    public var onStatusChanged: ((RecordingMenuBarStatus?) -> Void)?
    public var onNotice: ((String, String) -> Void)?
    /// Optional Save As delegate invoked when the user chooses Save As (`⌘S` or Save button)
    /// from the `.completed` HUD.
    ///
    /// While in flight, the session stays active with the completed control panel temporarily hidden
    /// and duplicate actions ignored. Invoke the completion closure on `@MainActor` with `true` once
    /// the file is saved or explicitly discarded (tearing down the session with `.cancelled` and
    /// `deleteStagedFile: false` to avoid another deletion or a second `.save` outcome),
    /// or `false` if the user cancels the save dialog (restoring the completed HUD with
    /// `result.fileURL` preserved). When `nil`, Save As falls back to legacy `.save(result)` output.
    public var onRequestSavePanel: ((RecordingResult, @escaping @MainActor (Bool) -> Void) -> Void)?

    public private(set) var isSessionActive = false
    public internal(set) var phase: RecordingPhase = .ready
    public private(set) var settings: RecordingSettings

    public var isRecordingOrPaused: Bool {
        switch phase {
        case .recording, .paused: true
        case .ready, .countdown, .finalizing, .completed: false
        }
    }

    private let settingsStore: RecordingSettingsStore
    let teardownState = OSAllocatedUnfairLock<TeardownState>(initialState: TeardownState())

    var sessionGeneration: UInt64 = 0
    var region: RecordingRegion?
    var effectiveSettings: RecordingSettings?
    private var completion: (@MainActor (RecordingOutcome) -> Void)?

    var isStartingRecording = false
    var isSavePanelInFlight = false
    private var savePanelRequestID: UInt64 = 0
    var isDiscardConfirmationInFlight = false
    var pendingCountdownSettings: RecordingSettings?
    var hasLaunchedCaptureForCurrentStart = false
    var isBorderHiddenForDisconnectedDisplay = false
    var accumulatedElapsed: TimeInterval = 0
    var activeSegmentStartTime: TimeInterval?
    var lastEmittedElapsedSecond: Int?

    // MARK: - Testing Hooks

    var confirmDiscardHandler: (() -> Bool)?
    var screenLookupForTesting: ((CGDirectDisplayID) -> NSScreen?)?
    var stopHandlerForTesting: (() -> Void)?
    var startCaptureHandlerForTesting: ((RecordingRegion, RecordingSettings) -> Void)?
    var reactivatePreviousAppHandlerForTesting: ((NSRunningApplication?) -> Void)?
    var countdownStepDurationForTesting: Duration = .seconds(1)

    // MARK: - Lock-Backed Teardown Resource Accessors

    var borderPanel: RecordingBorderPanel? {
        get { teardownState.withLock { $0.borderPanel }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.borderPanel = boxed }
        }
    }

    var controlPanel: RecordingControlPanel? {
        get { teardownState.withLock { $0.controlPanel }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.controlPanel = boxed }
        }
    }

    var pendingEngine: ScreenRecordingEngine? {
        get { teardownState.withLock { $0.pendingEngine }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.pendingEngine = boxed }
        }
    }

    var engine: ScreenRecordingEngine? {
        get { teardownState.withLock { $0.engine }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.engine = boxed }
        }
    }

    var stagedFileURL: URL? {
        get { teardownState.withLock { $0.stagedFileURL } }
        set { teardownState.withLock { $0.stagedFileURL = newValue } }
    }

    var countdownTask: Task<Void, Never>? {
        get { teardownState.withLock { $0.countdownTask } }
        set { teardownState.withLock { $0.countdownTask = newValue } }
    }

    var elapsedTimer: Timer? {
        get { teardownState.withLock { $0.elapsedTimer }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.elapsedTimer = boxed }
        }
    }

    var globalKeyMonitor: Any? {
        get { teardownState.withLock { $0.globalKeyMonitor }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.globalKeyMonitor = boxed }
        }
    }

    var localKeyMonitor: Any? {
        get { teardownState.withLock { $0.localKeyMonitor }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.localKeyMonitor = boxed }
        }
    }

    var screenParametersObserver: NSObjectProtocol? {
        get { teardownState.withLock { $0.screenParametersObserver }?.value }
        set {
            let boxed = newValue.map(UncheckedSendableBox.init)
            teardownState.withLock { $0.screenParametersObserver = boxed }
        }
    }

    // MARK: - Lifecycle

    public init(settingsStore: RecordingSettingsStore = RecordingSettingsStore()) {
        self.settingsStore = settingsStore
        self.settings = settingsStore.load()
    }

    deinit {
        let state = teardownState.withLock { $0.takeAll() }
        state.countdownTask?.cancel()
        if let staged = state.stagedFileURL {
            let standardized = staged.standardizedFileURL
            Self.activeStagedURLs.withLock { _ = $0.remove(standardized) }
        }
        guard state.hasMainThreadResources else { return }
        let cleanupMain: @Sendable () -> Void = {
            MainActor.assumeIsolated {
                state.elapsedTimer?.value.invalidate()
                if let monitor = state.globalKeyMonitor { NSEvent.removeMonitor(monitor.value) }
                if let monitor = state.localKeyMonitor { NSEvent.removeMonitor(monitor.value) }
                if let observer = state.screenParametersObserver {
                    NotificationCenter.default.removeObserver(observer.value)
                }
                state.pendingEngine?.value.cancel()
                state.engine?.value.cancel()
                state.borderPanel?.value.tearDown()
                state.controlPanel?.value.tearDown()
            }
        }
        if Thread.isMainThread {
            cleanupMain()
        } else {
            DispatchQueue.main.async(execute: cleanupMain)
        }
    }

    /// Removes stale temporary recordings older than `maxAgeSeconds` using `lstat`-verified
    /// directory and file checks while skipping symlinks and currently active staged files.
    public static func cleanupTemporaryRecordings(olderThan maxAgeSeconds: TimeInterval = 3600) {
        let active = activeStagedURLs.withLock { $0 }
        RecordingFileSecurity.cleanupStagingDirectory(
            at: stagingDirectoryURL(),
            olderThan: maxAgeSeconds,
            activeFileURLs: active
        )
    }

    public static func stagingDirectoryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("CCXRecordings", isDirectory: true)
    }

    /// Starts an interactive recording HUD session for `region`.
    public func startSession(
        region: RecordingRegion,
        completion: @escaping @MainActor (RecordingOutcome) -> Void
    ) {
        guard !isSessionActive else { return }
        sessionGeneration &+= 1
        isSessionActive = true
        self.region = region
        self.completion = completion
        self.settings = settingsStore.load()
        self.effectiveSettings = nil
        self.phase = .ready
        self.isStartingRecording = false
        self.isSavePanelInFlight = false
        self.savePanelRequestID &+= 1
        self.isDiscardConfirmationInFlight = false
        self.pendingCountdownSettings = nil
        self.hasLaunchedCaptureForCurrentStart = false
        self.isBorderHiddenForDisconnectedDisplay = false
        self.accumulatedElapsed = 0
        self.activeSegmentStartTime = nil
        self.lastEmittedElapsedSecond = nil
        self.stagedFileURL = nil

        let screen = Self.screen(for: region)
        let visibleFrame = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let topInset = screen?.safeAreaInsets.top ?? 0
        let border = RecordingBorderPanel(region: region, topInset: topInset, settings: settings)
        let initialRegion = border.currentRegion
        self.region = initialRegion
        let control = RecordingControlPanel(
            captureRect: initialRegion.screenRect,
            visibleFrame: visibleFrame,
            settings: settings
        )

        border.onRegionChanged = { [weak self] updated in
            guard let self, self.isSessionActive, self.phase == .ready, !self.isStartingRecording else { return }
            self.region = updated
            if self.borderPanel?.isActivelyAdjusting != true,
               let controlPanel = self.controlPanel,
               controlPanel.captureRect != updated.screenRect {
                controlPanel.updateCaptureRect(updated.screenRect)
            }
        }
        border.onInteractionStateChanged = { [weak self] isAdjusting in
            guard let self, self.isSessionActive, self.phase == .ready, !self.isStartingRecording else { return }
            self.controlPanel?.setTemporarilyHidden(isAdjusting)
            if !isAdjusting,
               let rect = self.region?.screenRect,
               let controlPanel = self.controlPanel,
               controlPanel.captureRect != rect {
                controlPanel.updateCaptureRect(rect)
            }
        }

        control.onSettingsChanged = { [weak self] updated in
            guard let self, self.phase == .ready, !self.isStartingRecording else { return }
            self.settings = updated
            self.settingsStore.save(updated)
            self.refreshChrome()
        }
        control.onStart = { [weak self] in self?.beginRecording() }
        control.onSkipCountdown = { [weak self] in self?.skipCountdownAndStartRecording() }
        control.onSwitchToSnip = { [weak self] in self?.switchToSnip() }
        control.onTogglePause = { [weak self] in self?.togglePause() }
        control.onStop = { [weak self] in self?.stopActiveRecording() }
        control.onCancel = { [weak self] in self?.requestUserDiscard() }
        control.onCopy = { [weak self] in self?.emitCompleted(.copy) }
        control.onSave = { [weak self] in self?.emitCompleted(.save) }
        control.onQuickSave = { [weak self] in self?.emitCompleted(.quickSave) }
        control.onReveal = { [weak self] in self?.emitCompleted(.reveal) }
        control.onDiscard = { [weak self] in self?.requestUserDiscard() }
        control.onHUDFrameChanged = { [weak self] hudFrame in
            guard let self, self.isSessionActive, self.phase == .ready, !self.isStartingRecording,
                  !self.isBorderHiddenForDisconnectedDisplay
            else { return }
            self.borderPanel?.updateHUDFrame(hudFrame)
        }

        self.borderPanel = border
        self.controlPanel = control

        border.updateHUDFrame(control.visibleHUDFrameInScreen)
        border.update(phase: .ready, region: initialRegion, settings: settings)
        border.orderFrontRegardless()
        control.makeKeyAndOrderFront(nil)

        installMonitors()
        installScreenParametersObserver()
        emitMenuBarStatus()
    }

    /// Starts recording when an active session is currently waiting in `.ready` phase.
    public func startRecordingIfReady() {
        guard isSessionActive, case .ready = phase else { return }
        beginRecording()
    }

    /// Brings the completed recording HUD forward and gives it key focus when active.
    public func focusCompletedHUDIfPresent() {
        guard isSessionActive, case .completed = phase, !isSavePanelInFlight, !isDiscardConfirmationInFlight else { return }
        controlPanel?.makeKeyAndOrderFront(nil)
    }

    /// Cancels the active session and returns `true` only when currently in `.ready` phase.
    @discardableResult
    public func cancelIfInReadyPhase() -> Bool {
        guard isSessionActive, case .ready = phase else { return false }
        cancelActiveSession()
        return true
    }

    /// Switches from `.ready` phase back to Smart Snip while preserving the current selected region.
    @discardableResult
    public func switchToSnip() -> Bool {
        guard isSessionActive, case .ready = phase, !isStartingRecording, let currentRegion = region else {
            return false
        }
        tearDown(outcome: .switchToSnip(currentRegion), deleteStagedFile: true)
        return true
    }

    public func togglePause() {
        switch phase {
        case .recording:
            pauseActiveRecording()
        case .paused:
            resumePausedRecording()
        case .ready, .countdown, .finalizing, .completed:
            break
        }
    }

    func pauseActiveRecording() {
        guard case .recording = phase else { return }
        stopElapsedTimer()
        lastEmittedElapsedSecond = nil
        engine?.pause()
        if let start = activeSegmentStartTime {
            accumulatedElapsed += max(0, ProcessInfo.processInfo.systemUptime - start)
            activeSegmentStartTime = nil
        }
        phase = .paused
        refreshChrome()
        controlPanel?.resignKeyFocusIfNeeded()
        emitMenuBarStatus()
    }

    func resumePausedRecording() {
        guard case .paused = phase else { return }
        engine?.resume()
        activeSegmentStartTime = ProcessInfo.processInfo.systemUptime
        phase = .recording
        let elapsed = currentElapsedSeconds()
        lastEmittedElapsedSecond = max(0, Int(elapsed.rounded(.down)))
        refreshChrome()
        controlPanel?.resignKeyFocusIfNeeded()
        startElapsedTimer()
        emitMenuBarStatus(elapsed: elapsed)
    }

    public func stopActiveRecording() {
        guard isRecordingOrPaused else { return }
        if let stopHandlerForTesting {
            stopHandlerForTesting()
            return
        }
        guard let engine else {
            cancelActiveSession()
            return
        }

        let generation = sessionGeneration
        stopElapsedTimer()
        lastEmittedElapsedSecond = nil
        if let start = activeSegmentStartTime {
            accumulatedElapsed += max(0, ProcessInfo.processInfo.systemUptime - start)
            activeSegmentStartTime = nil
        }

        phase = .finalizing
        refreshChrome()
        onStatusChanged?(nil)

        Task { @MainActor [weak self] in
            guard self?.isSessionActive == true, self?.sessionGeneration == generation else { return }
            do {
                let result = try await engine.stop()
                guard let self, self.isSessionActive, self.sessionGeneration == generation else {
                    RecordingFileSecurity.removeRegularFileIfPresent(at: result.fileURL)
                    return
                }
                self.engine = nil
                self.phase = .completed(result)
                self.refreshChrome()
                if !self.isDiscardConfirmationInFlight {
                    self.controlPanel?.makeKeyAndOrderFront(nil)
                }
            } catch {
                guard let self, self.isSessionActive, self.sessionGeneration == generation else { return }
                self.engine = nil
                if error is CancellationError {
                    self.tearDown(outcome: .cancelled, deleteStagedFile: true)
                    return
                }
                Self.logger.error("Failed to finalize recording")
                if Self.isPermissionDeniedError(error) {
                    PermissionManager.setScreenRecordingVerified(false)
                    self.tearDown(outcome: .permissionDenied, deleteStagedFile: true)
                } else {
                    self.tearDown(outcome: .failed(Self.userFacingErrorMessage(for: error)), deleteStagedFile: true)
                }
            }
        }
    }

    /// Requests discarding the active session with user confirmation when a live recording
    /// has reached 2 seconds, a recording is finalizing, or a completed recording has not yet been saved.
    public func requestDiscardActiveSession() {
        requestUserDiscard()
    }

    public func cancelActiveSession() {
        guard isSessionActive else { return }
        tearDown(outcome: .cancelled, deleteStagedFile: true)
    }

    // MARK: - Completed Disposition, Chrome & Teardown

    enum CompletedDisposition {
        case copy, save, quickSave, reveal
    }

    func emitCompleted(_ kind: CompletedDisposition) {
        guard case .completed(let result) = phase, !isSavePanelInFlight else { return }
        if kind == .save, let requestSavePanel = onRequestSavePanel {
            isSavePanelInFlight = true
            savePanelRequestID &+= 1
            let generation = sessionGeneration
            let requestID = savePanelRequestID
            borderPanel?.orderOut(nil)
            controlPanel?.setTemporarilyHidden(true)
            controlPanel?.orderOut(nil)
            requestSavePanel(result) { [weak self] didFinish in
                guard let self,
                      self.isSessionActive,
                      self.sessionGeneration == generation,
                      self.isSavePanelInFlight,
                      self.savePanelRequestID == requestID
                else {
                    return
                }
                self.isSavePanelInFlight = false
                if didFinish {
                    self.tearDown(outcome: .cancelled, deleteStagedFile: false)
                } else {
                    if !self.isBorderHiddenForDisconnectedDisplay {
                        self.borderPanel?.orderFrontRegardless()
                    }
                    self.controlPanel?.setTemporarilyHidden(false)
                    self.controlPanel?.makeKeyAndOrderFront(nil)
                }
            }
            return
        }
        let outcome: RecordingOutcome = switch kind {
        case .copy: .copy(result)
        case .save: .save(result)
        case .quickSave: .quickSave(result)
        case .reveal: .reveal(result)
        }
        tearDown(outcome: outcome, deleteStagedFile: false)
    }

    func currentElapsedSeconds() -> TimeInterval {
        var total = accumulatedElapsed
        if case .recording = phase, let start = activeSegmentStartTime {
            total += max(0, ProcessInfo.processInfo.systemUptime - start)
        }
        return total
    }

    func refreshChrome() {
        let displaySettings = effectiveSettings ?? pendingCountdownSettings ?? settings
        let elapsed = currentElapsedSeconds()
        controlPanel?.update(phase: phase, settings: displaySettings, elapsedSeconds: elapsed)
        if let region, !isBorderHiddenForDisconnectedDisplay {
            if case .ready = phase {
                borderPanel?.updateHUDFrame(controlPanel?.visibleHUDFrameInScreen)
            }
            borderPanel?.update(phase: phase, region: region, settings: displaySettings)
        }
    }

    func emitMenuBarStatus(elapsed: TimeInterval? = nil) {
        let resolvedElapsed = elapsed ?? currentElapsedSeconds()
        let activeFormat = (effectiveSettings ?? pendingCountdownSettings ?? settings).format
        switch phase {
        case .countdown(let remaining):
            onStatusChanged?(RecordingMenuBarStatus(
                isPaused: false,
                elapsedSeconds: 0,
                format: activeFormat,
                countdownRemaining: max(1, remaining)
            ))
        case .recording:
            onStatusChanged?(RecordingMenuBarStatus(
                isPaused: false,
                elapsedSeconds: resolvedElapsed,
                format: activeFormat
            ))
        case .paused:
            onStatusChanged?(RecordingMenuBarStatus(
                isPaused: true,
                elapsedSeconds: resolvedElapsed,
                format: activeFormat
            ))
        case .ready, .finalizing, .completed:
            onStatusChanged?(nil)
        }
    }

    func startElapsedTimer() {
        stopElapsedTimer()
        let elapsed = currentElapsedSeconds()
        let fractional = elapsed.truncatingRemainder(dividingBy: 1.0)
        let nextSecondDelay = max(0.05, 1.0 - fractional)
        let fireDate = Date().addingTimeInterval(nextSecondDelay)
        let timer = Timer(fire: fireDate, interval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleElapsedTimerTick()
            }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        elapsedTimer = timer
    }

    private func handleElapsedTimerTick() {
        guard isSessionActive, phase == .recording else { return }
        let elapsed = currentElapsedSeconds()
        let wholeSecond = max(0, Int(elapsed.rounded(.down)))
        guard wholeSecond != lastEmittedElapsedSecond else { return }
        lastEmittedElapsedSecond = wholeSecond
        controlPanel?.updateElapsedSeconds(elapsed)
        emitMenuBarStatus(elapsed: elapsed)
    }

    func stopElapsedTimer() {
        let timer = teardownState.withLock { state -> UncheckedSendableBox<Timer>? in
            let existing = state.elapsedTimer
            state.elapsedTimer = nil
            return existing
        }
        timer?.value.invalidate()
    }

    func registerActiveStagedURL(_ url: URL) {
        let standardized = url.standardizedFileURL
        Self.activeStagedURLs.withLock { _ = $0.insert(standardized) }
    }

    func unregisterActiveStagedURL(_ url: URL?) {
        guard let url else { return }
        let standardized = url.standardizedFileURL
        Self.activeStagedURLs.withLock { _ = $0.remove(standardized) }
    }

    func tearDown(outcome: RecordingOutcome, deleteStagedFile: Bool) {
        guard isSessionActive else { return }
        let previousPhase = phase
        sessionGeneration &+= 1
        isSessionActive = false
        isStartingRecording = false
        isSavePanelInFlight = false
        savePanelRequestID &+= 1
        isDiscardConfirmationInFlight = false
        pendingCountdownSettings = nil
        hasLaunchedCaptureForCurrentStart = false
        isBorderHiddenForDisconnectedDisplay = false
        lastEmittedElapsedSecond = nil

        let resources = teardownState.withLock { $0.takeAll() }
        resources.countdownTask?.cancel()
        resources.elapsedTimer?.value.invalidate()
        if let monitor = resources.globalKeyMonitor { NSEvent.removeMonitor(monitor.value) }
        if let monitor = resources.localKeyMonitor { NSEvent.removeMonitor(monitor.value) }
        if let observer = resources.screenParametersObserver {
            NotificationCenter.default.removeObserver(observer.value)
        }

        resources.pendingEngine?.value.cancel()
        resources.engine?.value.cancel()

        let staged = resources.stagedFileURL
        unregisterActiveStagedURL(staged)
        if deleteStagedFile {
            if let staged {
                RecordingFileSecurity.removeRegularFileIfPresent(at: staged)
            }
            if case .completed(let result) = previousPhase,
               result.fileURL.standardizedFileURL != staged?.standardizedFileURL {
                RecordingFileSecurity.removeRegularFileIfPresent(at: result.fileURL)
            }
        }

        region = nil
        effectiveSettings = nil
        accumulatedElapsed = 0
        activeSegmentStartTime = nil
        phase = .ready

        resources.borderPanel?.value.tearDown()
        resources.controlPanel?.value.tearDown()
        NSCursor.arrow.set()

        onStatusChanged?(nil)

        let finish = completion
        completion = nil
        finish?(outcome)
    }

    // MARK: - Testing Helpers

    var controlPanelWindowNumberForTesting: Int? { controlPanel?.windowNumber }
    var borderPanelWindowNumberForTesting: Int? { borderPanel?.windowNumber }
    var borderPanelForTesting: RecordingBorderPanel? { borderPanel }
    var controlPanelForTesting: RecordingControlPanel? { controlPanel }
    var isSavePanelInFlightForTesting: Bool { isSavePanelInFlight }
    var isBorderHiddenForDisconnectedDisplayForTesting: Bool { isBorderHiddenForDisconnectedDisplay }
    var hasActiveElapsedTimerForTesting: Bool { elapsedTimer != nil }

    func setEngineForTesting(_ testEngine: ScreenRecordingEngine?) {
        self.engine = testEngine
    }

    func startElapsedTimerForTesting() {
        startElapsedTimer()
    }

    static func isActiveStagedURLForTesting(_ url: URL) -> Bool {
        let standardized = url.standardizedFileURL
        return activeStagedURLs.withLock { $0.contains(standardized) }
    }

    func setPhaseForTesting(_ testPhase: RecordingPhase) {
        self.phase = testPhase
    }

    func setElapsedSecondsForTesting(_ seconds: TimeInterval) {
        self.accumulatedElapsed = max(0, seconds)
        self.activeSegmentStartTime = nil
    }

    func setStagedFileURLForTesting(_ url: URL?) {
        unregisterActiveStagedURL(stagedFileURL)
        stagedFileURL = url
        if let url {
            registerActiveStagedURL(url)
        }
    }

    func triggerScreenParametersChangedForTesting() {
        handleScreenParametersChanged()
    }

    func refreshChromeForTesting() {
        refreshChrome()
    }
}
