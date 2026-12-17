import AppKit
import CCXCore
import SwiftUI

/// Live localized copy and layout constants for the Release Notes window.
/// Referenced directly by `ReleaseNotesView` and verified by `CCXTests`.
enum ReleaseNotesCopy {
    static let windowWidth: CGFloat = 464
    static let cardInnerWidth: CGFloat = 408

    static var windowTitle: String { CCXL10n.text("CCX Release Notes", zh: "CCX 更新记录") }
    static var headerTitle: String { CCXL10n.text("Release Notes", zh: "更新记录") }
    static var headerSubtitle: String {
        CCXL10n.text("Version history & highlights", zh: "版本演进与更新说明")
    }
    static var currentBadge: String { CCXL10n.text("Current", zh: "当前版本") }
    static var earlierVersionsHeader: String { CCXL10n.text("Earlier Versions", zh: "更早版本") }
    static var fullChangelogLink: String {
        CCXL10n.text("Full Changelog on GitHub ↗", zh: "在 GitHub 查看完整变更日志 ↗")
    }
    static var doneButton: String { CCXL10n.text("Done", zh: "完成") }
    static var emptyStateTitle: String {
        CCXL10n.text("Release notes unavailable", zh: "暂无内置更新记录")
    }
    static var emptyStateSubtitle: String {
        CCXL10n.text("View the full version history on GitHub.", zh: "可前往 GitHub 查看完整版本更新记录。")
    }
    static var updateBannerSubtitle: String {
        CCXL10n.text("Review highlights on GitHub or update now.", zh: "可在 GitHub 查看新版说明或立即更新")
    }
    static var updateBannerGitHubLink: String { CCXL10n.text("GitHub ↗", zh: "查看详情 ↗") }
    static var updateNowButton: String { CCXL10n.text("Update", zh: "更新") }
    static var restartToUpdateButton: String { CCXL10n.text("Restart", zh: "立即更新") }
    static var retryUpdateButton: String { CCXL10n.text("Retry", zh: "重试") }
    static var cancelDownloadButton: String { CCXL10n.text("Cancel", zh: "取消") }
    static var verifyingTitle: String { CCXL10n.text("Verifying update…", zh: "正在校验更新…") }
    static var installingTitle: String { CCXL10n.text("Installing update…", zh: "正在安装更新…") }
    static var updateFailedTitle: String { CCXL10n.text("Update failed", zh: "更新失败") }

    static func downloadingTitle(version: String, percent: Int) -> String {
        CCXL10n.text("Downloading v\(version)… \(percent)%", zh: "正在下载 v\(version)… \(percent)%")
    }

    static func updateBannerTitle(version: String, isReady: Bool) -> String {
        if isReady {
            return CCXL10n.text("v\(version) ready to install", zh: "v\(version) 已就绪")
        }
        return CCXL10n.text("v\(version) available", zh: "有新版本 v\(version)")
    }
}

struct ReleaseNotesView: View {
    @ObservedObject var model: ReleaseNotesViewModel
    @ObservedObject var updateManager: AppUpdateManager
    let onCopyVersion: (String) -> Void
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(
                colors: [
                    CCXBadgePalette.blue.topColor.opacity(0.14),
                    CCXBadgePalette.indigo.topColor.opacity(0.05),
                    Color.clear,
                ],
                startPoint: .top,
                endPoint: .center
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                ReleaseNotesHeaderBar(onCopyVersion: onCopyVersion)

                Divider().opacity(0.6)

                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if shouldShowUpdateBanner {
                            ReleaseNotesUpdateBanner(updateManager: updateManager)
                        }

                        if model.entries.isEmpty {
                            ReleaseNotesEmptyState(offline: updateManager.updateMode == .offline)
                        } else {
                            ForEach(Array(model.recentEntries)) { entry in
                                ReleaseNoteCardView(
                                    entry: entry,
                                    isCurrentVersion: entry.version == model.currentVersion,
                                    isExpanded: model.isExpanded(entry.version),
                                    onToggle: { model.toggleExpanded(entry.version) }
                                )
                            }

                            if !model.earlierEntries.isEmpty {
                                EarlierReleasesGroupView(
                                    entries: Array(model.earlierEntries),
                                    currentVersion: model.currentVersion,
                                    isExpanded: { model.isExpanded($0) },
                                    onToggle: { model.toggleExpanded($0) }
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }

                Divider().opacity(0.6)

                ReleaseNotesFooterBar(offline: updateManager.updateMode == .offline, onClose: onClose)
            }
            .id(model.languageRevision)
        }
        .frame(minWidth: ReleaseNotesCopy.windowWidth)
    }

    private var shouldShowUpdateBanner: Bool {
        switch updateManager.state {
        case .available, .downloading, .verifying, .readyToInstall, .installing, .failed:
            return true
        case .idle, .checking, .upToDate:
            return false
        }
    }

    @MainActor
    static func retryFailedUpdate(release: AppReleaseInfo?, using updateManager: AppUpdateManager) {
        if release != nil {
            updateManager.installAvailableUpdate()
        } else {
            updateManager.checkForUpdates(userInitiated: true)
        }
    }
}

// MARK: - Header & Footer Chrome

private struct ReleaseNotesHeaderBar: View {
    let onCopyVersion: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHoveringVersion = false

    var body: some View {
        let versionString = "CCX v\(AppVersion.shortDisplay)"
        HStack(spacing: 10) {
            CCXBrandIcon(size: 32)

            VStack(alignment: .leading, spacing: 1.5) {
                Text(ReleaseNotesCopy.headerTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(ReleaseNotesCopy.headerSubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                onCopyVersion(versionString)
            } label: {
                Text("v\(AppVersion.shortDisplay)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(isHoveringVersion ? Color.primary : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule()
                            .fill(
                                colorScheme == .dark
                                    ? Color.white.opacity(isHoveringVersion ? 0.11 : 0.065)
                                    : Color.black.opacity(isHoveringVersion ? 0.075 : 0.045)
                            )
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(isHoveringVersion ? 0.16 : 0.09), lineWidth: 0.75)
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { isHoveringVersion = $0 }
            .help(CCXL10n.text("Click to copy version", zh: "点击拷贝版本号"))
            .accessibilityLabel(CCXL10n.text("Version \(AppVersion.shortDisplay)", zh: "版本 \(AppVersion.shortDisplay)"))
            .accessibilityHint(CCXL10n.text("Click to copy version string", zh: "点击拷贝版本号"))
            .contextMenu {
                Button(SettingsCopy.copyVersionMenuTitle) {
                    onCopyVersion(versionString)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 26)
        .padding(.bottom, 12)
    }
}

private struct ReleaseNotesFooterBar: View {
    let offline: Bool
    let onClose: () -> Void
    @State private var isHoveringLink = false

    var body: some View {
        HStack(spacing: 10) {
            if !offline {
                Button {
                    NSWorkspace.shared.open(AppUpdateURLPolicy.releasesIndexURL)
                } label: {
                    Text(ReleaseNotesCopy.fullChangelogLink)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .underline(isHoveringLink)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .onHover { isHoveringLink = $0 }
            }

            Spacer(minLength: 8)

            Button(ReleaseNotesCopy.doneButton, action: onClose)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

// MARK: - Optional Available-Update Banner

private struct ReleaseNotesUpdateBanner: View {
    @ObservedObject var updateManager: AppUpdateManager

    @Environment(\.colorScheme) private var colorScheme

    private var palette: CCXBadgePalette {
        switch updateManager.state {
        case .available, .readyToInstall: .green
        case .downloading, .verifying, .installing: .blue
        case .failed: .orange
        case .idle, .checking, .upToDate: .blue
        }
    }

    var body: some View {
        Group {
            switch updateManager.state {
            case .available(let release):
                actionRow(release: release, isReady: false)

            case .readyToInstall(let release):
                actionRow(release: release, isReady: true)

            case .downloading(let release, let progress):
                let pct = Int((progress * 100).rounded())
                HStack(spacing: 9) {
                    CCXIconBadge(
                        symbol: "arrow.down.circle.fill",
                        palette: .blue,
                        size: 24,
                        cornerRadius: 6.5,
                        symbolSize: 12
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        Text(ReleaseNotesCopy.downloadingTitle(version: release.version.description, percent: pct))
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Button(ReleaseNotesCopy.cancelDownloadButton) {
                        updateManager.cancelDownload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }

            case .verifying:
                HStack(spacing: 9) {
                    ProgressView()
                        .controlSize(.small)
                    Text(ReleaseNotesCopy.verifyingTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }

            case .installing:
                HStack(spacing: 9) {
                    ProgressView()
                        .controlSize(.small)
                    Text(ReleaseNotesCopy.installingTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }

            case .failed(let message, let release):
                HStack(spacing: 9) {
                    CCXIconBadge(
                        symbol: "exclamationmark.triangle.fill",
                        palette: .orange,
                        size: 24,
                        cornerRadius: 6.5,
                        symbolSize: 12
                    )

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(ReleaseNotesCopy.updateFailedTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(CCXBadgePalette.orange.labelColor(for: colorScheme))
                            .lineLimit(1)

                        Text(message)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 6) {
                        Button {
                            NSWorkspace.shared.open(release?.releaseURL ?? AppUpdateURLPolicy.releasesPageURL)
                        } label: {
                            Text(ReleaseNotesCopy.updateBannerGitHubLink)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .pointerStyle(.link)
                        .fixedSize()

                        Button(ReleaseNotesCopy.retryUpdateButton) {
                            ReleaseNotesView.retryFailedUpdate(release: release, using: updateManager)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize()
                    }
                }

            case .idle, .checking, .upToDate:
                EmptyView()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(palette.accentColor.opacity(colorScheme == .dark ? 0.10 : 0.06))
        .ccxSettingsCard(cornerRadius: 12)
    }

    private func actionRow(release: AppReleaseInfo, isReady: Bool) -> some View {
        HStack(spacing: 9) {
            CCXIconBadge(
                symbol: "arrow.down.circle.fill",
                palette: .green,
                size: 24,
                cornerRadius: 6.5,
                symbolSize: 12
            )

            VStack(alignment: .leading, spacing: 1.5) {
                Text(ReleaseNotesCopy.updateBannerTitle(version: release.version.description, isReady: isReady))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(CCXBadgePalette.green.labelColor(for: colorScheme))
                    .lineLimit(1)

                Text(ReleaseNotesCopy.updateBannerSubtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Button {
                    NSWorkspace.shared.open(release.releaseURL)
                } label: {
                    Text(ReleaseNotesCopy.updateBannerGitHubLink)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .fixedSize()

                Button(
                    isReady ? ReleaseNotesCopy.restartToUpdateButton : ReleaseNotesCopy.updateNowButton
                ) {
                    updateManager.installAvailableUpdate()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
            }
        }
    }
}

// MARK: - Version Cards & Earlier Versions Accordion

private struct ReleaseNoteCardView: View {
    let entry: ReleaseNoteEntry
    let isCurrentVersion: Bool
    let isExpanded: Bool
    let onToggle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHoveringHeader = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                VStack(alignment: .leading, spacing: 3.5) {
                    HStack(spacing: 7) {
                        Text(entry.displayVersion)
                            .font(.system(size: 13.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if isCurrentVersion {
                            SettingsDisclosureBadge(text: ReleaseNotesCopy.currentBadge, palette: .blue)
                        }

                        Spacer(minLength: 6)

                        Text(entry.date)
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()

                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isExpanded)
                            .frame(width: 11, height: 11)
                    }

                    Text(entry.summary.localized)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(isHoveringHeader ? Color.primary.opacity(0.035) : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringHeader = $0 }
            .accessibilityLabel("\(entry.displayVersion), \(entry.date), \(entry.summary.localized)")
            .accessibilityValue(
                isExpanded
                    ? CCXL10n.text("Expanded", zh: "已展开")
                    : CCXL10n.text("Collapsed", zh: "已收起")
            )

            if isExpanded {
                Divider().padding(.horizontal, 12)

                ReleaseNoteSectionsListView(sections: entry.sections)
                    .padding(.horizontal, 12)
                    .padding(.top, 9)
                    .padding(.bottom, 11)
                    .transition(.identity)
            }
        }
        .ccxSettingsCard(cornerRadius: 12)
    }
}

private struct EarlierReleasesGroupView: View {
    let entries: [ReleaseNoteEntry]
    let currentVersion: String
    let isExpanded: (String) -> Bool
    let onToggle: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(ReleaseNotesCopy.earlierVersionsHeader)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text("\(entries.count)")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule()
                            .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))
                    )
                    .fixedSize()

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
            .padding(.top, 4)

            VStack(spacing: 0) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    if index > 0 {
                        Divider().padding(.leading, 12)
                    }
                    EarlierReleaseRowView(
                        entry: entry,
                        isCurrentVersion: entry.version == currentVersion,
                        isExpanded: isExpanded(entry.version),
                        onToggle: { onToggle(entry.version) }
                    )
                }
            }
            .ccxSettingsCard(cornerRadius: 12)
        }
    }
}

private struct EarlierReleaseRowView: View {
    let entry: ReleaseNoteEntry
    let isCurrentVersion: Bool
    let isExpanded: Bool
    let onToggle: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 6) {
                        Text(entry.displayVersion)
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if isCurrentVersion {
                            SettingsDisclosureBadge(text: ReleaseNotesCopy.currentBadge, palette: .blue)
                        }

                        Spacer(minLength: 6)

                        Text(entry.date)
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()

                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isExpanded)
                            .frame(width: 11, height: 11)
                    }

                    Text(entry.summary.localized)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8.5)
                .background(isHovering ? Color.primary.opacity(0.04) : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .accessibilityLabel("\(entry.displayVersion), \(entry.date), \(entry.summary.localized)")
            .accessibilityValue(
                isExpanded
                    ? CCXL10n.text("Expanded", zh: "已展开")
                    : CCXL10n.text("Collapsed", zh: "已收起")
            )

            if isExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    Divider().padding(.horizontal, 12)
                    ReleaseNoteSectionsListView(sections: entry.sections)
                        .padding(.horizontal, 12)
                        .padding(.top, 9)
                        .padding(.bottom, 10)
                }
                .background(colorScheme == .dark ? Color.white.opacity(0.028) : Color.black.opacity(0.018))
                .transition(.identity)
            }
        }
    }
}

// MARK: - Section & Item Rendering

private struct ReleaseNoteSectionsListView: View {
    let sections: [ReleaseNoteSection]

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(sections) { section in
                let palette = palette(for: section.kind)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 4) {
                        Image(systemName: section.kind.symbolName)
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(section.kind.localizedTitle)
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.labelColor(for: colorScheme))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(palette.accentColor.opacity(0.12), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(palette.accentColor.opacity(0.22), lineWidth: 0.75)
                    )
                    .fixedSize()

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(section.items) { item in
                            HStack(alignment: .top, spacing: 7) {
                                Circle()
                                    .fill(palette.labelColor(for: colorScheme).opacity(0.72))
                                    .frame(width: 4.5, height: 4.5)
                                    .padding(.top, 5.5)

                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(item.title.localized)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)

                                    Text(item.detail.localized)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineSpacing(1.5)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            }
        }
    }

    private func palette(for kind: ReleaseNoteSectionKind) -> CCXBadgePalette {
        switch kind {
        case .added: .blue
        case .improved: .teal
        case .fixed: .orange
        case .security: .green
        }
    }
}

private struct ReleaseNotesEmptyState: View {
    let offline: Bool
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "doc.text")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.secondary)
            Text(ReleaseNotesCopy.emptyStateTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
            if !offline {
                Text(ReleaseNotesCopy.emptyStateSubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .ccxSettingsCard(cornerRadius: 12)
    }
}
