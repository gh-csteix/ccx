import AppKit
import CCXCore
import SwiftUI

// MARK: - Settings Header & Footer Chrome

struct SettingsIdentityHeader: View {
    let onCopyVersion: (String) -> Void
    let onOpenReleaseNotes: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHoveringVersion = false

    var body: some View {
        let versionDisplay = "v\(AppVersion.shortDisplay)"
        let versionString = "CCX \(versionDisplay)"
        VStack(spacing: 4) {
            CCXBrandIcon(size: 44)

            VStack(spacing: 2) {
                Text("Control · Command · X")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)

                Button(action: onOpenReleaseNotes) {
                    HStack(spacing: 4) {
                        Text(versionDisplay)
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(isHoveringVersion ? Color.primary : Color.secondary)

                        Text("·")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)

                        HStack(spacing: 2) {
                            Text(SettingsCopy.releaseNotesLabel)
                                .font(.system(size: 11, weight: .medium))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        .foregroundStyle(isHoveringVersion ? Color.accentColor : Color.secondary)
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(
                                isHoveringVersion
                                    ? (colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.06))
                                    : Color.clear
                            )
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .onHover { isHoveringVersion = $0 }
                .help(SettingsCopy.versionReleaseNotesTooltip)
                .accessibilityLabel(CCXL10n.text("\(versionString), Release Notes", zh: "\(versionString)，更新记录"))
                .accessibilityHint(SettingsCopy.versionReleaseNotesTooltip)
                .accessibilityAction(named: Text(SettingsCopy.copyVersionMenuTitle)) {
                    onCopyVersion(versionString)
                }
                .contextMenu {
                    Button(SettingsCopy.viewReleaseNotesMenuTitle, action: onOpenReleaseNotes)
                    Divider()
                    Button(SettingsCopy.copyVersionMenuTitle) {
                        onCopyVersion(versionString)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

struct SettingsFooter: View {
    @ObservedObject var updateManager: AppUpdateManager
    private static let authorURL = URL(string: "https://lizhichao.com")
    @State private var isHoveringAuthor = false

    var body: some View {
        VStack(spacing: 3) {
            Text(SettingsCopy.footerTagline)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 0) {
                Text("Made By ")
                    .foregroundStyle(.tertiary)

                if updateManager.updateMode == .offline {
                    Text("LIZHICHAO")
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        if let url = Self.authorURL {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Text("LIZHICHAO")
                            .fontWeight(.semibold)
                            .foregroundStyle(isHoveringAuthor ? Color.accentColor : Color.secondary)
                            .underline(isHoveringAuthor)
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    .onHover { hovering in
                        isHoveringAuthor = hovering
                    }
                }

                Text(" with ❤️.")
                    .foregroundStyle(.tertiary)
            }
            .font(.system(size: 11))
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Settings & Release Notes Card Surface

private struct CCXSettingsCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let fallbackTint = colorScheme == .dark
            ? Color.white.opacity(0.065)
            : Color.white.opacity(0.82)
        let borderColor = colorScheme == .dark
            ? Color.white.opacity(0.14)
            : Color.black.opacity(0.085)
        let shadowColor = colorScheme == .dark ? Color.black.opacity(0.24) : Color.black.opacity(0.035)
        let shadowRadius: CGFloat = colorScheme == .dark ? 8 : 6

        content
            .ccxGlassSurface(
                cornerRadius: cornerRadius,
                fallbackTint: fallbackTint,
                borderColor: borderColor
            )
            .shadow(color: shadowColor, radius: shadowRadius, x: 0, y: 2)
    }
}

extension View {
    func ccxSettingsCard(cornerRadius: CGFloat = 12) -> some View {
        modifier(CCXSettingsCardModifier(cornerRadius: cornerRadius))
    }
}

// MARK: - Full-Width Native Segmented Picker

/// Native `NSSegmentedControl` wrapper using `.fillProportionally` so a segmented picker
/// stretches edge-to-edge across an explicit SwiftUI `.frame(width:)` instead of
/// remaining centered at its narrower intrinsic content width.
struct FullWidthSegmentedPicker<Option: Hashable>: NSViewRepresentable {
    let options: [Option]
    let titleProvider: (Option) -> String
    let selection: Option
    let accessibilityLabel: String
    let onSelect: @MainActor (Option) -> Void

    @MainActor
    final class Coordinator: NSObject {
        var options: [Option]
        var selection: Option
        var onSelect: @MainActor (Option) -> Void

        init(options: [Option], selection: Option, onSelect: @escaping @MainActor (Option) -> Void) {
            self.options = options
            self.selection = selection
            self.onSelect = onSelect
        }

        @objc func handleChange(_ sender: NSSegmentedControl) {
            let index = sender.selectedSegment
            guard index >= 0, index < options.count else { return }
            let chosen = options[index]
            guard chosen != selection else { return }
            selection = chosen
            let callback = onSelect
            Task { @MainActor in
                callback(chosen)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(options: options, selection: selection, onSelect: onSelect)
    }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl()
        control.controlSize = .small
        control.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        control.segmentStyle = .automatic
        control.trackingMode = .selectOne
        control.segmentDistribution = .fillProportionally
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        control.target = context.coordinator
        control.action = #selector(Coordinator.handleChange(_:))
        configure(control, coordinator: context.coordinator)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        configure(control, coordinator: context.coordinator)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        let intrinsic = nsView.intrinsicContentSize
        let height = intrinsic.height > 0 ? intrinsic.height : 20
        let proposedWidth = proposal.width ?? intrinsic.width
        return CGSize(width: max(proposedWidth, intrinsic.width), height: height)
    }

    private func configure(_ control: NSSegmentedControl, coordinator: Coordinator) {
        coordinator.options = options
        coordinator.selection = selection
        coordinator.onSelect = onSelect
        if control.segmentCount != options.count {
            control.segmentCount = options.count
        }
        for (index, option) in options.enumerated() {
            let title = titleProvider(option)
            if control.label(forSegment: index) != title {
                control.setLabel(title, forSegment: index)
            }
            control.setWidth(0, forSegment: index)
        }
        if let selectedIndex = options.firstIndex(of: selection),
           control.selectedSegment != selectedIndex
        {
            control.selectedSegment = selectedIndex
        }
        control.setAccessibilityLabel(accessibilityLabel)
    }
}
