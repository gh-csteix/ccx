import AppKit
@testable import CCX
import CCXCore
import Foundation
import os
import XCTest

@MainActor
final class AppReleaseNotesTests: XCTestCase {
    override func tearDown() {
        CCXL10n.setLanguageOverrideForTesting(nil)
        super.tearDown()
    }

    func testBundledReleaseNotesCatalogIsValidAndMatchesCurrentMarketingVersion() throws {
        let catalog = ReleaseNotesCatalog.load(from: .main)
        XCTAssertGreaterThanOrEqual(
            catalog.entries.count,
            27,
            "Bundled ReleaseNotes.json must include full CCX release history back to v0.2.0"
        )

        let issues = ReleaseNotesCatalog.validate(
            catalog,
            expectedCurrentVersion: AppVersion.marketingVersion
        )
        XCTAssertEqual(
            issues,
            [],
            "Bundled ReleaseNotes.json validation failed:\n\(issues.joined(separator: "\n"))"
        )
        XCTAssertEqual(catalog.entries.last?.version, "0.2.0")
    }

    func testReleaseNotesViewModelLazyLoadDefaultExpansionAndUnload() {
        let model = ReleaseNotesViewModel(currentVersion: AppVersion.marketingVersion)
        XCTAssertTrue(model.entries.isEmpty)
        XCTAssertTrue(model.expandedVersions.isEmpty)

        model.load(from: .main)
        XCTAssertFalse(model.entries.isEmpty)
        XCTAssertEqual(model.recentEntries.count, ReleaseNotesViewModel.defaultExpandedCount)
        XCTAssertEqual(model.expandedVersions.count, ReleaseNotesViewModel.defaultExpandedCount)

        for entry in model.recentEntries {
            XCTAssertTrue(model.isExpanded(entry.version))
        }
        if let firstEarlier = model.earlierEntries.first {
            XCTAssertFalse(model.isExpanded(firstEarlier.version))
            model.toggleExpanded(firstEarlier.version)
            XCTAssertTrue(model.isExpanded(firstEarlier.version))
            model.toggleExpanded(firstEarlier.version)
            XCTAssertFalse(model.isExpanded(firstEarlier.version))
        }

        model.unload()
        XCTAssertTrue(model.entries.isEmpty)
        XCTAssertTrue(model.expandedVersions.isEmpty)
    }

    func testEarlierReleaseSummariesFitSingleLineInBothLanguages() {
        let catalog = ReleaseNotesCatalog.load(from: .main)
        let earlier = catalog.entries.dropFirst(ReleaseNotesViewModel.defaultExpandedCount)
        XCTAssertFalse(earlier.isEmpty)

        let summaryFont = NSFont.systemFont(ofSize: 11.0)
        let maxSummaryWidth = ReleaseNotesCopy.cardInnerWidth // 408pt inside 464pt window

        for language in CCXLanguage.allCases {
            CCXL10n.withLanguageForTesting(language) {
                for entry in earlier {
                    let text = entry.summary.localized
                    let width = ceil(NSAttributedString(string: text, attributes: [.font: summaryFont]).size().width)
                    XCTAssertLessThanOrEqual(
                        width,
                        maxSummaryWidth,
                        "[\(language.rawValue)] Release \(entry.version) summary '\(text)' measured \(width)pt > \(maxSummaryWidth)pt"
                    )
                }
            }
        }
    }

    func testToastHUDWeightsCJKReadingDurationAndRecognizesWarningSymbols() {
        XCTAssertTrue(ToastHUD.isWarningSymbol("exclamationmark.triangle"))
        XCTAssertTrue(ToastHUD.isWarningSymbol("mic.slash"))
        XCTAssertTrue(ToastHUD.isWarningSymbol("display.trianglebadge.exclamationmark"))
        XCTAssertFalse(ToastHUD.isWarningSymbol("checkmark.circle.fill"))

        let zhClickThrough = "已开启穿透，可在菜单栏解除" // 13 CJK chars => readingLength 26 => medium (1.75s), not short (1.15s)
        XCTAssertEqual(ToastHUD.effectiveReadingLength(for: zhClickThrough), 26)
        XCTAssertGreaterThan(ToastHUD.holdDuration(for: zhClickThrough, isWarning: false), 1.5)

        let zhMicOff = "系统设置已禁用麦克风，将无麦录制" // 16 CJK chars => readingLength 32 => extended (2.30s)
        XCTAssertGreaterThanOrEqual(ToastHUD.holdDuration(for: zhMicOff, isWarning: false), 2.3)
        XCTAssertGreaterThanOrEqual(ToastHUD.holdDuration(for: "短提示", isWarning: true), 2.3)
    }

    func testDismissibleWindowHandlesCmdQUnlessSuppressed() throws {
        let window = DismissibleWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        var terminateCount = 0
        window.terminateHandler = { terminateCount += 1 }

        let cmdQ = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "q",
            charactersIgnoringModifiers: "q",
            isARepeat: false,
            keyCode: 12
        ))

        XCTAssertTrue(window.performKeyEquivalent(with: cmdQ))
        XCTAssertEqual(terminateCount, 1)

        window.suppressDismissKeyEquivalents = true
        XCTAssertFalse(window.performKeyEquivalent(with: cmdQ))
        XCTAssertEqual(terminateCount, 1)
    }

    func testReleaseNotesRetryActionChecksWhenReleaseNilAndInstallsWhenReleasePresent() async throws {
        final class RetryMockTransport: AppUpdateTransport, @unchecked Sendable {
            enum FetchMode: Sendable {
                case fail
                case succeed(Data)
            }

            private struct State: Sendable {
                var releaseFetchMode: FetchMode = .fail
                var releaseCheckCount = 0
                var installFetchCount = 0
            }

            private let state = OSAllocatedUnfairLock(initialState: State())

            var releaseCheckCount: Int { state.withLock(\.releaseCheckCount) }
            var installFetchCount: Int { state.withLock(\.installFetchCount) }

            func setReleaseFetchMode(_ mode: FetchMode) {
                state.withLock { $0.releaseFetchMode = mode }
            }

            func fetchData(from url: URL, maxBytes: Int, userAgent: String) async throws -> Data {
                if url == AppUpdateURLPolicy.latestReleaseAPIURL {
                    let mode = state.withLock { s -> FetchMode in
                        s.releaseCheckCount += 1
                        return s.releaseFetchMode
                    }
                    switch mode {
                    case .fail:
                        throw AppUpdateError.networkUnavailable
                    case .succeed(let data):
                        return data
                    }
                }
                state.withLock { $0.installFetchCount += 1 }
                throw AppUpdateError.networkUnavailable
            }

            func downloadFile(
                from url: URL,
                to destinationURL: URL,
                maxBytes: Int64,
                userAgent: String,
                onProgress: @escaping @Sendable (Double) -> Void
            ) async throws {
                throw AppUpdateError.networkUnavailable
            }
        }

        func makeReleaseJSON(version: String) throws -> Data {
            let payload: [String: Any] = [
                "tag_name": "v\(version)",
                "html_url": "https://github.com/gh-csteix/ccx/releases/tag/v\(version)",
                "draft": false,
                "prerelease": false,
                "body": "Test release",
                "published_at": "2026-12-01T00:00:00Z",
                "assets": [
                    [
                        "name": "CCX-\(version)-macOS-universal.zip",
                        "browser_download_url": "https://github.com/gh-csteix/ccx/releases/download/v\(version)/CCX-\(version)-macOS-universal.zip",
                        "size": 1024,
                    ],
                    [
                        "name": "SHA256SUMS.txt",
                        "browser_download_url": "https://github.com/gh-csteix/ccx/releases/download/v\(version)/SHA256SUMS.txt",
                        "size": 128,
                    ],
                ],
            ]
            return try JSONSerialization.data(withJSONObject: payload, options: [])
        }

        func waitUntil(timeout: Duration = .seconds(2), _ predicate: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return predicate()
        }

        let suiteName = "com.lizhichaox.ccx.tests.release-notes-retry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(AppUpdateMode.manual.rawValue, forKey: AppUpdateManager.updateModeKey)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let transport = RetryMockTransport()
        let tempAppURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("CCX-RetryTest-\(UUID().uuidString).app", isDirectory: true)
        var blockedCount = 0
        var allowTerminate = true

        let updateManager = AppUpdateManager(
            userDefaults: defaults,
            currentVersion: AppSemanticVersion(major: 0, minor: 13, patch: 7),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: tempAppURL,
            transport: transport,
            installEligibilityProvider: { .canInstallInPlace(targetAppURL: $0) },
            canTerminateNow: { allowTerminate },
            onBlockedByActiveSession: { blockedCount += 1 }
        )

        // 1. Check failure (`release == nil`): Retry must trigger `checkForUpdates(userInitiated: true)`.
        updateManager.checkForUpdates(userInitiated: true)
        let reachedCheckFailure = await waitUntil {
            if case .failed(_, let release) = updateManager.state { return release == nil }
            return false
        }
        XCTAssertTrue(reachedCheckFailure)
        XCTAssertEqual(transport.releaseCheckCount, 1)

        transport.setReleaseFetchMode(.succeed(try makeReleaseJSON(version: "0.14.0")))
        ReleaseNotesView.retryFailedUpdate(release: nil, using: updateManager)

        let reachedAvailable = await waitUntil {
            if case .available(let release) = updateManager.state {
                return release.version == AppSemanticVersion(major: 0, minor: 14, patch: 0)
            }
            return false
        }
        XCTAssertTrue(reachedAvailable, "Retrying a failed check (`release == nil`) must re-check for updates")
        XCTAssertEqual(transport.releaseCheckCount, 2)
        XCTAssertEqual(transport.installFetchCount, 0)

        // 2. Download/install failure (`release != nil`): Retry must invoke `installAvailableUpdate()` instead of re-checking.
        guard case .available(let discoveredRelease) = updateManager.state else {
            return XCTFail("Expected available release after successful retry")
        }
        updateManager.installAvailableUpdate()
        let reachedInstallFailure = await waitUntil {
            if case .failed(_, let release) = updateManager.state { return release == discoveredRelease }
            return false
        }
        XCTAssertTrue(reachedInstallFailure)
        XCTAssertEqual(transport.installFetchCount, 1)
        XCTAssertEqual(transport.releaseCheckCount, 2)

        allowTerminate = false
        ReleaseNotesView.retryFailedUpdate(release: discoveredRelease, using: updateManager)
        XCTAssertEqual(blockedCount, 1, "Retrying a failed install (`release != nil`) must call installAvailableUpdate()")
        XCTAssertEqual(transport.releaseCheckCount, 2, "Retrying with a known release must not trigger a fresh release check")
    }
}
