import AppKit
import CCXCore
import SwiftUI

// MARK: - Resource Usage Sampling & Polling Controller Logic

extension SettingsWindowController {
    func refreshResourceUsage(scheduleFollowUp: Bool = false) {
        guard isWindowVisible else { return }

        if !resourceState.isExpanded {
            cancelResourceSamplingTasks()

            let input = resourceMetricsProvider()
            let collapsedSnapshot = ResourceUsageSnapshot(
                physicalMemoryBytes: AppResourceMonitor.currentPhysicalMemoryBytes(),
                historyCount: input.historyCount,
                maxHistoryCount: input.maxHistoryCount,
                activePinCount: input.activePinCount,
                diskCacheBytes: resourceState.snapshot.diskCacheBytes,
                retentionPolicy: input.retentionPolicy
            )
            applyResourceSnapshotIfDisplayChanged(collapsedSnapshot, isExpanded: false)
            return
        }

        let input = resourceMetricsProvider()
        if resourceState.snapshot.physicalMemoryBytes == nil
            || resourceState.snapshot.retentionPolicy != input.retentionPolicy
        {
            let initialSnapshot = ResourceUsageSnapshot(
                physicalMemoryBytes: AppResourceMonitor.currentPhysicalMemoryBytes(),
                historyCount: input.historyCount,
                maxHistoryCount: input.maxHistoryCount,
                activePinCount: input.activePinCount,
                diskCacheBytes: resourceState.snapshot.diskCacheBytes,
                retentionPolicy: input.retentionPolicy
            )
            applyResourceSnapshotIfDisplayChanged(initialSnapshot, isExpanded: true)
        }

        resourceSampleGeneration &+= 1
        let sampleGeneration = resourceSampleGeneration
        let directories = input.cacheDirectories
        let measureDiskCacheBytes = input.measureDiskCacheBytes
        let sampleTask = Task.detached(priority: .utility) { [weak self] in
            let diskBytes = measureDiskCacheBytes?() ?? AppResourceMonitor.totalRegularFilesByteSize(in: directories)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.isWindowVisible,
                      self.resourceState.isExpanded,
                      self.resourceSampleGeneration == sampleGeneration
                else { return }
                let latestInput = self.resourceMetricsProvider()
                let updated = ResourceUsageSnapshot(
                    physicalMemoryBytes: AppResourceMonitor.currentPhysicalMemoryBytes(),
                    historyCount: latestInput.historyCount,
                    maxHistoryCount: latestInput.maxHistoryCount,
                    activePinCount: latestInput.activePinCount,
                    diskCacheBytes: diskBytes,
                    retentionPolicy: latestInput.retentionPolicy
                )
                self.applyResourceSnapshotIfDisplayChanged(updated, isExpanded: true)
            }
        }
        let previousSample = lifecycleState.withLock { state -> Task<Void, Never>? in
            let old = state.resourceSampleTask
            state.resourceSampleTask = sampleTask
            return old
        }
        previousSample?.cancel()

        if scheduleFollowUp {
            let followUpTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self, self.isWindowVisible, self.resourceState.isExpanded else { return }
                self.refreshResourceUsage(scheduleFollowUp: false)
            }
            let previousFollowUp = lifecycleState.withLock { state -> Task<Void, Never>? in
                let old = state.resourceFollowUpTask
                state.resourceFollowUpTask = followUpTask
                return old
            }
            previousFollowUp?.cancel()
        }
    }

    func cancelResourceSamplingTasks() {
        resourceSampleGeneration &+= 1
        let tasks = lifecycleState.withLock { state -> [Task<Void, Never>] in
            let list = [state.resourceSampleTask, state.resourceFollowUpTask].compactMap { $0 }
            state.resourceSampleTask = nil
            state.resourceFollowUpTask = nil
            return list
        }
        for task in tasks {
            task.cancel()
        }
    }

    func cancelAllResourceTasks() {
        resourcePollGeneration &+= 1
        resourceSampleGeneration &+= 1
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

    func syncResourcePolling() {
        let shouldPoll = isWindowVisible
            && resourceState.isExpanded
            && !isWindowMiniaturized
            && !isWindowOccluded
        guard shouldPoll else {
            resourcePollGeneration &+= 1
            let existing = lifecycleState.withLock { state -> Task<Void, Never>? in
                let current = state.resourcePollTask
                state.resourcePollTask = nil
                return current
            }
            existing?.cancel()
            return
        }
        let alreadyPolling = lifecycleState.withLock { $0.resourcePollTask != nil }
        guard !alreadyPolling else { return }

        resourcePollGeneration &+= 1
        let generation = resourcePollGeneration
        let pollTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.resourcePollGeneration == generation {
                    self.lifecycleState.withLock { $0.resourcePollTask = nil }
                }
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2_500))
                guard !Task.isCancelled,
                      let self,
                      self.resourcePollGeneration == generation,
                      self.isWindowVisible,
                      self.resourceState.isExpanded,
                      !self.isWindowMiniaturized,
                      !self.isWindowOccluded
                else {
                    break
                }
                self.refreshResourceUsage()
            }
        }
        lifecycleState.withLock { $0.resourcePollTask = pollTask }
    }

    private func applyResourceSnapshotIfDisplayChanged(_ candidate: ResourceUsageSnapshot, isExpanded: Bool) {
        let current = resourceState.snapshot
        let displayChanged: Bool
        if isExpanded {
            displayChanged = current.formattedMemory != candidate.formattedMemory
                || current.formattedDiskCache != candidate.formattedDiskCache
                || current.historyCount != candidate.historyCount
                || current.maxHistoryCount != candidate.maxHistoryCount
                || current.activePinCount != candidate.activePinCount
                || current.retentionPolicy != candidate.retentionPolicy
        } else {
            displayChanged = current.formattedMemory != candidate.formattedMemory
                || current.retentionPolicy != candidate.retentionPolicy
        }
        if displayChanged {
            resourceState.snapshot = candidate
        }
    }
}

// MARK: - Storage & Privacy Section

struct StorageAndPrivacyDisclosureSection: View {
    @ObservedObject var hotKeyState: SettingsHotKeyState
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    let onChooseFolder: () -> Void
    let onOpenFolder: () -> Void
    let onResetFolder: () -> Void
    let onCopyFolderPath: () -> Void
    let onChangeHistoryRetention: @MainActor (SnipHistoryRetention) -> Void
    let onToggleConcealClipboard: @MainActor (Bool) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var subtitle: String {
        SettingsCopy.storageAndPrivacySubtitle(
            retention: hotKeyState.historyRetention,
            concealed: hotKeyState.concealFromClipboardManagers
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsDisclosureHeader(
                symbol: "folder.badge.gearshape",
                palette: .orange,
                title: SettingsCopy.storageAndPrivacyTitle,
                subtitle: subtitle,
                isExpanded: isExpanded,
                accessibilityLabel: CCXL10n.text("Storage & Privacy, \(subtitle)", zh: "存储与隐私，\(subtitle)"),
                onToggle: onToggleExpand
            ) {
                EmptyView()
            }

            if isExpanded {
                VStack(spacing: 0) {
                    Divider().padding(.horizontal, 10)
                    RecordingsFolderRow(
                        folderPath: hotKeyState.recordingsFolderPath,
                        isCustom: hotKeyState.isCustomRecordingsFolder,
                        onChoose: onChooseFolder,
                        onOpen: onOpenFolder,
                        onReset: onResetFolder,
                        onCopyPath: onCopyFolderPath
                    )
                    Divider().padding(.leading, 42)
                    HistoryRetentionRow(
                        retention: hotKeyState.historyRetention,
                        onChange: onChangeHistoryRetention
                    )
                    Divider().padding(.leading, 42)
                    ClipboardPrivacyRow(
                        isConcealed: hotKeyState.concealFromClipboardManagers,
                        onToggle: onToggleConcealClipboard
                    )
                }
                .background(colorScheme == .dark ? Color.white.opacity(0.028) : Color.black.opacity(0.018))
                .transition(.identity)
            }
        }
    }
}

private struct RecordingsFolderRow: View {
    let folderPath: String
    let isCustom: Bool
    let onChoose: () -> Void
    let onOpen: () -> Void
    let onReset: () -> Void
    let onCopyPath: () -> Void

    @State private var isHoveringReset = false

    var body: some View {
        HStack(spacing: 9) {
            CCXIconBadge(
                symbol: "folder.fill",
                palette: .orange,
                size: 24,
                cornerRadius: 6.5,
                symbolSize: 12
            )

            VStack(alignment: .leading, spacing: 1.5) {
                Text(SettingsCopy.recordingsTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)

                Text(folderPath)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityAction(named: Text(CCXL10n.text("Copy Folder Path", zh: "拷贝目录路径")), onCopyPath)

            HStack(spacing: 5) {
                if isCustom {
                    Button(action: onReset) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isHoveringReset ? Color.primary : Color.secondary)
                            .frame(width: 22, height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isHoveringReset ? Color.primary.opacity(0.10) : Color.primary.opacity(0.05))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(isHoveringReset ? 0.18 : 0.10), lineWidth: 0.75)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(CCXL10n.text("Reset to default (~/Movies/CCX)", zh: "恢复默认录屏目录 (~/Movies/CCX)"))
                    .accessibilityLabel(CCXL10n.text("Reset recordings folder to default", zh: "恢复默认录屏目录"))
                    .onHover { isHoveringReset = $0 }
                }
                Button(SettingsCopy.chooseButton, action: onChoose)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                Button(SettingsCopy.openButton, action: onOpen)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
        .help(CCXL10n.text("Default recordings folder: \(folderPath)", zh: "默认录屏目录：\(folderPath)"))
        .contextMenu {
            Button(CCXL10n.text("Open in Finder", zh: "在访达中打开"), action: onOpen)
            Button(CCXL10n.text("Copy Folder Path", zh: "拷贝目录路径"), action: onCopyPath)
            if isCustom {
                Divider()
                Button(CCXL10n.text("Reset to Default", zh: "恢复默认目录"), action: onReset)
            }
        }
    }
}

private struct HistoryRetentionRow: View {
    let retention: SnipHistoryRetention
    let onChange: @MainActor (SnipHistoryRetention) -> Void

    var body: some View {
        SettingsRow(symbol: "clock.arrow.circlepath", palette: .indigo, title: SettingsCopy.historyTitle) {
            Picker("", selection: Binding(
                get: { retention },
                set: { newValue in
                    Task { @MainActor in onChange(newValue) }
                }
            )) {
                ForEach(SnipHistoryRetention.allCases, id: \.self) { option in
                    Text(option.localizedTitle).tag(option)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel(SettingsCopy.historyTitle)
        }
    }
}

private struct ClipboardPrivacyRow: View {
    let isConcealed: Bool
    let onToggle: @MainActor (Bool) -> Void

    var body: some View {
        HStack(spacing: 9) {
            CCXIconBadge(
                symbol: "eye.slash.fill",
                palette: .pink,
                size: 24,
                cornerRadius: 6.5,
                symbolSize: 12
            )

            VStack(alignment: .leading, spacing: 1.5) {
                Text(SettingsCopy.privateClipboardTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)

                Text(SettingsCopy.privateClipboardSubtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Toggle("", isOn: Binding(
                get: { isConcealed },
                set: { newValue in
                    Task { @MainActor in onToggle(newValue) }
                }
            ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel(SettingsCopy.privateClipboardTitle)
                .help(SettingsCopy.privateClipboardHelp)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
    }
}

// MARK: - Permissions Section

struct PermissionsDisclosureSection: View {
    @ObservedObject var permissions: PermissionStatusModel
    @Binding var openedScreenRecordingSettings: Bool
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    let onRelaunch: () -> Void
    let onPermissionReset: @MainActor (Bool) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var grantedCount: Int {
        (permissions.status.screenRecording ? 1 : 0)
            + (permissions.status.accessibility ? 1 : 0)
            + (permissions.status.microphone ? 1 : 0)
    }

    private var iconSymbol: String {
        permissions.status.screenRecording ? "checkmark.shield.fill" : "exclamationmark.shield.fill"
    }

    private var palette: CCXBadgePalette {
        if !permissions.status.screenRecording {
            return .orange
        }
        return grantedCount == 3 ? .green : .blue
    }

    private var subtitle: String {
        SettingsCopy.permissionsSubtitle(
            screenRecordingGranted: permissions.status.screenRecording,
            grantedCount: grantedCount
        )
    }

    private var badgeText: String {
        SettingsCopy.permissionsBadge(
            screenRecordingGranted: permissions.status.screenRecording,
            grantedCount: grantedCount
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsDisclosureHeader(
                symbol: iconSymbol,
                palette: palette,
                title: SettingsCopy.permissionsTitle,
                subtitle: subtitle,
                subtitleColor: permissions.status.screenRecording ? .secondary : .orange,
                isExpanded: isExpanded,
                accessibilityLabel: CCXL10n.text("Permissions, \(badgeText)", zh: "系统权限，\(badgeText)"),
                onToggle: onToggleExpand
            ) {
                SettingsDisclosureBadge(text: badgeText, palette: palette)
            }

            if isExpanded {
                VStack(spacing: 0) {
                    Divider().padding(.horizontal, 10)
                    ScreenRecordingSettingRow(
                        granted: permissions.status.screenRecording,
                        isChecking: permissions.isCheckingScreenRecording,
                        isResetting: permissions.isResettingScreenRecording,
                        showRelaunch: openedScreenRecordingSettings && !permissions.status.screenRecording,
                        showReset: permissions.mayHaveStaleScreenRecordingGrant && !permissions.status.screenRecording,
                        onOpen: {
                            openedScreenRecordingSettings = true
                            permissions.openScreenRecordingSettings()
                        },
                        onReset: {
                            openedScreenRecordingSettings = true
                            permissions.resetAndReopenScreenRecording(onComplete: onPermissionReset)
                        },
                        onVerify: {
                            permissions.verifyScreenRecordingLive()
                        },
                        onRelaunch: onRelaunch
                    )
                    Divider().padding(.leading, 42)
                    PermissionSettingRow(
                        symbol: "accessibility",
                        palette: .indigo,
                        title: SettingsCopy.accessibilityTitle,
                        granted: permissions.status.accessibility,
                        openAction: permissions.openAccessibilitySettings
                    )
                    Divider().padding(.leading, 42)
                    PermissionSettingRow(
                        symbol: "mic.fill",
                        palette: .pink,
                        title: SettingsCopy.microphoneTitle,
                        granted: permissions.status.microphone,
                        openAction: permissions.openMicrophoneSettings
                    )
                }
                .background(colorScheme == .dark ? Color.white.opacity(0.028) : Color.black.opacity(0.018))
                .transition(.identity)
            }
        }
    }
}

private struct ScreenRecordingSettingRow: View {
    let granted: Bool
    let isChecking: Bool
    let isResetting: Bool
    let showRelaunch: Bool
    let showReset: Bool
    let onOpen: () -> Void
    let onReset: () -> Void
    let onVerify: () -> Void
    let onRelaunch: () -> Void

    private var hintText: String {
        SettingsCopy.screenRecordingHint(showReset: showReset, showRelaunch: showRelaunch)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            SettingsRow(
                symbol: "rectangle.dashed.badge.record",
                palette: granted ? .green : .orange,
                title: SettingsCopy.screenRecordingTitle
            ) {
                HStack(spacing: 6) {
                    PermissionBadge(granted: granted)
                    Button(SettingsCopy.openButton, action: onOpen)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                }
            }

            if !granted {
                HStack(spacing: 5) {
                    Text(hintText)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if showReset {
                        Button(
                            isResetting
                                ? PermissionManager.ScreenRecordingCopy.resettingButtonTitle
                                : PermissionManager.ScreenRecordingCopy.resetButtonTitle,
                            action: onReset
                        )
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .disabled(isChecking || isResetting)
                            .help(PermissionManager.ScreenRecordingCopy.resetTooltip)
                            .fixedSize()
                    }
                    Button(
                        isChecking ? SettingsCopy.checkingButton : SettingsCopy.verifyButton,
                        action: onVerify
                    )
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(isChecking || isResetting)
                        .fixedSize()
                    if showRelaunch {
                        if showReset {
                            Button(SettingsCopy.relaunchButton, action: onRelaunch)
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(isResetting)
                                .fixedSize()
                        } else {
                            Button(SettingsCopy.relaunchButton, action: onRelaunch)
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                                .disabled(isResetting)
                                .fixedSize()
                        }
                    }
                }
                .padding(.leading, 43)
                .padding(.trailing, 10)
                .padding(.bottom, 7)
            }
        }
    }
}

private struct PermissionSettingRow: View {
    let symbol: String
    let palette: CCXBadgePalette
    let title: String
    let granted: Bool
    let openAction: () -> Void

    var body: some View {
        SettingsRow(symbol: symbol, palette: granted ? .green : palette, title: title) {
            HStack(spacing: 6) {
                PermissionBadge(granted: granted)
                Button(SettingsCopy.openButton, action: openAction)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
            }
        }
    }
}

// MARK: - Resource Usage Section

struct ResourceUsageDisclosureSection: View {
    @ObservedObject var resourceState: SettingsResourceState
    let updateManager: AppUpdateManager
    let isExpanded: Bool
    let onToggleExpand: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let snapshot = resourceState.snapshot
        VStack(alignment: .leading, spacing: 0) {
            SettingsDisclosureHeader(
                symbol: "cpu.fill",
                palette: .teal,
                title: ResourceUsageSnapshot.headerTitle,
                subtitle: ResourceUsageSnapshot.headerSubtitle,
                isExpanded: isExpanded,
                tooltip: ResourceUsageSnapshot.headerTooltip(isExpanded: isExpanded),
                accessibilityLabel: CCXL10n.text(
                    "Resource Usage, \(snapshot.formattedMemory)",
                    zh: "资源占用，当前内存 \(snapshot.formattedMemory)"
                ),
                onToggle: onToggleExpand
            ) {
                SettingsDisclosureBadge(text: snapshot.formattedMemory, palette: .teal)
            }

            if isExpanded {
                VStack(spacing: 0) {
                    Divider().padding(.horizontal, 10)
                    ResourceUsageExpandedDetails(snapshot: snapshot, updateManager: updateManager)
                }
                .background(colorScheme == .dark ? Color.white.opacity(0.028) : Color.black.opacity(0.018))
                .transition(.identity)
            }
        }
    }
}

private struct ResourceUsageExpandedDetails: View {
    let snapshot: ResourceUsageSnapshot
    @ObservedObject var updateManager: AppUpdateManager

    @Environment(\.colorScheme) private var colorScheme

    private func palette(for kind: ResourceUsageGuideItem.Kind) -> CCXBadgePalette {
        switch kind {
        case .idle: .green
        case .memory: .indigo
        case .capture: .blue
        case .storage: .orange
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(snapshot.guideItems(automaticallyChecksForUpdates: updateManager.automaticallyChecksForUpdates)) { item in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette(for: item.kind).labelColor(for: colorScheme))
                            .frame(width: 14, alignment: .center)

                        Text(item.title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Spacer(minLength: 6)

                        Text(item.badge)
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }

                    Text(item.detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 20)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 9)
    }
}
