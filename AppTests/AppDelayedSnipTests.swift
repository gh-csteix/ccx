import AppKit
@testable import CCX
import CCXCore
import Foundation
import XCTest

@MainActor
final class AppDelayedSnipTests: XCTestCase {
    override func tearDown() {
        CCXL10n.setLanguageOverrideForTesting(nil)
        super.tearDown()
    }

    private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "com.lizhichaox.ccx.tests.delayed-snip.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 2.0,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() && Date() < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    func testFastCountdownEmitsTicksHidesNonActivatingHUDBeforeReady() async throws {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = DelayedSnipController(
            userDefaults: defaults,
            tickNanoseconds: 20_000_000,
            postHideDelayNanoseconds: 10_000_000
        )
        defer { controller.cancel(notify: false) }

        XCTAssertEqual(controller.defaultDuration, .threeSeconds)
        XCTAssertNil(controller.remainingSeconds)
        XCTAssertFalse(controller.isCountingDown)
        XCTAssertNil(controller.hudPanelForTesting, "HUD panel should be created lazily when countdown starts")

        var emittedStates: [Int?] = []
        var readyCount = 0
        var cancelledCount = 0
        var hudVisibleWhenCleared: Bool?
        var hudVisibleWhenReady: Bool?
        var remainingWhenReady: Int?

        controller.onStateChanged = { [weak controller] remaining in
            emittedStates.append(remaining)
            if remaining == nil {
                hudVisibleWhenCleared = controller?.hudPanelForTesting?.isVisible
            }
        }
        controller.onReadyToSnip = { [weak controller] in
            readyCount += 1
            hudVisibleWhenReady = controller?.hudPanelForTesting?.isVisible
            remainingWhenReady = controller?.remainingSeconds
        }
        controller.onCancelled = {
            cancelledCount += 1
        }

        controller.start()

        XCTAssertTrue(controller.isCountingDown)
        XCTAssertEqual(controller.remainingSeconds, 3)

        let panel = try XCTUnwrap(controller.hudPanelForTesting)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertEqual(panel.sharingType, .none)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))

        let reachedReady = await waitUntil { readyCount == 1 }
        XCTAssertTrue(reachedReady, "Countdown should invoke onReadyToSnip after final tick")

        try? await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(emittedStates, [3, 2, 1, nil])
        XCTAssertEqual(readyCount, 1)
        XCTAssertEqual(cancelledCount, 0)
        XCTAssertEqual(hudVisibleWhenCleared, false)
        XCTAssertEqual(hudVisibleWhenReady, false)
        XCTAssertNil(remainingWhenReady)
        XCTAssertFalse(controller.isCountingDown)
        XCTAssertNil(controller.remainingSeconds)
        XCTAssertFalse(panel.isVisible)
    }

    func testCancelStopsCountdownCleanlyWithoutFiringReady() async {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = DelayedSnipController(
            userDefaults: defaults,
            tickNanoseconds: 100_000_000,
            postHideDelayNanoseconds: 10_000_000
        )
        defer { controller.cancel(notify: false) }

        var emittedStates: [Int?] = []
        var readyCount = 0
        var cancelledCount = 0

        controller.onStateChanged = { emittedStates.append($0) }
        controller.onReadyToSnip = { readyCount += 1 }
        controller.onCancelled = { cancelledCount += 1 }

        controller.start(duration: .fiveSeconds)
        XCTAssertTrue(controller.isCountingDown)
        XCTAssertEqual(controller.remainingSeconds, 5)
        XCTAssertEqual(emittedStates, [5])

        controller.cancel(notify: true)
        XCTAssertFalse(controller.isCountingDown)
        XCTAssertNil(controller.remainingSeconds)
        XCTAssertEqual(controller.hudPanelForTesting?.isVisible, false)
        XCTAssertEqual(cancelledCount, 1)
        XCTAssertEqual(emittedStates, [5, nil])

        try? await Task.sleep(for: .milliseconds(180))

        XCTAssertEqual(readyCount, 0)
        XCTAssertEqual(cancelledCount, 1)
        XCTAssertEqual(emittedStates, [5, nil])

        controller.start(duration: .threeSeconds)
        XCTAssertTrue(controller.isCountingDown)
        controller.cancel(notify: false)
        XCTAssertFalse(controller.isCountingDown)
        XCTAssertNil(controller.remainingSeconds)
        XCTAssertEqual(controller.hudPanelForTesting?.isVisible, false)
        XCTAssertEqual(cancelledCount, 1, "cancel(notify: false) must not invoke onCancelled")
    }

    func testTriggerNowSkipsRemainingTicksHidesHUDFirstAndFiresReadyOnce() async {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = DelayedSnipController(
            userDefaults: defaults,
            tickNanoseconds: 120_000_000,
            postHideDelayNanoseconds: 15_000_000
        )
        defer { controller.cancel(notify: false) }

        var emittedStates: [Int?] = []
        var readyCount = 0
        var cancelledCount = 0
        var hudVisibleWhenReady: Bool?

        controller.onStateChanged = { emittedStates.append($0) }
        controller.onReadyToSnip = { [weak controller] in
            readyCount += 1
            hudVisibleWhenReady = controller?.hudPanelForTesting?.isVisible
        }
        controller.onCancelled = { cancelledCount += 1 }

        controller.start(duration: .tenSeconds)
        XCTAssertTrue(controller.isCountingDown)
        XCTAssertEqual(controller.remainingSeconds, 10)

        controller.triggerNow()
        XCTAssertFalse(controller.isCountingDown)
        XCTAssertNil(controller.remainingSeconds)
        XCTAssertEqual(controller.hudPanelForTesting?.isVisible, false)
        XCTAssertEqual(emittedStates, [10, nil])
        XCTAssertEqual(readyCount, 0, "triggerNow should wait postHideDelayNanoseconds before firing onReadyToSnip")

        // A second immediate triggerNow must be ignored so onReadyToSnip fires exactly once.
        controller.triggerNow()

        let reachedReady = await waitUntil { readyCount == 1 }
        XCTAssertTrue(reachedReady)

        try? await Task.sleep(for: .milliseconds(160))

        XCTAssertEqual(readyCount, 1)
        XCTAssertEqual(hudVisibleWhenReady, false)
        XCTAssertEqual(cancelledCount, 0)
        XCTAssertEqual(emittedStates, [10, nil])
    }

    func testDefaultDurationPersistsAcrossInstancesAndStartRemembersOverride() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = DelayedSnipController(
            userDefaults: defaults,
            tickNanoseconds: 100_000_000,
            postHideDelayNanoseconds: 10_000_000
        )
        XCTAssertEqual(first.defaultDuration, .threeSeconds)

        first.setDefaultDuration(.tenSeconds)
        XCTAssertEqual(first.defaultDuration, .tenSeconds)
        XCTAssertEqual(DelayedSnipDuration.load(from: defaults), .tenSeconds)

        let second = DelayedSnipController(
            userDefaults: defaults,
            tickNanoseconds: 100_000_000,
            postHideDelayNanoseconds: 10_000_000
        )
        XCTAssertEqual(second.defaultDuration, .tenSeconds)

        second.start(duration: .fiveSeconds)
        XCTAssertEqual(second.defaultDuration, .fiveSeconds)
        XCTAssertEqual(second.remainingSeconds, 5)
        second.cancel(notify: false)

        let third = DelayedSnipController(
            userDefaults: defaults,
            tickNanoseconds: 100_000_000,
            postHideDelayNanoseconds: 10_000_000
        )
        XCTAssertEqual(third.defaultDuration, .fiveSeconds)

        third.start(duration: nil)
        XCTAssertEqual(third.remainingSeconds, 5)
        third.cancel(notify: false)
    }

    func testDeinitCancelsActiveCountdownWithoutFiringReady() async {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var readyCount = 0
        var controller: DelayedSnipController? = DelayedSnipController(
            userDefaults: defaults,
            tickNanoseconds: 20_000_000,
            postHideDelayNanoseconds: 10_000_000
        )
        controller?.onReadyToSnip = { readyCount += 1 }
        controller?.start(duration: .threeSeconds)
        controller = nil

        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(readyCount, 0)
    }

    func testRefreshLocalizationHandlesIdleAndActiveStates() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = DelayedSnipController(
            userDefaults: defaults,
            tickNanoseconds: 100_000_000,
            postHideDelayNanoseconds: 10_000_000
        )
        defer { controller.cancel(notify: false) }

        controller.refreshLocalization()
        XCTAssertNil(controller.hudPanelForTesting, "Refreshing localization while idle should not allocate the HUD")

        controller.start(duration: .fiveSeconds)
        for language in CCXLanguage.allCases {
            CCXL10n.withLanguageForTesting(language) {
                controller.refreshLocalization()
                XCTAssertTrue(controller.isCountingDown)
                XCTAssertEqual(controller.remainingSeconds, 5)
            }
        }
    }

    func testInitialSelectionPreservedForToolbarTriggeredDelayedRecapture() async {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = DelayedSnipController(
            userDefaults: defaults,
            tickNanoseconds: 15_000_000,
            postHideDelayNanoseconds: 10_000_000
        )
        defer { controller.cancel(notify: false) }

        let region = (displayID: CGDirectDisplayID(42), localRect: CGRect(x: 120, y: 80, width: 480, height: 320))
        var consumedSelection: (displayID: CGDirectDisplayID, localRect: CGRect)?
        var readyCount = 0
        controller.onReadyToSnip = {
            readyCount += 1
            consumedSelection = controller.consumePendingInitialSelection()
        }

        controller.start(duration: .threeSeconds, initialSelection: region)
        XCTAssertEqual(controller.pendingInitialSelection?.displayID, region.displayID)
        XCTAssertEqual(controller.pendingInitialSelection?.localRect, region.localRect)

        let reachedReady = await waitUntil { readyCount == 1 }
        XCTAssertTrue(reachedReady, "The delayed capture should fire exactly once")
        XCTAssertEqual(consumedSelection?.displayID, region.displayID)
        XCTAssertEqual(consumedSelection?.localRect, region.localRect)
        XCTAssertNil(controller.consumePendingInitialSelection(), "Consuming pending selection must clear it")

        // Cancelling a countdown must also clear any pending initial selection.
        controller.start(duration: .fiveSeconds, initialSelection: region)
        XCTAssertNotNil(controller.pendingInitialSelection)
        controller.cancel(notify: false)
        XCTAssertNil(controller.pendingInitialSelection)
    }

    func testStartWithNilDurationReloadsExternalUserDefaultsChange() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = DelayedSnipController(
            userDefaults: defaults,
            tickNanoseconds: 100_000_000,
            postHideDelayNanoseconds: 10_000_000
        )
        defer { controller.cancel(notify: false) }

        XCTAssertEqual(controller.defaultDuration, .threeSeconds)
        // Simulate Smart Snip toolbar cycling duration directly into UserDefaults.
        DelayedSnipDuration.tenSeconds.save(to: defaults)
        controller.start(duration: nil)
        XCTAssertEqual(controller.defaultDuration, .tenSeconds)
        XCTAssertEqual(controller.remainingSeconds, 10)
    }
}
