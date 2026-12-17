import AppKit
import CCXCore
import os
import SwiftUI

/// Hosts the compact Settings window: preferences (updates, launch at login, recordings folder,
/// customizable snip shortcut), macOS permissions, and an expandable resource usage overview.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    struct LifecycleState: Sendable {
        var shortcutMonitor: UncheckedSendableBox<Any>?
        var didBecomeActiveObserver: UncheckedSendableBox<NSObjectProtocol>?
        var occlusionObserver: UncheckedSendableBox<NSObjectProtocol>?
        var screenParametersObserver: UncheckedSendableBox<NSObjectProtocol>?
        var resourcePollTask: Task<Void, Never>?
        var resourceSampleTask: Task<Void, Never>?
        var resourceFollowUpTask: Task<Void, Never>?
    }

    let permissions: PermissionStatusModel
    let hotKeyState: SettingsHotKeyState
    let launchAtLoginState = SettingsLaunchAtLoginState()
    let resourceState: SettingsResourceState
    let updateManager: AppUpdateManager
    let resourceMetricsProvider: () -> SettingsResourceMetricsInput
    let onBeginShortcutRecording: @MainActor () -> Void
    let onEndShortcutRecording: @MainActor () -> Void
    let onChangeHotKey: @MainActor (CCXHotKeyAction, HotKeyCombo?) -> HotKeyConflict?
    let onResetSnipHotKey: @MainActor () -> HotKeyConflict?
    let onRetryHotKey: @MainActor (CCXHotKeyAction) -> Bool
    private let onOpenRecordingsFolder: () -> Void
    private let onChooseRecordingsFolder: () -> Void
    private let onResetRecordingsFolder: () -> Void
    private let onCopyRecordingsFolderPath: () -> Void
    private let onCopyVersion: (String) -> Void
    private let onOpenReleaseNotes: (NSRect?) -> Void
    private let onOpenGuide: (NSRect?) -> Void
    private let onClearHistory: () -> Void
    private let onChangeLanguage: @MainActor (CCXLanguagePreference) -> Void
    private let onChangeHistoryRetention: @MainActor (SnipHistoryRetention) -> Void
    private let onToggleConcealClipboard: @MainActor (Bool) -> Void
    private let onRelaunch: () -> Void
    private let onPermissionReset: @MainActor (Bool) -> Void
    private let onChangeDelayedSnipDuration: @MainActor (DelayedSnipDuration) -> Void

    var window: NSWindow?
    let lifecycleState = OSAllocatedUnfairLock(initialState: LifecycleState())
    private let teardownBag = TeardownBag()
    var resourceSampleGeneration: UInt64 = 0
    var resourcePollGeneration: UInt64 = 0
    var isWindowMiniaturized = false
    var isWindowOccluded = false
    private var isConfirmationSheetPresented = false

    var onWindowVisibilityChanged: ((Bool) -> Void)?
    private(set) var isWindowVisible = false

    init(
        permissions: PermissionStatusModel = PermissionStatusModel(),
        updateManager: AppUpdateManager,
        snipCombo: HotKeyCombo = .defaultSnip,
        isSnipHotKeyRegistered: Bool = true,
        optionalBindings: [CCXHotKeyAction: HotKeyCombo] = [:],
        unregisteredOptionalActions: Set<CCXHotKeyAction> = [],
        hasClearableHistory: Bool = false,
        recordingsFolderPath: String = "~/Movies/CCX",
        isCustomRecordingsFolder: Bool = false,
        historyRetention: SnipHistoryRetention = .keep20,
        concealClipboard: Bool = false,
        languagePreference: CCXLanguagePreference = CCXL10n.preferredLanguage,
        delayedSnipDuration: DelayedSnipDuration = .threeSeconds,
        resourceMetricsProvider: @escaping () -> SettingsResourceMetricsInput = { .empty },
        onBeginShortcutRecording: @escaping @MainActor () -> Void = {},
        onEndShortcutRecording: @escaping @MainActor () -> Void = {},
        onChangeHotKey: @escaping @MainActor (CCXHotKeyAction, HotKeyCombo?) -> HotKeyConflict? = { _, _ in nil },
        onResetSnipHotKey: @escaping @MainActor () -> HotKeyConflict? = { nil },
        onRetryHotKey: @escaping @MainActor (CCXHotKeyAction) -> Bool = { _ in false },
        onOpenRecordingsFolder: @escaping () -> Void = {},
        onChooseRecordingsFolder: @escaping () -> Void = {},
        onResetRecordingsFolder: @escaping () -> Void = {},
        onCopyRecordingsFolderPath: @escaping () -> Void = {},
        onCopyVersion: @escaping (String) -> Void = { _ in },
        onOpenReleaseNotes: @escaping (NSRect?) -> Void = { _ in },
        onOpenGuide: @escaping (NSRect?) -> Void = { _ in },
        onClearHistory: @escaping () -> Void = {},
        onChangeLanguage: @escaping @MainActor (CCXLanguagePreference) -> Void = { _ in },
        onChangeHistoryRetention: @escaping @MainActor (SnipHistoryRetention) -> Void = { _ in },
        onToggleConcealClipboard: @escaping @MainActor (Bool) -> Void = { _ in },
        onRelaunch: @escaping () -> Void = {},
        onPermissionReset: @escaping @MainActor (Bool) -> Void = { _ in },
        onChangeDelayedSnipDuration: @escaping @MainActor (DelayedSnipDuration) -> Void = { _ in }
    ) {
        self.permissions = permissions
        self.updateManager = updateManager
        self.hotKeyState = SettingsHotKeyState(
            snipCombo: snipCombo,
            isSnipRegistered: isSnipHotKeyRegistered,
            optionalBindings: optionalBindings,
            unregisteredOptionalActions: unregisteredOptionalActions,
            hasClearableHistory: hasClearableHistory,
            recordingsFolderPath: recordingsFolderPath,
            isCustomRecordingsFolder: isCustomRecordingsFolder,
            historyRetention: historyRetention,
            concealFromClipboardManagers: concealClipboard,
            languagePreference: languagePreference,
            delayedSnipDuration: delayedSnipDuration
        )
        self.resourceState = SettingsResourceState(
            snapshot: ResourceUsageSnapshot(retentionPolicy: historyRetention)
        )
        self.resourceMetricsProvider = resourceMetricsProvider
        self.onBeginShortcutRecording = onBeginShortcutRecording
        self.onEndShortcutRecording = onEndShortcutRecording
        self.onChangeHotKey = onChangeHotKey
        self.onResetSnipHotKey = onResetSnipHotKey
        self.onRetryHotKey = onRetryHotKey
        self.onOpenRecordingsFolder = onOpenRecordingsFolder
        self.onChooseRecordingsFolder = onChooseRecordingsFolder
        self.onResetRecordingsFolder = onResetRecordingsFolder
        self.onCopyRecordingsFolderPath = onCopyRecordingsFolderPath
        self.onCopyVersion = onCopyVersion
        self.onOpenReleaseNotes = onOpenReleaseNotes
        self.onOpenGuide = onOpenGuide
        self.onClearHistory = onClearHistory
        self.onChangeLanguage = onChangeLanguage
        self.onChangeHistoryRetention = onChangeHistoryRetention
        self.onToggleConcealClipboard = onToggleConcealClipboard
        self.onRelaunch = onRelaunch
        self.onPermissionReset = onPermissionReset
        self.onChangeDelayedSnipDuration = onChangeDelayedSnipDuration
        super.init()

        let consumerID = ObjectIdentifier(self)
        let lifecycleState = self.lifecycleState
        teardownBag.register {
            let tasks = lifecycleState.withLock { state -> [Task<Void, Never>] in
                let list = [
                    state.resourcePollTask,
                    state.resourceSampleTask,
                    state.resourceFollowUpTask,
                ].compactMap { $0 }
                state.resourcePollTask = nil
                state.resourceSampleTask = nil
                state.resourceFollowUpTask = nil
                return list
            }
            for task in tasks {
                task.cancel()
            }
        }
        teardownBag.registerMainActor {
            permissions.stopPolling(consumerID: consumerID)
            let (monitor, observers) = lifecycleState.withLock { state -> (
                UncheckedSendableBox<Any>?,
                [UncheckedSendableBox<NSObjectProtocol>]
            ) in
                let mon = state.shortcutMonitor
                state.shortcutMonitor = nil
                let obs = [
                    state.didBecomeActiveObserver,
                    state.occlusionObserver,
                    state.screenParametersObserver,
                ].compactMap { $0 }
                state.didBecomeActiveObserver = nil
                state.occlusionObserver = nil
                state.screenParametersObserver = nil
                return (mon, obs)
            }
            if let monitor {
                NSEvent.removeMonitor(monitor.value)
            }
            for observer in observers {
                NotificationCenter.default.removeObserver(observer.value)
            }
        }
    }

    func updateAllHotKeys(
        snipCombo: HotKeyCombo,
        isSnipRegistered: Bool,
        optionalBindings: [CCXHotKeyAction: HotKeyCombo],
        unregisteredOptionalActions: Set<CCXHotKeyAction>
    ) {
        var needsHeightSync = false
        if hotKeyState.snipCombo != snipCombo {
            hotKeyState.snipCombo = snipCombo
        }
        if hotKeyState.isSnipRegistered != isSnipRegistered {
            hotKeyState.isSnipRegistered = isSnipRegistered
            needsHeightSync = true
        }
        if hotKeyState.optionalBindings != optionalBindings {
            hotKeyState.optionalBindings = optionalBindings
            needsHeightSync = true
        }
        if hotKeyState.unregisteredOptionalActions != unregisteredOptionalActions {
            hotKeyState.unregisteredOptionalActions = unregisteredOptionalActions
            needsHeightSync = true
        }
        if needsHeightSync {
            scheduleWindowHeightSync()
        }
    }

    func updateHotKeyRegistered(_ registered: Bool, for action: CCXHotKeyAction = .snip) {
        if action == .snip {
            if hotKeyState.isSnipRegistered != registered {
                hotKeyState.isSnipRegistered = registered
                scheduleWindowHeightSync()
            }
            return
        }
        let changed: Bool
        if registered {
            changed = hotKeyState.unregisteredOptionalActions.remove(action) != nil
        } else {
            changed = hotKeyState.unregisteredOptionalActions.insert(action).inserted
        }
        if changed {
            scheduleWindowHeightSync()
        }
    }

    func updateHasClearableHistory(_ hasHistory: Bool) {
        if hotKeyState.hasClearableHistory != hasHistory {
            hotKeyState.hasClearableHistory = hasHistory
        }
    }

    func updateRecordingsFolder(_ path: String, isCustom: Bool? = nil) {
        if hotKeyState.recordingsFolderPath != path {
            hotKeyState.recordingsFolderPath = path
        }
        if let isCustom, hotKeyState.isCustomRecordingsFolder != isCustom {
            hotKeyState.isCustomRecordingsFolder = isCustom
        }
    }

    func updateHistoryPrivacy(retention: SnipHistoryRetention, concealClipboard: Bool) {
        if hotKeyState.historyRetention != retention {
            hotKeyState.historyRetention = retention
        }
        if resourceState.snapshot.retentionPolicy != retention {
            let current = resourceState.snapshot
            resourceState.snapshot = ResourceUsageSnapshot(
                physicalMemoryBytes: current.physicalMemoryBytes,
                historyCount: current.historyCount,
                maxHistoryCount: current.maxHistoryCount,
                activePinCount: current.activePinCount,
                diskCacheBytes: current.diskCacheBytes,
                retentionPolicy: retention
            )
        }
        if hotKeyState.concealFromClipboardManagers != concealClipboard {
            hotKeyState.concealFromClipboardManagers = concealClipboard
        }
    }

    func updateLanguagePreference(_ preference: CCXLanguagePreference) {
        stopRecordingShortcut()
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            if hotKeyState.languagePreference != preference {
                hotKeyState.languagePreference = preference
            }
            hotKeyState.languageRevision &+= 1
            launchAtLoginState.refreshLocalization()
        }
        window?.title = SettingsCopy.windowTitle
        refreshResourceUsage()
        scheduleWindowHeightSync()
    }

    func updateDelayedSnipDuration(_ duration: DelayedSnipDuration) {
        if hotKeyState.delayedSnipDuration != duration {
            hotKeyState.delayedSnipDuration = duration
        }
    }

    private func toggleDisclosureSection(_ section: SettingsDisclosureSection) {
        stopRecordingShortcut()
        let next: SettingsDisclosureSection? = (hotKeyState.expandedSection == section) ? nil : section
        let isResourceExpanded = (next == .resourceUsage)
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            hotKeyState.expandedSection = next
            resourceState.isExpanded = isResourceExpanded
        }
        if isResourceExpanded {
            refreshResourceUsage()
        } else {
            cancelResourceSamplingTasks()
        }
        syncResourcePolling()
        syncWindowHeightToFit(preserveTopEdge: true)
    }

    private func installWindowObservers(for window: NSWindow) {
        removeWindowObservers()

        let didBecomeActive = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isWindowVisible else { return }
                self.launchAtLoginState.syncStatus()
            }
        }

        let occlusion = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, self.isWindowVisible else { return }
                let isOccluded = !window.occlusionState.contains(.visible)
                guard self.isWindowOccluded != isOccluded else { return }
                self.isWindowOccluded = isOccluded
                self.syncResourcePolling()
                if !isOccluded {
                    self.refreshResourceUsage()
                }
            }
        }

        let screenParameters = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isWindowVisible else { return }
                self.updateMaxContentHeight(for: nil)
                self.syncWindowHeightToFit(preserveTopEdge: true)
            }
        }

        let boxedDidBecomeActive = UncheckedSendableBox(didBecomeActive)
        let boxedOcclusion = UncheckedSendableBox(occlusion)
        let boxedScreenParameters = UncheckedSendableBox(screenParameters)

        lifecycleState.withLock { state in
            state.didBecomeActiveObserver = boxedDidBecomeActive
            state.occlusionObserver = boxedOcclusion
            state.screenParametersObserver = boxedScreenParameters
        }
    }

    private func removeWindowObservers() {
        let observers = lifecycleState.withLock { state -> [UncheckedSendableBox<NSObjectProtocol>] in
            let list = [
                state.didBecomeActiveObserver,
                state.occlusionObserver,
                state.screenParametersObserver,
            ].compactMap { $0 }
            state.didBecomeActiveObserver = nil
            state.occlusionObserver = nil
            state.screenParametersObserver = nil
            return list
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer.value)
        }
    }

    func show(anchoredTo anchorRect: NSRect? = nil) {
        let window = self.window ?? makeWindow()
        self.window = window
        if hotKeyState.recordingAction == nil {
            hotKeyState.shortcutFeedback = nil
            hotKeyState.optionalFeedbackAction = nil
            hotKeyState.optionalFeedbackMessage = nil
        }
        launchAtLoginState.syncStatus()
        permissions.refresh()
        permissions.startPolling(for: self)

        if !window.isVisible {
            let initialSection: SettingsDisclosureSection? = permissions.status.screenRecording ? nil : .permissions
            hotKeyState.expandedSection = initialSection
            let isResourceExpanded = (initialSection == .resourceUsage)
            if resourceState.isExpanded != isResourceExpanded {
                resourceState.isExpanded = isResourceExpanded
            }
            if !isResourceExpanded {
                cancelResourceSamplingTasks()
            }
        }

        let targetScreen = anchorRect.flatMap { WindowScreenLocator.screen(for: $0) }
            ?? WindowScreenLocator.activeCursorScreen()
        let currentScreen = window.screen ?? WindowScreenLocator.screen(for: window.frame)
        let shouldReposition: Bool
        if !window.isVisible {
            shouldReposition = true
        } else if anchorRect != nil,
                  let targetScreen,
                  !WindowScreenLocator.isSameScreen(currentScreen, targetScreen) {
            shouldReposition = true
        } else {
            shouldReposition = false
        }

        updateMaxContentHeight(for: targetScreen)
        syncWindowHeightToFit(preserveTopEdge: !shouldReposition)
        if shouldReposition {
            position(window: window, anchoredTo: anchorRect, targetScreen: targetScreen)
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(nil)
        isWindowMiniaturized = window.isMiniaturized
        isWindowOccluded = false
        installWindowObservers(for: window)
        if !isWindowVisible {
            isWindowVisible = true
            onWindowVisibilityChanged?(true)
        }
        refreshResourceUsage()
        syncResourcePolling()
    }

    private func makeWindow() -> NSWindow {
        let view = SettingsView(
            permissions: permissions,
            hotKeyState: hotKeyState,
            launchAtLoginState: launchAtLoginState,
            resourceState: resourceState,
            updateManager: updateManager,
            onStartRecordingShortcut: { [weak self] action in
                self?.startRecordingShortcut(for: action)
            },
            onCancelRecordingShortcut: { [weak self] in
                self?.stopRecordingShortcut()
            },
            onClearOptionalHotKey: { [weak self] action in
                self?.clearOptionalShortcut(for: action)
            },
            onResetSnipHotKey: { [weak self] in
                self?.resetSnipShortcut()
            },
            onRetryHotKey: { [weak self] action in
                guard let self else { return }
                self.stopRecordingShortcut()
                let registered = self.onRetryHotKey(action)
                self.updateHotKeyRegistered(registered, for: action)
                if registered {
                    if action == .snip {
                        self.hotKeyState.shortcutFeedback = nil
                    } else if self.hotKeyState.optionalFeedbackAction == action {
                        self.hotKeyState.optionalFeedbackAction = nil
                        self.hotKeyState.optionalFeedbackMessage = nil
                    }
                    self.scheduleWindowHeightSync()
                }
            },
            onOpenRecordingsFolder: { [weak self] in
                self?.stopRecordingShortcut()
                self?.onOpenRecordingsFolder()
            },
            onChooseRecordingsFolder: { [weak self] in
                self?.stopRecordingShortcut()
                self?.onChooseRecordingsFolder()
            },
            onResetRecordingsFolder: { [weak self] in
                self?.stopRecordingShortcut()
                self?.onResetRecordingsFolder()
            },
            onCopyRecordingsFolderPath: { [weak self] in
                self?.onCopyRecordingsFolderPath()
            },
            onCopyVersion: { [weak self] version in
                self?.onCopyVersion(version)
            },
            onOpenReleaseNotes: { [weak self] in
                self?.stopRecordingShortcut()
                self?.onOpenReleaseNotes(self?.window?.frame)
            },
            onToggleSection: { [weak self] section in
                self?.toggleDisclosureSection(section)
            },
            onOpenGuide: { [weak self] in
                self?.stopRecordingShortcut()
                self?.onOpenGuide(self?.window?.frame)
            },
            onClearHistory: { [weak self] in
                self?.confirmClearHistory()
            },
            onChangeLanguage: { [weak self] preference in
                self?.stopRecordingShortcut()
                self?.onChangeLanguage(preference)
            },
            onChangeHistoryRetention: { [weak self] policy in
                self?.handleHistoryRetentionSelection(policy)
            },
            onToggleConcealClipboard: { [weak self] concealed in
                self?.hotKeyState.concealFromClipboardManagers = concealed
                self?.onToggleConcealClipboard(concealed)
            },
            onRelaunch: { [weak self] in
                self?.onRelaunch()
            },
            onPermissionReset: { [weak self] succeeded in
                self?.onPermissionReset(succeeded)
            },
            onChangeDelayedSnipDuration: { [weak self] duration in
                self?.stopRecordingShortcut()
                self?.hotKeyState.delayedSnipDuration = duration
                self?.onChangeDelayedSnipDuration(duration)
            },
            onContentHeightChange: { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.syncWindowHeightToFit(preserveTopEdge: true)
                }
            }
        )
        let hostingView = NSHostingView(rootView: view)
        hostingView.safeAreaRegions = []
        hostingView.sizingOptions = [.intrinsicContentSize]
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = [.width, .height]
        hostingView.layoutSubtreeIfNeeded()
        let initialSize = hostingView.fittingSize
        let window = DismissibleWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = SettingsCopy.windowTitle
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = hostingView
        return window
    }

    // MARK: - Destructive Action Confirmations

    private func confirmClearHistory() {
        stopRecordingShortcut()
        guard !isConfirmationSheetPresented else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = CCXL10n.text("Clear Snip History?", zh: "清空截屏记录？")
        alert.informativeText = CCXL10n.text(
            "This removes saved recent snips, closed pins, and any CCX clipboard item. Items copied in other apps stay untouched.",
            zh: "将清除最近截屏、可恢复贴图以及 CCX 拷贝的剪贴板内容。其他应用的剪贴板内容不受影响。"
        )
        _ = alert.addButton(withTitle: CCXL10n.text("Cancel", zh: "取消"))
        let clearButton = alert.addButton(withTitle: CCXL10n.text("Clear History", zh: "清空记录"))
        clearButton.hasDestructiveAction = true

        presentConfirmationAlert(alert) { [weak self] confirmed in
            guard confirmed else { return }
            self?.onClearHistory()
        }
    }

    private func handleHistoryRetentionSelection(_ policy: SnipHistoryRetention) {
        guard policy != hotKeyState.historyRetention else { return }
        if policy == .disabled && resourceMetricsProvider().historyCount > 0 {
            stopRecordingShortcut()
            guard !isConfirmationSheetPresented else {
                hotKeyState.objectWillChange.send()
                return
            }

            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = CCXL10n.text("Stop Saving Snip History?", zh: "停止保存截屏记录？")
            alert.informativeText = CCXL10n.text(
                "Switching to \"Don't Save\" will immediately delete your saved recent snips.",
                zh: "切换到“不保存记录”将立即删除当前已保存的最近截屏。"
            )
            _ = alert.addButton(withTitle: CCXL10n.text("Keep History", zh: "保留记录"))
            let confirmButton = alert.addButton(withTitle: CCXL10n.text("Delete & Don't Save", zh: "删除且不保存"))
            confirmButton.hasDestructiveAction = true

            presentConfirmationAlert(alert) { [weak self] confirmed in
                guard let self else { return }
                if confirmed {
                    self.hotKeyState.historyRetention = .disabled
                    self.onChangeHistoryRetention(.disabled)
                } else {
                    self.hotKeyState.objectWillChange.send()
                }
            }
            return
        }

        hotKeyState.historyRetention = policy
        onChangeHistoryRetention(policy)
    }

    static func configureModalFallbackAlert(_ alert: NSAlert) {
        alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    private func presentConfirmationAlert(
        _ alert: NSAlert,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        isConfirmationSheetPresented = true
        if let window, window.isVisible {
            alert.beginSheetModal(for: window) { [weak self] response in
                Task { @MainActor [weak self] in
                    self?.isConfirmationSheetPresented = false
                    completion(response == .alertSecondButtonReturn)
                }
            }
        } else {
            NSApp.activate()
            Self.configureModalFallbackAlert(alert)
            let response = alert.runModal()
            isConfirmationSheetPresented = false
            completion(response == .alertSecondButtonReturn)
        }
    }

    // MARK: - Window Geometry & NSWindowDelegate

    private func updateMaxContentHeight(for screen: NSScreen?) {
        let resolvedScreen = screen
            ?? window?.screen
            ?? window.flatMap { WindowScreenLocator.screen(for: $0.frame) }
            ?? WindowScreenLocator.activeCursorScreen()
        guard let visibleFrame = resolvedScreen?.visibleFrame else { return }
        let maxFrameHeight = max(240, floor(visibleFrame.height - 14))
        let nextMax: CGFloat
        if let window {
            nextMax = max(
                240,
                floor(window.contentRect(forFrameRect: NSRect(x: 0, y: 0, width: SettingsCopy.windowWidth, height: maxFrameHeight)).height)
            )
        } else {
            nextMax = maxFrameHeight
        }
        if hotKeyState.maxContentHeight != nextMax {
            hotKeyState.maxContentHeight = nextMax
        }
    }

    func scheduleWindowHeightSync() {
        DispatchQueue.main.async { [weak self] in
            self?.syncWindowHeightToFit(preserveTopEdge: true)
        }
    }

    private func syncWindowHeightToFit(preserveTopEdge: Bool) {
        guard let window, let contentView = window.contentView else { return }
        updateMaxContentHeight(for: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        NSAnimationContext.current.allowsImplicitAnimation = false
        defer {
            NSAnimationContext.endGrouping()
            CATransaction.commit()
        }

        contentView.layoutSubtreeIfNeeded()
        var fitting = contentView.fittingSize
        guard fitting.width > 0, fitting.height > 0 else { return }
        if let maxHeight = hotKeyState.maxContentHeight, fitting.height > maxHeight + 0.5 {
            if hotKeyState.measuredContentHeight < fitting.height {
                hotKeyState.measuredContentHeight = fitting.height
            }
            fitting.height = maxHeight
            contentView.layoutSubtreeIfNeeded()
        }
        let currentContentSize = window.contentRect(forFrameRect: window.frame).size
        guard abs(currentContentSize.width - fitting.width) > 0.5
            || abs(currentContentSize.height - fitting.height) > 0.5
        else { return }

        if preserveTopEdge {
            let targetFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: fitting)).size
            var frame = window.frame
            frame.origin.y += frame.height - targetFrameSize.height
            frame.size = targetFrameSize
            if let visibleFrame = (window.screen ?? WindowScreenLocator.screen(for: window.frame))?.visibleFrame {
                let minY = visibleFrame.minY + 8
                let maxY = max(minY, visibleFrame.maxY - frame.height - 6)
                frame.origin.y = min(max(frame.origin.y, minY), maxY)
            }
            window.setFrame(frame, display: false)
        } else {
            window.setContentSize(fitting)
        }
        contentView.layoutSubtreeIfNeeded()
    }

    private func position(window: NSWindow, anchoredTo anchorRect: NSRect?, targetScreen: NSScreen?) {
        let size = window.frame.size
        let screen = targetScreen
            ?? anchorRect.flatMap { WindowScreenLocator.screen(for: $0) }
            ?? WindowScreenLocator.activeCursorScreen()

        var origin: NSPoint
        if let anchorRect {
            origin = NSPoint(
                x: (anchorRect.midX - size.width / 2).rounded(),
                y: (anchorRect.minY - 6 - size.height).rounded()
            )
        } else if let visibleFrame = screen?.visibleFrame {
            origin = NSPoint(
                x: (visibleFrame.midX - size.width / 2).rounded(),
                y: (visibleFrame.midY - size.height / 2).rounded()
            )
        } else {
            window.center()
            return
        }

        if let visibleFrame = screen?.visibleFrame {
            origin = WindowScreenLocator.clampOrigin(origin, windowSize: size, to: visibleFrame)
        }

        window.setFrame(NSRect(origin: origin, size: size), display: window.isVisible)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard isWindowVisible else { return }
        updateMaxContentHeight(for: window?.screen)
        syncWindowHeightToFit(preserveTopEdge: true)
    }

    func windowDidResignKey(_ notification: Notification) {
        if hotKeyState.recordingAction != nil {
            stopRecordingShortcut()
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        isWindowMiniaturized = true
        syncResourcePolling()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        isWindowMiniaturized = false
        if isWindowVisible {
            refreshResourceUsage()
            syncResourcePolling()
        }
    }

    func windowWillClose(_ notification: Notification) {
        if hotKeyState.recordingAction != nil {
            stopRecordingShortcut()
        }
        removeWindowObservers()
        permissions.stopPolling(for: self)
        isWindowMiniaturized = false
        isWindowOccluded = false
        cancelAllResourceTasks()
        if isWindowVisible {
            isWindowVisible = false
            onWindowVisibilityChanged?(false)
        }
    }
}
