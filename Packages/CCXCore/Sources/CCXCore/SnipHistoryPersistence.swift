import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// Codable metadata record persisted alongside each cached PNG in `RecentSnips`.
struct SnipHistoryManifestRecord: Codable, Sendable {
    let id: UUID
    let timestamp: Date
    let scale: CGFloat
    let screenRect: CGRect
    let pixelWidth: Int?
    let pixelHeight: Int?
    let fingerprint: ImageFingerprint?

    init(
        id: UUID,
        timestamp: Date,
        scale: CGFloat,
        screenRect: CGRect,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        fingerprint: ImageFingerprint? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.scale = scale
        self.screenRect = screenRect
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.fingerprint = fingerprint
    }
}

/// Private, user-only disk store backing `ClipboardStore.history` across app restarts.
final class SnipHistoryDiskStore: Sendable {
    static let maxIndexFileBytes = 2 * 1024 * 1024 // 2 MB

    let directoryURL: URL
    private let ioQueue = DispatchQueue(label: "com.lizhichaox.ccx.snip-history-io", qos: .utility)

    init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    static func defaultDirectoryURL() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("com.lizhichaox.ccx", isDirectory: true)
            .appendingPathComponent("RecentSnips", isDirectory: true)
    }

    func save(
        entry: SnipHistoryEntry,
        manifest: [SnipHistoryManifestRecord],
        preEncodedPNG: Data? = nil,
        onPersistedToDisk: (@Sendable (UUID, URL) -> Void)? = nil
    ) {
        ioQueue.async { [directoryURL] in
            autoreleasepool {
                guard Self.ensureSecureDirectory(at: directoryURL) else { return }

                let pngName = "\(entry.id.uuidString).png"
                let pngURL = directoryURL.appendingPathComponent(pngName)
                var hasPersistedPNG = Self.isExistingRegularUserFile(at: pngURL)
                if !hasPersistedPNG {
                    if let pngData = preEncodedPNG ?? entry.image.flatMap({ ClipboardStore.encodePNG($0, scale: entry.scale) }),
                       pngData.count <= ClipboardStore.maxDecodeFileBytes {
                        hasPersistedPNG = Self.writePrivateFileAtomically(pngData, to: pngURL)
                    }
                }

                let indexURL = directoryURL.appendingPathComponent("index.json")
                if let indexData = try? JSONEncoder().encode(manifest) {
                    _ = Self.writePrivateFileAtomically(indexData, to: indexURL)
                }

                Self.pruneUnreferencedFiles(in: directoryURL, keepingPNGNames: Set(manifest.map { "\($0.id.uuidString).png" }))

                if hasPersistedPNG {
                    onPersistedToDisk?(entry.id, pngURL)
                }
            }
        }
    }

    func saveManifestOnly(_ manifest: [SnipHistoryManifestRecord]) {
        ioQueue.async { [directoryURL] in
            autoreleasepool {
                guard Self.verifyExistingSecureDirectory(at: directoryURL) else { return }
                if manifest.isEmpty {
                    Self.removeAllChildren(in: directoryURL)
                    return
                }
                let indexURL = directoryURL.appendingPathComponent("index.json")
                if let indexData = try? JSONEncoder().encode(manifest) {
                    _ = Self.writePrivateFileAtomically(indexData, to: indexURL)
                }
                Self.pruneUnreferencedFiles(in: directoryURL, keepingPNGNames: Set(manifest.map { "\($0.id.uuidString).png" }))
            }
        }
    }

    func clearAll() {
        ioQueue.async { [directoryURL] in
            guard Self.verifyExistingSecureDirectory(at: directoryURL) else { return }
            Self.removeAllChildren(in: directoryURL)
        }
    }

    func loadAll(
        maxCount: Int,
        maxTotalMemoryBytes: Int = ClipboardStore.defaultMaxHistoryMemoryBytes,
        completion: @escaping @Sendable ([SnipHistoryEntry]) -> Void
    ) {
        ioQueue.async { [directoryURL] in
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
                    guard seenIDs.insert(record.id).inserted else {
                        needsCleanup = true
                        return
                    }

                    let pngURL = directoryURL.appendingPathComponent("\(record.id.uuidString).png")
                    guard let pngData = Self.readPrivateRegularFile(at: pngURL, maxBytes: ClipboardStore.maxDecodeFileBytes) else {
                        needsCleanup = true
                        return
                    }

                    let resolvedWidth: Int
                    let resolvedHeight: Int
                    let resolvedThumbnail: CGImage
                    let resolvedFingerprint: ImageFingerprint

                    if let cachedFingerprint = record.fingerprint,
                       let inspected = ClipboardStore.inspectAndMakeThumbnail(from: pngData, maxPixelDimension: 160),
                       cachedFingerprint.pixelWidth == inspected.pixelWidth,
                       cachedFingerprint.pixelHeight == inspected.pixelHeight
                    {
                        if let fastThumbnail = inspected.thumbnail {
                            resolvedWidth = inspected.pixelWidth
                            resolvedHeight = inspected.pixelHeight
                            resolvedThumbnail = fastThumbnail
                            resolvedFingerprint = cachedFingerprint
                        } else if let (decodedFull, _) = ClipboardStore.decode(pngData) {
                            resolvedWidth = inspected.pixelWidth
                            resolvedHeight = inspected.pixelHeight
                            resolvedThumbnail = SnipHistoryEntry.makeThumbnail(from: decodedFull, maxPixelDimension: 160)
                            resolvedFingerprint = cachedFingerprint
                        } else {
                            needsCleanup = true
                            return
                        }
                    } else if let (decodedFull, _) = ClipboardStore.decode(pngData) {
                        resolvedWidth = decodedFull.width
                        resolvedHeight = decodedFull.height
                        resolvedThumbnail = SnipHistoryEntry.makeThumbnail(from: decodedFull, maxPixelDimension: 160)
                        resolvedFingerprint = ImageFingerprint(image: decodedFull)
                        // Persist upgraded width/height/fingerprint into index.json for fast subsequent starts.
                        needsCleanup = true
                    } else {
                        needsCleanup = true
                        return
                    }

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
                if validRecords.isEmpty {
                    Self.removeAllChildren(in: directoryURL)
                } else {
                    if let indexData = try? JSONEncoder().encode(validRecords) {
                        _ = Self.writePrivateFileAtomically(indexData, to: indexURL)
                    }
                    Self.pruneUnreferencedFiles(
                        in: directoryURL,
                        keepingPNGNames: Set(validRecords.map { "\($0.id.uuidString).png" })
                    )
                }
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
        PrivateFileSecurity.isOwnedRegularFile(at: url, requireMode: 0o600, requireNonEmpty: true)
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
