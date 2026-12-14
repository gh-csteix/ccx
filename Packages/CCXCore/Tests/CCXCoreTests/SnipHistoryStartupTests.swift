import AppKit
@testable import CCXCore
import XCTest

@MainActor
final class SnipHistoryStartupTests: XCTestCase {
    private func image(width: Int = 360, height: Int = 240, gray: CGFloat = 0.4) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func makeStore(_ directory: URL, limit: Int = 3) -> ClipboardStore {
        ClipboardStore(
            maxHistoryCount: limit, pasteboard: InMemoryClipboardPasteboard(), historyDirectoryURL: directory
        )
    }

    private func records(in directory: URL) throws -> [SnipHistoryManifestRecord] {
        let data = try Data(contentsOf: directory.appendingPathComponent("index.json"))
        return try JSONDecoder().decode([SnipHistoryManifestRecord].self, from: data)
    }

    private func awaitHistory(_ store: ClipboardStore, count: Int) async throws {
        store.flushPendingPersistence()
        for _ in 0..<100 where store.history.count != count { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.history.count, count)
    }

    func testCaptureBeforeStartupDeliveryPreservesOlderOriginalsAndIndex() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = makeStore(directory)
        let original = try XCTUnwrap(first.recordSnip(image: image(gray: 0.3), scale: 2, screenRect: .zero))
        first.flushPendingPersistence()
        let originalURL = directory.appendingPathComponent("\(original.id.uuidString).png")
        let bytes = try Data(contentsOf: originalURL)

        // Do not yield the main actor between starting the load, capturing and flushing.
        let next = makeStore(directory)
        let newest = try XCTUnwrap(next.recordAndCopyImage(image(gray: 0.8), scale: 2, screenRect: .zero))
        next.flushPendingPersistence()
        XCTAssertEqual(try records(in: directory).map(\.id), [newest.id, original.id])
        XCTAssertEqual(try Data(contentsOf: originalURL), bytes)
        try await awaitHistory(next, count: 2)
        XCTAssertEqual(next.history.map(\.id), [newest.id, original.id])
        XCTAssertEqual(next.copyHistoryEntry(original), .copied)
    }

    func testBurstOnStartupRetainsNewestUpToLimitEvenBeforeMainActorDelivery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let seed = makeStore(directory)
        let input = try image()
        for _ in 0..<3 { seed.recordSnip(image: input, scale: 1, screenRect: .zero) }
        seed.flushPendingPersistence()
        let latest = try XCTUnwrap(seed.history.first)
        let store = makeStore(directory)
        let first = try XCTUnwrap(store.recordSnip(image: input, scale: 1, screenRect: .zero))
        let second = try XCTUnwrap(store.recordSnip(image: input, scale: 1, screenRect: .zero))
        store.handleApplicationWillTerminate()
        let kept = [second.id, first.id, latest.id]
        XCTAssertEqual(try records(in: directory).map(\.id), kept)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(Set(files), Set(["index.json"] + kept.map { "\($0.uuidString).png" }))
    }

    func testClearDuringStartupCannotRestorePreviouslyLoadedSnips() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let seed = makeStore(directory)
        let input = try image()
        seed.recordSnip(image: input, scale: 1, screenRect: .zero)
        seed.flushPendingPersistence()
        let store = makeStore(directory)
        store.clearHistory()
        let captured = try XCTUnwrap(store.recordSnip(image: input, scale: 1, screenRect: .zero))
        store.flushPendingPersistence()
        await Task.yield()
        XCTAssertEqual(try records(in: directory).map(\.id), [captured.id])
        XCTAssertEqual(store.history.map(\.id), [captured.id])
    }

    func testFailedIndexReplacementDoesNotEvictPreviouslySavedOriginal() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory, limit: 1)
        let first = try XCTUnwrap(store.recordSnip(image: image(), scale: 1, screenRect: .zero))
        store.flushPendingPersistence()
        let oldURL = directory.appendingPathComponent("\(first.id.uuidString).png")
        let oldBytes = try Data(contentsOf: oldURL)
        let index = directory.appendingPathComponent("index.json")
        try FileManager.default.removeItem(at: index)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        store.recordSnip(image: try image(gray: 0.9), scale: 1, screenRect: .zero)
        store.flushPendingPersistence()
        XCTAssertEqual(try Data(contentsOf: oldURL), oldBytes)
    }

    func testOversizedNewCaptureKeepsOlderDiskBackedEntries() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let seed = makeStore(directory, limit: 4)
        for _ in 0..<2 { seed.recordSnip(image: try image(), scale: 1, screenRect: .zero) }
        seed.flushPendingPersistence()
        let existing = seed.history.map(\.id)
        let store = ClipboardStore(
            maxHistoryCount: 4, pasteboard: InMemoryClipboardPasteboard(),
            historyDirectoryURL: directory, maxHistoryMemoryBytes: 1_048_576
        )
        try await awaitHistory(store, count: 2)
        XCTAssertTrue(store.history.allSatisfy { !$0.hasInMemoryFullImage })
        let large = try image(width: 2048, height: 1024)
        let newest = try XCTUnwrap(store.recordSnip(image: large, scale: 1, screenRect: .zero))
        store.flushPendingPersistence()
        XCTAssertEqual(store.history.map(\.id), [newest.id] + existing)
        XCTAssertEqual(try records(in: directory).map(\.id), [newest.id] + existing)
        XCTAssertTrue(store.history.allSatisfy { $0.image != nil })
    }
}
