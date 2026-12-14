import AppKit
import Foundation
import os

/// One encode shared by the pasteboard promise and the private history writer.
/// The encoder never calls AppKit or waits for the main actor.
final class DeferredClipboardImage: Sendable {
    typealias Encoder = @Sendable (CGImage, CGFloat) -> Data?
    private static let queue = DispatchQueue(label: "com.lizhichaox.ccx.clipboard-png", qos: .userInitiated)
    private let group = DispatchGroup()
    private let result = OSAllocatedUnfairLock<Data?>(initialState: nil)
    private let source: OSAllocatedUnfairLock<CGImage?>
    let scale: CGFloat

    init(image: CGImage, scale: CGFloat, encode: @escaping Encoder = ClipboardStore.encodePNG) {
        source = OSAllocatedUnfairLock(initialState: image)
        self.scale = scale
        // A superseded, non-persistent copy need not retain a queued bitmap.
        Self.queue.async(group: group) { [weak self] in
            guard let self, let input = self.source.withLock({ $0 }) else { return }
            let data = encode(input, scale)
            self.result.withLock { $0 = data }
            if data != nil { self.source.withLock { $0 = nil } }
        }
    }

    func whenReady(_ callback: @escaping @MainActor @Sendable () -> Void) {
        group.notify(queue: .main) { MainActor.assumeIsolated { callback() } }
    }

    /// Called by a synchronous pasteboard reader, the disk writer or the termination flush.
    func png() -> Data? {
        group.wait()
        return result.withLock { $0 }
    }

    func tiff() -> Data? {
        if let data = png() { return ClipboardStore.convertImageDataToTIFF(data, scale: scale) }
        guard let image = source.withLock({ $0 }) else { return nil }
        return ClipboardStore.encode(image, type: .tiff, scale: scale)
    }
}

extension ClipboardStore {
    /// Small images avoid the dispatch cost. Keep synchronous detachment for parent-backed crops.
    func deferredImage(for image: CGImage, scale: CGFloat) -> DeferredClipboardImage? {
        guard pasteboard is SystemClipboardPasteboard,
              Self.estimatedMemoryBytes(for: image) >= 2 * 1024 * 1024,
              !Self.isOversizedBackingImage(image) else { return nil }
        return DeferredClipboardImage(image: image, scale: scale)
    }
}

/// All mutable provider state is protected by the lock, including invalidation from AppKit.
final class ImagePasteboardProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private typealias Reader = @Sendable () -> Data?
    private let readers: OSAllocatedUnfairLock<[NSPasteboard.PasteboardType: Reader]>

    init(png: (@Sendable () -> Data?)? = nil, tiff: @escaping @Sendable () -> Data?) {
        var providers: [NSPasteboard.PasteboardType: Reader] = [.tiff: tiff]
        providers[.png] = png
        readers = OSAllocatedUnfairLock(initialState: providers)
    }

    func invalidate() { readers.withLock { $0.removeAll() } }
    var invalidated: Bool { readers.withLock { $0.isEmpty } }

    func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType
    ) {
        guard let read = readers.withLock({ $0[type] }), let data = read(), !invalidated else { return }
        item.setData(data, forType: type)
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) { invalidate() }
}
