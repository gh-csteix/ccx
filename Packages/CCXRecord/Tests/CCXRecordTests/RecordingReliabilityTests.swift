import AppKit
import CCXCore
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit
import Testing
@testable import CCXRecord

@Suite("CCXRecord Reliability Fixes")
struct RecordingReliabilityTests {
    private enum SimulatedStreamConfigError: Error {
        case failed
    }

    @MainActor
    private final class MockStreamUpdateRecorder {
        struct Snapshot {
            let interval: CMTime
            let mic: Bool
            let sys: Bool
        }

        var snapshots: [Snapshot] = []
        var shouldFail = false
        var suspendNextCall = false
        var suspendedCallEntered = false
        var continuation: CheckedContinuation<Void, Error>?

        func recordAndApply(_ config: SCStreamConfiguration) async throws {
            snapshots.append(Snapshot(
                interval: config.minimumFrameInterval,
                mic: config.captureMicrophone,
                sys: config.capturesAudio
            ))
            if suspendNextCall {
                suspendNextCall = false
                suspendedCallEntered = true
                try await withCheckedThrowingContinuation { cont in
                    continuation = cont
                }
            }
            if shouldFail {
                throw SimulatedStreamConfigError.failed
            }
        }
    }

    // MARK: - Fix 3: Restore previous external app after confirming Discard Recording

    @Test @MainActor func confirmedDiscardReactivatesPreviousAppAfterTeardownWhileNonModalCancelDoesNot() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-discard-focus-\(UUID().uuidString)", isDirectory: true)
        try RecordingFileSecurity.ensureSecureStagingDirectory(at: root)
        defer { try? fm.removeItem(at: root) }

        let suiteName = "CCXRecordDiscardFocus-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let region = makeRegion()
        let modalCases: [(name: String, phase: RecordingPhase, elapsed: TimeInterval)] = [
            ("recording", .recording, 3.0),
            ("paused", .paused, 3.0),
            ("finalizing", .finalizing, 3.0),
            (
                "completed",
                .completed(RecordingResult(
                    fileURL: root.appendingPathComponent("CCX-Rec-completed.mp4"),
                    format: .mp4,
                    duration: 3.0,
                    fileSizeBytes: 128,
                    pixelSize: CGSize(width: 800, height: 600),
                    screenRect: region.screenRect
                )),
                3.0
            ),
        ]

        for testCase in modalCases {
            let coordinator = RecordingCoordinator(settingsStore: RecordingSettingsStore(defaults: defaults))
            let stagedURL: URL
            if case .completed(let result) = testCase.phase {
                stagedURL = result.fileURL
            } else {
                stagedURL = root.appendingPathComponent("CCX-Rec-\(testCase.name).mp4")
            }
            try Data("payload-\(testCase.name)".utf8).write(to: stagedURL)

            var events: [String] = []
            coordinator.reactivatePreviousAppHandlerForTesting = { _ in
                #expect(!coordinator.isSessionActive)
                events.append("reactivate")
            }
            coordinator.confirmDiscardHandler = { true }

            coordinator.startSession(region: region) { outcome in
                if case .cancelled = outcome {
                    events.append("teardown:cancelled")
                } else {
                    Issue.record("Expected .cancelled outcome for \(testCase.name)")
                }
            }
            coordinator.setStagedFileURLForTesting(stagedURL)
            coordinator.setPhaseForTesting(testCase.phase)
            coordinator.setElapsedSecondsForTesting(testCase.elapsed)
            coordinator.refreshChromeForTesting()

            coordinator.requestDiscardActiveSession()

            #expect(events == ["teardown:cancelled", "reactivate"])
            #expect(!coordinator.isSessionActive)
            #expect(!fm.fileExists(atPath: stagedURL.path))
        }

        // Non-modal cancels (.ready, .countdown, short < 2s .recording) must not reactivate external app.
        let nonModalCases: [(name: String, phase: RecordingPhase, elapsed: TimeInterval)] = [
            ("ready", .ready, 0),
            ("countdown", .countdown(remaining: 2), 0),
            ("short-recording", .recording, 0.5),
        ]
        for testCase in nonModalCases {
            let coordinator = RecordingCoordinator(settingsStore: RecordingSettingsStore(defaults: defaults))
            var reactivateCalls = 0
            var outcomes: [RecordingOutcome] = []
            coordinator.reactivatePreviousAppHandlerForTesting = { _ in
                reactivateCalls += 1
            }
            coordinator.confirmDiscardHandler = {
                Issue.record("Non-modal cancel must not prompt for \(testCase.name)")
                return true
            }

            coordinator.startSession(region: region) { outcomes.append($0) }
            coordinator.setPhaseForTesting(testCase.phase)
            coordinator.setElapsedSecondsForTesting(testCase.elapsed)
            coordinator.refreshChromeForTesting()

            coordinator.requestDiscardActiveSession()

            #expect(!coordinator.isSessionActive)
            #expect(reactivateCalls == 0)
            if case .cancelled? = outcomes.last {} else {
                Issue.record("Expected .cancelled outcome for \(testCase.name)")
            }
        }
    }

    // MARK: - Fix 4: Do not steal key focus from Discard Recording modal

    @Test @MainActor func finalizationCompletingMidDiscardAlertAndFocusHelperDoNotStealKeyFocus() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ccx-mid-alert-focus-\(UUID().uuidString)", isDirectory: true)
        try RecordingFileSecurity.ensureSecureStagingDirectory(at: root)
        defer { try? fm.removeItem(at: root) }

        let suiteName = "CCXRecordMidAlertFocus-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let region = makeRegion()

        // 1. focusCompletedHUDIfPresent() must no-op while discard confirmation is in flight.
        do {
            let coordinator = RecordingCoordinator(settingsStore: RecordingSettingsStore(defaults: defaults))
            let completedURL = root.appendingPathComponent("CCX-Rec-focus-guard.gif")
            try Data("gif".utf8).write(to: completedURL)
            let completedResult = RecordingResult(
                fileURL: completedURL,
                format: .gif,
                duration: 2.0,
                fileSizeBytes: 3,
                pixelSize: CGSize(width: 64, height: 48),
                screenRect: region.screenRect
            )

            coordinator.startSession(region: region) { _ in }
            defer { coordinator.cancelActiveSession() }
            coordinator.setStagedFileURLForTesting(completedURL)
            coordinator.setPhaseForTesting(.completed(completedResult))
            coordinator.refreshChromeForTesting()

            let controlPanel = try #require(coordinator.controlPanelForTesting)
            controlPanel.orderOut(nil)
            let focusCallsBefore = controlPanel.makeKeyAndOrderFrontCallCountForTesting

            var focusCallsDuringModal = -1
            var visibleDuringModal = true
            coordinator.confirmDiscardHandler = {
                coordinator.focusCompletedHUDIfPresent()
                focusCallsDuringModal = controlPanel.makeKeyAndOrderFrontCallCountForTesting
                visibleDuringModal = controlPanel.isVisible
                return false
            }

            coordinator.requestDiscardActiveSession()

            #expect(focusCallsDuringModal == focusCallsBefore)
            #expect(!visibleDuringModal)
            // After user declines ("Keep"), requestUserDiscard focuses the completed HUD.
            #expect(controlPanel.makeKeyAndOrderFrontCallCountForTesting == focusCallsBefore + 1)
            #expect(controlPanel.isVisible)
        }

        // 2. stopActiveRecording() finishing while discard modal is open must NOT steal focus until modal returns.
        do {
            let gifSettings = RecordingSettings(format: .gif, gifFPS: 15)
            let gifURL = root.appendingPathComponent("CCX-Rec-mid-finalize.gif")
            let engine = ScreenRecordingEngine(region: region, settings: gifSettings, outputURL: gifURL)
            try await engine.prepareOutputPipelineForTesting(for: gifSettings)
            let encoder = try #require(engine.gifEncoderForTesting)
            let frame0 = try makeSolidImage(width: 64, height: 48, red: 0.9, green: 0.2, blue: 0.2)
            let frame1 = try makeSolidImage(width: 64, height: 48, red: 0.2, green: 0.8, blue: 0.3)
            encoder.appendImage(frame0, pts: CMTime(seconds: 0.0, preferredTimescale: 1000))
            encoder.appendImage(frame1, pts: CMTime(seconds: 0.15, preferredTimescale: 1000))
            _ = await encoder.debugMaterializedFrameCount()

            let coordinator = RecordingCoordinator(settingsStore: RecordingSettingsStore(defaults: defaults))
            coordinator.startSession(region: region) { _ in }
            defer { coordinator.cancelActiveSession() }
            coordinator.setStagedFileURLForTesting(gifURL)
            coordinator.setEngineForTesting(engine)
            coordinator.setPhaseForTesting(.recording)
            coordinator.refreshChromeForTesting()

            let controlPanel = try #require(coordinator.controlPanelForTesting)
            controlPanel.orderOut(nil)
            let focusCallsBefore = controlPanel.makeKeyAndOrderFrontCallCountForTesting

            // Start real finalization, then trigger requestDiscardActiveSession from a direct CFRunLoop
            // callback (mirroring an AppKit HUD click outside DispatchQueue.main) so the finalizing Task
            // can complete on MainActor while the modal loop is running.
            coordinator.stopActiveRecording()
            #expect(coordinator.phase == .finalizing)

            let observed = await withCheckedContinuation { (continuation: CheckedContinuation<(completed: Bool, calls: Int, visible: Bool), Never>) in
                let mainRunLoop = CFRunLoopGetMain()
                CFRunLoopPerformBlock(mainRunLoop, CFRunLoopMode.defaultMode.rawValue) {
                    MainActor.assumeIsolated {
                        var reachedCompleted = false
                        var callsInModal = -1
                        var visibleInModal = true
                        coordinator.confirmDiscardHandler = {
                            let deadline = Date().addingTimeInterval(3.0)
                            while Date() < deadline {
                                if case .completed = coordinator.phase {
                                    reachedCompleted = true
                                    break
                                }
                                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                            }
                            callsInModal = controlPanel.makeKeyAndOrderFrontCallCountForTesting
                            visibleInModal = controlPanel.isVisible
                            return false
                        }
                        coordinator.requestDiscardActiveSession()
                        continuation.resume(returning: (reachedCompleted, callsInModal, visibleInModal))
                    }
                }
                CFRunLoopWakeUp(mainRunLoop)
            }

            #expect(observed.completed)
            #expect(observed.calls == focusCallsBefore)
            #expect(!observed.visible)
            // Declining discard restores key focus to the completed HUD after the modal dismisses.
            #expect(controlPanel.makeKeyAndOrderFrontCallCountForTesting == focusCallsBefore + 1)
            #expect(controlPanel.isVisible)
        }
    }

    // MARK: - Fix 5: Cancel immediately on display disconnect during startup

    @Test @MainActor func displayDisconnectDuringStartupCancelsImmediatelyWithoutCountdownWhileConnectedDisplaySkipsBoundsSync() async throws {
        let suiteName = "CCXRecordStartupDisconnect-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = RecordingSettingsStore(defaults: defaults)
        store.save(RecordingSettings(format: .gif, countdownSeconds: 3))
        let region = makeRegion(displayID: 888_888)

        // 1. Disconnecting during startup (phase == .ready && isStartingRecording) cancels immediately and skips countdown.
        do {
            let coordinator = RecordingCoordinator(settingsStore: store)
            coordinator.countdownStepDurationForTesting = .milliseconds(20)
            var notices: [String] = []
            var outcomes: [RecordingOutcome] = []
            var captureStarts = 0
            coordinator.screenLookupForTesting = { _ in nil }
            coordinator.onNotice = { message, _ in notices.append(message) }
            coordinator.startCaptureHandlerForTesting = { _, _ in captureStarts += 1 }

            coordinator.startSession(region: region) { outcomes.append($0) }
            coordinator.startRecordingIfReady()
            #expect(coordinator.phase == .ready)
            #expect(coordinator.isStartingRecording)

            coordinator.triggerScreenParametersChangedForTesting()

            #expect(!coordinator.isSessionActive)
            #expect(!coordinator.isStartingRecording)
            #expect(notices.count == 1)
            if case .cancelled? = outcomes.last {} else {
                Issue.record("Expected .cancelled outcome when display disconnects during startup")
            }

            try await Task.sleep(for: .milliseconds(80))
            #expect(captureStarts == 0)
            #expect(coordinator.phase == .ready)
        }

        // 2. Disconnecting while pendingEngine is starting cancels pendingEngine cleanly.
        do {
            let fm = FileManager.default
            let stagedURL = fm.temporaryDirectory.appendingPathComponent("ccx-startup-pending-\(UUID().uuidString).gif")
            defer { try? fm.removeItem(at: stagedURL) }

            let coordinator = RecordingCoordinator(settingsStore: store)
            let pendingEngine = ScreenRecordingEngine(region: region, settings: RecordingSettings(format: .gif), outputURL: stagedURL)
            var outcomes: [RecordingOutcome] = []
            coordinator.screenLookupForTesting = { _ in nil }

            coordinator.startSession(region: region) { outcomes.append($0) }
            coordinator.isStartingRecording = true
            coordinator.pendingEngine = pendingEngine

            coordinator.triggerScreenParametersChangedForTesting()

            #expect(!coordinator.isSessionActive)
            #expect(pendingEngine.isCancelledForTesting)
            if case .cancelled? = outcomes.last {} else {
                Issue.record("Expected .cancelled outcome when pendingEngine display disconnects")
            }
        }

        // 3. Connected display parameter changes still respect `!isStartingRecording` and preserve the locked startup region.
        if let screen = NSScreen.main {
            let coordinator = RecordingCoordinator(settingsStore: store)
            let customRegion = RecordingRegion(
                displayID: 999_991,
                displayFrame: CGRect(x: 10, y: 20, width: 1200, height: 700),
                localRect: CGRect(x: 100, y: 120, width: 320, height: 240),
                screenRect: CGRect(x: 110, y: 140, width: 320, height: 240),
                scale: 2
            )
            coordinator.screenLookupForTesting = { _ in screen }
            coordinator.startSession(region: customRegion) { _ in }
            defer { coordinator.cancelActiveSession() }

            let regionBefore = coordinator.region
            coordinator.isStartingRecording = true
            coordinator.triggerScreenParametersChangedForTesting()

            #expect(coordinator.isSessionActive)
            #expect(coordinator.region == regionBefore)
        }
    }

    // MARK: - Fix 6: Coalesce stale intermediate pause/resume stream configuration updates

    @Test @MainActor func screenRecordingEngineCoalescesStaleIntermediatePauseResumeStreamUpdates() async throws {
        let fm = FileManager.default
        let outputURL = fm.temporaryDirectory.appendingPathComponent("ccx-coalesce-\(UUID().uuidString).mp4")
        defer { try? fm.removeItem(at: outputURL) }

        let settings = RecordingSettings(
            format: .mp4,
            videoFPS: 60,
            capturesSystemAudio: true,
            capturesMicrophone: true
        )
        let normal60 = CMTime(value: 1, timescale: 60)
        let paused1 = CMTime(value: 1, timescale: 1)

        let engine = ScreenRecordingEngine(region: makeRegion(), settings: settings, outputURL: outputURL)
        let recorder = MockStreamUpdateRecorder()
        engine.configureMockStreamForTesting(runSettings: settings) { config in
            try await recorder.recordAndApply(config)
        }

        // 1. Rapid pause -> resume -> pause while first pause IPC is in flight executes only 1 updateConfiguration call.
        recorder.suspendNextCall = true
        engine.pause()
        for _ in 0..<100 where !recorder.suspendedCallEntered {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(recorder.suspendedCallEntered)

        engine.resume()
        engine.pause()

        let pauseContinuation = recorder.continuation
        recorder.continuation = nil
        pauseContinuation?.resume()
        await engine.waitForPendingConfigUpdatesForTesting()

        #expect(recorder.snapshots.count == 1)
        #expect(recorder.snapshots[0].interval == paused1)
        #expect(!recorder.snapshots[0].mic)
        #expect(recorder.snapshots[0].sys)
        #expect(engine.isStreamPausedForTesting)
        #expect(engine.appliedStreamPausedForTesting)

        // 2. Rapid resume -> pause -> resume while resume IPC is in flight executes only 1 resume call.
        recorder.suspendedCallEntered = false
        recorder.suspendNextCall = true
        engine.resume()
        for _ in 0..<100 where !recorder.suspendedCallEntered {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(recorder.suspendedCallEntered)

        engine.pause()
        engine.resume()

        let resumeContinuation = recorder.continuation
        recorder.continuation = nil
        resumeContinuation?.resume()
        await engine.waitForPendingConfigUpdatesForTesting()

        #expect(recorder.snapshots.count == 2)
        #expect(recorder.snapshots[1].interval == normal60)
        #expect(recorder.snapshots[1].mic)
        #expect(recorder.snapshots[1].sys)
        #expect(!engine.isStreamPausedForTesting)
        #expect(!engine.appliedStreamPausedForTesting)

        // 3. Same-turn pause -> resume before any task starts triggers zero IPC calls.
        engine.pause()
        engine.resume()
        await engine.waitForPendingConfigUpdatesForTesting()
        #expect(recorder.snapshots.count == 2)
        #expect(!engine.appliedStreamPausedForTesting)

        // 4. Failed updateConfiguration leaves appliedStreamPaused unchanged so later transition retries.
        recorder.shouldFail = true
        engine.pause()
        await engine.waitForPendingConfigUpdatesForTesting()
        #expect(recorder.snapshots.count == 3)
        #expect(engine.isStreamPausedForTesting)
        #expect(!engine.appliedStreamPausedForTesting)

        // Resuming after a failed pause skips IPC because appliedStreamPaused is already false.
        engine.resume()
        await engine.waitForPendingConfigUpdatesForTesting()
        #expect(recorder.snapshots.count == 3)

        // Next pause succeeds and updates appliedStreamPaused to true.
        recorder.shouldFail = false
        engine.pause()
        await engine.waitForPendingConfigUpdatesForTesting()
        #expect(recorder.snapshots.count == 4)
        #expect(engine.appliedStreamPausedForTesting)

        // 5. cancel() resets appliedStreamPaused back to false.
        engine.cancel()
        #expect(!engine.appliedStreamPausedForTesting)
        #expect(!engine.isStreamPausedForTesting)
    }

    // MARK: - Helpers

    private func makeRegion(displayID: CGDirectDisplayID = 1) -> RecordingRegion {
        RecordingRegion(
            displayID: displayID,
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            localRect: CGRect(x: 120, y: 140, width: 400, height: 300),
            screenRect: CGRect(x: 120, y: 140, width: 400, height: 300),
            scale: 2
        )
    }

    private func makeSolidImage(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [red, green, blue, 1])!)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }
}
