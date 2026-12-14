import AppKit
import Darwin
import Foundation
import UniformTypeIdentifiers

@MainActor
internal final class SystemClipboardPasteboard: ClipboardPasteboard {
    private let pasteboard: NSPasteboard
    private var activeDataProvider: ImagePasteboardProvider?
    private var pendingRevision: Int?

    init(_ pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int { pasteboard.changeCount }

    private func releaseActiveProvider() {
        pendingRevision = nil
        activeDataProvider?.invalidate()
        activeDataProvider = nil
    }

    private static func applyConcealmentMarkers(to item: NSPasteboardItem) -> Bool {
        ClipboardStore.concealmentPasteboardTypes.allSatisfy { item.setData(Data(), forType: $0) }
    }

    internal static func makeLazyImagePasteboardItem(
        png: Data,
        concealed: Bool,
        provider: ImagePasteboardProvider
    ) -> NSPasteboardItem? {
        let item = NSPasteboardItem()
        guard item.setData(png, forType: .png),
              !concealed || applyConcealmentMarkers(to: item),
              item.setDataProvider(provider, forTypes: [.tiff]) else { return nil }
        return item
    }

    internal static func makeStringPasteboardItem(_ string: String, concealed: Bool) -> NSPasteboardItem? {
        let item = NSPasteboardItem()
        guard item.setString(string, forType: .string),
              !concealed || applyConcealmentMarkers(to: item) else { return nil }
        return item
    }

    internal static func makeFileURLPasteboardItems(_ urls: [URL], concealed: Bool) -> [NSPasteboardItem]? {
        var items: [NSPasteboardItem] = []
        for url in urls {
            let item = NSPasteboardItem()
            guard item.setString(url.absoluteString, forType: .fileURL),
                  !concealed || applyConcealmentMarkers(to: item) else { return nil }
            items.append(item)
        }
        return items
    }

    func clearContents() {
        releaseActiveProvider()
        // A normal clear would also reset the Universal Clipboard restriction.
        pasteboard.prepareForNewContents(with: .currentHostOnly)
    }

    @discardableResult
    func writeData(_ items: [(NSPasteboard.PasteboardType, Data)]) -> Bool {
        let item = NSPasteboardItem()
        for (type, data) in items {
            guard item.setData(data, forType: type) else { return false }
        }
        clearContents()
        return pasteboard.writeObjects([item])
    }

    @discardableResult
    func writeLazyImage(png: Data, tiffProvider: @escaping @Sendable () -> Data?) -> Bool {
        writeLazyImage(png: png, concealed: false, tiffProvider: tiffProvider)
    }

    @discardableResult
    func writeLazyImage(png: Data, concealed: Bool, tiffProvider: @escaping @Sendable () -> Data?) -> Bool {
        let provider = ImagePasteboardProvider(tiff: tiffProvider)
        guard let item = Self.makeLazyImagePasteboardItem(png: png, concealed: concealed, provider: provider) else { return false }
        clearContents()
        activeDataProvider = provider
        guard pasteboard.writeObjects([item]) else {
            releaseActiveProvider()
            return false
        }
        return true
    }

    @discardableResult
    func writeString(_ string: String) -> Bool {
        writeString(string, concealed: false)
    }

    @discardableResult
    func writeString(_ string: String, concealed: Bool) -> Bool {
        guard let item = Self.makeStringPasteboardItem(string, concealed: concealed) else { return false }
        clearContents()
        return pasteboard.writeObjects([item])
    }

    @discardableResult
    func writeFileURLs(_ urls: [URL]) -> Bool {
        writeFileURLs(urls, concealed: false)
    }

    @discardableResult
    func writeFileURLs(_ urls: [URL], concealed: Bool) -> Bool {
        guard !urls.isEmpty else { return false }
        if !concealed {
            clearContents()
            return pasteboard.writeObjects(urls.map { $0 as NSURL })
        }
        guard let items = Self.makeFileURLPasteboardItems(urls, concealed: true) else { return false }
        clearContents()
        return pasteboard.writeObjects(items)
    }

    /// Reading a representation may start a provider, fetch a file, or request a
    /// Universal Clipboard transfer. A passive menu refresh only needs the types.
    func advertisedBadge() -> ClipboardPinBadge {
        if hasImageData() { return .image }
        if pasteboard.availableType(from: [.fileURL]) != nil { return .file }
        if pasteboard.availableType(from: [.string]) != nil { return .text }
        return .empty
    }

    func hasImageData() -> Bool {
        pasteboard.availableType(from: [.png, .tiff]) != nil
    }

    func hasAnyContent() -> Bool {
        !(pasteboard.types?.isEmpty ?? true)
    }

    func hasConcealedOrTransientContent() -> Bool {
        if pasteboard.availableType(from: ClipboardStore.concealmentPasteboardTypes) != nil {
            return true
        }
        if let items = pasteboard.pasteboardItems {
            for item in items where item.availableType(from: ClipboardStore.concealmentPasteboardTypes) != nil {
                return true
            }
        }
        return false
    }

    func peekTextBadge() -> ClipboardPinBadge {
        guard pasteboard.availableType(from: [.string]) != nil else { return .empty }
        // Inspect raw UTF-8 bytes directly with a bounded prefix window so giant multi-MB
        // clipboard strings never materialize full Swift Strings during popover badge refreshes.
        if let rawData = pasteboard.data(forType: .string) {
            return ClipboardStore.classifyUTF8TextBadge(from: rawData)
        }
        guard let string = pasteboard.string(forType: .string) else { return .empty }
        return ClipboardStore.classifyTextBadge(from: string)
    }

    func data(forType type: NSPasteboard.PasteboardType) -> Data? {
        pasteboard.data(forType: type)
    }

    func string() -> String? {
        pasteboard.string(forType: .string)
    }

    private static let knownImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tiff", "tif", "gif", "heic", "heif", "webp", "bmp", "ico",
    ]

    /// Classifies whether a file URL refers to an image without triggering synchronous UTI
    /// filesystem/network probes on remote or mounted volumes.
    internal static func isImageFileURLWithoutRemoteProbe(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty {
            if knownImageExtensions.contains(ext) {
                return true
            }
            if let utType = UTType(filenameExtension: ext), !utType.isDynamic {
                return utType.conforms(to: .image)
            }
            return false
        }

        // Extensionless path: skip potentially remote or mounted volumes without disk/network I/O.
        let path = PrivateFileSecurity.normalizedPath(url.path)
        guard !path.isEmpty,
              !path.hasPrefix("/Volumes/"),
              !path.hasPrefix("/Network/"),
              !path.hasPrefix("/net/")
        else {
            return false
        }

        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }

        var fs = statfs()
        guard Darwin.fstatfs(fd, &fs) == 0,
              (fs.f_flags & UInt32(MNT_LOCAL)) != 0
        else {
            return false
        }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 8
        else {
            return false
        }

        var header = [UInt8](repeating: 0, count: 16)
        let bytesRead = header.withUnsafeMutableBytes { buf in
            Darwin.read(fd, buf.baseAddress, buf.count)
        }
        guard bytesRead >= 4 else { return false }
        return matchesImageMagicHeader(header, count: bytesRead)
    }

    private static func matchesImageMagicHeader(_ bytes: [UInt8], count: Int) -> Bool {
        // PNG
        if count >= 8 && bytes.prefix(8).elementsEqual(ClipboardStore.pngSignature) {
            return true
        }
        // JPEG
        if count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return true
        }
        // GIF87a / GIF89a
        if count >= 6 && bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38
            && (bytes[4] == 0x37 || bytes[4] == 0x39) && bytes[5] == 0x61 {
            return true
        }
        // TIFF (little-endian II*0 or big-endian MM0*)
        if count >= 4 && ((bytes[0] == 0x49 && bytes[1] == 0x49 && bytes[2] == 0x2A && bytes[3] == 0x00)
            || (bytes[0] == 0x4D && bytes[1] == 0x4D && bytes[2] == 0x00 && bytes[3] == 0x2A)) {
            return true
        }
        // BMP
        if count >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D {
            return true
        }
        // WebP (RIFF....WEBP)
        if count >= 12 && bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46
            && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50 {
            return true
        }
        // HEIC/HEIF/AVIF ISO BMFF container (....ftyp)
        if count >= 12 && bytes[4] == 0x66 && bytes[5] == 0x74 && bytes[6] == 0x79 && bytes[7] == 0x70 {
            let brand = String(bytes: bytes[8..<12], encoding: .ascii) ?? ""
            if ["heic", "heix", "hevc", "hevx", "mif1", "msf1", "avif", "avis"].contains(brand) {
                return true
            }
        }
        return false
    }

    func readImageFileURLs() -> [URL] {
        guard pasteboard.availableType(from: [.fileURL]) != nil else { return [] }
        // Avoid `.urlReadingContentsConformToTypes` so AppKit never performs synchronous
        // LaunchServices/filesystem UTI probes on remote or slow mounted volumes.
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
        ]
        guard let nsURLs = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [NSURL] else {
            return []
        }
        return nsURLs.compactMap { nsURL -> URL? in
            guard nsURL.isFileURL else { return nil }
            let resolved: URL
            if nsURL.isFileReferenceURL() {
                guard let pathURL = nsURL.filePathURL else { return nil }
                resolved = pathURL
            } else {
                resolved = nsURL as URL
            }
            return Self.isImageFileURLWithoutRemoteProbe(resolved) ? resolved : nil
        }
    }
}

extension SystemClipboardPasteboard {
    func writeDeferredImage(
        _ image: DeferredClipboardImage, concealed: Bool, onFailure: @escaping @MainActor @Sendable () -> Void
    ) -> Bool {
        let provider = ImagePasteboardProvider(png: image.png, tiff: image.tiff)
        let item = NSPasteboardItem()
        guard item.setDataProvider(provider, forTypes: [.png, .tiff]),
              !concealed || Self.applyConcealmentMarkers(to: item) else { return false }
        clearContents()
        activeDataProvider = provider
        guard pasteboard.writeObjects([item]) else {
            releaseActiveProvider()
            return false
        }
        pendingRevision = changeCount
        image.whenReady { [weak self, weak provider] in
            guard let self, let provider, self.activeDataProvider === provider else { return }
            if !self.materializePendingImage() { onFailure() }
        }
        return true
    }

    /// Resolve our own promise once so the pasteboard server retains the PNG after CCX exits.
    /// Never declare a second item or replace clipboard content copied in the interim.
    @discardableResult
    func materializePendingImage() -> Bool {
        guard let revision = pendingRevision else { return true }
        pendingRevision = nil
        guard revision == changeCount, activeDataProvider?.invalidated == false else {
            releaseActiveProvider()
            return true
        }
        if pasteboard.data(forType: .png) != nil { return true }
        guard revision == changeCount, activeDataProvider?.invalidated == false else { return true }
        return pasteboard.data(forType: .tiff) != nil
    }
}

/// In-memory `ClipboardPasteboard` implementation for deterministic, isolated tests.
@MainActor
public final class InMemoryClipboardPasteboard: ClipboardPasteboard {
    public private(set) var changeCount: Int = 0
    private var dataByType: [NSPasteboard.PasteboardType: Data] = [:]
    private var text: String?
    private var storedImageFileURLs: [URL] = []
    private var storedAllFileURLs: [URL] = []
    /// Per-item type/data snapshots for verifying multi-item concealment in unit tests.
    internal private(set) var writtenItemsForTesting: [[NSPasteboard.PasteboardType: Data]] = []

    public var imageFileURLs: [URL] {
        get { storedImageFileURLs }
        set {
            storedImageFileURLs = newValue
            storedAllFileURLs = newValue
            writtenItemsForTesting = newValue.map { url in
                [.fileURL: Data(url.absoluteString.utf8)]
            }
            changeCount += 1
        }
    }

    public init() {}

    public func clearContents() {
        dataByType.removeAll()
        text = nil
        storedImageFileURLs = []
        storedAllFileURLs = []
        writtenItemsForTesting = []
        changeCount += 1
    }

    @discardableResult
    public func writeData(_ items: [(NSPasteboard.PasteboardType, Data)]) -> Bool {
        dataByType.removeAll()
        text = nil
        storedImageFileURLs = []
        storedAllFileURLs = []
        var itemMap: [NSPasteboard.PasteboardType: Data] = [:]
        for (type, data) in items {
            dataByType[type] = data
            itemMap[type] = data
        }
        writtenItemsForTesting = itemMap.isEmpty ? [] : [itemMap]
        changeCount += 1
        return true
    }

    @discardableResult
    public func writeString(_ string: String) -> Bool {
        writeString(string, concealed: false)
    }

    @discardableResult
    public func writeString(_ string: String, concealed: Bool) -> Bool {
        dataByType.removeAll()
        storedImageFileURLs = []
        storedAllFileURLs = []
        text = string
        var itemMap: [NSPasteboard.PasteboardType: Data] = [.string: Data(string.utf8)]
        if concealed {
            for marker in ClipboardStore.concealmentPasteboardTypes {
                dataByType[marker] = Data()
                itemMap[marker] = Data()
            }
        }
        writtenItemsForTesting = [itemMap]
        changeCount += 1
        return true
    }

    @discardableResult
    public func writeFileURLs(_ urls: [URL]) -> Bool {
        writeFileURLs(urls, concealed: false)
    }

    @discardableResult
    public func writeFileURLs(_ urls: [URL], concealed: Bool) -> Bool {
        dataByType.removeAll()
        text = nil
        storedAllFileURLs = urls
        storedImageFileURLs = urls.filter(Self.isImageFileURL)
        if concealed && !urls.isEmpty {
            for marker in ClipboardStore.concealmentPasteboardTypes {
                dataByType[marker] = Data()
            }
        }
        writtenItemsForTesting = urls.map { url in
            var itemMap: [NSPasteboard.PasteboardType: Data] = [
                .fileURL: Data(url.absoluteString.utf8),
            ]
            if concealed {
                for marker in ClipboardStore.concealmentPasteboardTypes {
                    itemMap[marker] = Data()
                }
            }
            return itemMap
        }
        changeCount += 1
        return true
    }

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tiff", "tif", "gif", "heic", "heif", "webp", "bmp", "ico",
    ]

    private static func isImageFileURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext.isEmpty { return true }
        if imageExtensions.contains(ext) { return true }
        if let utType = UTType(filenameExtension: ext), !utType.isDynamic {
            return utType.conforms(to: .image)
        }
        return false
    }

    public func hasImageData() -> Bool {
        dataByType[.png] != nil || dataByType[.tiff] != nil
    }

    public func hasAnyContent() -> Bool {
        hasImageData()
            || !storedAllFileURLs.isEmpty
            || !(text?.allSatisfy(\.isWhitespace) ?? true)
    }

    public func hasConcealedOrTransientContent() -> Bool {
        for marker in ClipboardStore.concealmentPasteboardTypes {
            if dataByType[marker] != nil {
                return true
            }
        }
        for item in writtenItemsForTesting {
            for marker in ClipboardStore.concealmentPasteboardTypes where item[marker] != nil {
                return true
            }
        }
        return false
    }

    public func peekTextBadge() -> ClipboardPinBadge {
        guard let text else { return .empty }
        return ClipboardStore.classifyTextBadge(from: text)
    }

    /// Simulates a third-party app writing text tagged with explicit pasteboard markers
    /// (such as `org.nspasteboard.ConcealedType` or `org.nspasteboard.TransientType`) for unit tests.
    internal func writeStringForTesting(_ string: String, markers: [NSPasteboard.PasteboardType]) {
        dataByType.removeAll()
        storedImageFileURLs = []
        storedAllFileURLs = []
        text = string
        var itemMap: [NSPasteboard.PasteboardType: Data] = [.string: Data(string.utf8)]
        for marker in markers {
            dataByType[marker] = Data()
            itemMap[marker] = Data()
        }
        writtenItemsForTesting = [itemMap]
        changeCount += 1
    }

    public func data(forType type: NSPasteboard.PasteboardType) -> Data? {
        dataByType[type]
    }

    public func string() -> String? {
        text
    }

    public func readImageFileURLs() -> [URL] {
        storedImageFileURLs
    }
}

// MARK: - ClipboardStore Pasteboard Read, Write & Concealment

extension ClipboardStore {
    /// Empties the pasteboard and invalidates any cached badge, identity, or lazy TIFF provider.
    public func clearClipboard() {
        cachedBadge = nil
        cachedCopiedImageIdentity = nil
        lastOwnedPasteboardChangeCount = nil
        pasteboard.clearContents()
    }

    /// Clears both the in-memory recent snip history and the system pasteboard.
    public func clearHistoryAndClipboard() {
        clearHistory()
        clearClipboard()
    }

    /// Clears recent snip history and clears the system pasteboard only if its current contents
    /// were written by CCX (`pasteboard.changeCount == lastOwnedPasteboardChangeCount`).
    public func clearHistoryAndOwnedClipboard() {
        clearHistory()
        if ownsCurrentPasteboardContent {
            clearClipboard()
        }
    }

    public enum CopyResult: Equatable, Sendable {
        case copied, changed, unavailable, failed
    }

    /// Reuse the stored PNG. A preview is never an exportable substitute.
    @discardableResult
    public func copyHistoryEntry(_ entry: SnipHistoryEntry) -> CopyResult {
        guard let current = history.first(where: { $0.id == entry.id }) else { return .unavailable }
        if let png = current.originalPNG() {
            return writePNG(png, scale: current.scale, identity: current.pinIdentity) ? .copied : .failed
        }
        guard current.hasInMemoryFullImage, let image = current.image else {
            removeUnavailableEntry(current)
            return .unavailable
        }
        return copyImage(image, scale: current.scale, historyEntryID: current.id) ? .copied : .failed
    }

    internal nonisolated static func fallbackTIFFPasteboardItems(
        tiff: Data,
        concealed: Bool
    ) -> [(NSPasteboard.PasteboardType, Data)] {
        var items: [(NSPasteboard.PasteboardType, Data)] = [(.tiff, tiff)]
        if concealed {
            for marker in concealmentPasteboardTypes {
                items.append((marker, Data()))
            }
        }
        return items
    }

    /// Publishes both formats immediately. Large PNGs encode in the background, while
    /// LZW-compressed TIFF is only encoded when a receiving app requests it.
    @discardableResult
    public func copyImage(_ image: CGImage, scale: CGFloat, historyEntryID: UUID? = nil) -> Bool {
        let fingerprint = historyEntryID
            .flatMap { id in history.first(where: { $0.id == id })?.fingerprint }
            ?? ImageFingerprint(image: image)
        let identity = PinContentIdentity.image(fingerprint, historyEntryID: historyEntryID)
        if let deferred = deferredImage(for: image, scale: scale) {
            return writeDeferred(deferred, identity: identity)
        }
        if let png = Self.encodePNG(image, scale: scale) {
            return writePNG(png, scale: scale, identity: identity)
        }
        guard let tiff = Self.encode(image, type: .tiff, scale: scale) else { return false }
        let items = Self.fallbackTIFFPasteboardItems(tiff: tiff, concealed: concealFromClipboardManagers)
        return finishWrite(pasteboard.writeData(items), image: identity)
    }

    internal func writePNG(_ png: Data, scale: CGFloat, identity: PinContentIdentity) -> Bool {
        let success = pasteboard.writeLazyImage(png: png, concealed: concealFromClipboardManagers) {
            Self.convertImageDataToTIFF(png, scale: scale)
        }
        return finishWrite(success, image: identity)
    }

    func writeDeferred(_ image: DeferredClipboardImage, identity: PinContentIdentity) -> Bool {
        guard let system = pasteboard as? SystemClipboardPasteboard else { return false }
        let success = system.writeDeferredImage(image, concealed: concealFromClipboardManagers) { [weak self] in
            guard let self, self.ownsCurrentPasteboardContent else { return }
            self.clearClipboard()
            self.onDeferredCopyFailed?()
        }
        return finishWrite(success, image: identity)
    }

    private func finishWrite(_ success: Bool, image: PinContentIdentity? = nil) -> Bool {
        let count = pasteboard.changeCount
        lastOwnedPasteboardChangeCount = success ? count : nil
        cachedBadge = success && image != nil ? (count, .image) : nil
        cachedCopiedImageIdentity = success ? image.map { (count, $0) } : nil
        return success
    }

    /// Capture before suspending for OCR or a file export.
    public var clipboardRevision: Int { pasteboard.changeCount }

    public func copyText(_ text: String, ifUnchangedSince revision: Int) -> CopyResult {
        guard clipboardRevision == revision else { return .changed }
        return copyText(text) ? .copied : .failed
    }

    @discardableResult
    public func copyText(_ text: String) -> Bool {
        finishWrite(pasteboard.writeString(text, concealed: concealFromClipboardManagers))
    }

    @discardableResult
    public func copyFileURL(_ url: URL) -> Bool {
        finishWrite(pasteboard.writeFileURLs([url], concealed: concealFromClipboardManagers))
    }

    /// Returns `true` when the pasteboard carries `org.nspasteboard.ConcealedType` or
    /// `org.nspasteboard.TransientType` written by another application (e.g. a password manager).
    /// CCX never reads, previews, or pins concealed/transient third-party clipboard entries.
    internal var isExternalConcealedOrTransientPasteboard: Bool {
        !ownsCurrentPasteboardContent && pasteboard.hasConcealedOrTransientContent()
    }

    /// Zero-decode clipboard identity lookup when the current pasteboard item is text, HEX color,
    /// or a previously fingerprinted image at the same `changeCount`.
    public func cachedClipboardIdentityIfKnown() -> PinContentIdentity? {
        if isExternalConcealedOrTransientPasteboard {
            return nil
        }
        let changeCount = pasteboard.changeCount
        if let cached = cachedCopiedImageIdentity, cached.changeCount == changeCount {
            return cached.identity
        }
        guard ownsCurrentPasteboardContent || !(pasteboard is SystemClipboardPasteboard) else { return nil }
        switch peekPinBadge() {
        case .image, .file, .empty:
            return nil
        case let .color(sample):
            return .color(sample)
        case .text:
            guard let string = pasteboard.string(),
                  let trimmed = Self.trimmedPinText(from: string)
            else {
                return nil
            }
            return .text(trimmed)
        }
    }

    /// Computes or reuses the `PinContentIdentity` for a decoded `ClipboardPinPayload`.
    public func identity(for payload: ClipboardPinPayload) -> PinContentIdentity {
        let changeCount = pasteboard.changeCount
        switch payload {
        case let .image(image, _):
            if let cached = cachedCopiedImageIdentity, cached.changeCount == changeCount {
                return cached.identity
            }
            return .image(ImageFingerprint(image: image))
        case let .color(sample):
            return .color(sample)
        case let .text(string):
            return .text(string)
        }
    }

    /// Reads the pasteboard payload along with its cached or freshly computed identity.
    public func readPinPayloadWithIdentity() -> (payload: ClipboardPinPayload, identity: PinContentIdentity)? {
        let changeCount = pasteboard.changeCount
        guard let payload = readPinPayload() else { return nil }
        let resolved = identity(for: payload)
        if case .image = resolved {
            cachedCopiedImageIdentity = (changeCount, resolved)
        }
        return (payload, resolved)
    }

    /// Classifies the current pasteboard content without decoding full bitmap image payloads,
    /// caching the result against `pasteboard.changeCount`.
    public func peekPinBadge() -> ClipboardPinBadge {
        let changeCount = pasteboard.changeCount
        if let cached = cachedBadge, cached.changeCount == changeCount {
            return cached.badge
        }
        if isExternalConcealedOrTransientPasteboard {
            cachedBadge = (changeCount, .empty)
            return .empty
        }
        let badge: ClipboardPinBadge
        if let system = pasteboard as? SystemClipboardPasteboard, !ownsCurrentPasteboardContent {
            badge = system.advertisedBadge()
        } else if pasteboard.hasImageData() || !pasteboard.readImageFileURLs().isEmpty {
            badge = .image
        } else {
            badge = pasteboard.peekTextBadge()
        }
        cachedBadge = (changeCount, badge)
        return badge
    }

    /// Reads the pasteboard in priority order: bitmap image (PNG/TIFF data or an image
    /// file URL), then a HEX color string, then trimmed non-empty text.
    public func readPinPayload() -> ClipboardPinPayload? {
        guard !isExternalConcealedOrTransientPasteboard else { return nil }
        if let (image, scale) = readImage() {
            return .image(image, scale: scale)
        }
        guard let string = pasteboard.string() else { return nil }
        if let color = CCXColorSample.parseHex(string) {
            return .color(color)
        }
        guard let trimmed = Self.trimmedPinText(from: string) else { return nil }
        return .text(trimmed)
    }

    private func readImage() -> (CGImage, CGFloat)? {
        guard !isExternalConcealedOrTransientPasteboard else { return nil }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pasteboard.data(forType: type), let decoded = Self.decode(data) {
                return decoded
            }
        }
        for url in pasteboard.readImageFileURLs() {
            if let decoded = Self.decodeImageFile(at: url) {
                return decoded
            }
        }
        return nil
    }
}
