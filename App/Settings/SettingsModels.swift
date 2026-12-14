import AppKit
import CCXCore
import ServiceManagement
import SwiftUI

enum SettingsDisclosureSection: Hashable, Sendable {
    case moreShortcuts
    case storageAndPrivacy
    case permissions
    case resourceUsage
}

typealias SettingsUpdateMode = AppUpdateMode

extension AppUpdateMode {
    var localizedTitle: String {
        switch self {
        case .offline:
            CCXL10n.resource("Offline", table: "Privacy")
        case .manual:
            CCXL10n.text("Manual", zh: "手动")
        case .autoCheck:
            CCXL10n.text("Auto-Check", zh: "自动检查")
        case .autoInstall:
            CCXL10n.text("Auto-Install", zh: "自动安装")
        }
    }

    var localizedIdleSubtitle: String {
        switch self {
        case .offline:
            CCXL10n.resource("No network access", table: "Privacy")
        case .manual:
            CCXL10n.text("Check on demand", zh: "仅手动检查")
        case .autoCheck:
            CCXL10n.text("Daily · Notify only", zh: "每日检查 · 仅提醒")
        case .autoInstall:
            CCXL10n.text("Install when idle", zh: "空闲时自动安装")
        }
    }

    var localizedTooltip: String {
        switch self {
        case .offline:
            CCXL10n.resource("Updates are offline. Choose Manual to check GitHub on demand.", table: "Privacy")
        case .manual:
            CCXL10n.text(
                "Only check for updates when you click Check",
                zh: "仅在点击“检查”时手动检查更新"
            )
        case .autoCheck:
            CCXL10n.text(
                "Check for new versions daily without downloading automatically",
                zh: "每日在后台检查新版本，发现更新后仅提示而不自动下载"
            )
        case .autoInstall:
            CCXL10n.text(
                "Check daily, download verified updates, and install when idle or quitting",
                zh: "每日检查并下载校验更新，在空闲或退出时平滑安装"
            )
        }
    }
}

/// Live localized copy and layout constants rendered by the Settings window.
/// Referenced directly by Settings SwiftUI views and verified by `CCXTests` layout width tests.
enum SettingsCopy {
    static let windowWidth: CGFloat = 368
    static let cardInnerWidth: CGFloat = 316
    static let subRowWidth: CGFloat = 283
    static let trailingControlSpacing: CGFloat = 6

    /// Shared width for the wide trailing controls (`Language` segmented picker and
    /// `Updates` action + mode picker) so both rows share crisp vertical alignment and
    /// never shift horizontally when switching update modes.
    static var wideTrailingControlWidth: CGFloat {
        CCXL10n.currentLanguage == .zhHans ? 160 : 170
    }

    static var updateModePickerWidth: CGFloat {
        CCXL10n.currentLanguage == .zhHans ? 90 : 104
    }

    static var updateActionButtonWidth: CGFloat {
        wideTrailingControlWidth - updateModePickerWidth - trailingControlSpacing
    }

    static var windowTitle: String { CCXL10n.text("CCX Settings", zh: "CCX 设置") }
    static var updatesTitle: String { CCXL10n.text("Updates", zh: "更新") }
    static var languageTitle: String { CCXL10n.text("Language", zh: "语言") }
    static var launchAtLoginTitle: String { CCXL10n.text("Launch at Login", zh: "开机自启") }
    static var launchAtLoginApprove: String { CCXL10n.text("Approve", zh: "批准") }
    static var launchAtLoginApprovalHint: String {
        CCXL10n.text(
            "Approve in System Settings → Login Items.",
            zh: "请在系统设置 → 登录项中批准"
        )
    }
    static var launchAtLoginError: String {
        CCXL10n.text("Couldn't update Launch at Login.", zh: "无法更新开机自启设置")
    }

    static var snipShortcutTitle: String { CCXL10n.text("Snip Shortcut", zh: "截屏快捷键") }
    static var snipRecordingHint: String {
        CCXL10n.text("Press keys, or Esc to cancel.", zh: "按下新快捷键，或按 Esc 取消")
    }
    static var optionalRecordingHint: String {
        CCXL10n.text(
            "Press keys · Esc cancel · Delete clear",
            zh: "按下按键 · Esc 取消 · Delete 清除"
        )
    }
    static var notSetPill: String { CCXL10n.text("Not Set", zh: "未设置") }
    static var retryButton: String { CCXL10n.text("Retry", zh: "重试") }

    static var moreShortcutsTitle: String { CCXL10n.text("More Shortcuts", zh: "更多快捷键") }
    static var moreShortcutsSubtitle: String {
        CCXL10n.text("Quick OCR, Pin, Record & more", zh: "快速识字、贴图、录屏等")
    }
    static var conflictBadge: String { CCXL10n.text("Conflict", zh: "有冲突") }
    static var delayedSnipCountdownLabel: String { CCXL10n.text("Countdown", zh: "倒计时") }
    static var delayedSnipCountdownTooltip: String {
        CCXL10n.text(
            "Default countdown for Delayed Snip",
            zh: "延迟截屏的默认倒计时"
        )
    }

    static var storageAndPrivacyTitle: String { CCXL10n.text("Storage & Privacy", zh: "存储与隐私") }
    static var recordingsTitle: String { CCXL10n.text("Recordings", zh: "录屏目录") }
    static var chooseButton: String { CCXL10n.text("Choose…", zh: "选择…") }
    static var openButton: String { CCXL10n.text("Open", zh: "打开") }
    static var historyTitle: String { CCXL10n.text("History", zh: "截屏记录") }
    static var privateClipboardTitle: String { CCXL10n.text("Private Clipboard", zh: "隐私剪贴板") }
    static var privateClipboardSubtitle: String {
        CCXL10n.resource("Ask apps to skip history", table: "Privacy")
    }
    static var privateClipboardHelp: String {
        CCXL10n.resource("Copies stay on this Mac. Other apps can ignore private markers.", table: "Privacy")
    }

    static var permissionsTitle: String { CCXL10n.text("Permissions", zh: "系统权限") }
    static var screenRecordingTitle: String { CCXL10n.text("Screen Recording", zh: "屏幕录制") }
    static var accessibilityTitle: String { CCXL10n.text("Accessibility", zh: "辅助功能") }
    static var microphoneTitle: String { CCXL10n.text("Microphone", zh: "麦克风") }
    static var verifyButton: String { CCXL10n.text("Verify", zh: "验证") }
    static var checkingButton: String { CCXL10n.text("Checking…", zh: "验证中…") }
    static var relaunchButton: String { CCXL10n.text("Relaunch", zh: "重启") }

    static var setupGuideButton: String { CCXL10n.text("Setup Guide", zh: "使用指南") }
    static var clearHistoryButton: String { CCXL10n.text("Clear Snip History", zh: "清空记录") }
    static var footerTagline: String {
        CCXL10n.text("Local captures & OCR · Zero telemetry", zh: "本地截屏与 OCR · 零遥测")
    }

    static var updateModeAccessibilityLabel: String {
        CCXL10n.text("Update Mode", zh: "更新方式")
    }
    static var checkUpdatesButton: String { CCXL10n.text("Check", zh: "检查") }
    static var updateNowButton: String { CCXL10n.text("Update", zh: "更新") }
    static var restartToUpdateButton: String { CCXL10n.text("Restart", zh: "立即更新") }
    static var updateReadyAutoHint: String {
        CCXL10n.text("Installs automatically when idle.", zh: "空闲或退出时自动平滑更新")
    }
    static var updateReadyManualHint: String {
        CCXL10n.text("Ready to install on restart.", zh: "点击即可快速重启完成更新")
    }
    static var releaseNotesLabel: String { CCXL10n.text("Release Notes", zh: "更新记录") }
    static var availableReleaseNotesLink: String { CCXL10n.text("Release Notes ↗", zh: "更新记录 ↗") }
    static var notesLink: String { CCXL10n.text("Notes ↗", zh: "记录 ↗") }
    static var copyVersionMenuTitle: String { CCXL10n.text("Copy Version", zh: "拷贝版本号") }
    static var viewReleaseNotesMenuTitle: String { CCXL10n.text("View Release Notes", zh: "查看更新记录") }
    static var versionReleaseNotesTooltip: String {
        CCXL10n.text(
            "View Release Notes · Right-click to copy version",
            zh: "点击查看更新记录 · 右键拷贝版本号"
        )
    }

    static func languageTooltip(for preference: CCXLanguagePreference) -> String {
        switch preference {
        case .system:
            let active = CCXL10n.systemLanguage.localizedDisplayName
            return CCXL10n.text(
                "Follow macOS language (\(active))",
                zh: "跟随 macOS 系统语言（当前：\(active)）"
            )
        case .zhHans:
            return CCXL10n.text("Always use Simplified Chinese", zh: "始终使用简体中文")
        case .en:
            return CCXL10n.text("Always use English", zh: "始终使用英文")
        }
    }

    static func updateReadyHint(autoCheck: Bool, autoInstall: Bool) -> String {
        (autoCheck && autoInstall) ? updateReadyAutoHint : updateReadyManualHint
    }

    static func liveRecordingLabel(for modifiers: NSEvent.ModifierFlags) -> String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("⌃") }
        if modifiers.contains(.option) { parts.append("⌥") }
        if modifiers.contains(.shift) { parts.append("⇧") }
        if modifiers.contains(.command) { parts.append("⌘") }
        if parts.isEmpty {
            return CCXL10n.text("Press Keys", zh: "按下快捷键")
        }
        return parts.joined(separator: " ") + CCXL10n.text(" + Key", zh: " + 按键")
    }

    static func shortcutInUseHint(for combo: HotKeyCombo) -> String {
        CCXL10n.text(
            "\(combo.displayString) in use by another app.",
            zh: "\(combo.displayString) 已被其他应用占用"
        )
    }

    static func storageAndPrivacySubtitle(retention: SnipHistoryRetention, concealed: Bool) -> String {
        let retentionTitle = retention.localizedTitle
        if concealed {
            return CCXL10n.text(
                "Recordings · \(retentionTitle) · Private",
                zh: "录屏目录 · \(retentionTitle) · 隐私剪贴板"
            )
        }
        return CCXL10n.text("Recordings · \(retentionTitle)", zh: "录屏目录 · \(retentionTitle)")
    }

    static func permissionsSubtitle(screenRecordingGranted: Bool, grantedCount: Int) -> String {
        if !screenRecordingGranted {
            return CCXL10n.text("Screen Recording required", zh: "需要开启屏幕录制权限")
        }
        if grantedCount == 3 {
            return CCXL10n.text("Screen, Accessibility & Mic", zh: "录屏、辅助功能与麦克风")
        }
        return CCXL10n.text("Optional permissions available", zh: "可选权限按需开启")
    }

    static func permissionsBadge(screenRecordingGranted: Bool, grantedCount: Int) -> String {
        if !screenRecordingGranted {
            return CCXL10n.text("Required", zh: "待授权")
        }
        if grantedCount == 3 {
            return CCXL10n.text("All Granted", zh: "全部已授权")
        }
        return "\(grantedCount)/3"
    }

    static func screenRecordingHint(showReset: Bool, showRelaunch: Bool) -> String {
        if showReset {
            return PermissionManager.ScreenRecordingCopy.settingsHintStale
        }
        if showRelaunch {
            return PermissionManager.ScreenRecordingCopy.settingsHintRelaunch
        }
        return PermissionManager.ScreenRecordingCopy.settingsHintDefault
    }
}

@MainActor
final class SettingsHotKeyState: ObservableObject {
    @Published var snipCombo: HotKeyCombo
    @Published var isSnipRegistered: Bool
    @Published var recordingAction: CCXHotKeyAction?
    @Published var liveRecordingModifiers: NSEvent.ModifierFlags = []
    @Published var shortcutFeedback: String?
    @Published var optionalBindings: [CCXHotKeyAction: HotKeyCombo]
    @Published var unregisteredOptionalActions: Set<CCXHotKeyAction>
    @Published var optionalFeedbackAction: CCXHotKeyAction?
    @Published var optionalFeedbackMessage: String?
    @Published var expandedSection: SettingsDisclosureSection? = nil
    @Published var openedScreenRecordingSettings: Bool = false
    @Published var hasClearableHistory: Bool
    @Published var recordingsFolderPath: String
    @Published var isCustomRecordingsFolder: Bool
    @Published var historyRetention: SnipHistoryRetention
    @Published var concealFromClipboardManagers: Bool
    @Published var languagePreference: CCXLanguagePreference
    @Published var delayedSnipDuration: DelayedSnipDuration
    @Published var languageRevision: UInt64 = 0
    @Published var maxContentHeight: CGFloat? = nil
    @Published var measuredContentHeight: CGFloat = 0

    init(
        snipCombo: HotKeyCombo = .defaultSnip,
        isSnipRegistered: Bool = true,
        optionalBindings: [CCXHotKeyAction: HotKeyCombo] = [:],
        unregisteredOptionalActions: Set<CCXHotKeyAction> = [],
        hasClearableHistory: Bool = false,
        recordingsFolderPath: String = "~/Movies/CCX",
        isCustomRecordingsFolder: Bool = false,
        historyRetention: SnipHistoryRetention = .keep20,
        concealFromClipboardManagers: Bool = false,
        languagePreference: CCXLanguagePreference = CCXL10n.preferredLanguage,
        delayedSnipDuration: DelayedSnipDuration = .threeSeconds
    ) {
        self.snipCombo = snipCombo
        self.isSnipRegistered = isSnipRegistered
        self.optionalBindings = optionalBindings
        self.unregisteredOptionalActions = unregisteredOptionalActions
        self.hasClearableHistory = hasClearableHistory
        self.recordingsFolderPath = recordingsFolderPath
        self.isCustomRecordingsFolder = isCustomRecordingsFolder
        self.historyRetention = historyRetention
        self.concealFromClipboardManagers = concealFromClipboardManagers
        self.languagePreference = languagePreference
        self.delayedSnipDuration = delayedSnipDuration
    }
}

@MainActor
final class SettingsResourceState: ObservableObject {
    @Published var snapshot: ResourceUsageSnapshot
    @Published var isExpanded = false

    init(snapshot: ResourceUsageSnapshot = ResourceUsageSnapshot()) {
        self.snapshot = snapshot
    }
}

@MainActor
final class SettingsLaunchAtLoginState: ObservableObject {
    @Published private(set) var serviceStatus: SMAppService.Status = SMAppService.mainApp.status
    @Published private(set) var errorMessage: String?

    func syncStatus() {
        let next = SMAppService.mainApp.status
        if serviceStatus != next {
            serviceStatus = next
        }
        if (serviceStatus == .enabled || serviceStatus == .notRegistered) && errorMessage != nil {
            errorMessage = nil
        }
    }

    func apply(_ enabled: Bool) {
        errorMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            serviceStatus = SMAppService.mainApp.status
        } catch {
            serviceStatus = SMAppService.mainApp.status
            errorMessage = SettingsCopy.launchAtLoginError
        }
    }

    func refreshLocalization() {
        if errorMessage != nil {
            errorMessage = SettingsCopy.launchAtLoginError
        }
    }
}

struct SettingsResourceMetricsInput: Sendable {
    let historyCount: Int
    let maxHistoryCount: Int
    let activePinCount: Int
    let cacheDirectories: [URL]
    let retentionPolicy: SnipHistoryRetention?
    let measureDiskCacheBytes: (@Sendable () -> UInt64)?

    init(
        historyCount: Int,
        maxHistoryCount: Int,
        activePinCount: Int,
        cacheDirectories: [URL],
        retentionPolicy: SnipHistoryRetention? = nil,
        measureDiskCacheBytes: (@Sendable () -> UInt64)? = nil
    ) {
        self.historyCount = historyCount
        self.maxHistoryCount = maxHistoryCount
        self.activePinCount = activePinCount
        self.cacheDirectories = cacheDirectories
        self.retentionPolicy = retentionPolicy
        self.measureDiskCacheBytes = measureDiskCacheBytes
    }

    static let empty = SettingsResourceMetricsInput(
        historyCount: 0,
        maxHistoryCount: 20,
        activePinCount: 0,
        cacheDirectories: [],
        retentionPolicy: nil
    )
}
