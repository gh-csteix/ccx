import CoreGraphics
import Darwin
import Foundation
import ImageIO
import os

/// Private, user-only disk store backing `ClipboardStore.history` across app restarts.
final class SnipHistoryDiskStore: Sendable {
    static let maxIndexFileBytes = 2 * 1024 * 1024 // 2 MB

    let directoryURL: URL
    private let previews: SnipHistoryPreviews
    private let ioQueue = DispatchQueue(label: "com.lizhichaox.ccx.snip-history-io", qos: .utility)

    /// Keep queued bitmaps only while they belong to the latest history. The serial writer
    /// owns at most one additional, in-flight image when a burst of copies exceeds the limit.
    private final class PendingImage: Sendable {
        let read: @Sendable () -> Data?
        init(_ read: @escaping @Sendable () -> Data?) { self.read = read }
    }

    /// Saves can queue after the disk read but before the main actor has merged its result.
    /// Keep that prefix on the serial writer until the main actor takes ownership of it.
    private struct Startup {
        let records: [SnipHistoryManifestRecord]
        let capacity: Int
    }

    private let startup = OSAllocatedUnfairLock<Startup?>(initialState: nil)
    private let pendingImages = OSAllocatedUnfairLock(initialState: [UUID: PendingImage]())

    private func retainPendingImages(in manifest: [SnipHistoryManifestRecord]) {
        let kept = Set(manifest.map(\.id))
        pendingImages.withLock { images in
            images = images.filter { kept.contains($0.key) }
        }
    }

    init(directoryURL: URL) {
        self.directoryURL = directoryURL
        previews = SnipHistoryPreviews(directory: directoryURL)
    }

    static func defaultDirectoryURL() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("com.lizhichaox.ccx", isDirectory: true)
            .appendingPathComponent("RecentSnips", isDirectory: true)
    }

    func finishStartup() {
        ioQueue.async { [startup] in startup.withLock { $0 = nil } }
    }

    @discardableResult
    private func publish(_ requested: [SnipHistoryManifestRecord]) -> Bool {
        let records: [SnipHistoryManifestRecord]
        if let initial = startup.withLock({ $0 }) {
            let ids = Set(requested.map(\.id))
            let remaining = initial.records.filter { !ids.contains($0.id) }
            records = Array((requested + remaining).prefix(initial.capacity))
        } else {
            records = requested
        }
        if records.isEmpty {
            previews.retain([])
            Self.removeAllChildren(in: directoryURL)
            return true
        }
        let indexURL = directoryURL.appendingPathComponent("index.json")
        let indexed = previews.attachVersions(to: records)
        guard let data = try? JSONEncoder().encode(indexed), data.count <= Self.maxIndexFileBytes,
              Self.writePrivateFileAtomically(data, to: indexURL) else { return false }
        // Only evict originals after the replacement index has committed.
        pruneFiles(keeping: indexed)
        return true
    }

    private func pruneFiles(keeping indexed: [SnipHistoryManifestRecord]) {
        previews.retain(Set(indexed.map(\.id)))
        var names = Set(indexed.map { "\($0.id.uuidString).png" })
        for record in indexed where record.previewVersion != nil {
            names.insert(SnipHistoryPreviews.name(for: record.id))
        }
        Self.pruneUnreferencedFiles(in: directoryURL, keepingPNGNames: names)
    }

    func save(
        entry: SnipHistoryEntry,
        manifest: [SnipHistoryManifestRecord],
        preEncodedPNG: Data? = nil,
        deferredPNG: DeferredClipboardImage? = nil,
        onPersistedToDisk: (@Sendable (UUID, URL) -> Void)? = nil
    ) {
        let id = entry.id
        let thumbnail = entry.thumbnail
        let width = entry.pixelWidth
        let height = entry.pixelHeight
        let input: PendingImage
        if let preEncodedPNG {
            input = PendingImage { preEncodedPNG }
        } else if let deferredPNG {
            input = PendingImage(deferredPNG.png)
        } else {
            input = PendingImage { entry.image.flatMap { ClipboardStore.encodePNG($0, scale: entry.scale) } }
        }
        retainPendingImages(in: manifest)
        pendingImages.withLock { $0[id] = input }
        ioQueue.async { [self, weak input] in
            autoreleasepool {
                guard let input, pendingImages.withLock({ images in
                    guard images[id] === input else { return false }
                    images[id] = nil
                    return true
                }), Self.ensureSecureDirectory(at: directoryURL) else { return }

                let pngName = "\(id.uuidString).png"
                let pngURL = directoryURL.appendingPathComponent(pngName)
                var hasPersistedPNG = Self.isExistingRegularUserFile(at: pngURL)
                if !hasPersistedPNG {
                    if let pngData = input.read(),
                       pngData.count <= ClipboardStore.maxDecodeFileBytes {
                        hasPersistedPNG = Self.writePrivateFileAtomically(pngData, to: pngURL)
                    }
                }

                guard hasPersistedPNG else { return }
                previews.save(thumbnail, id: id, width: width, height: height, original: pngURL)
                guard publish(manifest) else { return }
                onPersistedToDisk?(id, pngURL)
            }
        }
    }

    func saveManifestOnly(_ manifest: [SnipHistoryManifestRecord]) {
        retainPendingImages(in: manifest)
        ioQueue.async { [self] in
            autoreleasepool {
                guard Self.verifyExistingSecureDirectory(at: directoryURL) else { return }
                publish(manifest)
            }
        }
    }

    func clearAll() {
        pendingImages.withLock { $0.removeAll() }
        ioQueue.async { [directoryURL, startup, previews] in
            startup.withLock { $0 = nil }
            previews.retain([])
            guard Self.verifyExistingSecureDirectory(at: directoryURL) else { return }
            Self.removeAllChildren(in: directoryURL)
        }
    }

    func loadAll(
        maxCount: Int,
        maxTotalMemoryBytes: Int = ClipboardStore.defaultMaxHistoryMemoryBytes,
        expiredThrough: Date? = nil,
        completion: @escaping @Sendable ([SnipHistoryEntry]) -> Void
    ) {
        ioQueue.async { [self] in
            guard maxCount > 0,
                  Self.verifyExistingSecureDirectory(at: directoryURL)
            else {
                completion([])
                return
            }

            // Harden existing directory permissions to 0o700 if loosened externally.
            _ = Self.enforcePrivateDirectoryPermissions(at: directoryURL)

            let indexURL = directoryURL.appendingPathComponent("index.json")
            guard Self.entryExists(at: indexURL) else {
                // Clean up any orphaned cached PNGs or temp files left without a manifest.
                Self.pruneUnreferencedFiles(in: directoryURL, keepingPNGNames: [])
                completion([])
                return
            }

            guard let data = Self.readPrivateRegularFile(at: indexURL, maxBytes: Self.maxIndexFileBytes),
                  let records = try? JSONDecoder().decode([SnipHistoryManifestRecord].self, from: data)
            else {
                // Self-heal corrupt, oversized, or symlinked index.json and orphaned files.
                Self.removeAllChildren(in: directoryURL)
                completion([])
                return
            }

            var entries: [SnipHistoryEntry] = []
            var validRecords: [SnipHistoryManifestRecord] = []
            var seenIDs: Set<UUID> = []
            var totalMemoryBytes = 0
            var needsCleanup = records.count > maxCount

            for record in records.prefix(maxCount) {
                var reachedBudget = false
                autoreleasepool {
                    // Discard expired records before reading pixels or generating previews.
                    if let expiredThrough, record.timestamp <= expiredThrough {
                        needsCleanup = true
                        return
                    }
                    guard seenIDs.insert(record.id).inserted else {
                        needsCleanup = true
                        return
                    }

                    let pngURL = directoryURL.appendingPathComponent("\(record.id.uuidString).png")
                    guard let image = previews.resolve(record, original: pngURL) else {
                        needsCleanup = true
                        return
                    }
                    needsCleanup = needsCleanup || image.needsUpdate
                    let resolvedThumbnail = image.thumbnail
                    let resolvedFingerprint = image.fingerprint
                    let resolvedWidth = resolvedFingerprint.pixelWidth
                    let resolvedHeight = resolvedFingerprint.pixelHeight
                    let residentBytes = ClipboardStore.estimatedDiskBackedMemoryBytes(thumbnail: resolvedThumbnail)
                    let (nextTotalBytes, overflow) = totalMemoryBytes.addingReportingOverflow(residentBytes)
                    if !entries.isEmpty, maxTotalMemoryBytes > 0, (overflow || nextTotalBytes > maxTotalMemoryBytes) {
                        needsCleanup = true
                        reachedBudget = true
                        return
                    }

                    let sanitizedScale = Self.sanitizeScale(record.scale)
                    let sanitizedRect = Self.sanitizeRect(record.screenRect)
                    let sanitizedTimestamp = Self.sanitizeTimestamp(record.timestamp)
                    if sanitizedScale != record.scale
                        || sanitizedRect != record.screenRect
                        || sanitizedTimestamp != record.timestamp
                        || record.pixelWidth != resolvedWidth
                        || record.pixelHeight != resolvedHeight
                    {
                        needsCleanup = true
                    }

                    entries.append(SnipHistoryEntry(
                        id: record.id,
                        timestamp: sanitizedTimestamp,
                        pixelWidth: resolvedWidth,
                        pixelHeight: resolvedHeight,
                        thumbnail: resolvedThumbnail,
                        fingerprint: resolvedFingerprint,
                        scale: sanitizedScale,
                        screenRect: sanitizedRect,
                        backingFileURL: pngURL,
                        inMemoryImage: nil
                    ))
                    validRecords.append(SnipHistoryManifestRecord(
                        id: record.id,
                        timestamp: sanitizedTimestamp,
                        scale: sanitizedScale,
                        screenRect: sanitizedRect,
                        pixelWidth: resolvedWidth,
                        pixelHeight: resolvedHeight,
                        fingerprint: resolvedFingerprint
                    ))
                    totalMemoryBytes = overflow ? Int.max : nextTotalBytes
                }
                if reachedBudget {
                    break
                }
            }

            if needsCleanup {
                publish(validRecords)
            } else {
                // A prior crash can leave a new original or preview without a committed record.
                pruneFiles(keeping: previews.attachVersions(to: validRecords))
            }
            if !validRecords.isEmpty {
                let initial = Startup(records: validRecords, capacity: maxCount)
                startup.withLock { $0 = initial }
            }
            completion(entries)
        }
    }

    func flush() {
        ioQueue.sync {}
    }

    // MARK: - Private Security Helpers

    private static let maxPlausibleCoordinate: CGFloat = 1_000_000
    private static let minPlausibleTimestamp = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01
    private static let maxFutureSkewSeconds: TimeInterval = 86_400

    private static func sanitizeScale(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite, scale > 0 else { return 1 }
        return min(max(scale, 0.5), 8)
    }

    private static func sanitizeRect(_ rect: CGRect) -> CGRect {
        guard !rect.isNull, !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width >= 0, rect.size.height >= 0,
              abs(rect.origin.x) <= maxPlausibleCoordinate,
              abs(rect.origin.y) <= maxPlausibleCoordinate,
              rect.size.width <= maxPlausibleCoordinate,
              rect.size.height <= maxPlausibleCoordinate
        else { return .zero }
        return rect
    }

    private static func sanitizeTimestamp(_ timestamp: Date, now: Date = Date()) -> Date {
        let raw = timestamp.timeIntervalSinceReferenceDate
        guard raw.isFinite,
              timestamp >= minPlausibleTimestamp,
              timestamp <= now.addingTimeInterval(maxFutureSkewSeconds)
        else {
            return now
        }
        return timestamp
    }

    private static func ensureSecureDirectory(at directoryURL: URL) -> Bool {
        let parentURL = directoryURL.deletingLastPathComponent()
        if parentURL.lastPathComponent == "com.lizhichaox.ccx" {
            guard PrivateFileSecurity.ensurePrivateDirectory(at: parentURL) else { return false }
        }
        return PrivateFileSecurity.ensurePrivateDirectory(at: directoryURL)
    }

    private static func verifyExistingSecureDirectory(at directoryURL: URL) -> Bool {
        let parentURL = directoryURL.deletingLastPathComponent()
        if parentURL.lastPathComponent == "com.lizhichaox.ccx" {
            guard PrivateFileSecurity.isOwnedRealDirectory(at: parentURL) else { return false }
        }
        return PrivateFileSecurity.isOwnedRealDirectory(at: directoryURL)
    }

    private static func enforcePrivateDirectoryPermissions(at url: URL) -> Bool {
        PrivateFileSecurity.ensurePrivateDirectory(at: url)
    }

    private static func entryExists(at url: URL) -> Bool {
        var st = stat()
        return Darwin.lstat(PrivateFileSecurity.normalizedPath(url.path), &st) == 0
    }

    private static func isExistingRegularUserFile(at url: URL) -> Bool {
        PrivateFileSecurity.isOwnedRegularFile(
            at: url, requireMode: 0o600, requireNonEmpty: true, allowHardLinks: false
        )
    }

    private static func writePrivateFileAtomically(_ data: Data, to destinationURL: URL) -> Bool {
        PrivateFileSecurity.writePrivateRegularFileAtomically(data, to: destinationURL, mode: 0o600)
    }

    static func readPrivateRegularFile(at url: URL, maxBytes: Int) -> Data? {
        PrivateFileSecurity.readOwnedRegularFile(at: url, maxBytes: maxBytes, selfHealPermissions: true)
    }

    private static func pruneUnreferencedFiles(in directoryURL: URL, keepingPNGNames validNames: Set<String>) {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) else {
            return
        }
        for fileURL in contents {
            let name = fileURL.lastPathComponent
            if name == "index.json" || validNames.contains(name) {
                continue
            }
            if name.hasSuffix(".png") || name.hasPrefix(".tmp-") {
                _ = PrivateFileSecurity.removeOwnedEntryIfPresent(at: fileURL)
            }
        }
    }

    internal static func removeAllChildren(in directoryURL: URL) {
        guard PrivateFileSecurity.isOwnedRealDirectory(at: directoryURL) else { return }
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) else {
            return
        }
        let uid = Darwin.getuid()
        for fileURL in contents {
            if PrivateFileSecurity.removeOwnedEntryIfPresent(at: fileURL) {
                continue
            }
            var st = stat()
            guard Darwin.lstat(PrivateFileSecurity.normalizedPath(fileURL.path), &st) == 0,
                  st.st_uid == uid,
                  (st.st_mode & S_IFMT) == S_IFDIR
            else { continue }
            try? fm.removeItem(at: fileURL)
        }
    }
}
