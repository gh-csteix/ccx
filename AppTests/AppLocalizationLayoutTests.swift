import AppKit
@testable import CCX
import CCXCore
import CCXRecord
import Foundation
import SwiftUI
import XCTest

/// Verifies live localized strings and formatting helpers directly from `App/` against single-line
/// `NSFont` pixel-width budgets for Settings (368pt), Menu Bar Popover (316pt), and Setup Guide (464pt)
/// across both English (`en`) and Simplified Chinese (`zh-Hans`).
@MainActor
final class AppLocalizationLayoutTests: XCTestCase {
    override func tearDown() {
        CCXL10n.setLanguageOverrideForTesting(nil)
        super.tearDown()
    }

    private func measureWidth(_ text: String, font: NSFont) -> CGFloat {
        XCTAssertFalse(text.isEmpty, "UI string must not be empty")
        XCTAssertFalse(text.contains("\n"), "Single-line UI string '\(text)' must not contain newlines")
        return ceil(NSAttributedString(string: text, attributes: [.font: font]).size().width)
    }

    func testClipboardNoticesFollowLanguageSwitchAndStayCompact() {
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        for result in [ClipboardStore.CopyResult.changed, .failed, .unavailable, .copied] {
            CCXL10n.setLanguageOverrideForTesting(.en)
            let english = result.message
            CCXL10n.setLanguageOverrideForTesting(.zhHans)
            let chinese = result.message
            XCTAssertNotEqual(english, chinese)
            XCTAssertLessThan(measureWidth(english, font: font), 260)
            XCTAssertLessThan(measureWidth(chinese, font: font), 260)
        }
    }

    func testResourceGuideTranslationsFitAllHistoryAndUpdateModes() throws {
        let font = NSFont.systemFont(ofSize: 10.5)
        for policy in SnipHistoryRetention.allCases {
            let snapshot = ResourceUsageSnapshot(retentionPolicy: policy)
            for mode in AppUpdateMode.allCases {
                func labels(in language: CCXLanguage) throws -> [String] {
                    try CCXL10n.withLanguageForTesting(language) {
                        let rows = snapshot.guideItems(automaticallyChecksForUpdates: mode.automaticallyChecks)
                        let idle = try XCTUnwrap(rows.first { $0.kind == .idle })
                        let subtitle = ResourceUsageSnapshot.headerSubtitle
                        XCTAssertLessThanOrEqual(measureWidth(subtitle, font: font), 180)
                        XCTAssertLessThanOrEqual(measureWidth(idle.badge, font: font), 110)
                        for row in rows {
                            XCTAssertLessThanOrEqual(measureWidth(row.detail, font: font), 290)
                        }
                        return [subtitle, idle.badge] + rows.map(\.detail)
                    }
                }
                let english = try labels(in: .en)
                let chinese = try labels(in: .zhHans)
                for (first, second) in zip(english, chinese) {
                    XCTAssertNotEqual(first, second, "Missing translation for \(policy) / \(mode)")
                }
            }
        }
    }

    private func findFirstSubview<T: NSView>(
        ofType type: T.Type,
        in view: NSView,
        where predicate: (T) -> Bool = { _ in true }
    ) -> T? {
        if let match = view as? T, predicate(match) {
            return match
        }
        for subview in view.subviews {
            if let match = findFirstSubview(ofType: type, in: subview, where: predicate) {
                return match
            }
        }
        return nil
    }

    // MARK: - Settings (368pt window / 316pt card inner / 283pt sub-row)

    func testSettingsWindowLiveCopyFitsSingleLineInBothLanguages() {
        let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let subtitleFont = NSFont.systemFont(ofSize: 10.5)
        let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        let smallButtonFont = NSFont.systemFont(ofSize: 11.0)
        let miniButtonFont = NSFont.systemFont(ofSize: 9.5)
        let actionTitleFont = NSFont.systemFont(ofSize: 12.0)

        let cardInnerWidth = SettingsCopy.cardInnerWidth // 316pt
        let subRowWidth = SettingsCopy.subRowWidth // 283pt
        // Disclosure header chrome: 24 icon + 9 gap + 9 gap + 6 chevron gap + 12 chevron = 60pt.
        let disclosureChromeWidth: CGFloat = 24 + 9 + 9 + 6 + 12

        func measureDisclosure(title: String, subtitle: String, badge: String?) -> CGFloat {
            let textWidth = max(measureWidth(title, font: titleFont), measureWidth(subtitle, font: subtitleFont))
            let badgeWidth: CGFloat = badge.map { measureWidth($0, font: badgeFont) + 14 } ?? 0
            return disclosureChromeWidth + textWidth + badgeWidth
        }

        for language in CCXLanguage.allCases {
            CCXL10n.withLanguageForTesting(language) {
                XCTAssertEqual(SettingsUpdateMode.offline.localizedTitle, language == .en ? "Offline" : "离线")
                XCTAssertEqual(ClipboardPinBadge.file.displayText, language == .en ? "File" : "文件")
                // 1. Storage & Privacy disclosure header with live subtitle across all retention/privacy states.
                for policy in SnipHistoryRetention.allCases {
                    for concealed in [false, true] {
                        let subtitle = SettingsCopy.storageAndPrivacySubtitle(retention: policy, concealed: concealed)
                        let width = measureDisclosure(
                            title: SettingsCopy.storageAndPrivacyTitle,
                            subtitle: subtitle,
                            badge: nil
                        )
                        XCTAssertLessThanOrEqual(
                            width,
                            cardInnerWidth,
                            "[\(language.rawValue)] Storage & Privacy '\(subtitle)' measured \(width)pt > \(cardInnerWidth)pt"
                        )
                    }
                }

                // 2. RecordingsFolderRow (worst case with reset icon button + Choose… + Open).
                let recordingsWidth = 24 + 9
                    + measureWidth(SettingsCopy.recordingsTitle, font: titleFont) + 9
                    + 22 + 5
                    + measureWidth(SettingsCopy.chooseButton, font: smallButtonFont) + 18 + 5
                    + measureWidth(SettingsCopy.openButton, font: smallButtonFont) + 18
                XCTAssertLessThanOrEqual(
                    recordingsWidth,
                    cardInnerWidth,
                    "[\(language.rawValue)] RecordingsFolderRow measured \(recordingsWidth)pt > \(cardInnerWidth)pt"
                )

                // 3. HistoryRetentionRow across all policies.
                let historyTitleW = measureWidth(SettingsCopy.historyTitle, font: titleFont)
                for policy in SnipHistoryRetention.allCases {
                    let rowWidth = 24 + 9 + historyTitleW + 9 + measureWidth(policy.localizedTitle, font: smallButtonFont) + 28
                    XCTAssertLessThanOrEqual(
                        rowWidth,
                        cardInnerWidth,
                        "[\(language.rawValue)] HistoryRetentionRow '\(policy.localizedTitle)' measured \(rowWidth)pt > \(cardInnerWidth)pt"
                    )
                }

                // 4. ClipboardPrivacyRow.
                let privacyLabelW = max(
                    measureWidth(SettingsCopy.privateClipboardTitle, font: titleFont),
                    measureWidth(SettingsCopy.privateClipboardSubtitle, font: subtitleFont)
                )
                let privacyRowWidth = 24 + 9 + privacyLabelW + 9 + 38
                XCTAssertLessThanOrEqual(
                    privacyRowWidth,
                    cardInnerWidth,
                    "[\(language.rawValue)] ClipboardPrivacyRow measured \(privacyRowWidth)pt > \(cardInnerWidth)pt"
                )

                // 5. More Shortcuts disclosure header & optional shortcut rows.
                for badge in [nil, "\(CCXHotKeyAction.optionalActions.count)", SettingsCopy.conflictBadge] {
                    let width = measureDisclosure(
                        title: SettingsCopy.moreShortcutsTitle,
                        subtitle: SettingsCopy.moreShortcutsSubtitle,
                        badge: badge
                    )
                    XCTAssertLessThanOrEqual(
                        width,
                        cardInnerWidth,
                        "[\(language.rawValue)] More Shortcuts header measured \(width)pt > \(cardInnerWidth)pt"
                    )
                }

                let optionalRowAvailableWidth = cardInnerWidth - 33.0
                let notSetW = measureWidth(SettingsCopy.notSetPill, font: smallButtonFont) + 18
                let maxLiveRecordingW = measureWidth(
                    SettingsCopy.liveRecordingLabel(for: [.control, .option, .shift, .command]),
                    font: NSFont.systemFont(ofSize: 11.0, weight: .semibold)
                ) + 18 + 4 + 20
                XCTAssertTrue(CCXHotKeyAction.optionalActions.contains(.delayedSnip))
                for action in CCXHotKeyAction.optionalActions {
                    let nameW = measureWidth(action.displayName, font: actionTitleFont)
                    let rowWidth = nameW + 8 + max(notSetW, maxLiveRecordingW)
                    XCTAssertLessThanOrEqual(
                        rowWidth,
                        optionalRowAvailableWidth,
                        "[\(language.rawValue)] OptionalShortcutRow '\(action.displayName)' measured \(rowWidth)pt > \(optionalRowAvailableWidth)pt"
                    )
                }

                // 5b. Delayed Snip countdown selector sub-row inside OptionalShortcutRow (283pt budget).
                let delayLabelW = measureWidth(
                    SettingsCopy.delayedSnipCountdownLabel,
                    font: NSFont.systemFont(ofSize: 11.0)
                )
                for option in DelayedSnipDuration.allCases {
                    XCTAssertGreaterThan(measureWidth(option.localizedShortLabel, font: miniButtonFont), 0)
                    XCTAssertGreaterThan(measureWidth(option.localizedDurationTitle, font: smallButtonFont), 0)
                    XCTAssertGreaterThan(measureWidth(option.localizedMenuTitle, font: smallButtonFont), 0)
                }
                let delayPickerHost = NSHostingView(
                    rootView: Picker("", selection: .constant(DelayedSnipDuration.tenSeconds)) {
                        ForEach(DelayedSnipDuration.allCases, id: \.self) { option in
                            Text(option.localizedShortLabel).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.mini)
                    .fixedSize()
                )
                delayPickerHost.layoutSubtreeIfNeeded()
                let delayPickerW = ceil(delayPickerHost.fittingSize.width)
                XCTAssertGreaterThan(delayPickerW, 0)
                let delaySubRowW = delayLabelW + 8 + delayPickerW
                XCTAssertLessThanOrEqual(
                    delaySubRowW,
                    optionalRowAvailableWidth,
                    "[\(language.rawValue)] DelayedSnip countdown sub-row measured \(delaySubRowW)pt > \(optionalRowAvailableWidth)pt"
                )

                // 6. Snip & optional recording/conflict sub-row hints.
                XCTAssertLessThanOrEqual(measureWidth(SettingsCopy.snipRecordingHint, font: subtitleFont), subRowWidth)
                XCTAssertLessThanOrEqual(measureWidth(SettingsCopy.optionalRecordingHint, font: subtitleFont), subRowWidth)
                XCTAssertLessThanOrEqual(measureWidth(SettingsCopy.launchAtLoginApprovalHint, font: subtitleFont), subRowWidth)
                XCTAssertLessThanOrEqual(measureWidth(SettingsCopy.launchAtLoginError, font: subtitleFont), subRowWidth)

                let conflictHintW = measureWidth(SettingsCopy.shortcutInUseHint(for: .defaultSnip), font: subtitleFont)
                let retryW = measureWidth(SettingsCopy.retryButton, font: miniButtonFont) + 14 + 10
                XCTAssertLessThanOrEqual(conflictHintW + retryW, subRowWidth)

                // 7. Updates single-row layout & Language segmented picker share an exact unified trailing width
                // (ordered in Card 1 from shortest to longest: Switch < Keycaps < Language == Updates).
                let unifiedTrailingW = SettingsCopy.wideTrailingControlWidth
                let modePickerW = SettingsCopy.updateModePickerWidth
                let actionButtonW = SettingsCopy.updateActionButtonWidth
                XCTAssertEqual(
                    actionButtonW + SettingsCopy.trailingControlSpacing + modePickerW,
                    unifiedTrailingW
                )

                // Verify every update action button fits comfortably inside `updateActionButtonWidth` via real NSHostingView sizing.
                let updateActionTitles = [
                    SettingsCopy.checkUpdatesButton,
                    SettingsCopy.updateNowButton,
                    SettingsCopy.restartToUpdateButton,
                    SettingsCopy.retryButton,
                    CCXL10n.text("Cancel", zh: "取消"),
                ]
                for buttonTitle in updateActionTitles {
                    let host = NSHostingView(
                        rootView: Button(buttonTitle) {}
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()
                    )
                    host.layoutSubtreeIfNeeded()
                    let naturalW = ceil(host.fittingSize.width)
                    XCTAssertLessThanOrEqual(
                        naturalW,
                        actionButtonW,
                        "[\(language.rawValue)] Update action button '\(buttonTitle)' natural width \(naturalW)pt > \(actionButtonW)pt"
                    )
                }

                // Verify every update mode menu picker label fits inside `updateModePickerWidth` without truncation.
                for mode in SettingsUpdateMode.allCases {
                    let host = NSHostingView(
                        rootView: Picker("", selection: .constant(mode)) {
                            ForEach(SettingsUpdateMode.allCases, id: \.self) { item in
                                Text(item.localizedTitle).tag(item)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                        .fixedSize()
                    )
                    host.layoutSubtreeIfNeeded()
                    let naturalPickerW = ceil(host.fittingSize.width)
                    XCTAssertLessThanOrEqual(
                        naturalPickerW,
                        modePickerW,
                        "[\(language.rawValue)] Update mode picker '\(mode.localizedTitle)' natural width \(naturalPickerW)pt > \(modePickerW)pt"
                    )
                }

                for mode in SettingsUpdateMode.allCases {
                    let subtitle = mode.localizedIdleSubtitle
                    let textW = max(
                        measureWidth(SettingsCopy.updatesTitle, font: titleFont),
                        measureWidth(subtitle, font: subtitleFont)
                    )
                    let rowW = 24 + 9 + textW + 9 + unifiedTrailingW
                    XCTAssertLessThanOrEqual(
                        rowW,
                        cardInnerWidth,
                        "[\(language.rawValue)] Updates idle row '\(subtitle)' measured \(rowW)pt > \(cardInnerWidth)pt"
                    )
                }

                let activeUpdateRows = [
                    CCXL10n.text("v0.99.9 available", zh: "有新版本 v0.99.9"),
                    CCXL10n.text("v0.99.9 ready", zh: "v0.99.9 已就绪"),
                    CCXL10n.text("Update failed", zh: "更新失败"),
                ]
                for subtitle in activeUpdateRows {
                    let textW = max(
                        measureWidth(SettingsCopy.updatesTitle, font: titleFont),
                        measureWidth(subtitle, font: subtitleFont)
                    )
                    let rowW = 24 + 9 + textW + 9 + unifiedTrailingW
                    XCTAssertLessThanOrEqual(
                        rowW,
                        cardInnerWidth,
                        "[\(language.rawValue)] Updates active row '\(subtitle)' measured \(rowW)pt > \(cardInnerWidth)pt"
                    )
                }

                // Verify ready-to-install hint selection follows (autoCheck && autoInstall) semantics.
                XCTAssertEqual(
                    SettingsCopy.updateReadyHint(autoCheck: true, autoInstall: true),
                    SettingsCopy.updateReadyAutoHint
                )
                XCTAssertEqual(
                    SettingsCopy.updateReadyHint(autoCheck: true, autoInstall: false),
                    SettingsCopy.updateReadyManualHint
                )
                XCTAssertEqual(
                    SettingsCopy.updateReadyHint(autoCheck: false, autoInstall: true),
                    SettingsCopy.updateReadyManualHint
                )
                XCTAssertEqual(
                    SettingsCopy.updateReadyHint(autoCheck: false, autoInstall: false),
                    SettingsCopy.updateReadyManualHint
                )

                let notesW = measureWidth(SettingsCopy.notesLink, font: NSFont.systemFont(ofSize: 10.5, weight: .medium))
                for readyHint in [SettingsCopy.updateReadyAutoHint, SettingsCopy.updateReadyManualHint] {
                    let total = measureWidth(readyHint, font: subtitleFont) + 6 + notesW
                    XCTAssertLessThanOrEqual(
                        total,
                        subRowWidth,
                        "[\(language.rawValue)] Update ready sub-row '\(readyHint)' measured \(total)pt > \(subRowWidth)pt"
                    )
                }

                // 7b. LanguageRow 3-segment Picker (System / 中文 / English) fills `wideTrailingControlWidth`
                // edge-to-edge (matching Updates' exact trailing column width) without clipping.
                let languageTitleW = measureWidth(SettingsCopy.languageTitle, font: titleFont)
                let segmented = NSSegmentedControl()
                segmented.controlSize = .small
                segmented.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
                segmented.segmentStyle = .automatic
                segmented.trackingMode = .selectOne
                segmented.segmentDistribution = .fillProportionally
                segmented.segmentCount = CCXLanguagePreference.allCases.count
                for (index, option) in CCXLanguagePreference.allCases.enumerated() {
                    segmented.setLabel(option.localizedTitle, forSegment: index)
                    segmented.setWidth(0, forSegment: index)
                }
                let naturalSegmentedW = ceil(segmented.intrinsicContentSize.width)
                XCTAssertGreaterThan(naturalSegmentedW, 0)
                XCTAssertLessThanOrEqual(
                    naturalSegmentedW,
                    unifiedTrailingW,
                    "[\(language.rawValue)] Language segmented control natural width \(naturalSegmentedW)pt > unified \(unifiedTrailingW)pt"
                )
                let cardWidth = SettingsCopy.windowWidth - 32
                let languageRowHost = NSHostingView(
                    rootView: LanguageRow(preference: .system, onChange: { _ in })
                        .frame(width: cardWidth)
                )
                languageRowHost.frame = NSRect(x: 0, y: 0, width: cardWidth, height: 42)
                languageRowHost.layoutSubtreeIfNeeded()
                let hostedSegmented = findFirstSubview(ofType: NSSegmentedControl.self, in: languageRowHost)
                XCTAssertNotNil(hostedSegmented, "[\(language.rawValue)] LanguageRow must host an NSSegmentedControl")
                if let hostedSegmented {
                    XCTAssertEqual(hostedSegmented.segmentDistribution, .fillProportionally)
                    let segRect = languageRowHost.convert(
                        hostedSegmented.alignmentRect(forFrame: hostedSegmented.bounds),
                        from: hostedSegmented
                    )
                    let expectedMaxX = cardWidth - 10
                    let expectedMinX = expectedMaxX - unifiedTrailingW
                    XCTAssertEqual(
                        segRect.width,
                        unifiedTrailingW,
                        accuracy: 1.5,
                        "[\(language.rawValue)] Language segmented control width \(segRect.width)pt != unified \(unifiedTrailingW)pt"
                    )
                    XCTAssertEqual(
                        segRect.minX,
                        expectedMinX,
                        accuracy: 1.5,
                        "[\(language.rawValue)] Language left edge \(segRect.minX)pt != expected \(expectedMinX)pt"
                    )
                    XCTAssertEqual(
                        segRect.maxX,
                        expectedMaxX,
                        accuracy: 1.5,
                        "[\(language.rawValue)] Language right edge \(segRect.maxX)pt != expected \(expectedMaxX)pt"
                    )
                }
                let languageRowTotalW = 24 + 9 + languageTitleW + 8 + unifiedTrailingW
                XCTAssertLessThanOrEqual(
                    languageRowTotalW,
                    cardInnerWidth,
                    "[\(language.rawValue)] LanguageRow total \(languageRowTotalW)pt > \(cardInnerWidth)pt"
                )
                for option in CCXLanguagePreference.allCases {
                    XCTAssertFalse(SettingsCopy.languageTooltip(for: option).isEmpty)
                    XCTAssertFalse(SettingsCopy.languageTooltip(for: option).contains("\n"))
                }

                // 8. Permissions disclosure header + Screen Recording recovery sub-row.
                let permStates: [(Bool, Int)] = [(false, 0), (true, 2), (true, 3)]
                for (screenGranted, grantedCount) in permStates {
                    let sub = SettingsCopy.permissionsSubtitle(
                        screenRecordingGranted: screenGranted,
                        grantedCount: grantedCount
                    )
                    let badge = SettingsCopy.permissionsBadge(
                        screenRecordingGranted: screenGranted,
                        grantedCount: grantedCount
                    )
                    let width = measureDisclosure(title: SettingsCopy.permissionsTitle, subtitle: sub, badge: badge)
                    XCTAssertLessThanOrEqual(
                        width,
                        cardInnerWidth,
                        "[\(language.rawValue)] Permissions header '\(sub)' measured \(width)pt > \(cardInnerWidth)pt"
                    )
                }

                let maxVerifyW = max(
                    measureWidth(SettingsCopy.verifyButton, font: miniButtonFont),
                    measureWidth(SettingsCopy.checkingButton, font: miniButtonFont)
                )
                let maxResetW = max(
                    measureWidth(PermissionManager.ScreenRecordingCopy.resetButtonTitle, font: miniButtonFont),
                    measureWidth(PermissionManager.ScreenRecordingCopy.resettingButtonTitle, font: miniButtonFont)
                )
                let relaunchW = measureWidth(SettingsCopy.relaunchButton, font: miniButtonFont)

                let staleHintW = measureWidth(
                    SettingsCopy.screenRecordingHint(showReset: true, showRelaunch: true),
                    font: subtitleFont
                )
                let staleTotalW = staleHintW + maxResetW + maxVerifyW + relaunchW + (14 * 3 + 19)
                XCTAssertLessThanOrEqual(
                    staleTotalW,
                    subRowWidth,
                    "[\(language.rawValue)] Settings stale permission hint measured \(staleTotalW)pt > \(subRowWidth)pt"
                )

                // 9. Identity header version + Release Notes pill, bottom 2-column action buttons & footer tagline inside 336pt.
                let settingsContentWidth = SettingsCopy.windowWidth - 32
                let versionPillFont = NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .regular)
                let versionActionFont = NSFont.systemFont(ofSize: 11.0, weight: .medium)
                let versionPillWidth = 16
                    + measureWidth("v0.12.1 (999)", font: versionPillFont)
                    + 4 + measureWidth("·", font: versionActionFont) + 4
                    + measureWidth(SettingsCopy.releaseNotesLabel, font: versionActionFont) + 2 + 8
                XCTAssertLessThanOrEqual(
                    versionPillWidth,
                    settingsContentWidth,
                    "[\(language.rawValue)] Settings version/Release Notes pill measured \(versionPillWidth)pt > \(settingsContentWidth)pt"
                )
                XCTAssertLessThanOrEqual(
                    measureWidth(SettingsCopy.availableReleaseNotesLink, font: NSFont.systemFont(ofSize: 10.5, weight: .medium)),
                    subRowWidth
                )

                let halfButtonWidth = (settingsContentWidth - 8) / 2
                let buttonFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
                for title in [SettingsCopy.setupGuideButton, SettingsCopy.clearHistoryButton] {
                    let total = 14 + 5 + measureWidth(title, font: buttonFont) + 18
                    XCTAssertLessThanOrEqual(
                        total,
                        halfButtonWidth,
                        "[\(language.rawValue)] Settings action button '\(title)' measured \(total)pt > \(halfButtonWidth)pt"
                    )
                }
                XCTAssertLessThanOrEqual(measureWidth(SettingsCopy.footerTagline, font: subtitleFont), settingsContentWidth)

                // 10. Release Notes window header, update banner, and footer chrome inside 464pt.
                let releaseNotesInnerWidth = ReleaseNotesCopy.windowWidth - 32 // 432pt
                let rnHeaderTitleW = max(
                    measureWidth(ReleaseNotesCopy.headerTitle, font: NSFont.systemFont(ofSize: 14.0, weight: .semibold)),
                    measureWidth(ReleaseNotesCopy.headerSubtitle, font: NSFont.systemFont(ofSize: 11.0))
                )
                let rnVersionBadgeW = measureWidth("v0.12.1 (999)", font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)) + 16
                XCTAssertLessThanOrEqual(
                    32 + 10 + rnHeaderTitleW + 10 + rnVersionBadgeW,
                    releaseNotesInnerWidth,
                    "[\(language.rawValue)] Release Notes header exceeds \(releaseNotesInnerWidth)pt"
                )

                let rnFooterLinkW = measureWidth(ReleaseNotesCopy.fullChangelogLink, font: NSFont.systemFont(ofSize: 11.0, weight: .medium))
                let rnDoneW = measureWidth(ReleaseNotesCopy.doneButton, font: smallButtonFont) + 18
                XCTAssertLessThanOrEqual(
                    rnFooterLinkW + 8 + rnDoneW,
                    releaseNotesInnerWidth,
                    "[\(language.rawValue)] Release Notes footer exceeds \(releaseNotesInnerWidth)pt"
                )

                for isReady in [false, true] {
                    let bannerTitle = ReleaseNotesCopy.updateBannerTitle(version: "0.99.9", isReady: isReady)
                    let bannerButton = isReady ? ReleaseNotesCopy.restartToUpdateButton : ReleaseNotesCopy.updateNowButton
                    let bannerTextW = max(
                        measureWidth(bannerTitle, font: NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .semibold)),
                        measureWidth(ReleaseNotesCopy.updateBannerSubtitle, font: subtitleFont)
                    )
                    let bannerTrailingW = measureWidth(
                        ReleaseNotesCopy.updateBannerGitHubLink,
                        font: NSFont.systemFont(ofSize: 10.5, weight: .medium)
                    ) + 6 + measureWidth(bannerButton, font: smallButtonFont) + 18
                    XCTAssertLessThanOrEqual(
                        24 + 9 + bannerTextW + 9 + bannerTrailingW,
                        ReleaseNotesCopy.cardInnerWidth,
                        "[\(language.rawValue)] Release Notes update banner (ready=\(isReady)) exceeds \(ReleaseNotesCopy.cardInnerWidth)pt"
                    )
                }
            }
        }
    }

    // MARK: - Menu Bar Popover (316pt window / 288pt inner)

    func testMenuBarPopoverLiveCopyFitsSingleLineInBothLanguages() {
        let tileTitleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        let tileBadgeFont = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .semibold)
        let sectionFont = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        let sectionBadgeFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .bold)
        let pillFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let dockFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        let bannerTitleFont = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
        let updateTitleFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let updatePillFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)

        let innerWidth = MenuBarPopoverCopy.popoverInnerWidth // 288pt
        // 3 equal hero tiles with 8pt gaps: (288 - 16) / 3 = 90.6pt total, minus 16pt horizontal padding = 74.6pt text width.
        let heroTileTextBudget: CGFloat = (innerWidth - 16) / 3 - 16
        // 3 equal utility dock buttons with 6pt gaps: (288 - 12) / 3 = 92pt.
        let dockButtonWidth: CGFloat = (innerWidth - 12) / 3

        for language in CCXLanguage.allCases {
            CCXL10n.withLanguageForTesting(language) {
                // 1. Hero QuickActionTile titles & badges.
                let heroTitles = [
                    MenuBarPopoverCopy.snipTitle,
                    MenuBarPopoverCopy.pinTitle,
                    MenuBarPopoverCopy.recordTitle,
                ]
                for title in heroTitles {
                    XCTAssertLessThanOrEqual(
                        measureWidth(title, font: tileTitleFont),
                        heroTileTextBudget,
                        "[\(language.rawValue)] Hero tile title '\(title)' exceeds \(heroTileTextBudget)pt"
                    )
                }
                let heroBadges = [
                    HotKeyCombo.defaultSnip.displayString,
                    MenuBarPopoverCopy.snipConflictBadge,
                    MenuBarPopoverCopy.recordBadge,
                ]
                for badge in heroBadges {
                    XCTAssertLessThanOrEqual(
                        measureWidth(badge, font: tileBadgeFont),
                        heroTileTextBudget,
                        "[\(language.rawValue)] Hero tile badge '\(badge)' exceeds \(heroTileTextBudget)pt"
                    )
                }

                // 2. ActiveRecordingBanner titles across countdown / recording / paused × all formats.
                let bannerInnerWidth = innerWidth - 20
                for format in RecordingFormat.allCases {
                    let states = [
                        RecordingMenuBarStatus(isPaused: false, elapsedSeconds: 0, format: format, countdownRemaining: 3),
                        RecordingMenuBarStatus(isPaused: false, elapsedSeconds: 3661, format: format),
                        RecordingMenuBarStatus(isPaused: true, elapsedSeconds: 3661, format: format),
                    ]
                    for status in states {
                        let title = MenuBarPopoverCopy.recordingBannerTitle(for: status)
                        let total = 8 + 8 + measureWidth(title, font: bannerTitleFont) + 8 + 56
                        XCTAssertLessThanOrEqual(
                            total,
                            bannerInnerWidth,
                            "[\(language.rawValue)] Recording banner '\(title)' measured \(total)pt > \(bannerInnerWidth)pt"
                        )
                    }
                }

                // 2b. DelayedSnipBanner header & dual action pills inside 268pt banner inner width (288pt popover).
                let delayedCountdownFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
                let delayedHeaderW = 8 + 8
                    + measureWidth(MenuBarPopoverCopy.delayedSnipTitle, font: bannerTitleFont) + 8
                    + measureWidth(DelayedSnipDuration.tenSeconds.shortBadge, font: delayedCountdownFont)
                XCTAssertLessThanOrEqual(
                    delayedHeaderW,
                    bannerInnerWidth,
                    "[\(language.rawValue)] DelayedSnipBanner header measured \(delayedHeaderW)pt > \(bannerInnerWidth)pt"
                )
                let delayedBannerHalfPillWidth = (bannerInnerWidth - 6) / 2
                for buttonTitle in [MenuBarPopoverCopy.snipNowButton, MenuBarPopoverCopy.cancelDelayedSnip] {
                    let total = 14 + 5 + measureWidth(buttonTitle, font: pillFont) + 16
                    XCTAssertLessThanOrEqual(
                        total,
                        delayedBannerHalfPillWidth,
                        "[\(language.rawValue)] DelayedSnipBanner pill '\(buttonTitle)' measured \(total)pt > \(delayedBannerHalfPillWidth)pt"
                    )
                }
                XCTAssertFalse(MenuBarPopoverCopy.delayedSnipAccessoryTooltip.isEmpty)
                XCTAssertFalse(MenuBarPopoverCopy.delayedSnipAccessoryTooltip.contains("\n"))

                // 2c. Always-visible DelayedSnipQuickBar fits single line inside 268pt inner width (288pt popover - 20pt padding).
                let quickBarTitleFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
                let quickBarPillFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
                let quickBarPillsWidth = DelayedSnipDuration.allCases.reduce(CGFloat(0)) { partial, duration in
                    partial + measureWidth(duration.localizedShortLabel, font: quickBarPillFont) + 15
                } + CGFloat(DelayedSnipDuration.allCases.count - 1) * 4
                let quickBarTotalW = 14 + 5
                    + measureWidth(MenuBarPopoverCopy.delayedSnipTitle, font: quickBarTitleFont) + 6
                    + quickBarPillsWidth
                XCTAssertLessThanOrEqual(
                    quickBarTotalW,
                    bannerInnerWidth,
                    "[\(language.rawValue)] DelayedSnipQuickBar measured \(quickBarTotalW)pt > \(bannerInnerWidth)pt"
                )

                // 3. FloatingPinsSection header & status badges + control pills.
                let pinsHeaderW = measureWidth(MenuBarPopoverCopy.floatingPinsHeader, font: sectionFont)
                for (count, hidden) in [(0, false), (99, false), (99, true)] {
                    let status = MenuBarPopoverCopy.floatingPinsStatusBadge(pinCount: count, arePinsHidden: hidden)
                    let total = pinsHeaderW + 6 + measureWidth(status, font: sectionBadgeFont) + 12
                    XCTAssertLessThanOrEqual(
                        total,
                        innerWidth,
                        "[\(language.rawValue)] FloatingPins header '\(status)' measured \(total)pt > \(innerWidth)pt"
                    )
                }

                let halfPillWidth = (innerWidth - 8) / 2
                for title in [MenuBarPopoverCopy.showAllPins, MenuBarPopoverCopy.hideAllPins, MenuBarPopoverCopy.closeAllPins] {
                    let total = 14 + 5 + measureWidth(title, font: pillFont) + 16
                    XCTAssertLessThanOrEqual(
                        total,
                        halfPillWidth,
                        "[\(language.rawValue)] Half-width pin pill '\(title)' measured \(total)pt > \(halfPillWidth)pt"
                    )
                }
                for fullTitle in [
                    MenuBarPopoverCopy.unlockClickThrough,
                    MenuBarPopoverCopy.reopenClosedPin,
                    MenuBarPopoverCopy.cancelCountdown,
                ] {
                    let total = 14 + 5 + measureWidth(fullTitle, font: pillFont) + 20
                    XCTAssertLessThanOrEqual(total, innerWidth)
                }

                // 4. UpdateAvailableBanner rows (288 - 20 horizontal padding = 268pt).
                let updateBannerInnerWidth = innerWidth - 20
                let availableTotal = 16 + 8
                    + measureWidth(MenuBarPopoverCopy.updateAvailableTitle(version: "0.12.0"), font: updateTitleFont) + 8
                    + measureWidth(MenuBarPopoverCopy.updateButton, font: updatePillFont) + 18 + 8 + 18
                XCTAssertLessThanOrEqual(availableTotal, updateBannerInnerWidth)

                let readyTotal = 16 + 8
                    + measureWidth(MenuBarPopoverCopy.updateReadyTitle(version: "0.12.0"), font: updateTitleFont) + 8
                    + measureWidth(MenuBarPopoverCopy.restartButton, font: updatePillFont) + 18 + 8 + 18
                XCTAssertLessThanOrEqual(readyTotal, updateBannerInnerWidth)

                let failedTotal = 15 + 6
                    + measureWidth(MenuBarPopoverCopy.updateFailedTitle, font: updateTitleFont) + 6
                    + measureWidth(MenuBarPopoverCopy.retryButton, font: updatePillFont) + 16 + 6
                    + measureWidth("GitHub", font: updatePillFont) + 6 + 18
                XCTAssertLessThanOrEqual(failedTotal, updateBannerInnerWidth)

                // 5. UtilityFooterSection dock buttons.
                for dockTitle in [
                    MenuBarPopoverCopy.readyDockTitle,
                    MenuBarPopoverCopy.guideDockTitle,
                    MenuBarPopoverCopy.settingsDockTitle,
                    MenuBarPopoverCopy.quitDockTitle,
                ] {
                    XCTAssertLessThanOrEqual(measureWidth(dockTitle, font: dockFont) + 8, dockButtonWidth)
                }
            }
        }
    }

    // MARK: - Onboarding / Setup Guide (464 × 344 window)

    func testOnboardingGuideLiveCopyFitsSingleLineInBothLanguages() {
        let pageInnerWidth = OnboardingWindowController.windowSize.width - 40 // 424pt
        // 3 bento cards with 8pt gaps: (424 - 16) / 3 = 136pt card width, minus 20pt padding = 116pt text width.
        let bentoTextBudget: CGFloat = (pageInnerWidth - 16) / 3 - 20
        let hintStripInnerWidth = pageInnerWidth - 20 // 404pt
        let readyRowInnerWidth = pageInnerWidth - 24 // 400pt

        let taglineFont = NSFont.systemFont(ofSize: 11.0)
        let bentoTitleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        let bentoDetailFont = NSFont.systemFont(ofSize: 10.5)
        let guideHintFont = NSFont.systemFont(ofSize: 11.0)
        let smallButtonFont = NSFont.systemFont(ofSize: 11.0)
        let rowTitleFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let pillFont = NSFont.systemFont(ofSize: 11.0, weight: .medium)

        for language in CCXLanguage.allCases {
            CCXL10n.withLanguageForTesting(language) {
                // 1. Step 1: Welcome tagline & 3 bento cards.
                XCTAssertLessThanOrEqual(measureWidth(OnboardingCopy.welcomeTagline, font: taglineFont), pageInnerWidth)
                let bentoCards = [
                    (OnboardingCopy.smartSnipTitle, OnboardingCopy.smartSnipDetail),
                    (OnboardingCopy.floatingPinsTitle, OnboardingCopy.floatingPinsDetail),
                    (OnboardingCopy.screenRecordTitle, OnboardingCopy.screenRecordDetail),
                ]
                for (title, detail) in bentoCards {
                    XCTAssertLessThanOrEqual(
                        measureWidth(title, font: bentoTitleFont),
                        bentoTextBudget,
                        "[\(language.rawValue)] Bento title '\(title)' exceeds \(bentoTextBudget)pt"
                    )
                    XCTAssertLessThanOrEqual(
                        measureWidth(detail, font: bentoDetailFont),
                        bentoTextBudget,
                        "[\(language.rawValue)] Bento detail '\(detail)' exceeds \(bentoTextBudget)pt"
                    )
                }

                // 2. Step 2: ScreenRecordingHintStrip (default & stale with 3 buttons).
                let maxVerifyW = max(
                    measureWidth(OnboardingCopy.verifyButton, font: smallButtonFont),
                    measureWidth(OnboardingCopy.checkingButton, font: smallButtonFont)
                )
                let maxResetW = max(
                    measureWidth(PermissionManager.ScreenRecordingCopy.resetButtonTitle, font: smallButtonFont),
                    measureWidth(PermissionManager.ScreenRecordingCopy.resettingButtonTitle, font: smallButtonFont)
                )
                let relaunchW = measureWidth(OnboardingCopy.relaunchButton, font: smallButtonFont)

                let staleTotal = measureWidth(OnboardingCopy.hintText(showReset: true), font: guideHintFont)
                    + maxResetW + maxVerifyW + relaunchW + (18 * 3 + 22)
                XCTAssertLessThanOrEqual(
                    staleTotal,
                    hintStripInnerWidth,
                    "[\(language.rawValue)] Guide stale hint measured \(staleTotal)pt > \(hintStripInnerWidth)pt"
                )

                let defaultTotal = measureWidth(OnboardingCopy.hintText(showReset: false), font: guideHintFont)
                    + maxVerifyW + relaunchW + (18 * 2 + 16)
                XCTAssertLessThanOrEqual(
                    defaultTotal,
                    hintStripInnerWidth,
                    "[\(language.rawValue)] Guide default hint measured \(defaultTotal)pt > \(hintStripInnerWidth)pt"
                )

                // 3. Step 3: ReadyStepView rows.
                let pastePinRowW = 24 + 10
                    + measureWidth(OnboardingCopy.pasteAsPinTitle, font: rowTitleFont) + 10
                    + measureWidth(OnboardingCopy.pasteAsPinPill, font: pillFont) + 18
                XCTAssertLessThanOrEqual(pastePinRowW, readyRowInnerWidth)

                let annotateRowW = 24 + 10
                    + measureWidth(OnboardingCopy.annotateOCRScrollTitle, font: rowTitleFont) + 10
                    + measureWidth(OnboardingCopy.annotateOCRScrollPill, font: pillFont) + 18
                XCTAssertLessThanOrEqual(annotateRowW, readyRowInnerWidth)
            }
        }
    }
}
