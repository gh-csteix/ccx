import AppKit
@testable import CCX
import CCXCore
import CCXRecord
import Foundation
import XCTest

@MainActor
final class AppTerminationAndArbiterTests: XCTestCase {
    private final class DummyConsumer {}

    func testCaptureEntryAndPresentationYieldToModalDialog() {
        let delegate = AppDelegate(clipboardStore: ClipboardStore(pasteboard: InMemoryClipboardPasteboard()))
        let alert = NSAlert()
        alert.messageText = "Pending confirmation"
        let session = NSApp.beginModalSession(for: alert.window)
        defer {
            NSApp.endModalSession(session)
            alert.window.orderOut(nil)
        }
        XCTAssertTrue(NSApp.modalWindow === alert.window)
        XCTAssertFalse(delegate.prepareForCaptureSession())
        XCTAssertFalse(delegate.snipCoordinator.canPresentOverlay())
        XCTAssertFalse(delegate.snipCoordinator.isSessionActive)
    }

    // MARK: - Termination & Relaunch Policy Tests

    func testTerminationDecisionAllowsIdleAndNonBlockingActivities() {
        let arbiter = ActivityArbiter()
        XCTAssertEqual(
            AppDelegate.evaluateTerminationDecision(
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false,
                recordingPhase: nil
            ),
            .allowNow
        )

        let snip = arbiter.begin(.snipSession)
        let ocr = arbiter.begin(.ocrTask)
        arbiter.setCondition(.pin, active: true)
        arbiter.setCondition(.menuBarPopover, active: true)
        arbiter.setCondition(.settingsWindow, active: true)
        arbiter.setCondition(.onboardingWindow, active: true)
        arbiter.setCondition(.releaseNotesWindow, active: true)

        XCTAssertFalse(arbiter.canInstallSilentlyNow)
        XCTAssertTrue(arbiter.canTerminateNow)
        XCTAssertEqual(
            AppDelegate.evaluateTerminationDecision(
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false,
                recordingPhase: .ready
            ),
            .allowNow
        )
        XCTAssertEqual(
            AppDelegate.evaluateTerminationDecision(
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false,
                recordingPhase: .countdown(remaining: 2)
            ),
            .allowNow
        )

        snip.end()
        ocr.end()
    }

    func testDelayedSnipCountdownBlocksSilentInstallWithoutBlockingTermination() {
        let arbiter = ActivityArbiter()
        XCTAssertTrue(arbiter.canInstallSilentlyNow)
        XCTAssertTrue(arbiter.canTerminateNow)

        arbiter.setCondition(.delayedSnipCountdown, active: true)
        XCTAssertTrue(arbiter.isActive(.delayedSnipCountdown))
        XCTAssertFalse(arbiter.canInstallSilentlyNow)
        XCTAssertTrue(arbiter.canTerminateNow)
        XCTAssertFalse(
            AppDelegate.hasNonRecordingTerminationBlocker(
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false
            )
        )
        XCTAssertEqual(
            AppDelegate.evaluateTerminationDecision(
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false,
                recordingPhase: nil
            ),
            .allowNow
        )

        arbiter.setCondition(.delayedSnipCountdown, active: false)
        XCTAssertFalse(arbiter.isActive(.delayedSnipCountdown))
        XCTAssertTrue(arbiter.canInstallSilentlyNow)
        XCTAssertTrue(arbiter.canTerminateNow)
    }

    func testTerminationDecisionBlocksForSaveExportScrollAndFinalizing() {
        let arbiter = ActivityArbiter()

        XCTAssertEqual(
            AppDelegate.evaluateTerminationDecision(
                activityArbiter: arbiter,
                isPresentingSavePanel: true,
                hasPendingRecordingSaves: false,
                recordingPhase: nil
            ),
            .blockWithToast
        )

        XCTAssertEqual(
            AppDelegate.evaluateTerminationDecision(
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: true,
                recordingPhase: nil
            ),
            .blockWithToast
        )

        XCTAssertEqual(
            AppDelegate.evaluateTerminationDecision(
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false,
                recordingPhase: .finalizing
            ),
            .blockWithToast
        )

        for blockingKind: ActivityKind in [.savePanel, .backgroundExport, .scrollCapture] {
            let token = arbiter.begin(blockingKind)
            XCTAssertEqual(
                AppDelegate.evaluateTerminationDecision(
                    activityArbiter: arbiter,
                    isPresentingSavePanel: false,
                    hasPendingRecordingSaves: false,
                    recordingPhase: .recording
                ),
                .blockWithToast,
                "\(blockingKind) must take precedence and block termination immediately"
            )
            XCTAssertTrue(
                AppDelegate.hasNonRecordingTerminationBlocker(
                    activityArbiter: arbiter,
                    isPresentingSavePanel: false,
                    hasPendingRecordingSaves: false
                )
            )
            token.end()
        }
    }

    func testTerminationDecisionPromptsForActivePausedAndCompletedRecordings() {
        let arbiter = ActivityArbiter()
        let recToken = arbiter.begin(.recordingSession)
        defer { recToken.end() }

        XCTAssertFalse(
            AppDelegate.hasNonRecordingTerminationBlocker(
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false
            )
        )

        XCTAssertEqual(
            AppDelegate.evaluateTerminationDecision(
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false,
                recordingPhase: .recording
            ),
            .promptActiveRecording
        )

        XCTAssertEqual(
            AppDelegate.evaluateTerminationDecision(
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false,
                recordingPhase: .paused
            ),
            .promptActiveRecording
        )

        let result = RecordingResult(
            fileURL: URL(fileURLWithPath: "/tmp/sample.mp4"),
            format: .mp4,
            duration: 4.5,
            fileSizeBytes: 1_024,
            pixelSize: CGSize(width: 640, height: 480),
            screenRect: CGRect(x: 0, y: 0, width: 320, height: 240)
        )
        XCTAssertEqual(
            AppDelegate.evaluateTerminationDecision(
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false,
                recordingPhase: .completed(result)
            ),
            .promptUnsavedRecording
        )
    }

    func testRelaunchGuardAndBundleValidation() throws {
        let arbiter = ActivityArbiter()
        XCTAssertEqual(
            AppDelegate.evaluateRelaunchGuard(
                validatedBundlePath: nil,
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false
            ),
            .missingValidBundle
        )

        XCTAssertEqual(
            AppDelegate.evaluateRelaunchGuard(
                validatedBundlePath: "/Applications/CCX.app",
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false
            ),
            .allowed
        )

        XCTAssertEqual(
            AppDelegate.evaluateRelaunchGuard(
                validatedBundlePath: "/Applications/CCX.app",
                activityArbiter: arbiter,
                isPresentingSavePanel: true,
                hasPendingRecordingSaves: false
            ),
            .blockedByActiveWork
        )

        XCTAssertEqual(
            AppDelegate.evaluateRelaunchGuard(
                validatedBundlePath: "/Applications/CCX.app",
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: true
            ),
            .blockedByActiveWork
        )

        let exportToken = arbiter.begin(.backgroundExport)
        XCTAssertEqual(
            AppDelegate.evaluateRelaunchGuard(
                validatedBundlePath: "/Applications/CCX.app",
                activityArbiter: arbiter,
                isPresentingSavePanel: false,
                hasPendingRecordingSaves: false
            ),
            .blockedByActiveWork
        )
        exportToken.end()

        // Validate real vs symlinked/non-.app paths in AppRelauncher.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CCXRelauncherTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let realApp = tempDir.appendingPathComponent("Fake.app", isDirectory: true)
        try FileManager.default.createDirectory(at: realApp, withIntermediateDirectories: true)
        XCTAssertEqual(AppRelauncher.validatedBundlePath(for: realApp, pid: 1234), realApp.path)
        XCTAssertNil(AppRelauncher.validatedBundlePath(for: realApp, pid: 1))
        XCTAssertNil(AppRelauncher.validatedBundlePath(for: realApp, pid: 0))

        let symlinkApp = tempDir.appendingPathComponent("Linked.app", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkApp, withDestinationURL: realApp)
        XCTAssertNil(AppRelauncher.validatedBundlePath(for: symlinkApp, pid: 1234))

        let regularFileApp = tempDir.appendingPathComponent("File.app", isDirectory: false)
        try Data("not a bundle".utf8).write(to: regularFileApp)
        XCTAssertNil(AppRelauncher.validatedBundlePath(for: regularFileApp, pid: 1234))

        let nonAppDir = tempDir.appendingPathComponent("PlainDir", isDirectory: true)
        try FileManager.default.createDirectory(at: nonAppDir, withIntermediateDirectories: true)
        XCTAssertNil(AppRelauncher.validatedBundlePath(for: nonAppDir, pid: 1234))
    }

    func testAppRelauncherSanitizesHelperProcessEnvironmentAndArguments() {
        let bundlePath = "/Applications/CCX.app"
        let process = AppRelauncher.makeRelaunchProcess(bundlePath: bundlePath, pid: 4242)

        XCTAssertEqual(process.executableURL, URL(fileURLWithPath: "/bin/sh"))
        XCTAssertEqual(
            process.environment,
            [
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "LC_ALL": "C",
            ]
        )
        XCTAssertNil(process.environment?["DYLD_INSERT_LIBRARIES"])
        XCTAssertNil(process.environment?["ENV"])
        XCTAssertNil(process.environment?["BASH_ENV"])
        XCTAssertNil(process.environment?["HOME"])

        let args = process.arguments ?? []
        XCTAssertEqual(args.count, 5)
        XCTAssertEqual(args[0], "-c")
        XCTAssertFalse(args[1].contains(bundlePath), "Bundle path must be passed as positional arg $2, not interpolated")
        XCTAssertEqual(args[2], "ccx-relaunch")
        XCTAssertEqual(args[3], "4242")
        XCTAssertEqual(args[4], bundlePath)
    }

    // MARK: - PermissionStatusModel Refcounting & Task Cancellation

    func testPermissionStatusModelRefcountingAndCancelsAllFourAsyncTasksOnLastConsumerStop() async {
        var openedScreenSettingsCount = 0
        var openedAccessibilitySettingsCount = 0
        var verifyStarted = false
        var verifyCancelledCount = 0
        var resetStarted = false
        var resetCancelledCount = 0
        var allowScreenStarted = false
        var allowScreenCancelledCount = 0
        var resetCompletionCalled = false

        func waitUntil(_ condition: @MainActor () -> Bool) async {
            let deadline = Date().addingTimeInterval(2.0)
            while !condition() && Date() < deadline {
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        let makeSlowVerifyModel: () -> PermissionStatusModel = {
            PermissionStatusModel(
                statusProvider: { CCXPermissionStatus(screenRecording: false, accessibility: false, microphone: false) },
                verifyScreenRecordingLiveHandler: {
                    verifyStarted = true
                    do {
                        try await Task.sleep(for: .seconds(5))
                        return false
                    } catch {
                        verifyCancelledCount += 1
                        return false
                    }
                },
                resetTCCPermissionHandler: { _ in
                    resetStarted = true
                    do {
                        try await Task.sleep(for: .seconds(5))
                        return true
                    } catch {
                        resetCancelledCount += 1
                        return false
                    }
                },
                requestScreenRecordingHandler: {},
                requestAccessibilityHandler: { _ in },
                openScreenRecordingSettingsHandler: { openedScreenSettingsCount += 1 },
                openAccessibilitySettingsHandler: { openedAccessibilitySettingsCount += 1 },
                openMicrophoneSettingsHandler: {},
                pollInterval: .seconds(5),
                settingsOpenDelay: .milliseconds(80)
            )
        }

        // Scenario 1: shared refcounting + verifyScreenRecordingLive + allowAccessibility cancellation.
        let model = makeSlowVerifyModel()
        let consumerA = DummyConsumer()
        let consumerB = DummyConsumer()

        model.startPolling(for: consumerA)
        model.startPolling(for: consumerB)
        XCTAssertEqual(model.activePollingConsumerCount, 2)
        XCTAssertTrue(model.hasActivePollTask)
        XCTAssertTrue(model.hasActiveObserver)

        model.verifyScreenRecordingLive()
        model.allowAccessibility()
        XCTAssertTrue(model.isCheckingScreenRecording)
        XCTAssertTrue(model.hasActiveActionTasks)
        await waitUntil { verifyStarted }

        // Stopping first consumer must keep polling and tasks alive.
        model.stopPolling(for: consumerA)
        XCTAssertEqual(model.activePollingConsumerCount, 1)
        XCTAssertTrue(model.hasActivePollTask)
        XCTAssertTrue(model.hasActiveObserver)
        XCTAssertTrue(model.hasActiveActionTasks)

        // Stopping last consumer cancels poll task, observer, and in-flight action tasks.
        model.stopPolling(for: consumerB)
        XCTAssertEqual(model.activePollingConsumerCount, 0)
        XCTAssertFalse(model.hasActivePollTask)
        XCTAssertFalse(model.hasActiveObserver)
        XCTAssertFalse(model.hasActiveActionTasks)
        XCTAssertFalse(model.isCheckingScreenRecording)

        await waitUntil { verifyCancelledCount == 1 }
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(verifyCancelledCount, 1)
        XCTAssertEqual(openedAccessibilitySettingsCount, 0)

        // Scenario 2: resetAndReopenScreenRecording cancellation on last consumer stop.
        let resetModel = makeSlowVerifyModel()
        let consumerC = DummyConsumer()
        resetModel.startPolling(for: consumerC)
        resetModel.resetAndReopenScreenRecording { _ in
            resetCompletionCalled = true
        }
        XCTAssertTrue(resetModel.isResettingScreenRecording)
        XCTAssertTrue(resetModel.hasActiveActionTasks)
        await waitUntil { resetStarted }

        resetModel.stopPolling(for: consumerC)
        XCTAssertFalse(resetModel.isResettingScreenRecording)
        XCTAssertFalse(resetModel.hasActiveActionTasks)
        await waitUntil { resetCancelledCount == 1 }
        XCTAssertEqual(resetCancelledCount, 1)
        XCTAssertFalse(resetCompletionCalled)
        XCTAssertEqual(openedScreenSettingsCount, 0)

        // Scenario 3: allowScreenRecording cancellation on deinit via TeardownBag.
        var ephemeralModel: PermissionStatusModel? = PermissionStatusModel(
            statusProvider: { CCXPermissionStatus(screenRecording: false, accessibility: false, microphone: false) },
            verifyScreenRecordingLiveHandler: {
                allowScreenStarted = true
                do {
                    try await Task.sleep(for: .seconds(5))
                    return false
                } catch {
                    allowScreenCancelledCount += 1
                    return false
                }
            },
            requestScreenRecordingHandler: {},
            requestAccessibilityHandler: { _ in },
            openScreenRecordingSettingsHandler: { openedScreenSettingsCount += 1 },
            openAccessibilitySettingsHandler: { openedAccessibilitySettingsCount += 1 },
            openMicrophoneSettingsHandler: {},
            pollInterval: .seconds(5),
            settingsOpenDelay: .milliseconds(80)
        )
        ephemeralModel?.startPolling()
        ephemeralModel?.allowScreenRecording()
        XCTAssertTrue(ephemeralModel?.hasActiveActionTasks == true)
        await waitUntil { allowScreenStarted }
        ephemeralModel = nil

        await waitUntil { allowScreenCancelledCount == 1 }
        XCTAssertEqual(allowScreenCancelledCount, 1)
        XCTAssertEqual(openedScreenSettingsCount, 0)
    }

    func testPendingScreenRecordingRelaunchFlagConsumesOnce() {
        let suiteName = "com.lizhichaox.ccx.tests.relaunch-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(PermissionStatusModel.consumePendingScreenRecordingRelaunch(userDefaults: defaults))
        PermissionStatusModel.markPendingScreenRecordingRelaunch(userDefaults: defaults)
        XCTAssertTrue(PermissionStatusModel.consumePendingScreenRecordingRelaunch(userDefaults: defaults))
        XCTAssertFalse(PermissionStatusModel.consumePendingScreenRecordingRelaunch(userDefaults: defaults))
    }

    // MARK: - AppVersion & WindowScreenLocator Tests

    func testAppVersionShortDisplayFormattingAndFallbacks() {
        XCTAssertEqual(
            AppVersion.marketingVersion(from: ["CFBundleShortVersionString": "0.12.1"]),
            "0.12.1"
        )
        XCTAssertEqual(AppVersion.marketingVersion(from: nil), "0.1.0")
        XCTAssertEqual(AppVersion.marketingVersion(from: ["CFBundleShortVersionString": ""]), "0.1.0")
        XCTAssertEqual(
            AppVersion.shortDisplay(from: [
                "CFBundleShortVersionString": "0.11.0",
                "CFBundleVersion": "26",
            ]),
            "0.11.0 (26)"
        )
        XCTAssertEqual(AppVersion.shortDisplay(from: nil), "0.1.0 (1)")
        XCTAssertEqual(
            AppVersion.shortDisplay(from: [
                "CFBundleShortVersionString": "",
                "CFBundleVersion": "",
            ]),
            "0.1.0 (1)"
        )
    }

    func testWindowScreenLocatorMatchingAndClamping() {
        let screens = [
            NSRect(x: 0, y: 0, width: 1512, height: 982),
            NSRect(x: 1512, y: 0, width: 2560, height: 1440),
        ]

        // Center containment picks exact display.
        XCTAssertEqual(
            WindowScreenLocator.matchingScreenIndex(for: NSRect(x: 200, y: 200, width: 300, height: 200), in: screens),
            0
        )
        XCTAssertEqual(
            WindowScreenLocator.matchingScreenIndex(for: NSRect(x: 1800, y: 400, width: 400, height: 300), in: screens),
            1
        )

        // When center is outside both displays, pick the largest positive overlap area.
        let straddlingTop = NSRect(x: 1480, y: 900, width: 200, height: 600)
        XCTAssertEqual(
            WindowScreenLocator.matchingScreenIndex(for: straddlingTop, in: screens),
            1
        )

        // Disjoint and non-finite rectangles return nil.
        XCTAssertNil(WindowScreenLocator.matchingScreenIndex(for: NSRect(x: -900, y: -900, width: 100, height: 100), in: screens))
        XCTAssertNil(WindowScreenLocator.matchingScreenIndex(for: .null, in: screens))
        XCTAssertNil(WindowScreenLocator.matchingScreenIndex(for: .infinite, in: screens))
        XCTAssertNil(WindowScreenLocator.matchingScreenIndex(for: NSRect(x: CGFloat.nan, y: 0, width: 100, height: 100), in: screens))

        // Clamping respects all insets and handles oversized windows safely.
        let visible = NSRect(x: 100, y: 50, width: 800, height: 600)
        let clampedLow = WindowScreenLocator.clampOrigin(
            NSPoint(x: -50, y: -20),
            windowSize: NSSize(width: 300, height: 200),
            to: visible
        )
        XCTAssertEqual(clampedLow, NSPoint(x: 108, y: 58))

        let clampedHigh = WindowScreenLocator.clampOrigin(
            NSPoint(x: 2000, y: 2000),
            windowSize: NSSize(width: 300, height: 200),
            to: visible
        )
        XCTAssertEqual(clampedHigh, NSPoint(x: 592, y: 444))

        let clampedOversized = WindowScreenLocator.clampOrigin(
            NSPoint(x: 500, y: 500),
            windowSize: NSSize(width: 1200, height: 900),
            to: visible
        )
        XCTAssertEqual(clampedOversized, NSPoint(x: 108, y: 58))
    }

    // MARK: - OCR Feedback & Persistent Progress Toast Tests

    func testOCRCopiedToastMessageUsesConciseCopyNotice() {
        let textResult = TextRecognitionResult(text: "First line\nSecond line", kind: .text)
        CCXL10n.withLanguageForTesting(.en) {
            XCTAssertEqual(
                AppDelegate.ocrCopiedToastMessage(for: textResult),
                "Copied to Clipboard"
            )
        }
        CCXL10n.withLanguageForTesting(.zhHans) {
            XCTAssertEqual(
                AppDelegate.ocrCopiedToastMessage(for: textResult),
                "已拷贝到剪贴板"
            )
        }

        let qrResult = TextRecognitionResult(text: "https://github.com/lizhichaox/ccx/releases/latest", kind: .qrCode)
        CCXL10n.withLanguageForTesting(.en) {
            XCTAssertEqual(
                AppDelegate.ocrCopiedToastMessage(for: qrResult),
                "QR Copied"
            )
        }
        CCXL10n.withLanguageForTesting(.zhHans) {
            XCTAssertEqual(
                AppDelegate.ocrCopiedToastMessage(for: qrResult),
                "已拷贝二维码"
            )
        }
    }

    func testToastHUDShowProgressPersistsUntilReplacedOrHidden() {
        let toast = ToastHUD()
        XCTAssertFalse(toast.isShowingProgressForTesting)

        toast.showProgress("Recognizing Text…")
        XCTAssertTrue(toast.isShowingProgressForTesting)

        toast.show("Copied 8 chars · CCX 2026", symbolName: "text.viewfinder")
        XCTAssertFalse(toast.isShowingProgressForTesting)

        toast.showProgress("Recognizing Text…")
        XCTAssertTrue(toast.isShowingProgressForTesting)

        toast.hide()
        XCTAssertFalse(toast.isShowingProgressForTesting)
    }

    // MARK: - Termination Alerts, Update Staging Cleanup & Manifest Key Wiring

    func testTerminationRecordingAlertsUseFullScreenAuxiliaryWithoutMoveToActiveSpace() {
        for isActiveRecording in [true, false] {
            let alert = AppDelegate.makeTerminationRecordingAlert(isActiveRecording: isActiveRecording)
            XCTAssertTrue(alert.window.collectionBehavior.contains(.canJoinAllSpaces))
            XCTAssertTrue(alert.window.collectionBehavior.contains(.fullScreenAuxiliary))
            XCTAssertFalse(
                alert.window.collectionBehavior.contains(.moveToActiveSpace),
                "AppKit forbids combining .canJoinAllSpaces with .moveToActiveSpace"
            )
            XCTAssertEqual(alert.buttons.count, 2)
            XCTAssertTrue(alert.buttons[1].hasDestructiveAction)
        }
    }

    func testFinalizeUpdateOnTerminateCleansStagingWheneverUpdateNotApplied() {
        // 1. Normal quit, update not applied -> cleans staging, does not spawn relaunch helper.
        var events: [String] = []
        AppDelegate.finalizeUpdateOnTerminate(
            isRelaunching: false,
            applyPreparedUpdate: { relaunch in
                events.append("apply:\(relaunch)")
                return false
            },
            cleanupUninstalledStaging: { events.append("cleanup") },
            spawnRelaunchHelper: { events.append("relaunch") }
        )
        XCTAssertEqual(events, ["apply:false", "cleanup"])

        // 2. Normal quit, update applied -> leaves staging for detached swap helper.
        events.removeAll()
        AppDelegate.finalizeUpdateOnTerminate(
            isRelaunching: false,
            applyPreparedUpdate: { relaunch in
                events.append("apply:\(relaunch)")
                return true
            },
            cleanupUninstalledStaging: { events.append("cleanup") },
            spawnRelaunchHelper: { events.append("relaunch") }
        )
        XCTAssertEqual(events, ["apply:false"])

        // 3. Relaunch quit, update not applied -> cleans staging BEFORE spawning relaunch helper.
        events.removeAll()
        AppDelegate.finalizeUpdateOnTerminate(
            isRelaunching: true,
            applyPreparedUpdate: { relaunch in
                events.append("apply:\(relaunch)")
                return false
            },
            cleanupUninstalledStaging: { events.append("cleanup") },
            spawnRelaunchHelper: { events.append("relaunch") }
        )
        XCTAssertEqual(events, ["apply:true", "cleanup", "relaunch"])

        // 4. Relaunch quit, update applied -> swap helper handles relaunch and cleanup.
        events.removeAll()
        AppDelegate.finalizeUpdateOnTerminate(
            isRelaunching: true,
            applyPreparedUpdate: { relaunch in
                events.append("apply:\(relaunch)")
                return true
            },
            cleanupUninstalledStaging: { events.append("cleanup") },
            spawnRelaunchHelper: { events.append("relaunch") }
        )
        XCTAssertEqual(events, ["apply:true"])
    }

    func testInfoPlistWiresManifestSigningPublicKeyAndUpdaterDefaultsToOffline() throws {
        if Bundle.main.bundleIdentifier == "com.lizhichaox.ccx" {
            XCTAssertNotNil(
                Bundle.main.infoDictionary?[AppUpdateManager.manifestSigningPublicKeyInfoKey],
                "CCX.app Info.plist must declare CCXManifestSigningPublicKey"
            )
        }
        let plistURL = URL(fileURLWithPath: #filePath)
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("App/Info.plist")
        if FileManager.default.fileExists(atPath: plistURL.path) {
            let data = try Data(contentsOf: plistURL)
            let plist = try XCTUnwrap(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            )
            XCTAssertEqual(
                plist[AppUpdateManager.manifestSigningPublicKeyInfoKey] as? String,
                "$(CCX_MANIFEST_SIGNING_PUBLIC_KEY)"
            )
        }
        XCTAssertNil(
            AppUpdateManager.loadPinnedManifestPublicKey(
                from: [AppUpdateManager.manifestSigningPublicKeyInfoKey: ""]
            )
        )
        XCTAssertNil(
            AppUpdateManager.loadPinnedManifestPublicKey(
                from: [AppUpdateManager.manifestSigningPublicKeyInfoKey: "$(CCX_MANIFEST_SIGNING_PUBLIC_KEY)"]
            )
        )
        let sampleKey = Data(repeating: 0x2A, count: 32).base64EncodedString()
        XCTAssertEqual(
            AppUpdateManager.loadPinnedManifestPublicKey(
                from: [AppUpdateManager.manifestSigningPublicKeyInfoKey: sampleKey]
            ),
            sampleKey
        )

        let suiteName = "com.lizhichaox.ccx.tests.updater-defaults.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = AppUpdateManager(userDefaults: defaults)
        XCTAssertEqual(manager.updateMode, .offline)
        XCTAssertFalse(manager.automaticallyChecksForUpdates)
        XCTAssertFalse(manager.automaticallyInstallsUpdates)
    }

    func testSettingsUpdateModeMappingAndStateTransitions() {
        let suiteName = "com.lizhichaox.ccx.tests.update-mode.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = AppUpdateManager(userDefaults: defaults)
        for mode in [SettingsUpdateMode.autoInstall, .manual, .autoCheck, .offline] {
            manager.updateMode = mode
            XCTAssertEqual(manager.automaticallyChecksForUpdates, mode == .autoCheck || mode == .autoInstall)
            XCTAssertEqual(manager.automaticallyInstallsUpdates, mode == .autoInstall)
            XCTAssertEqual(AppUpdateManager(userDefaults: defaults).updateMode, mode)
        }
    }

    func testLanguagePreferenceLiveSwitchRefreshesCopyAndControllers() {
        let suiteName = "com.lizhichaox.ccx.tests.app-language.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let previousPreference = CCXL10n.preferredLanguage
        defer {
            CCXL10n.setLanguageOverrideForTesting(nil)
            CCXL10n.setPreferredLanguage(previousPreference, userDefaults: defaults)
            defaults.removePersistentDomain(forName: suiteName)
        }

        CCXL10n.setLanguageOverrideForTesting(nil)
        let updateManager = AppUpdateManager(userDefaults: defaults)
        let settingsController = SettingsWindowController(
            updateManager: updateManager,
            languagePreference: .system
        )
        let releaseNotesController = ReleaseNotesWindowController(updateManager: updateManager)

        let initialRevision = settingsController.hotKeyState.languageRevision

        CCXL10n.setPreferredLanguage(.zhHans, userDefaults: defaults)
        settingsController.updateLanguagePreference(.zhHans)
        releaseNotesController.handleLanguageChanged()
        XCTAssertEqual(CCXL10n.currentLanguage, .zhHans)
        XCTAssertEqual(SettingsCopy.windowTitle, "CCX 设置")
        XCTAssertEqual(SettingsCopy.languageTitle, "语言")
        XCTAssertEqual(MenuBarPopoverCopy.settingsDockTitle, "设置")
        XCTAssertEqual(OnboardingCopy.readyHeader, "准备就绪")
        XCTAssertEqual(ReleaseNotesCopy.windowTitle, "CCX 更新记录")
        XCTAssertEqual(settingsController.hotKeyState.languagePreference, .zhHans)
        XCTAssertEqual(settingsController.hotKeyState.languageRevision, initialRevision + 1)

        CCXL10n.setPreferredLanguage(.en, userDefaults: defaults)
        settingsController.updateLanguagePreference(.en)
        releaseNotesController.handleLanguageChanged()
        XCTAssertEqual(CCXL10n.currentLanguage, .en)
        XCTAssertEqual(SettingsCopy.windowTitle, "CCX Settings")
        XCTAssertEqual(SettingsCopy.languageTitle, "Language")
        XCTAssertEqual(MenuBarPopoverCopy.settingsDockTitle, "Settings")
        XCTAssertEqual(OnboardingCopy.readyHeader, "All Set")
        XCTAssertEqual(ReleaseNotesCopy.windowTitle, "CCX Release Notes")
        XCTAssertEqual(settingsController.hotKeyState.languagePreference, .en)
        XCTAssertEqual(settingsController.hotKeyState.languageRevision, initialRevision + 2)

        CCXL10n.setPreferredLanguage(.system, userDefaults: defaults)
        settingsController.updateLanguagePreference(.system)
        releaseNotesController.handleLanguageChanged()
        XCTAssertEqual(CCXL10n.currentLanguage, CCXL10n.systemLanguage)
        XCTAssertEqual(settingsController.hotKeyState.languagePreference, .system)
        XCTAssertEqual(settingsController.hotKeyState.languageRevision, initialRevision + 3)
    }
}
