import CoreGraphics
import CryptoKit
import Foundation
import os

/// Only persistent history uses this cache. Preview bytes are never used for an export.
/// The original file generation and the preview digest must both match the committed index.
final class SnipHistoryPreviews: Sendable {
    private static let minimumPixels = 2_000_000
    private static let maxBytes = 128 * 1024
    private static let maxSide = 160

    private let versions = OSAllocatedUnfairLock(initialState: [UUID: String]())
    private let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    static func name(for id: UUID) -> String { "\(id.uuidString).preview.png" }

    func attachVersions(to records: [SnipHistoryManifestRecord]) -> [SnipHistoryManifestRecord] {
        let current = versions.withLock { $0 }
        return records.map { entry in
            var record = entry
            record.previewVersion = current[entry.id]
            return record
        }
    }

    func retain(_ ids: Set<UUID>) {
        versions.withLock { $0 = $0.filter { ids.contains($0.key) } }
    }

    private static func eligible(width: Int, height: Int) -> Bool {
        ClipboardStore.isSafeImageSize(width: width, height: height) && width * height >= minimumPixels
    }

    private static func version(original: String, data: Data) -> String {
        "1:\(original):\(Data(SHA256.hash(data: data)).base64EncodedString())"
    }

    func save(
        _ thumbnail: CGImage, id: UUID, width: Int, height: Int, original: URL, expectedVersion: String? = nil
    ) {
        guard Self.eligible(width: width, height: height),
              max(thumbnail.width, thumbnail.height) <= Self.maxSide,
              let version = PrivateFileSecurity.privateFileVersion(
                at: original, maxBytes: ClipboardStore.maxDecodeFileBytes
              ),
              expectedVersion == nil || version == expectedVersion,
              let data = ClipboardStore.encodePNG(thumbnail, scale: 1),
              data.count <= Self.maxBytes,
              PrivateFileSecurity.writePrivateRegularFileAtomically(
                data, to: directory.appendingPathComponent(Self.name(for: id)), mode: 0o600
              ) else { return }
        let token = Self.version(original: version, data: data)
        versions.withLock { $0[id] = token }
    }

    private func cachedImage(for record: SnipHistoryManifestRecord, version: String) -> CGImage? {
        guard let token = record.previewVersion,
              let width = record.pixelWidth, let height = record.pixelHeight,
              Self.eligible(width: width, height: height),
              record.fingerprint?.pixelWidth == width, record.fingerprint?.pixelHeight == height,
              let data = SnipHistoryDiskStore.readPrivateRegularFile(
                at: directory.appendingPathComponent(Self.name(for: record.id)), maxBytes: Self.maxBytes
              ),
              Self.version(original: version, data: data) == token,
              let (image, _) = ClipboardStore.decode(data),
              max(image.width, image.height) <= Self.maxSide else { return nil }
        versions.withLock { $0[record.id] = token }
        return image
    }

    struct ResolvedImage {
        let thumbnail: CGImage
        let fingerprint: ImageFingerprint
        let needsUpdate: Bool
    }

    func resolve(_ record: SnipHistoryManifestRecord, original: URL) -> ResolvedImage? {
        let version = PrivateFileSecurity.privateFileVersion(at: original, maxBytes: ClipboardStore.maxDecodeFileBytes)
        if let version, let fingerprint = record.fingerprint,
           let image = cachedImage(for: record, version: version) {
            return ResolvedImage(thumbnail: image, fingerprint: fingerprint, needsUpdate: false)
        }
        guard let data = SnipHistoryDiskStore.readPrivateRegularFile(
            at: original, maxBytes: ClipboardStore.maxDecodeFileBytes
        ) else { return nil }

        // A changed original must not inherit the old pin fingerprint, even if its dimensions match.
        let thumbnail: CGImage
        let fingerprint: ImageFingerprint
        var update = record.previewVersion != nil
        if record.previewVersion == nil, let known = record.fingerprint,
           let inspected = ClipboardStore.inspectAndMakeThumbnail(from: data, maxPixelDimension: CGFloat(Self.maxSide)),
           known.pixelWidth == inspected.pixelWidth, known.pixelHeight == inspected.pixelHeight,
           let fastThumbnail = inspected.thumbnail {
            thumbnail = fastThumbnail
            fingerprint = known
        } else {
            guard let (image, _) = ClipboardStore.decode(data) else { return nil }
            thumbnail = SnipHistoryEntry.makeThumbnail(from: image, maxPixelDimension: CGFloat(Self.maxSide))
            fingerprint = ImageFingerprint(image: image)
            update = update || fingerprint != record.fingerprint
        }

        let width = fingerprint.pixelWidth
        let height = fingerprint.pixelHeight
        guard ClipboardStore.matchesHistoryPNG(data, width: width, height: height) else { return nil }
        if Self.eligible(width: width, height: height) {
            save(thumbnail, id: record.id, width: width, height: height, original: original, expectedVersion: version)
            update = update || versions.withLock { $0[record.id] != nil }
        }
        return ResolvedImage(thumbnail: thumbnail, fingerprint: fingerprint, needsUpdate: update)
    }
}
