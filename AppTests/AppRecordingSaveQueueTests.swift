import AppKit
@testable import CCX
import CCXCore
import CCXRecord
import Darwin
import Foundation
import XCTest

@MainActor
final class AppRecordingSaveQueueTests: XCTestCase {
    private var tempRoot: URL!
    private var defaultsSuiteName: String!
    private var userDefaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CCXSaveQueueTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defaultsSuiteName = "com.lizhichaox.ccx.tests.savequeue.\(UUID().uuidString)"
        userDefaults = UserDefaults(suiteName: defaultsSuiteName)!
    }

    override func tearDown() async throws {
        if let defaultsSuiteName {
            userDefaults?.removePersistentDomain(forName: defaultsSuiteName)
        }
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try await super.tearDown()
    }

    func testOnlyLocalSaveLocationsAreReused() throws {
        let coordinator = AppFileSaveCoordinator(
            clipboardStore: ClipboardStore(pasteboard: InMemoryClipboardPasteboard()),
            activityArbiter: ActivityArbiter(), userDefaults: userDefaults
        )
        let pictures = try XCTUnwrap(FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first)
        let movies = coordinator.defaultRecordingsDirectoryURL()
        XCTAssertEqual(coordinator.preferredSaveDirectoryURL().path, pictures.path)
        for key in ["CCXLastSaveDirectory", "CCXRecordingsDirectory"] {
            userDefaults.set(tempRoot.path, forKey: key)
        }
        XCTAssertEqual(coordinator.preferredSaveDirectoryURL().path, tempRoot.path)
        XCTAssertEqual(coordinator.preferredRecordingsDirectoryURL().path, tempRoot.path)
        XCTAssertTrue(coordinator.isUsingCustomRecordingsFolder)

        let provider = tempRoot.appendingPathComponent("Library/CloudStorage/CCXFixture", isDirectory: true)
        try FileManager.default.createDirectory(at: provider, withIntermediateDirectories: true)
        for path in [provider.path, "/net/nas/share", "/Volumes/CCX-Missing-\(UUID())/out"] {
            for key in ["CCXLastSaveDirectory", "CCXRecordingsDirectory"] {
                userDefaults.set(path, forKey: key)
            }
            XCTAssertEqual(coordinator.preferredSaveDirectoryURL().path, pictures.path)
            XCTAssertEqual(coordinator.preferredRecordingsDirectoryURL().path, movies.path)
            XCTAssertFalse(coordinator.isUsingCustomRecordingsFolder)
        }
    }

    private func makeRecordingResult(
        name: String,
        format: RecordingFormat = .mp4,
        contents: String
    ) throws -> RecordingResult {
        let url = tempRoot.appendingPathComponent(name)
        let data = Data(contents.utf8)
        try data.write(to: url)
        return RecordingResult(
            fileURL: url,
            format: format,
            duration: 3.0,
            fileSizeBytes: Int64(data.count),
            pixelSize: CGSize(width: 640, height: 480),
            screenRect: CGRect(x: 0, y: 0, width: 320, height: 240)
        )
    }

    private func waitUntil(timeoutSeconds: TimeInterval = 2.0, condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() && Date() < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testRecordingSaveQueueSerializesSavesWithoutOverwrite() async throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        let arbiter = ActivityArbiter()

        var presentedResults: [RecordingResult] = []
        var completions: [@MainActor (URL?) -> Void] = []
        var notices: [String] = []

        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            pasteboardDirectoryProvider: { [tempRoot] in
                tempRoot!.appendingPathComponent("Pasteboard", isDirectory: true)
            },
            recordingSavePanelPresenter: { result, _, _, completion in
                presentedResults.append(result)
                completions.append(completion)
                return nil
            }
        )
        coordinator.onNotice = { message, _ in
            notices.append(message)
        }

        let first = try makeRecordingResult(name: "first.mp4", format: .mp4, contents: "VIDEO-ONE")
        let second = try makeRecordingResult(name: "second.mov", format: .mov, contents: "VIDEO-TWO")
        let dest1 = tempRoot.appendingPathComponent("saved-first.mp4")
        let dest2 = tempRoot.appendingPathComponent("saved-second.mov")

        var firstCompleted: Bool?
        var secondCompleted: Bool?

        coordinator.presentSavePanel(for: first) { firstCompleted = $0 }
        coordinator.presentSavePanel(for: second) { secondCompleted = $0 }

        // Second recording must queue rather than overwriting the active save panel.
        XCTAssertEqual(presentedResults.count, 1)
        XCTAssertEqual(presentedResults.first, first)
        XCTAssertEqual(coordinator.activeRecordingSave, first)
        XCTAssertEqual(coordinator.pendingSaveCount, 1)
        XCTAssertTrue(coordinator.isPresentingSavePanel)
        XCTAssertTrue(arbiter.isActive(.savePanel))
        XCTAssertFalse(arbiter.canTerminateNow)
        XCTAssertFalse(notices.isEmpty)

        // Complete save #1 and wait for background move + automatic dequeue of save #2.
        completions[0](dest1)
        await waitUntil { presentedResults.count == 2 }

        XCTAssertEqual(firstCompleted, true)
        XCTAssertEqual(try Data(contentsOf: dest1), Data("VIDEO-ONE".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.fileURL.path))
        XCTAssertEqual(presentedResults[1], second)
        XCTAssertEqual(coordinator.activeRecordingSave, second)
        XCTAssertEqual(coordinator.pendingSaveCount, 0)

        // Complete save #2 and confirm both files remain intact with zero overwrite.
        completions[1](dest2)
        await waitUntil { !coordinator.isPresentingSavePanel && arbiter.canTerminateNow }

        XCTAssertEqual(secondCompleted, true)
        XCTAssertEqual(try Data(contentsOf: dest1), Data("VIDEO-ONE".utf8))
        XCTAssertEqual(try Data(contentsOf: dest2), Data("VIDEO-TWO".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.fileURL.path))
        XCTAssertNil(coordinator.activeRecordingSave)
        XCTAssertTrue(arbiter.canTerminateNow)
    }

    func testCancelRestoresHUDOrRequiresExplicitDiscardOfStandaloneRecording() async throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        let arbiter = ActivityArbiter()

        var completions: [@MainActor (URL?) -> Void] = []
        var promptCount = 0
        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            recordingSavePanelPresenter: { _, _, _, completion in
                completions.append(completion)
                return nil
            },
            recordingRecoveryPrompt: { _, _ in
                promptCount += 1
                return promptCount == 1 // Keep on the first prompt and discard on retry.
            }
        )

        // 1. With onComplete callback (from RecordingCoordinator): Cancel preserves source file.
        let preserved = try makeRecordingResult(name: "preserved.mp4", contents: "KEEP-ME")
        var preservedResult: Bool?
        coordinator.presentSavePanel(for: preserved) { preservedResult = $0 }
        completions[0](nil)

        XCTAssertEqual(preservedResult, false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: preserved.fileURL.path))
        XCTAssertFalse(coordinator.isPresentingSavePanel)
        XCTAssertTrue(arbiter.canTerminateNow)

        XCTAssertEqual(promptCount, 0)

        // 2. Without a HUD owner, cancellation must offer to keep the only copy.
        let disposable = try makeRecordingResult(name: "disposable.mp4", contents: "DELETE-ME")
        coordinator.presentSavePanel(for: disposable, onComplete: nil)
        completions[1](nil)
        XCTAssertEqual(promptCount, 1)
        XCTAssertEqual(try Data(contentsOf: disposable.fileURL), Data("DELETE-ME".utf8))
        XCTAssertTrue(coordinator.isPresentingSavePanel)
        let retry = try XCTUnwrap(completions.dropFirst(2).first)
        retry(nil)
        XCTAssertEqual(promptCount, 2)

        XCTAssertFalse(FileManager.default.fileExists(atPath: disposable.fileURL.path))
        XCTAssertTrue(arbiter.canTerminateNow)

        // 3. Symlink path must NOT be unlinked or followed by PrivateFileSecurity cleanup.
        let victimTarget = tempRoot.appendingPathComponent("victim.txt")
        try Data("DO-NOT-DELETE".utf8).write(to: victimTarget)
        let symlinkURL = tempRoot.appendingPathComponent("symlink.mp4")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: victimTarget)
        let symlinkRecording = RecordingResult(
            fileURL: symlinkURL,
            format: .mp4,
            duration: 1.0,
            fileSizeBytes: 13,
            pixelSize: CGSize(width: 100, height: 100),
            screenRect: CGRect(x: 0, y: 0, width: 100, height: 100)
        )
        coordinator.presentSavePanel(for: symlinkRecording, onComplete: nil)
        completions[3](nil)

        var st = stat()
        XCTAssertEqual(Darwin.lstat(symlinkURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(try Data(contentsOf: victimTarget), Data("DO-NOT-DELETE".utf8))
    }

    func testRecordingRecoveryPanelWaitsUntilSnipReleasesAllDisplays() throws {
        let arbiter = ActivityArbiter()
        var selections: [@MainActor (URL?) -> Void] = []
        let coordinator = AppFileSaveCoordinator(
            clipboardStore: ClipboardStore(pasteboard: InMemoryClipboardPasteboard(), userDefaults: userDefaults),
            activityArbiter: arbiter, userDefaults: userDefaults,
            recordingSavePanelPresenter: { _, _, _, selection in selections.append(selection); return nil }
        )
        let token = arbiter.begin(.snipSession)
        let recording = try makeRecordingResult(name: "deferred.mp4", contents: "KEEP")
        var results: [Bool] = []
        coordinator.presentSavePanel(for: recording) { results.append($0) }
        coordinator.drainPendingSavesIfIdle()
        XCTAssertTrue(selections.isEmpty)
        XCTAssertTrue(arbiter.isActive(.savePanel))
        token.end()
        coordinator.drainPendingSavesIfIdle()
        let selection = try XCTUnwrap(selections.first)
        selection(nil)
        XCTAssertEqual(results, [false])
        XCTAssertEqual(try Data(contentsOf: recording.fileURL), Data("KEEP".utf8))
        XCTAssertFalse(arbiter.isActive(.savePanel))
    }

    func testFailedSaveThenCancelRetryPreservesRecordingAndRestoresOwner() async throws {
        let arbiter = ActivityArbiter()
        var panels: [@MainActor (URL?) -> Void] = []
        var results: [Bool] = []
        let coordinator = AppFileSaveCoordinator(
            clipboardStore: ClipboardStore(pasteboard: InMemoryClipboardPasteboard(), userDefaults: userDefaults),
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            recordingSavePanelPresenter: { _, _, _, selection in
                panels.append(selection)
                return nil
            },
            recordingRecoveryPrompt: { _, _ in true }
        )
        let recording = try makeRecordingResult(name: "retry.mp4", contents: "ORIGINAL")
        coordinator.presentSavePanel(for: recording) { results.append($0) }
        panels[0](tempRoot.appendingPathComponent("missing/recording.mp4"))
        await waitUntil { panels.count == 2 }
        XCTAssertTrue(results.isEmpty)
        let retry = try XCTUnwrap(panels.dropFirst().first)
        retry(nil)
        XCTAssertEqual(results, [false])
        XCTAssertEqual(try Data(contentsOf: recording.fileURL), Data("ORIGINAL".utf8))
        await waitUntil { arbiter.canTerminateNow }
        XCTAssertTrue(arbiter.canTerminateNow)
    }

    func testSaveFailureDiscardCleansUpAndDrainsNextQueuedRecording() async throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        let arbiter = ActivityArbiter()

        var presented: [RecordingResult] = []
        var completions: [@MainActor (URL?) -> Void] = []
        var failurePromptCalled = false

        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            recordingSavePanelPresenter: { result, _, _, completion in
                presented.append(result)
                completions.append(completion)
                return nil
            },
            recordingRecoveryPrompt: { _, _ in
                failurePromptCalled = true
                return false // Discard Recording
            }
        )

        let failing = try makeRecordingResult(name: "failing.mp4", contents: "FAIL-DATA")
        let queued = try makeRecordingResult(name: "queued.gif", format: .gif, contents: "GIF-DATA")
        let missingParentTarget = tempRoot
            .appendingPathComponent("nonexistent-dir", isDirectory: true)
            .appendingPathComponent("out.mp4")
        let validTarget = tempRoot.appendingPathComponent("out.gif")

        coordinator.presentSavePanel(for: failing)
        coordinator.presentSavePanel(for: queued)
        XCTAssertEqual(presented.count, 1)

        completions[0](missingParentTarget)
        await waitUntil { presented.count == 2 }

        XCTAssertTrue(failurePromptCalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failing.fileURL.path))
        XCTAssertEqual(presented[1], queued)

        completions[1](validTarget)
        await waitUntil { !coordinator.isPresentingSavePanel && arbiter.canTerminateNow }
        XCTAssertEqual(try Data(contentsOf: validTarget), Data("GIF-DATA".utf8))
    }

    func testTerminationCleanupRemovesOwnedFilesAndPreservesSymlinkTargets() throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        let arbiter = ActivityArbiter()

        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            recordingSavePanelPresenter: { _, _, _, _ in nil }
        )

        let active = try makeRecordingResult(name: "active.mp4", contents: "ACTIVE")
        let queued = try makeRecordingResult(name: "queued.mp4", contents: "QUEUED")
        let victim = tempRoot.appendingPathComponent("keep-victim.dat")
        try Data("SAFE".utf8).write(to: victim)
        let link = tempRoot.appendingPathComponent("link-queued.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: victim)
        let symlinkQueued = RecordingResult(
            fileURL: link,
            format: .mp4,
            duration: 1.0,
            fileSizeBytes: 4,
            pixelSize: CGSize(width: 64, height: 64),
            screenRect: CGRect(x: 0, y: 0, width: 64, height: 64)
        )

        coordinator.presentSavePanel(for: active)
        coordinator.presentSavePanel(for: queued)
        coordinator.presentSavePanel(for: symlinkQueued)
        XCTAssertEqual(coordinator.pendingSaveCount, 2)

        coordinator.cleanupPendingRecordingSavesOnTerminate()

        XCTAssertNil(coordinator.activeRecordingSave)
        XCTAssertEqual(coordinator.pendingSaveCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: active.fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: queued.fileURL.path))
        XCTAssertEqual(try Data(contentsOf: victim), Data("SAFE".utf8))
    }

    func testStandaloneRecordingExpiresWithoutSnipsOrMenuInteraction() async throws {
        let pb = InMemoryClipboardPasteboard()
        let store = ClipboardStore(pasteboard: pb, userDefaults: userDefaults)
        store.retentionPolicy = .clearAfter24Hours
        let dir = tempRoot.appendingPathComponent("Expiry", isDirectory: true)
        let coordinator = AppFileSaveCoordinator(
            clipboardStore: store, activityArbiter: ActivityArbiter(), userDefaults: userDefaults,
            pasteboardDirectoryProvider: { dir }
        )
        coordinator.pasteboardRetentionInterval = 0.5
        let result = try makeRecordingResult(name: "solo.mp4", contents: "VIDEO")
        coordinator.copyRecordingToPasteboard(result)
        await waitUntil { coordinator.pasteboardExpiryTask != nil }
        XCTAssertTrue(store.history.isEmpty)
        XCTAssertTrue(store.ownsCurrentPasteboardContent)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
        pb.writeString("New content")
        await waitUntil { !FileManager.default.fileExists(atPath: file.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(coordinator.pasteboardExpiryTask)
        XCTAssertEqual(pb.string(), "New content")
    }

    func testRecordingExpiryRearmsAtStartupAndCancelsOnPolicyChange() async throws {
        let store = ClipboardStore(pasteboard: InMemoryClipboardPasteboard(), userDefaults: userDefaults)
        store.retentionPolicy = .clearAfter24Hours
        let dir = tempRoot.appendingPathComponent("ExistingCache", isDirectory: true)
        XCTAssertTrue(AtomicFileWriter.ensurePrivateDirectory(at: dir))
        let file = dir.appendingPathComponent("existing.mp4")
        try Data("Existing".utf8).write(to: file)
        let coordinator = AppFileSaveCoordinator(
            clipboardStore: store, activityArbiter: ActivityArbiter(), userDefaults: userDefaults,
            pasteboardDirectoryProvider: { dir }
        )
        coordinator.scheduleStartupPasteboardCleanup()
        await waitUntil { coordinator.pasteboardExpiryTask != nil }
        XCTAssertNotNil(coordinator.pasteboardExpiryTask)
        store.retentionPolicy = .keep20
        coordinator.handleRetentionPolicyChanged(.keep20)
        XCTAssertNil(coordinator.pasteboardExpiryTask)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        store.retentionPolicy = .clearAfter24Hours
        coordinator.handleRetentionPolicyChanged(.clearAfter24Hours)
        await waitUntil { coordinator.pasteboardExpiryTask != nil }
        XCTAssertNotNil(coordinator.pasteboardExpiryTask)
        coordinator.scheduleClearPasteboardRecordings()
        coordinator.flushPasteboardCleanupForTesting()
        XCTAssertNil(coordinator.pasteboardExpiryTask)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testNewerCopyDuringRecordingStagingOffersOriginalForSaveAs() async throws {
        let pb = InMemoryClipboardPasteboard()
        let store = ClipboardStore(pasteboard: pb, userDefaults: userDefaults)
        let dir = tempRoot.appendingPathComponent("CopyRace", isDirectory: true)
        var recovery: RecordingResult?
        var finish: (@MainActor (URL?) -> Void)?
        let coordinator = AppFileSaveCoordinator(
            clipboardStore: store, activityArbiter: ActivityArbiter(), userDefaults: userDefaults,
            pasteboardDirectoryProvider: { dir },
            recordingSavePanelPresenter: { result, _, _, completion in
                recovery = result
                finish = completion
                return nil
            }
        )
        let result = try makeRecordingResult(name: "recover.mp4", contents: "ORIGINAL")
        coordinator.copyRecordingToPasteboard(result)
        pb.writeString("New content")
        await waitUntil { recovery != nil }
        XCTAssertEqual(recovery, result)
        XCTAssertEqual(try Data(contentsOf: result.fileURL), Data("ORIGINAL".utf8))
        XCTAssertEqual(pb.string(), "New content")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        let destination = tempRoot.appendingPathComponent("saved.mp4")
        finish?(destination)
        await waitUntil { !coordinator.isPresentingSavePanel }
        XCTAssertEqual(try Data(contentsOf: destination), Data("ORIGINAL".utf8))
    }

    func testCopyRecordingToPasteboardAndOwnedOnlyClipboardClear() async throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        let arbiter = ActivityArbiter()
        let pasteDir = tempRoot.appendingPathComponent("PrivatePasteboard", isDirectory: true)

        var updatedCount = 0
        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            pasteboardDirectoryProvider: { pasteDir }
        )
        coordinator.onClipboardOrHistoryUpdated = {
            updatedCount += 1
        }

        let recording = try makeRecordingResult(name: "clip.mp4", format: .mp4, contents: "CLIP-BYTES")
        coordinator.copyRecordingToPasteboard(recording)

        await waitUntil { updatedCount == 1 && arbiter.canTerminateNow }

        XCTAssertTrue(clipboardStore.ownsCurrentPasteboardContent)
        XCTAssertTrue(PrivateFileSecurity.isOwnedRealDirectory(at: pasteDir))
        let stagedFiles = try FileManager.default.contentsOfDirectory(at: pasteDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(stagedFiles.count, 1)
        XCTAssertTrue(PrivateFileSecurity.isOwnedRegularFile(at: stagedFiles[0], requireMode: 0o600))

        // Clearing owned clipboard removes CCX's own item.
        clipboardStore.clearHistoryAndOwnedClipboard()
        XCTAssertFalse(clipboardStore.ownsCurrentPasteboardContent)
        XCTAssertFalse(clipboardStore.hasPasteboardContent)

        // External app writes to pasteboard: clearHistoryAndOwnedClipboard MUST preserve it.
        pasteboard.writeString("External App Secret Note")
        XCTAssertFalse(clipboardStore.ownsCurrentPasteboardContent)
        XCTAssertTrue(clipboardStore.hasPasteboardContent)

        clipboardStore.clearHistoryAndOwnedClipboard()
        XCTAssertTrue(clipboardStore.hasPasteboardContent)
        XCTAssertEqual(pasteboard.string(), "External App Secret Note")
    }

    func testFileNamingAndUserFriendlyErrorScrubbing() {
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let pngName = AppFileSaveCoordinator.defaultPNGFileName(for: fixedDate)
        let mp4Name = AppFileSaveCoordinator.defaultRecordingFileName(for: fixedDate, format: .mp4)
        let gifName = AppFileSaveCoordinator.defaultRecordingFileName(for: fixedDate, format: .gif)

        XCTAssertTrue(pngName.hasPrefix("CCX-"))
        XCTAssertTrue(pngName.hasSuffix(".png"))
        XCTAssertTrue(mp4Name.hasSuffix(".mp4"))
        XCTAssertTrue(gifName.hasSuffix(".gif"))

        CCXL10n.withLanguageForTesting(.en) {
            let scrubbed = AppFileSaveCoordinator.userFriendlyNotice(
                "Error Domain=NSCocoaErrorDomain Code=513"
            )
            XCTAssertFalse(scrubbed.contains("NSCocoaErrorDomain"))
            XCTAssertFalse(scrubbed.contains("Error Domain="))

            let permMsg = AppFileSaveCoordinator.userFriendlySaveError(CocoaError(.fileWriteNoPermission))
            XCTAssertTrue(permMsg.contains("permission"))
        }
    }

    func testPasteboardRecordingsClearedOnRetentionSwitchAndTerminateForClearOnQuitAndDisabled() async throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        let arbiter = ActivityArbiter()
        let pasteDir = tempRoot.appendingPathComponent("RetentionPasteboard", isDirectory: true)

        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            pasteboardDirectoryProvider: { pasteDir }
        )

        func seedPasteboardRecording(name: String) throws -> URL {
            XCTAssertTrue(AtomicFileWriter.ensurePrivateDirectory(at: pasteDir))
            let url = pasteDir.appendingPathComponent(name)
            try Data("RECORDING-BYTES".utf8).write(to: url)
            PrivateFileSecurity.restrictRegularFilePermissions(at: url, mode: 0o600)
            return url
        }

        // 1. Non-purging policies (.keep20, .clearAfter24Hours) preserve pasteboard files on switch & terminate.
        let keptFile = try seedPasteboardRecording(name: "kept.mp4")
        clipboardStore.retentionPolicy = .keep20
        coordinator.handleRetentionPolicyChanged(.keep20)
        coordinator.flushPasteboardCleanupForTesting()
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptFile.path))

        clipboardStore.retentionPolicy = .clearAfter24Hours
        coordinator.handleRetentionPolicyChanged(.clearAfter24Hours)
        coordinator.flushPasteboardCleanupForTesting()
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptFile.path))

        coordinator.clearPasteboardRecordingsIfNeededOnTerminate()
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptFile.path))

        // 2. Switching to .clearOnQuit immediately clears pasteboard dir (while preserving symlink targets).
        let externalVictim = tempRoot.appendingPathComponent("external-victim.dat")
        try Data("PRESERVE".utf8).write(to: externalVictim)
        let symlinkEntry = pasteDir.appendingPathComponent("symlink.mp4")
        try FileManager.default.createSymbolicLink(at: symlinkEntry, withDestinationURL: externalVictim)

        clipboardStore.retentionPolicy = .clearOnQuit
        coordinator.handleRetentionPolicyChanged(.clearOnQuit)
        coordinator.flushPasteboardCleanupForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: keptFile.path))
        XCTAssertEqual(try Data(contentsOf: externalVictim), Data("PRESERVE".utf8))

        // 3. Terminate under .clearOnQuit clears synchronously (no flush needed before asserting).
        let quitFile = try seedPasteboardRecording(name: "quit-clear.mp4")
        XCTAssertTrue(FileManager.default.fileExists(atPath: quitFile.path))
        coordinator.clearPasteboardRecordingsIfNeededOnTerminate()
        XCTAssertFalse(FileManager.default.fileExists(atPath: quitFile.path))

        // 4. Switching to .disabled clears immediately, and terminate under .disabled clears synchronously.
        clipboardStore.retentionPolicy = .keep20
        let disabledSwitchFile = try seedPasteboardRecording(name: "disabled-switch.mp4")
        clipboardStore.retentionPolicy = .disabled
        coordinator.handleRetentionPolicyChanged(.disabled)
        coordinator.flushPasteboardCleanupForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: disabledSwitchFile.path))

        let disabledQuitFile = try seedPasteboardRecording(name: "disabled-quit.mp4")
        coordinator.clearPasteboardRecordingsIfNeededOnTerminate()
        XCTAssertFalse(FileManager.default.fileExists(atPath: disabledQuitFile.path))
    }

    func testResourceMetricsInputIncludesRecordingStagingAndRecursiveUpdatesAccounting() throws {
        // Default wiring includes RecordingCoordinator.stagingDirectoryURL(),
        // AppUpdateInstaller.updatesRootDirectoryURL(), and forwards retentionPolicy.
        let defaultInput = AppDelegate.makeResourceMetricsInput(
            historyCount: 3,
            maxHistoryCount: 20,
            activePinCount: 1,
            retentionPolicy: .clearOnQuit
        )
        XCTAssertEqual(defaultInput.retentionPolicy, .clearOnQuit)
        XCTAssertTrue(
            defaultInput.cacheDirectories.contains(RecordingCoordinator.stagingDirectoryURL()),
            "Settings Resource Usage cache directories must include RecordingCoordinator.stagingDirectoryURL()"
        )
        XCTAssertTrue(
            defaultInput.cacheDirectories.contains(AppUpdateInstaller.updatesRootDirectoryURL()),
            "Settings Resource Usage cache directories must include AppUpdateInstaller.updatesRootDirectoryURL()"
        )

        // Custom directories verify disk cache byte measurement sums history + pasteboard +
        // recording staging + recursive nested CCXUpdates bundles (ignoring symlinks).
        let historyDir = tempRoot.appendingPathComponent("History", isDirectory: true)
        let pasteDir = tempRoot.appendingPathComponent("Pasteboard", isDirectory: true)
        let stagingDir = tempRoot.appendingPathComponent("Staging", isDirectory: true)
        let updatesDir = tempRoot.appendingPathComponent("CCXUpdates", isDirectory: true)
        let nestedAppBinDir = updatesDir
            .appendingPathComponent("update-123", isDirectory: true)
            .appendingPathComponent("extracted", isDirectory: true)
            .appendingPathComponent("CCX.app", isDirectory: true)
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
        for dir in [historyDir, pasteDir, stagingDir, nestedAppBinDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data(repeating: 0x01, count: 1_200).write(to: historyDir.appendingPathComponent("h.png"))
        try Data(repeating: 0x02, count: 2_300).write(to: pasteDir.appendingPathComponent("p.mp4"))
        try Data(repeating: 0x03, count: 3_500).write(to: stagingDir.appendingPathComponent("s.mp4"))
        try Data(repeating: 0x04, count: 4_500).write(to: nestedAppBinDir.appendingPathComponent("CCX"))

        // Symlink inside updatesDir pointing outside must not inflate disk cache bytes.
        let externalFile = tempRoot.appendingPathComponent("external-large.bin")
        try Data(repeating: 0x05, count: 50_000).write(to: externalFile)
        try FileManager.default.createSymbolicLink(
            at: updatesDir.appendingPathComponent("symlink.bin"),
            withDestinationURL: externalFile
        )

        let customInput = AppDelegate.makeResourceMetricsInput(
            historyCount: 2,
            maxHistoryCount: 20,
            activePinCount: 1,
            retentionPolicy: .clearOnQuit,
            historyDirectoryURL: historyDir,
            pasteboardDirectoryURL: pasteDir,
            recordingStagingDirectoryURL: stagingDir,
            updatesDirectoryURL: updatesDir
        )
        XCTAssertEqual(customInput.cacheDirectories, [historyDir, pasteDir, stagingDir, updatesDir])
        XCTAssertEqual(customInput.measureDiskCacheBytes?(), 11_500)

        // SettingsWindowController propagates retentionPolicy into ResourceUsageSnapshot and retention-aware guide copy.
        let controller = SettingsWindowController(
            updateManager: AppUpdateManager(),
            historyRetention: .clearOnQuit,
            resourceMetricsProvider: { customInput }
        )
        XCTAssertEqual(controller.resourceState.snapshot.retentionPolicy, .clearOnQuit)
        CCXL10n.withLanguageForTesting(.en) {
            let items = Dictionary(
                uniqueKeysWithValues: controller.resourceState.snapshot
                    .guideItems(automaticallyChecksForUpdates: false)
                    .map { ($0.kind, $0) }
            )
            XCTAssertTrue(items[.memory]?.detail.contains("RAM-only") == true)
            XCTAssertTrue(items[.storage]?.detail.contains("No snip cache on disk") == true)
        }

        controller.updateHistoryPrivacy(retention: .disabled, concealClipboard: false)
        XCTAssertEqual(controller.resourceState.snapshot.retentionPolicy, .disabled)
        CCXL10n.withLanguageForTesting(.en) {
            let items = Dictionary(
                uniqueKeysWithValues: controller.resourceState.snapshot
                    .guideItems(automaticallyChecksForUpdates: false)
                    .map { ($0.kind, $0) }
            )
            XCTAssertTrue(items[.memory]?.detail.contains("History off") == true)
            XCTAssertTrue(items[.storage]?.detail.contains("No snip cache on disk") == true)
        }
    }

    func testClearOnQuitTerminateClearsOwnedPasteboardAndPreservesThirdPartyPasteboard() async throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        clipboardStore.retentionPolicy = .clearOnQuit
        let arbiter = ActivityArbiter()
        let pasteDir = tempRoot.appendingPathComponent("QuitOwnedPasteboard", isDirectory: true)

        var updatedCount = 0
        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            pasteboardDirectoryProvider: { pasteDir }
        )
        coordinator.onClipboardOrHistoryUpdated = {
            updatedCount += 1
        }

        // 1. Copy recording to pasteboard under .clearOnQuit, then terminate:
        //    both the staged recording file AND CCX's owned pasteboard entry must be cleared.
        let firstRecording = try makeRecordingResult(name: "quit-owned.mp4", format: .mp4, contents: "OWNED-VIDEO")
        coordinator.copyRecordingToPasteboard(firstRecording)
        await waitUntil { updatedCount == 1 && arbiter.canTerminateNow }

        XCTAssertTrue(clipboardStore.ownsCurrentPasteboardContent)
        XCTAssertTrue(clipboardStore.hasPasteboardContent)

        coordinator.clearPasteboardRecordingsIfNeededOnTerminate()
        let remainingAfterFirst = (try? FileManager.default.contentsOfDirectory(at: pasteDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(remainingAfterFirst.isEmpty)
        XCTAssertFalse(clipboardStore.ownsCurrentPasteboardContent)
        XCTAssertFalse(clipboardStore.hasPasteboardContent)

        // 2. Copy recording, then third-party app overwrites pasteboard before terminate:
        //    staged file is cleared, but third-party pasteboard content is strictly preserved.
        let secondRecording = try makeRecordingResult(name: "quit-external.mp4", format: .mp4, contents: "SECOND-VIDEO")
        coordinator.copyRecordingToPasteboard(secondRecording)
        await waitUntil { updatedCount == 2 && arbiter.canTerminateNow }
        XCTAssertTrue(clipboardStore.ownsCurrentPasteboardContent)

        pasteboard.writeString("Third-Party Clipboard Text")
        XCTAssertFalse(clipboardStore.ownsCurrentPasteboardContent)

        coordinator.clearPasteboardRecordingsIfNeededOnTerminate()
        let remainingAfterSecond = (try? FileManager.default.contentsOfDirectory(at: pasteDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(remainingAfterSecond.isEmpty)
        XCTAssertTrue(clipboardStore.hasPasteboardContent)
        XCTAssertEqual(pasteboard.string(), "Third-Party Clipboard Text")
    }

    func testExpiredEntriesPrunedCallbackPrunesAgedPasteboardRecordings() throws {
        let pasteboard = InMemoryClipboardPasteboard()
        let clipboardStore = ClipboardStore(pasteboard: pasteboard, userDefaults: userDefaults)
        clipboardStore.retentionPolicy = .clearAfter24Hours
        let arbiter = ActivityArbiter()
        let pasteDir = tempRoot.appendingPathComponent("ExpiredPasteboard", isDirectory: true)
        XCTAssertTrue(AtomicFileWriter.ensurePrivateDirectory(at: pasteDir))

        let coordinator = AppFileSaveCoordinator(
            clipboardStore: clipboardStore,
            activityArbiter: arbiter,
            userDefaults: userDefaults,
            pasteboardDirectoryProvider: { pasteDir }
        )

        let recordingURL = pasteDir.appendingPathComponent("CCX-aged.mp4")
        try Data("AGED-CLIP".utf8).write(to: recordingURL)
        PrivateFileSecurity.restrictRegularFilePermissions(at: recordingURL, mode: 0o600)

        let futureNow = Date().addingTimeInterval(ClipboardStore.retention24HoursInterval + 120)
        var callbackCount = 0
        clipboardStore.onExpiredEntriesPruned = {
            callbackCount += 1
            coordinator.schedulePruneExpiredPasteboardRecordings(
                olderThan: ClipboardStore.retention24HoursInterval,
                now: futureNow
            )
        }

        // First verify a current-time prune keeps the fresh file intact.
        coordinator.schedulePruneExpiredPasteboardRecordings(
            olderThan: ClipboardStore.retention24HoursInterval,
            now: Date()
        )
        coordinator.flushPasteboardCleanupForTesting()
        XCTAssertTrue(FileManager.default.fileExists(atPath: recordingURL.path))

        // Triggering 24h expiry pruning fires onExpiredEntriesPruned and removes aged pasteboard recordings.
        clipboardStore.pruneExpiredHistoryIfNeeded(now: futureNow)
        coordinator.flushPasteboardCleanupForTesting()
        XCTAssertEqual(callbackCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordingURL.path))
    }
}
