import AppKit
import CoreGraphics
import Foundation

/// Content read from the pasteboard that can be turned into a pin.
public enum ClipboardPinPayload: Sendable {
    case image(CGImage, scale: CGFloat)
    case color(CCXColorSample)
    case text(String)
}

/// Lightweight badge classification for the menu bar popover without decoding clipboard images.
public enum ClipboardPinBadge: Equatable, Sendable {
    case image
    case color(CCXColorSample)
    case text
    case file
    case empty

    public var displayText: String {
        switch self {
        case .image: CCXL10n.text("Image", zh: "图片")
        case let .color(sample): sample.hexString
        case .text: CCXL10n.text("Text", zh: "文本")
        case .file: CCXL10n.resource("File", table: "Clipboard")
        case .empty: CCXL10n.text("Empty", zh: "空")
        }
    }
}

public enum SnipHistoryRetention: String, CaseIterable, Codable, Sendable {
    case keep20
    case clearAfter24Hours
    case clearOnQuit
    case disabled

    public var localizedTitle: String {
        switch self {
        case .keep20:
            CCXL10n.text("Keep Last 20", zh: "保留最近 20 条")
        case .clearAfter24Hours:
            CCXL10n.text("Clear After 24h", zh: "24 小时后清理")
        case .clearOnQuit:
            CCXL10n.text("Clear on Quit", zh: "退出时清理")
        case .disabled:
            CCXL10n.text("Don't Save", zh: "不保存记录")
        }
    }
}

/// Codable metadata record persisted alongside each cached PNG in `RecentSnips`.
struct SnipHistoryManifestRecord: Codable, Sendable {
    let id: UUID
    let timestamp: Date
    let scale: CGFloat
    let screenRect: CGRect
    let pixelWidth: Int?
    let pixelHeight: Int?
    let fingerprint: ImageFingerprint?
    /// An optional cache hint. Older builds ignore it and can always read the original PNG.
    var previewVersion: String?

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

    // A malformed optional optimization must not invalidate any original screenshots.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        timestamp = try values.decode(Date.self, forKey: .timestamp)
        scale = try values.decode(CGFloat.self, forKey: .scale)
        screenRect = try values.decode(CGRect.self, forKey: .screenRect)
        pixelWidth = try? values.decode(Int.self, forKey: .pixelWidth)
        pixelHeight = try? values.decode(Int.self, forKey: .pixelHeight)
        fingerprint = try? values.decode(ImageFingerprint.self, forKey: .fingerprint)
        previewVersion = try? values.decode(String.self, forKey: .previewVersion)
    }
}

/// One captured snip kept in the recent history (disk-backed lazily, or strictly in-memory under `.clearOnQuit`).
public struct SnipHistoryEntry: Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// Pre-downsampled thumbnail (max 160px on longest side) for fast popover rendering.
    public let thumbnail: CGImage
    /// Visual fingerprint used to deduplicate clipboard copies and on-screen pins.
    public let fingerprint: ImageFingerprint
    /// Pixels per point of `image`.
    public let scale: CGFloat
    /// Captured area in AppKit global screen coordinates (points).
    public let screenRect: CGRect

    private let inMemoryImage: CGImage?
    internal let backingFileURL: URL?

    /// Never substitute a preview for a missing original. Tall previews can be cropped.
    public var image: CGImage? {
        if let inMemoryImage { return inMemoryImage }
        guard let png = originalPNG(), let (decoded, _) = ClipboardStore.decode(png),
              decoded.width == pixelWidth, decoded.height == pixelHeight else { return nil }
        return decoded
    }

    internal func originalPNG() -> Data? {
        guard let backingFileURL,
              let png = SnipHistoryDiskStore.readPrivateRegularFile(
                  at: backingFileURL, maxBytes: ClipboardStore.maxDecodeFileBytes
              ),
              ClipboardStore.matchesHistoryPNG(png, width: pixelWidth, height: pixelHeight)
        else { return nil }
        return png
    }

    /// Returns `true` when the full-resolution `CGImage` is already resident in RAM (not disk-backed).
    public var hasInMemoryFullImage: Bool {
        inMemoryImage != nil
    }

    /// Exposed for testing lazy startup loading without decoding disk-backed full PNGs.
    public var hasInMemoryFullImageForTesting: Bool {
        hasInMemoryFullImage
    }

    var estimatedMemoryBytes: Int {
        if let inMemory = inMemoryImage {
            return ClipboardStore.estimatedMemoryBytes(for: inMemory)
        }
        // Disk-backed entry: only thumbnail (~160px) + fingerprint (~9 KB) stay resident.
        return ClipboardStore.estimatedDiskBackedMemoryBytes(thumbnail: thumbnail)
    }

    public var pinIdentity: PinContentIdentity {
        .image(fingerprint, historyEntryID: id)
    }

    public init(id: UUID = UUID(), timestamp: Date = Date(), image: CGImage, scale: CGFloat, screenRect: CGRect) {
        let thumb = Self.makeThumbnail(from: image, maxPixelDimension: 160)
        self.id = id
        self.timestamp = timestamp
        self.pixelWidth = image.width
        self.pixelHeight = image.height
        self.thumbnail = thumb
        self.fingerprint = ImageFingerprint(image: image)
        self.scale = scale
        self.screenRect = screenRect
        self.inMemoryImage = image
        self.backingFileURL = nil
    }

    internal init(
        id: UUID,
        timestamp: Date,
        pixelWidth: Int,
        pixelHeight: Int,
        thumbnail: CGImage,
        fingerprint: ImageFingerprint,
        scale: CGFloat,
        screenRect: CGRect,
        backingFileURL: URL?,
        inMemoryImage: CGImage?
    ) {
        self.id = id
        self.timestamp = timestamp
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.thumbnail = thumbnail
        self.fingerprint = fingerprint
        self.scale = scale
        self.screenRect = screenRect
        self.inMemoryImage = inMemoryImage
        self.backingFileURL = backingFileURL
    }

    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    static func makeThumbnail(from image: CGImage, maxPixelDimension: CGFloat) -> CGImage {
        // For ultra-tall scrolling captures, crop the top portion so thumbnails show crisp header content.
        let sourceImage: CGImage
        let wasCropped: Bool
        if CGFloat(image.height) > CGFloat(image.width) * 2.5, image.width > 0 {
            let cropHeight = min(image.height, image.width * 2)
            if let cropped = image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: cropHeight)) {
                sourceImage = cropped
                wasCropped = true
            } else {
                sourceImage = image
                wasCropped = false
            }
        } else {
            sourceImage = image
            wasCropped = false
        }
        let width = CGFloat(sourceImage.width)
        let height = CGFloat(sourceImage.height)
        let longest = max(width, height)
        guard width > 0, height > 0 else {
            return sourceImage
        }
        // Always render cropped slices into a fresh CGContext even when the cropped slice already
        // fits within maxPixelDimension (e.g. narrow-tall captures with width <= 80 and aspect > 2.5)
        // so the thumbnail never retains the full tall source image's CGDataProvider.
        guard wasCropped || longest > maxPixelDimension else {
            return sourceImage
        }
        let scale = longest > maxPixelDimension ? (maxPixelDimension / longest) : 1
        let targetWidth = max(1, Int((width * scale).rounded()))
        let targetHeight = max(1, Int((height * scale).rounded()))
        guard let colorSpace = sRGBColorSpace,
              let context = CGContext(
                  data: nil,
                  width: targetWidth,
                  height: targetHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return sourceImage
        }
        context.interpolationQuality = .medium
        context.draw(sourceImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return context.makeImage() ?? sourceImage
    }
}

public enum ClipboardStoreError: Error, Equatable, LocalizedError {
    case encodingFailed
    case writeFailed

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            CCXL10n.text("Could not encode the image as PNG.", zh: "无法将图片编码为 PNG。")
        case .writeFailed:
            CCXL10n.text("Could not write the PNG file to disk.", zh: "无法将 PNG 文件写入磁盘。")
        }
    }
}

/// Pasteboard abstraction used by `ClipboardStore` (defaults to `NSPasteboard.general`;
/// tests can supply `InMemoryClipboardPasteboard` when the pasteboard daemon is unavailable).
@MainActor
public protocol ClipboardPasteboard: AnyObject {
    var changeCount: Int { get }
    func clearContents()
    @discardableResult
    func writeData(_ items: [(NSPasteboard.PasteboardType, Data)]) -> Bool
    @discardableResult
    func writeLazyImage(png: Data, tiffProvider: @escaping @Sendable () -> Data?) -> Bool
    @discardableResult
    func writeLazyImage(png: Data, concealed: Bool, tiffProvider: @escaping @Sendable () -> Data?) -> Bool
    @discardableResult
    func writeString(_ string: String) -> Bool
    @discardableResult
    func writeString(_ string: String, concealed: Bool) -> Bool
    @discardableResult
    func writeFileURLs(_ urls: [URL]) -> Bool
    @discardableResult
    func writeFileURLs(_ urls: [URL], concealed: Bool) -> Bool
    func hasImageData() -> Bool
    func hasAnyContent() -> Bool
    func hasConcealedOrTransientContent() -> Bool
    func peekTextBadge() -> ClipboardPinBadge
    func data(forType type: NSPasteboard.PasteboardType) -> Data?
    func string() -> String?
    func readImageFileURLs() -> [URL]
}

public extension ClipboardPasteboard {
    @discardableResult
    func writeLazyImage(png: Data, tiffProvider: @escaping @Sendable () -> Data?) -> Bool {
        var items: [(NSPasteboard.PasteboardType, Data)] = [(.png, png)]
        if let tiff = tiffProvider() {
            items.append((.tiff, tiff))
        }
        return writeData(items)
    }

    @discardableResult
    func writeLazyImage(png: Data, concealed: Bool, tiffProvider: @escaping @Sendable () -> Data?) -> Bool {
        if !concealed {
            return writeLazyImage(png: png, tiffProvider: tiffProvider)
        }
        var items: [(NSPasteboard.PasteboardType, Data)] = [(.png, png)]
        for marker in ClipboardStore.concealmentPasteboardTypes {
            items.append((marker, Data()))
        }
        if let tiff = tiffProvider() {
            items.append((.tiff, tiff))
        }
        return writeData(items)
    }

    @discardableResult
    func writeString(_ string: String, concealed: Bool) -> Bool {
        writeString(string)
    }

    @discardableResult
    func writeFileURLs(_ urls: [URL]) -> Bool { false }

    @discardableResult
    func writeFileURLs(_ urls: [URL], concealed: Bool) -> Bool {
        writeFileURLs(urls)
    }

    func hasAnyContent() -> Bool {
        if hasImageData() || !readImageFileURLs().isEmpty { return true }
        if let text = string(), !text.allSatisfy(\.isWhitespace) { return true }
        return false
    }

    func hasConcealedOrTransientContent() -> Bool {
        for marker in ClipboardStore.concealmentPasteboardTypes {
            if data(forType: marker) != nil {
                return true
            }
        }
        return false
    }

    func peekTextBadge() -> ClipboardPinBadge {
        guard let string = string() else { return .empty }
        return ClipboardStore.classifyTextBadge(from: string)
    }
}
