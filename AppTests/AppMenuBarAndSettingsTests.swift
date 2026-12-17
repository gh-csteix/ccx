import AppKit
@testable import CCX
@testable import CCXCore
import CCXPin
import CoreGraphics
import Foundation
import os
import XCTest

@MainActor
final class AppMenuBarAndSettingsTests: XCTestCase {
    override func tearDown() {
        CCXL10n.setLanguageOverrideForTesting(nil)
        super.tearDown()
    }

    private func makeSyntheticImage(gray: CGFloat = 0.4) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw XCTSkip("Could not allocate CGContext for synthetic test image")
        }
        context.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return try XCTUnwrap(context.makeImage())
    }

    func testMenuBarCopyExpiredOrEvictedHistoryEntryShowsUnavailableFeedback() throws {
        let suiteName = "com.lizhichaox.ccx.tests.menubar-copy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pasteboard = InMemoryClipboardPasteboard()
        let store = ClipboardStore(pasteboard: pasteboard, userDefaults: defaults)
        let delegate = AppDelegate(clipboardStore: store)
        defer { delegate.toast.hide() }

        // Record a synthetic snip, then evict it so the menu entry is stale.
        let image = try makeSyntheticImage()
        let staleEntry = try XCTUnwrap(store.recordSnip(image: image, scale: 1, screenRect: .zero))
        store.clearHistory()
        XCTAssertTrue(store.history.isEmpty)

        let changeCountBefore = pasteboard.changeCount

        // Show a progress toast first: `menuBarRequestedCopyHistoryEntry` must not return silently;
        // it must flow through `showCopyIssue(.unavailable)`, replacing the progress toast.
        delegate.toast.showProgress("Pending")
        XCTAssertTrue(delegate.toast.isShowingProgressForTesting)

        delegate.menuBarRequestedCopyHistoryEntry(staleEntry)
        XCTAssertFalse(
            delegate.toast.isShowingProgressForTesting,
            "Copying an evicted/expired history entry must present `.unavailable` feedback via showCopyIssue"
        )
        XCTAssertEqual(pasteboard.changeCount, changeCountBefore)
        XCTAssertEqual(delegate.copyHistoryEntryFromMenuBar(staleEntry), .unavailable)

        // A live history entry still copies cleanly and updates the pasteboard.
        let freshEntry = try XCTUnwrap(store.recordSnip(image: try makeSyntheticImage(gray: 0.7), scale: 1, screenRect: .zero))
        let countBeforeFreshCopy = pasteboard.changeCount
        XCTAssertEqual(delegate.copyHistoryEntryFromMenuBar(freshEntry), .copied)
        XCTAssertGreaterThan(pasteboard.changeCount, countBeforeFreshCopy)
    }

    func testMenuBarShowPanelPrunesDue24hHistoryBeforeSyncWithoutScanningWhenNotDue() throws {
        let suiteName = "com.lizhichaox.ccx.tests.menubar-prune.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pasteboard = InMemoryClipboardPasteboard()
        let store = ClipboardStore(pasteboard: pasteboard, userDefaults: defaults)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = OSAllocatedUnfairLock(initialState: start)
        store.nowProvider = { clock.withLock { $0 } }
        store.retentionPolicy = .clearAfter24Hours

        var pruneCallbackCount = 0
        store.onExpiredEntriesPruned = { pruneCallbackCount += 1 }

        let pinManager = PinManager(clipboardStore: store)
        let updateManager = AppUpdateManager(userDefaults: defaults)
        let controller = MenuBarController(
            pinManager: pinManager,
            clipboardStore: store,
            updateManager: updateManager
        )
        store.onHistoryChanged = { [weak controller] in
            controller?.handleHistoryChanged()
        }
        defer {
            controller.hidePanel()
            NSStatusBar.system.removeStatusItem(controller.statusItem)
        }

        // 1. Add an entry that is NOT yet due: opening the popover must show it and skip pruning scans.
        let expiredEntry = try XCTUnwrap(store.recordSnip(image: try makeSyntheticImage(gray: 0.2), scale: 1, screenRect: .zero))
        clock.withLock { $0 = start.addingTimeInterval(3_600) }
        let keptEntry = try XCTUnwrap(store.recordSnip(image: try makeSyntheticImage(gray: 0.8), scale: 1, screenRect: .zero))

        var visibleHistoryCounts: [Int] = []
        controller.onPanelVisibilityChanged = { visible in
            if visible {
                visibleHistoryCounts.append(controller.recentSnipsForTesting.count)
            }
        }

        controller.showPanel()
        XCTAssertEqual(pruneCallbackCount, 0, "Opening the menu before expiry must not trigger recording-folder scans")
        XCTAssertEqual(controller.recentSnipsForTesting.map(\.id), [keptEntry.id, expiredEntry.id])
        XCTAssertEqual(visibleHistoryCounts, [2])
        controller.hidePanel()

        // 2. Advance past 24h for `expiredEntry` only: `showPanel()` must prune BEFORE `syncModel()`,
        // so the popover never displays `expiredEntry` even for a single frame.
        clock.withLock { $0 = start.addingTimeInterval(ClipboardStore.retention24HoursInterval + 5) }
        XCTAssertEqual(store.history.count, 2, "Precondition: expired entry is still in history until due prune runs")

        controller.showPanel()
        XCTAssertEqual(pruneCallbackCount, 1)
        XCTAssertEqual(store.history.map(\.id), [keptEntry.id])
        XCTAssertEqual(
            controller.recentSnipsForTesting.map(\.id),
            [keptEntry.id],
            "Expired 24h snips must be pruned before syncModel() renders the popover"
        )
        XCTAssertEqual(visibleHistoryCounts, [2, 1])
    }

    func testSettingsModalFallbackAlertUsesAllSpacesAndFullScreenAuxiliaryWithoutMoveToActiveSpace() {
        let alert = NSAlert()
        alert.messageText = "Confirm"
        alert.window.collectionBehavior = [.moveToActiveSpace]

        SettingsWindowController.configureModalFallbackAlert(alert)

        XCTAssertTrue(alert.window.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(alert.window.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertFalse(
            alert.window.collectionBehavior.contains(.moveToActiveSpace),
            "AppKit forbids combining .canJoinAllSpaces with .moveToActiveSpace"
        )
    }

    func testBundledResourceLocalizationSwitchesLiveAndCachesLanguageBundles() throws {
        CCXL10n.withLanguageForTesting(.en) {
            XCTAssertEqual(CCXL10n.resource("Offline", table: "Privacy"), "Offline")
            XCTAssertEqual(CCXL10n.resource("Original screenshot unavailable", table: "Clipboard"), "Original screenshot unavailable")
        }

        CCXL10n.withLanguageForTesting(.zhHans) {
            XCTAssertEqual(CCXL10n.resource("Offline", table: "Privacy"), "离线")
            XCTAssertEqual(CCXL10n.resource("Original screenshot unavailable", table: "Clipboard"), "截屏原图已不可用")
        }

        CCXL10n.withLanguageForTesting(.en) {
            XCTAssertEqual(CCXL10n.resource("Offline", table: "Privacy"), "Offline")
        }

        let enBundle = try XCTUnwrap(CCXL10n.cachedMainBundleForTesting(for: .en))
        let zhBundle = try XCTUnwrap(CCXL10n.cachedMainBundleForTesting(for: .zhHans))
        XCTAssertTrue(enBundle === CCXL10n.cachedMainBundleForTesting(for: .en))
        XCTAssertTrue(zhBundle === CCXL10n.cachedMainBundleForTesting(for: .zhHans))
        XCTAssertFalse(enBundle === zhBundle)
    }
}
