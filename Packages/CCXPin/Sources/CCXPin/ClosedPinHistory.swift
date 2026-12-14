import CCXCore
import CoreGraphics
import Foundation
import ImageIO

/// A pending entry occupies its original LIFO position, so immediate reopen never waits
/// for compression. Removing an entry drops its queued work and rejects late results.
@MainActor
final class ClosedPinHistory {
    enum Payload {
        case pending(PinImageCompression)
        case compressedPNG(Data, scale: CGFloat)
        case text(String)
        case color(CCXColorSample)

        var compressedBytes: Int {
            switch self {
            case let .compressedPNG(data, _): data.count
            case .pending, .text, .color: 0
            }
        }
    }

    struct Snapshot {
        var payload: Payload
        let frame: CGRect
        let state: PinState
        let contentIdentity: PinContentIdentity
    }

    private var entries: [Snapshot] = []
    var snapshotLimit = PinManager.maxClosedPinSnapshotBytes
    var totalLimit = PinManager.maxClosedPinHistoryBytes
    var pendingLimit = 192 * 1024 * 1024
    var onEviction: (() -> Void)?
    private(set) var encodeCount = 0

    var count: Int { entries.count }
    var last: Snapshot? { entries.last }
    var compressedBytes: Int { entries.reduce(0) { $0 + $1.payload.compressedBytes } }
    var pendingBytes: Int {
        entries.reduce(0) { sum, entry in
            if case let .pending(input) = entry.payload { return sum + input.bytes }
            return sum
        }
    }

    func removeLast() { entries.removeLast() }
    func removeAll() { entries.removeAll() }

    func append(_ content: PinContent, frame: CGRect, state: PinState, identity: PinContentIdentity) -> Bool {
        let payload: Payload
        switch content {
        case let .image(image, scale):
            guard snapshotLimit > 0, totalLimit > 0 else { return false }
            encodeCount += 1
            let input = PinImageCompression(image, scale: scale)
            if input.shouldDefer {
                payload = .pending(input)
                compress(input)
            } else {
                guard let png = ClipboardStore.encodePNG(image, scale: scale), fits(png) else { return false }
                payload = .compressedPNG(png, scale: scale)
            }
        case let .text(text): payload = .text(text)
        case let .color(color): payload = .color(color)
        }
        var restored = state
        restored.isClickThrough = false
        entries.append(Snapshot(payload: payload, frame: frame, state: restored, contentIdentity: identity))
        trim()
        return true
    }

    private func fits(_ png: Data) -> Bool {
        !png.isEmpty && png.count <= min(snapshotLimit, totalLimit)
    }

    private func compress(_ input: PinImageCompression) {
        input.start { [weak self] input, png in
            guard let self, let index = self.entries.firstIndex(where: {
                if case let .pending(other) = $0.payload { return other === input }
                return false
            }) else { return }
            let oldCount = self.count
            if let png, self.fits(png) {
                self.entries[index].payload = .compressedPNG(png, scale: input.scale)
                self.trim()
            } else {
                self.entries.remove(at: index)
            }
            if self.count != oldCount { self.onEviction?() }
        }
    }

    private func trim() {
        while count > PinManager.maxClosedPinHistory { entries.removeFirst() }
        // Retain at most one exceptional image above the working budget.
        while pendingBytes > pendingLimit, let index = entries.firstIndex(where: {
            if case .pending = $0.payload { return true }
            return false
        }), case let .pending(input) = entries[index].payload, pendingBytes > input.bytes {
            entries.remove(at: index)
        }
        while compressedBytes > max(0, totalLimit),
              let index = entries.firstIndex(where: { $0.payload.compressedBytes > 0 }) {
            entries.remove(at: index)
        }
    }

    func content(of snapshot: Snapshot) -> PinContent? {
        switch snapshot.payload {
        case let .pending(input):
            return .image(input.image, scale: input.scale)
        case let .compressedPNG(pngData, scale):
            let maxBytes = max(PinManager.maxClosedPinSnapshotBytes, snapshotLimit)
            guard let image = Self.decodePNG(pngData, maxBytes: maxBytes) else { return nil }
            return .image(image, scale: scale)
        case let .text(string):
            return .text(string)
        case let .color(sample):
            return .color(sample)
        }
    }

    private static func decodePNG(_ data: Data, maxBytes: Int) -> CGImage? {
        guard !data.isEmpty, data.count <= maxBytes else { return nil }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let propWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let propHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              isSafeDecodedImageSize(width: propWidth, height: propHeight),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              isSafeDecodedImageSize(width: image.width, height: image.height)
        else {
            return nil
        }
        return image
    }

    private static func isSafeDecodedImageSize(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0,
              width <= PinLayout.maxImagePixelDimension,
              height <= PinLayout.maxImagePixelDimension
        else { return false }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && pixels <= PinLayout.maxImagePixelCount
    }
}
