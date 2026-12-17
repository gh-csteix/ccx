import AppKit
import CoreGraphics
import Darwin
import Foundation
import os
@testable import CCXCore
import XCTest

final class ClipboardAndProcessHardeningTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for dir in tempDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ccx-clip-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    func testRecordingCopyPreservesSourceAndRefusesExistingDestinationsAndLinks() throws {
        let root = try makeTempDirectory()
        let cache = root.appendingPathComponent("private")
        XCTAssertTrue(PrivateFileSecurity.ensurePrivateDirectory(at: cache))
        let source = root.appendingPathComponent("source.mp4")
        let dest = cache.appendingPathComponent("copy.mp4")
        let data = Data("test recording".utf8)
        try data.write(to: source)
        try PrivateFileSecurity.copyPrivateFileExclusively(from: source, to: dest)
        XCTAssertTrue(PrivateFileSecurity.isOwnedRegularFile(at: dest, requireMode: 0o600, allowHardLinks: false))
        XCTAssertEqual(try Data(contentsOf: dest), data)
        try Data("changed".utf8).write(to: source)
        XCTAssertThrowsError(try PrivateFileSecurity.copyPrivateFileExclusively(from: source, to: dest))
        XCTAssertEqual(try Data(contentsOf: dest), data)
        let link = cache.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try PrivateFileSecurity.copyPrivateFileExclusively(from: source, to: link))
        XCTAssertThrowsError(try PrivateFileSecurity.copyPrivateFileExclusively(from: link, to: cache.appendingPathComponent("other")))
        XCTAssertEqual(try Data(contentsOf: source), Data("changed".utf8))
    }

    // MARK: - [P0] Clipboard Privacy Boundary & Bounded Peek

    @MainActor
    func testExternalConcealedAndTransientPasteboardNeverReadIntoMemoryOrPinned() throws {
        @MainActor
        final class SpyPasteboard: ClipboardPasteboard {
            var changeCount = 1
            var stringReads = 0
            var imageDataReads = 0
            var fileURLReads = 0
            var concealed = false
            var storedString: String?
            var storedPNG: Data?

            func clearContents() {
                storedString = nil
                storedPNG = nil
                concealed = false
                changeCount += 1
            }

            @discardableResult
            func writeData(_ items: [(NSPasteboard.PasteboardType, Data)]) -> Bool {
                storedString = nil
                storedPNG = items.first(where: { $0.0 == .png })?.1
                concealed = items.contains(where: { ClipboardStore.concealmentPasteboardTypes.contains($0.0) })
                changeCount += 1
                return true
            }

            @discardableResult
            func writeString(_ string: String) -> Bool {
                writeString(string, concealed: false)
            }

            @discardableResult
            func writeString(_ string: String, concealed: Bool) -> Bool {
                storedPNG = nil
                storedString = string
                self.concealed = concealed
                changeCount += 1
                return true
            }

            func hasImageData() -> Bool {
                imageDataReads += 1
                return storedPNG != nil
            }

            func hasConcealedOrTransientContent() -> Bool {
                concealed
            }

            func data(forType type: NSPasteboard.PasteboardType) -> Data? {
                if type == .png || type == .tiff {
                    imageDataReads += 1
                    return type == .png ? storedPNG : nil
                }
                return nil
            }

            func string() -> String? {
                stringReads += 1
                return storedString
            }

            func readImageFileURLs() -> [URL] {
                fileURLReads += 1
                return []
            }
        }

        let spy = SpyPasteboard()
        let store = ClipboardStore(pasteboard: spy)

        // Simulate 1Password writing a concealed password directly to pasteboard (CCX does not own changeCount).
        spy.storedString = "SuperSecretPassword!123"
        spy.concealed = true
        spy.changeCount += 1

        XCTAssertEqual(store.peekPinBadge(), .empty)
        XCTAssertNil(store.cachedClipboardIdentityIfKnown())
        XCTAssertNil(store.readPinPayload())
        XCTAssertNil(store.readPinPayloadWithIdentity())
        XCTAssertEqual(spy.stringReads, 0, "Concealed third-party text must never be read into CCX memory")
        XCTAssertEqual(spy.imageDataReads, 0)
        XCTAssertEqual(spy.fileURLReads, 0)

        // Simulate third-party app writing a concealed PNG image.
        let img = makeTestImage(width: 8, height: 8) { _, _ in (220, 40, 40, 255) }
        let png = try XCTUnwrap(ClipboardStore.encodePNG(img, scale: 2))
        spy.storedString = nil
        spy.storedPNG = png
        spy.concealed = true
        spy.changeCount += 1

        XCTAssertEqual(store.peekPinBadge(), .empty)
        XCTAssertNil(store.cachedClipboardIdentityIfKnown())
        XCTAssertNil(store.readPinPayload())
        XCTAssertEqual(spy.imageDataReads, 0, "Concealed third-party image must never be read or decoded")

        // Verify InMemoryClipboardPasteboard with individual ConcealedType and TransientType markers.
        let pb = InMemoryClipboardPasteboard()
        let memStore = ClipboardStore(pasteboard: pb)

        pb.writeStringForTesting("password-only-concealed", markers: [ClipboardStore.concealedPasteboardType])
        XCTAssertEqual(memStore.peekPinBadge(), .empty)
        XCTAssertNil(memStore.readPinPayload())
        XCTAssertNil(memStore.cachedClipboardIdentityIfKnown())

        pb.writeStringForTesting("otp-only-transient", markers: [ClipboardStore.transientPasteboardType])
        XCTAssertEqual(memStore.peekPinBadge(), .empty)
        XCTAssertNil(memStore.readPinPayload())
        XCTAssertNil(memStore.cachedClipboardIdentityIfKnown())

        pb.writeData([(.png, png), (ClipboardStore.concealedPasteboardType, Data())])
        XCTAssertEqual(memStore.peekPinBadge(), .empty)
        XCTAssertNil(memStore.readPinPayload())

        // CCX's own Private Clipboard writes remain readable/identifiable while CCX owns changeCount.
        memStore.concealFromClipboardManagers = true
        let entry = try XCTUnwrap(memStore.recordAndCopyImage(img, scale: 2, screenRect: .zero))
        XCTAssertTrue(memStore.ownsCurrentPasteboardContent)
        XCTAssertEqual(memStore.peekPinBadge(), .image)
        XCTAssertEqual(memStore.cachedClipboardIdentityIfKnown(), entry.pinIdentity)
        XCTAssertNotNil(memStore.readPinPayload())

        memStore.copyText("ccx-own-ocr-text")
        XCTAssertTrue(memStore.ownsCurrentPasteboardContent)
        XCTAssertEqual(memStore.peekPinBadge(), .text)
        XCTAssertEqual(memStore.cachedClipboardIdentityIfKnown(), .text("ccx-own-ocr-text"))

        // Once a third-party password manager overwrites the pasteboard, CCX immediately blocks reading it.
        pb.writeStringForTesting("external-1password-secret", markers: [ClipboardStore.concealedPasteboardType])
        XCTAssertFalse(memStore.ownsCurrentPasteboardContent)
        XCTAssertEqual(memStore.peekPinBadge(), .empty)
        XCTAssertNil(memStore.readPinPayload())
        XCTAssertNil(memStore.cachedClipboardIdentityIfKnown())

        // Isolated real NSPasteboard verification when the pasteboard server is available.
        let uniquePB = NSPasteboard.withUniqueName()
        defer { uniquePB.releaseGlobally() }
        let sysStore = ClipboardStore(pasteboard: SystemClipboardPasteboard(uniquePB))
        let thirdPartyItem = NSPasteboardItem()
        thirdPartyItem.setString("TopSecretFromKeychain", forType: .string)
        thirdPartyItem.setData(Data(), forType: ClipboardStore.concealedPasteboardType)
        uniquePB.clearContents()
        if uniquePB.writeObjects([thirdPartyItem]), uniquePB.pasteboardItems?.isEmpty == false {
            XCTAssertEqual(sysStore.peekPinBadge(), .empty)
            XCTAssertNil(sysStore.readPinPayload())
            XCTAssertNil(sysStore.cachedClipboardIdentityIfKnown())
        }
    }

    @MainActor
    func testBoundedTextBadgeClassificationAndRemoteFileURLFilter() throws {
        // Multi-MB ASCII text, whitespace, CJK text, and padded hex color classify cleanly in bounded time.
        let hugeASCII = Data(repeating: 0x41, count: 4 * 1024 * 1024)
        XCTAssertEqual(ClipboardStore.classifyUTF8TextBadge(from: hugeASCII), .text)

        let hugeSpaces = Data(repeating: 0x20, count: 4 * 1024 * 1024)
        XCTAssertEqual(ClipboardStore.classifyUTF8TextBadge(from: hugeSpaces), .empty)

        let hugeCJK = Data(("   " + String(repeating: "截", count: 100_000)).utf8)
        XCTAssertEqual(ClipboardStore.classifyUTF8TextBadge(from: hugeCJK), .text)

        let unicodeWSPlusCJK = Data((String(repeating: "\u{3000}", count: 2_000) + "测试").utf8)
        XCTAssertEqual(ClipboardStore.classifyUTF8TextBadge(from: unicodeWSPlusCJK), .text)

        let paddedColor = Data((String(repeating: " ", count: 6_000) + "#12AB34" + String(repeating: "\n", count: 500)).utf8)
        XCTAssertEqual(
            ClipboardStore.classifyUTF8TextBadge(from: paddedColor),
            .color(CCXColorSample(red: 0x12, green: 0xAB, blue: 0x34))
        )

        let hugeStringSpaces = String(repeating: " ", count: 500_000)
        XCTAssertEqual(ClipboardStore.classifyTextBadge(from: hugeStringSpaces), .empty)
        let hugeStringText = "  " + String(repeating: "Z", count: 500_000)
        XCTAssertEqual(ClipboardStore.classifyTextBadge(from: hugeStringText), .text)

        // Extension-based image URL classification without remote filesystem probes.
        XCTAssertTrue(SystemClipboardPasteboard.isImageFileURLWithoutRemoteProbe(URL(fileURLWithPath: "/Volumes/SMBShare/photo.png")))
        XCTAssertTrue(SystemClipboardPasteboard.isImageFileURLWithoutRemoteProbe(URL(fileURLWithPath: "/Volumes/SMBShare/shot.heic")))
        XCTAssertFalse(SystemClipboardPasteboard.isImageFileURLWithoutRemoteProbe(URL(fileURLWithPath: "/Volumes/SMBShare/video.mp4")))
        XCTAssertFalse(SystemClipboardPasteboard.isImageFileURLWithoutRemoteProbe(URL(fileURLWithPath: "/Volumes/SMBShare/extensionless")))
        XCTAssertFalse(SystemClipboardPasteboard.isImageFileURLWithoutRemoteProbe(URL(fileURLWithPath: "/Network/Server/file")))
        XCTAssertFalse(SystemClipboardPasteboard.isImageFileURLWithoutRemoteProbe(URL(fileURLWithPath: "/net/host/file")))
        XCTAssertFalse(SystemClipboardPasteboard.isImageFileURLWithoutRemoteProbe(URL(string: "https://example.com/photo.png")!))

        // Local extensionless files: directories and plain text are rejected, real PNG magic bytes accepted.
        let dir = try makeTempDirectory()
        XCTAssertFalse(SystemClipboardPasteboard.isImageFileURLWithoutRemoteProbe(dir))

        let plainNoExt = dir.appendingPathComponent("notes-file")
        try Data("just plain text bytes".utf8).write(to: plainNoExt)
        XCTAssertFalse(SystemClipboardPasteboard.isImageFileURLWithoutRemoteProbe(plainNoExt))

        let pngNoExt = dir.appendingPathComponent("raw-png-no-ext")
        let img = makeTestImage(width: 4, height: 4) { _, _ in (10, 20, 30, 255) }
        try XCTUnwrap(ClipboardStore.encodePNG(img, scale: 1)).write(to: pngNoExt)
        XCTAssertTrue(SystemClipboardPasteboard.isImageFileURLWithoutRemoteProbe(pngNoExt))
    }

    // MARK: - [P1] ClipboardStore Ordering, Compaction & Narrow-Tall Thumbnail

    @MainActor
    func testRecordAndCopyImageStampsChangeCountAfterWriteAndSkipsRedundantDecodeForCompactImage() throws {
        let pb = InMemoryClipboardPasteboard()
        let store = ClipboardStore(maxHistoryCount: 5, pasteboard: pb, historyDirectoryURL: nil)

        let compactImg = makeTestImage(width: 32, height: 24) { _, _ in (40, 160, 220, 255) }
        XCTAssertFalse(ClipboardStore.isOversizedBackingImage(compactImg))

        var observedUnchangedInCallback = false
        store.onHistoryChanged = {
            observedUnchangedInCallback = !store.hasClipboardChangedSinceLatestSnip
                && store.ownsCurrentPasteboardContent
                && store.peekPinBadge() == .image
        }

        let compactEntry = try XCTUnwrap(
            store.recordAndCopyImage(compactImg, scale: 2, screenRect: CGRect(x: 0, y: 0, width: 16, height: 12))
        )
        XCTAssertTrue(observedUnchangedInCallback)
        XCTAssertFalse(store.hasClipboardChangedSinceLatestSnip, "hasClipboardChangedSinceLatestSnip must be false immediately after recordAndCopyImage")
        XCTAssertTrue(store.ownsCurrentPasteboardContent)
        XCTAssertEqual(store.peekPinBadge(), .image)
        XCTAssertEqual(store.cachedClipboardIdentityIfKnown(), compactEntry.pinIdentity)
        // Compact image skips synchronous MainActor PNG re-decode round-trip.
        XCTAssertTrue(compactEntry.image === compactImg)

        // Undetached sub-image crop from a large bitmap still compacts to drop oversized stride.
        let wideCanvas = makeTestImage(width: 1000, height: 600) { _, _ in (220, 80, 40, 255) }
        let cropped = try XCTUnwrap(wideCanvas.cropping(to: CGRect(x: 10, y: 10, width: 40, height: 40)))
        XCTAssertTrue(ClipboardStore.isOversizedBackingImage(cropped))

        let compactedEntry = try XCTUnwrap(store.recordAndCopyImage(cropped, scale: 1, screenRect: .zero))
        XCTAssertTrue(compactedEntry.image !== cropped)
        XCTAssertFalse(ClipboardStore.isOversizedBackingImage(try XCTUnwrap(compactedEntry.image)))
        XCTAssertFalse(store.hasClipboardChangedSinceLatestSnip)

        // External clipboard write flips hasClipboardChangedSinceLatestSnip to true.
        pb.writeString("copied elsewhere")
        XCTAssertTrue(store.hasClipboardChangedSinceLatestSnip)
    }

    func testNarrowTallThumbnailMaterializesFreshContextWithoutRetainingTallSourceProvider() throws {
        let tallNarrow = makeTestImage(width: 60, height: 5_000) { _, y in
            y < 120 ? (240, 20, 20, 255) : (20, 20, 240, 255)
        }
        let entry = SnipHistoryEntry(image: tallNarrow, scale: 2, screenRect: .zero)
        XCTAssertEqual(entry.thumbnail.width, 60)
        XCTAssertEqual(entry.thumbnail.height, 120)
        XCTAssertTrue(entry.thumbnail.dataProvider !== tallNarrow.dataProvider)

        let thumbData = try XCTUnwrap(entry.thumbnail.dataProvider?.data as Data?)
        let sourceData = try XCTUnwrap(tallNarrow.dataProvider?.data as Data?)
        XCTAssertLessThan(thumbData.count, sourceData.count / 10)
        XCTAssertGreaterThan(CCXColorSample.samplePixel(from: entry.thumbnail, pixelX: 10, pixelY: 10)?.red ?? 0, 200)
    }

    // MARK: - [P2] PermissionManager Process SIGKILL & TimeoutRace, SnipHistoryPersistence removeAllChildren

    func testPermissionManagerRunProcessSigkillsStubbornChildAndTimesOutShareableDisplays() async throws {
        let dir = try makeTempDirectory()
        let pidFile = dir.appendingPathComponent("child.pid")

        let succeeded = await PermissionManager.runProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo $$ > '\(pidFile.path)'; trap '' TERM; sleep 30"],
            timeout: .milliseconds(150),
            killGracePeriod: .milliseconds(100)
        )
        XCTAssertFalse(succeeded)

        // Wait briefly past killGracePeriod and confirm child PID was killed by SIGKILL.
        try await Task.sleep(for: .milliseconds(250))
        if let pidText = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let childPID = Int32(pidText),
           childPID > 0
        {
            XCTAssertNotEqual(Darwin.kill(childPID, 0), 0, "Stubborn child ignoring SIGTERM must be terminated via SIGKILL")
        }

        // Hanging ScreenCaptureKit probe times out promptly instead of stalling.
        let start = Date()
        let liveGranted = await PermissionManager.hasLiveShareableDisplays(timeout: .milliseconds(60)) {
            try? await Task.sleep(for: .seconds(10))
            return true
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(liveGranted)
        XCTAssertLessThan(elapsed, 1.0)
    }

    @MainActor
    func testVerifyScreenRecordingLiveTimeoutPreservesExistingOverrideAndNil() async {
        defer { PermissionManager.resetScreenRecordingOverrideForTesting() }

        // 1. Starting from `nil`, a timed-out probe must leave the override `nil` and fall back to preflight.
        PermissionManager.resetScreenRecordingOverrideForTesting()
        let preflight = PermissionManager.currentStatus().screenRecording
        let rawTimeoutResult = await PermissionManager.probeLiveShareableDisplays(timeout: .milliseconds(40)) {
            try? await Task.sleep(for: .seconds(10))
            return false
        }
        XCTAssertNil(rawTimeoutResult)

        let timeoutFromNil = await PermissionManager.verifyScreenRecordingLive(timeout: .milliseconds(40)) {
            try? await Task.sleep(for: .seconds(10))
            return false
        }
        XCTAssertNil(PermissionManager.liveScreenRecordingOverrideForTesting)
        XCTAssertEqual(timeoutFromNil, preflight)
        XCTAssertEqual(PermissionManager.currentStatus().screenRecording, preflight)

        // 2. Starting from an existing `true` override, a timeout must not poison it to `false`.
        PermissionManager.setScreenRecordingVerified(true)
        let timeoutFromTrue = await PermissionManager.verifyScreenRecordingLive(timeout: .milliseconds(40)) {
            try? await Task.sleep(for: .seconds(10))
            return false
        }
        XCTAssertEqual(PermissionManager.liveScreenRecordingOverrideForTesting, true)
        XCTAssertTrue(timeoutFromTrue)
        XCTAssertTrue(PermissionManager.currentStatus().screenRecording)

        // 3. Definite non-cancelled probe results still update the override normally.
        let definiteFalse = await PermissionManager.verifyScreenRecordingLive(timeout: .seconds(2)) {
            false
        }
        XCTAssertEqual(PermissionManager.liveScreenRecordingOverrideForTesting, false)
        XCTAssertFalse(definiteFalse)
        XCTAssertFalse(PermissionManager.currentStatus().screenRecording)

        let definiteTrue = await PermissionManager.verifyScreenRecordingLive(timeout: .seconds(2)) {
            true
        }
        XCTAssertEqual(PermissionManager.liveScreenRecordingOverrideForTesting, true)
        XCTAssertTrue(definiteTrue)
        XCTAssertTrue(PermissionManager.currentStatus().screenRecording)
    }

    @MainActor
    func testVerifyScreenRecordingLiveCancellationPreservesExistingOverrideAndNil() async {
        defer { PermissionManager.resetScreenRecordingOverrideForTesting() }

        // 1. Cancelling an in-flight probe must preserve an existing `true` override.
        PermissionManager.setScreenRecordingVerified(true)
        let startedTrue = AsyncStream<Void>.makeStream()
        let taskFromTrue = Task { @MainActor in
            await PermissionManager.verifyScreenRecordingLive(timeout: .seconds(5)) {
                startedTrue.continuation.yield()
                startedTrue.continuation.finish()
                try? await Task.sleep(for: .seconds(10))
                return false
            }
        }
        for await _ in startedTrue.stream { break }
        taskFromTrue.cancel()
        let cancelledFromTrue = await taskFromTrue.value
        XCTAssertEqual(PermissionManager.liveScreenRecordingOverrideForTesting, true)
        XCTAssertTrue(cancelledFromTrue)
        XCTAssertTrue(PermissionManager.currentStatus().screenRecording)

        // 2. Cancelling an in-flight probe from `nil` must keep `nil` and return preflight.
        PermissionManager.resetScreenRecordingOverrideForTesting()
        let preflight = PermissionManager.currentStatus().screenRecording
        let startedNil = AsyncStream<Void>.makeStream()
        let taskFromNil = Task { @MainActor in
            await PermissionManager.verifyScreenRecordingLive(timeout: .seconds(5)) {
                startedNil.continuation.yield()
                startedNil.continuation.finish()
                try? await Task.sleep(for: .seconds(10))
                return false
            }
        }
        for await _ in startedNil.stream { break }
        taskFromNil.cancel()
        let cancelledFromNil = await taskFromNil.value
        XCTAssertNil(PermissionManager.liveScreenRecordingOverrideForTesting)
        XCTAssertEqual(cancelledFromNil, preflight)
        XCTAssertEqual(PermissionManager.currentStatus().screenRecording, preflight)

        // 3. Even a pre-cancelled task whose probe would return `false` must not poison a `true` override.
        PermissionManager.setScreenRecordingVerified(true)
        let probeRan = OSAllocatedUnfairLock(initialState: false)
        let preCancelledTask = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await PermissionManager.verifyScreenRecordingLive(timeout: .seconds(5)) {
                probeRan.withLock { $0 = true }
                return false
            }
        }
        let preCancelledResult = await preCancelledTask.value
        XCTAssertFalse(probeRan.withLock { $0 })
        XCTAssertEqual(PermissionManager.liveScreenRecordingOverrideForTesting, true)
        XCTAssertTrue(preCancelledResult)
    }

    func testSnipHistoryRemoveAllChildrenRemovesOwnedSubdirsAndUnlinksSymlinksSafely() throws {
        let dir = try makeTempDirectory()
        let externalDir = try makeTempDirectory()
        let sentinel = externalDir.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: sentinel)

        let childFile = dir.appendingPathComponent("entry.png")
        let childSubdir = dir.appendingPathComponent("nested-dir", isDirectory: true)
        let nestedFile = childSubdir.appendingPathComponent("inner.txt")
        let childSymlink = dir.appendingPathComponent("link-out")
        try Data("png".utf8).write(to: childFile)
        try FileManager.default.createDirectory(at: childSubdir, withIntermediateDirectories: true)
        try Data("inner".utf8).write(to: nestedFile)
        try FileManager.default.createSymbolicLink(at: childSymlink, withDestinationURL: externalDir)

        SnipHistoryDiskStore.removeAllChildren(in: dir)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path), "External symlink target must stay untouched")
    }
}
