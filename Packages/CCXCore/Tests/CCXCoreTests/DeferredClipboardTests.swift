import AppKit
@testable import CCXCore
import os
import XCTest

@MainActor
final class DeferredClipboardTests: XCTestCase {
    private func image(width: Int = 1280, height: Int = 720) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(gray: 0.75, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    func testImmediatePasteAndDiskHistoryUseSamePNGWithPrivateMarkers() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let system = SystemClipboardPasteboard(pasteboard)
        let store = ClipboardStore(pasteboard: system, historyDirectoryURL: directory)
        store.concealFromClipboardManagers = true
        let input = try image()
        XCTAssertNotNil(store.deferredImage(for: input, scale: 2))
        XCTAssertNil(store.deferredImage(for: try image(width: 80, height: 40), scale: 1))
        let result = store.recordAndCopyImageWithResult(input, scale: 2, screenRect: .zero)
        XCTAssertTrue(result.copied)
        let entry = try XCTUnwrap(result.entry)
        let revision = pasteboard.changeCount
        XCTAssertTrue(store.ownsCurrentPasteboardContent)
        XCTAssertEqual(store.cachedClipboardIdentityIfKnown(), entry.pinIdentity)
        XCTAssertTrue(system.hasConcealedOrTransientContent())
        let bytes = try XCTUnwrap(pasteboard.data(forType: .png))
        let (decoded, scale) = try XCTUnwrap(ClipboardStore.decode(bytes))
        XCTAssertEqual(decoded.width, input.width)
        XCTAssertEqual(decoded.height, input.height)
        XCTAssertEqual(scale, 2, accuracy: 0.01)
        XCTAssertNotNil(pasteboard.data(forType: .tiff))
        store.flushPendingPersistence()
        let file = directory.appendingPathComponent("\(entry.id.uuidString).png")
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(pasteboard.changeCount, revision)
        XCTAssertTrue(store.ownsCurrentPasteboardContent)
    }

    func testSupersededEncodingCannotOverwriteAnotherWriterOrResurrectAClear() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let system = SystemClipboardPasteboard(pasteboard)
        for clear in [false, true] {
            let gate = DispatchSemaphore(value: 0)
            let encoded = OSAllocatedUnfairLock(initialState: false)
            let pending = DeferredClipboardImage(image: try image(), scale: 1) { image, scale in
                _ = gate.wait(timeout: .now() + 3)
                encoded.withLock { $0 = !Thread.isMainThread }
                return ClipboardStore.encodePNG(image, scale: scale)
            }
            XCTAssertTrue(system.writeDeferredImage(pending, concealed: false) { XCTFail("Superseded copy failed") })
            XCTAssertFalse(encoded.withLock { $0 })
            if clear {
                system.clearContents()
            } else {
                pasteboard.clearContents()
                XCTAssertTrue(pasteboard.setString("Newer text", forType: .string))
            }
            let revision = pasteboard.changeCount
            gate.signal()
            await withCheckedContinuation { continuation in
                pending.whenReady { continuation.resume() }
            }
            XCTAssertTrue(encoded.withLock { $0 })
            XCTAssertEqual(pasteboard.changeCount, revision)
            XCTAssertNil(pasteboard.data(forType: .png))
            XCTAssertEqual(pasteboard.string(forType: .string), clear ? nil : "Newer text")
        }
    }

    func testTerminationFlushAndImmediateTIFFOnlyRead() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let store = ClipboardStore(pasteboard: SystemClipboardPasteboard(pasteboard))
        XCTAssertTrue(store.copyImage(try image(), scale: 2))
        let bytes = try XCTUnwrap(pasteboard.data(forType: .tiff))
        XCTAssertEqual(try XCTUnwrap(ClipboardStore.decode(bytes)).0.width, 1280)
        XCTAssertTrue(store.copyImage(try image(width: 1400), scale: 1))
        let revision = pasteboard.changeCount
        store.handleApplicationWillTerminate()
        let png = try XCTUnwrap(pasteboard.data(forType: .png))
        XCTAssertEqual(try XCTUnwrap(ClipboardStore.decode(png)).0.width, 1400)
        XCTAssertEqual(pasteboard.changeCount, revision)
    }

    func testBurstDropsQueuedImagesAsSoonAsTheyLeaveHistory() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let disk = SnipHistoryDiskStore(directoryURL: url)
        let image = try image()
        let gate = DispatchSemaphore(value: 0)
        let first = DeferredClipboardImage(image: image, scale: 1) { image, scale in
            _ = gate.wait(timeout: .now() + 5)
            return ClipboardStore.encodePNG(image, scale: scale)
        }
        defer { gate.signal() }
        func enqueue(
            _ input: DeferredClipboardImage,
            keeping previous: [SnipHistoryManifestRecord]
        ) -> SnipHistoryManifestRecord {
            let entry = SnipHistoryEntry(image: image, scale: 1, screenRect: .zero)
            let record = SnipHistoryManifestRecord(
                id: entry.id, timestamp: entry.timestamp, scale: 1, screenRect: .zero
            )
            disk.save(entry: entry, manifest: [record] + previous, deferredPNG: input)
            return record
        }

        let active = enqueue(first, keeping: [])
        weak var queued: DeferredClipboardImage?
        do {
            let input = DeferredClipboardImage(image: image, scale: 1)
            queued = input
            _ = enqueue(input, keeping: [active])
        }
        XCTAssertNotNil(queued)
        let latest = enqueue(DeferredClipboardImage(image: image, scale: 1), keeping: [active])
        XCTAssertNil(queued, "An evicted copy must not wait behind the active disk writer")
        gate.signal()
        disk.flush()
        let files = try FileManager.default.contentsOfDirectory(atPath: url.path)
        XCTAssertEqual(Set(files), ["index.json", "\(active.id.uuidString).png", "\(latest.id.uuidString).png"])
    }

    func testLatePNGIsAvailableWithoutAnEarlyPasteAndDoesNotChangeOwnership() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let system = SystemClipboardPasteboard(pasteboard)
        let pending = DeferredClipboardImage(image: try image(), scale: 2)
        XCTAssertTrue(system.writeDeferredImage(pending, concealed: false) { XCTFail("Copy failed") })
        let revision = pasteboard.changeCount
        await withCheckedContinuation { continuation in
            pending.whenReady { continuation.resume() }
        }
        XCTAssertEqual(pasteboard.changeCount, revision)
        XCTAssertEqual(try XCTUnwrap(pasteboard.data(forType: .png)), pending.png())
        XCTAssertTrue(system.materializePendingImage())
        XCTAssertEqual(pasteboard.changeCount, revision)
    }

    func testFailedPNGCanStillBePastedAsTIFFWithoutRewritingTheClipboard() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let system = SystemClipboardPasteboard(pasteboard)
        let pending = DeferredClipboardImage(image: try image(), scale: 2) { _, _ in nil }
        XCTAssertTrue(system.writeDeferredImage(pending, concealed: true) { XCTFail("TIFF should still be usable") })
        let revision = pasteboard.changeCount
        await withCheckedContinuation { continuation in
            pending.whenReady { continuation.resume() }
        }
        let tiff = try XCTUnwrap(pasteboard.data(forType: .tiff))
        let decoded = try XCTUnwrap(ClipboardStore.decode(tiff))
        XCTAssertEqual(decoded.0.width, 1280)
        XCTAssertEqual(decoded.1, 2, accuracy: 0.01)
        XCTAssertTrue(system.hasConcealedOrTransientContent())
        XCTAssertEqual(pasteboard.changeCount, revision)
    }

    func testOneBackgroundEncodeAcrossConcurrentReadersAndTIFFFallback() async throws {
        let input = try image()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let pending = DeferredClipboardImage(image: input, scale: 1) { image, scale in
            calls.withLock { $0 += 1 }
            return ClipboardStore.encodePNG(image, scale: scale)
        }
        async let first = Task.detached { pending.png() }.value
        async let second = Task.detached { pending.png() }.value
        let results = await (first, second)
        XCTAssertNotNil(results.0)
        XCTAssertEqual(results.0, results.1)
        XCTAssertEqual(calls.withLock { $0 }, 1)
        let failed = DeferredClipboardImage(image: input, scale: 1) { _, _ in nil }
        XCTAssertNil(failed.png())
        XCTAssertNotNil(failed.tiff())
    }
}
