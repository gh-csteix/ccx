import AppKit
import os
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

// MARK: - Private disk previews

extension SnipHistoryStartupTests {
    private func previewURL(_ directory: URL, _ entry: SnipHistoryEntry) -> URL {
        directory.appendingPathComponent(SnipHistoryPreviews.name(for: entry.id))
    }

    private func originalURL(_ directory: URL, _ entry: SnipHistoryEntry) -> URL {
        directory.appendingPathComponent("\(entry.id.uuidString).png")
    }

    func testWarmPreviewIsPrivateSurvivesRestartAndEvictsWithItsOriginal() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let seed = makeStore(directory, limit: 1)
        let input = try image(width: 2000, height: 1200)
        let entry = try XCTUnwrap(seed.recordSnip(image: input, scale: 2, screenRect: .zero))
        seed.flushPendingPersistence()
        let preview = previewURL(directory, entry)
        let original = originalURL(directory, entry)
        let originalBytes = try Data(contentsOf: original)
        let previewBytes = try Data(contentsOf: preview)
        XCTAssertTrue(PrivateFileSecurity.isOwnedRegularFile(at: preview, requireMode: 0o600))
        XCTAssertLessThanOrEqual(previewBytes.count, 128 * 1024)
        let version = try XCTUnwrap(PrivateFileSecurity.privateFileVersion(at: preview, maxBytes: 128 * 1024))
        let index = directory.appendingPathComponent("index.json")
        let indexVersion = try XCTUnwrap(PrivateFileSecurity.privateFileVersion(at: index, maxBytes: 2_000_000))
        XCTAssertNotNil(try records(in: directory).first?.previewVersion)

        let store = makeStore(directory, limit: 1)
        try await awaitHistory(store, count: 1)
        let restored = try XCTUnwrap(store.history.first)
        XCTAssertFalse(restored.hasInMemoryFullImage)
        XCTAssertEqual(restored.fingerprint, entry.fingerprint)
        XCTAssertEqual(restored.thumbnail.width, 160)
        XCTAssertEqual(restored.originalPNG(), originalBytes)
        XCTAssertEqual(PrivateFileSecurity.privateFileVersion(at: preview, maxBytes: 128 * 1024), version)
        XCTAssertEqual(PrivateFileSecurity.privateFileVersion(at: index, maxBytes: 2_000_000), indexVersion)

        store.recordSnip(image: try image(), scale: 1, screenRect: .zero)
        store.flushPendingPersistence()
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertNil(try records(in: directory).first?.previewVersion)
    }

    func testWrongPreviewAndSameSizeOriginalReplacementCannotReuseOldPixelsOrIdentity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let seed = makeStore(directory)
        let first = try image(width: 2048, height: 1024, gray: 0.1)
        let entry = try XCTUnwrap(seed.recordSnip(image: first, scale: 1, screenRect: .zero))
        seed.flushPendingPersistence()
        let preview = previewURL(directory, entry)
        let original = originalURL(directory, entry)
        let wrongPreview = try XCTUnwrap(ClipboardStore.encodePNG(image(width: 160, height: 80, gray: 0.9), scale: 1))
        XCTAssertTrue(PrivateFileSecurity.writePrivateRegularFileAtomically(wrongPreview, to: preview))
        let healed = makeStore(directory)
        try await awaitHistory(healed, count: 1)
        let old = try XCTUnwrap(healed.history.first)
        XCTAssertEqual(old.fingerprint, entry.fingerprint)
        XCTAssertNotEqual(try Data(contentsOf: preview), wrongPreview)
        let oldSample = try XCTUnwrap(CCXColorSample.samplePixel(from: old.thumbnail, pixelX: 5, pixelY: 5))
        XCTAssertLessThan(oldSample.red, 100)

        let second = try image(width: 2048, height: 1024, gray: 0.9)
        let replacement = try XCTUnwrap(ClipboardStore.encodePNG(second, scale: 1))
        XCTAssertTrue(PrivateFileSecurity.writePrivateRegularFileAtomically(replacement, to: original))
        let changed = makeStore(directory)
        try await awaitHistory(changed, count: 1)
        let latest = try XCTUnwrap(changed.history.first)
        XCTAssertNotEqual(latest.fingerprint, entry.fingerprint)
        XCTAssertTrue(latest.fingerprint.matches(ImageFingerprint(image: second)))
        let sample = try XCTUnwrap(CCXColorSample.samplePixel(from: latest.thumbnail, pixelX: 5, pixelY: 5))
        XCTAssertGreaterThan(sample.red, 180)
        XCTAssertEqual(latest.originalPNG(), replacement)
    }

    func testTallPreviewDoesNotReplaceMissingOriginalAndPrivacyModesLeaveNoFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let seed = makeStore(directory)
        let input = try image(width: 600, height: 4000)
        let entry = try XCTUnwrap(seed.recordSnip(image: input, scale: 1, screenRect: .zero))
        seed.flushPendingPersistence()
        let store = makeStore(directory)
        try await awaitHistory(store, count: 1)
        let tall = try XCTUnwrap(store.history.first)
        XCTAssertEqual(tall.thumbnail.width, 80)
        XCTAssertEqual(tall.thumbnail.height, 160)
        XCTAssertEqual(tall.image?.height, 4000)
        try FileManager.default.removeItem(at: originalURL(directory, entry))
        let missing = makeStore(directory)
        missing.flushPendingPersistence()
        await Task.yield()
        XCTAssertTrue(missing.history.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewURL(directory, entry).path))

        for mode in [SnipHistoryRetention.clearOnQuit, .disabled] {
            missing.retentionPolicy = .keep20
            let saved = try XCTUnwrap(missing.recordSnip(image: input, scale: 1, screenRect: .zero))
            missing.flushPendingPersistence()
            XCTAssertTrue(FileManager.default.fileExists(atPath: previewURL(directory, saved).path))
            missing.retentionPolicy = mode
            missing.recordSnip(image: input, scale: 1, screenRect: .zero)
            missing.flushPendingPersistence()
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    func testPrivatePreviewRejectsSymlinksAndSharedFilePermissionsAreNeverChanged() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: outside)
        }
        let seed = makeStore(directory)
        let input = try image(width: 2048, height: 1024)
        let entry = try XCTUnwrap(seed.recordSnip(image: input, scale: 2, screenRect: .zero))
        seed.flushPendingPersistence()
        let preview = previewURL(directory, entry)
        let data = try Data(contentsOf: preview)
        try data.write(to: outside)
        XCTAssertEqual(chmod(outside.path, 0o644), 0)
        try FileManager.default.removeItem(at: preview)
        try FileManager.default.createSymbolicLink(at: preview, withDestinationURL: outside)
        let relaunched = makeStore(directory)
        try await awaitHistory(relaunched, count: 1)
        XCTAssertEqual(relaunched.history.first?.id, entry.id)
        XCTAssertTrue(PrivateFileSecurity.isOwnedRegularFile(at: outside, requireMode: 0o644))
        XCTAssertEqual(try Data(contentsOf: outside), data)
        let link = directory.appendingPathComponent("test-link")
        try FileManager.default.linkItem(at: outside, to: link)
        XCTAssertNil(SnipHistoryDiskStore.readPrivateRegularFile(at: link, maxBytes: 128 * 1024))
        XCTAssertTrue(PrivateFileSecurity.isOwnedRegularFile(at: outside, requireMode: 0o644))
    }

    func testMalformedOptionalPreviewFieldsAndOrphansCannotDamageOriginals() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory)
        let image = try image(width: 2048, height: 1024)
        let older = try XCTUnwrap(store.recordSnip(image: image, scale: 1, screenRect: .zero))
        let newer = try XCTUnwrap(store.recordSnip(image: image, scale: 1, screenRect: .zero))
        store.flushPendingPersistence()
        let index = directory.appendingPathComponent("index.json")
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [[String: Any]])
        raw[0]["previewVersion"] = [1, 2, 3]
        raw[1]["fingerprint"] = false
        XCTAssertTrue(PrivateFileSecurity.writePrivateRegularFileAtomically(
            try JSONSerialization.data(withJSONObject: raw), to: index
        ))
        let recovered = makeStore(directory)
        try await awaitHistory(recovered, count: 2)
        XCTAssertEqual(recovered.history.map(\.id), [newer.id, older.id])
        XCTAssertTrue(try records(in: directory).allSatisfy { $0.previewVersion != nil && $0.fingerprint != nil })

        let orphan = directory.appendingPathComponent(SnipHistoryPreviews.name(for: UUID()))
        try Data([1, 2, 3]).write(to: orphan)
        let warm = makeStore(directory)
        try await awaitHistory(warm, count: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(warm.history.allSatisfy { $0.originalPNG() != nil })
    }
}

extension SnipHistoryStartupTests {
    func testDeadlineOnlyChangesWhenEarliestEntryChangesAndIdleMenusDoNoWork() throws {
        let store = ClipboardStore(pasteboard: InMemoryClipboardPasteboard())
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let time = OSAllocatedUnfairLock(initialState: start)
        store.nowProvider = { time.withLock { $0 } }
        store.retentionPolicy = .clearAfter24Hours
        var scans = 0
        store.onExpiredEntriesPruned = { scans += 1 }
        store.pruneExpiredHistoryIfDue()
        _ = store.recordSnip(image: try image(), scale: 1, screenRect: .zero)
        let timer = try XCTUnwrap(store.expirationTimerForTesting)
        time.withLock { $0 = start.addingTimeInterval(3_600) }
        let newer = try XCTUnwrap(store.recordSnip(image: image(gray: 0.8), scale: 1, screenRect: .zero))
        for _ in 0..<100 { store.pruneExpiredHistoryIfDue() }
        XCTAssertTrue(timer === store.expirationTimerForTesting)
        XCTAssertEqual(scans, 0)

        time.withLock { $0 = start.addingTimeInterval(86_400) }
        store.pruneExpiredHistoryIfDue()
        XCTAssertEqual(store.history.map(\.id), [newer.id])
        XCTAssertEqual(scans, 1)
        XCTAssertFalse(timer.isValid)
        let next = try XCTUnwrap(store.expirationTimerForTesting)
        XCTAssertEqual(next.fireDate.timeIntervalSinceNow, 3_600, accuracy: 2)
        time.withLock { $0 = start.addingTimeInterval(84_000) }
        store.handleExpirationClockChange()
        XCTAssertFalse(next.isValid)
        let adjusted = try XCTUnwrap(store.expirationTimerForTesting)
        XCTAssertEqual(adjusted.fireDate.timeIntervalSinceNow, 6_000, accuracy: 2)

        time.withLock { $0 = start.addingTimeInterval(120_000) }
        store.handleExpirationClockChange()
        XCTAssertTrue(store.history.isEmpty)
        XCTAssertNil(store.expirationTimerForTesting)
        store.handleExpirationClockChange()
        XCTAssertEqual(scans, 4, "Wake must also recheck temporary recordings with empty history")
        store.handleApplicationWillTerminate()
        store.handleExpirationClockChange()
        XCTAssertEqual(scans, 4)
        XCTAssertNil(store.expirationTimerForTesting)
    }

    func testExpiredOriginalAndPreviewPrunedBeforeStartupDelivery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "CCX.expired.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let initial = ClipboardStore(
            pasteboard: InMemoryClipboardPasteboard(), historyDirectoryURL: directory, userDefaults: defaults
        )
        let old = Date().addingTimeInterval(-90_000)
        initial.nowProvider = { old }
        initial.retentionPolicy = .clearAfter24Hours
        let original = try image(width: 2_048, height: 1_024)
        let entry = try XCTUnwrap(initial.recordSnip(image: original, scale: 1, screenRect: .zero))
        initial.handleApplicationWillTerminate()
        let preview = directory.appendingPathComponent(SnipHistoryPreviews.name(for: entry.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: preview.path))
        let restored = ClipboardStore(
            pasteboard: InMemoryClipboardPasteboard(), historyDirectoryURL: directory, userDefaults: defaults
        )
        // No main actor yield. The I/O queue must discard expired files on its own.
        restored.flushPendingPersistence()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        XCTAssertNil(restored.expirationTimerForTesting)
    }
}
