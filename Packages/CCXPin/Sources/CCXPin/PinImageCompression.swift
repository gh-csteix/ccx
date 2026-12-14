import CCXCore
import CoreGraphics
import Foundation

/// Serial compression bounds simultaneous scratch buffers. The owner retains the job only
/// while a closed snapshot or idle editor still needs it. Queued work never owns a panel.
final class PinImageCompression: Sendable {
    private static let queue = DispatchQueue(label: "com.lizhichaox.ccx.pin-compression", qos: .utility)
    let image: CGImage
    let scale: CGFloat
    let bytes: Int
    var shouldDefer: Bool { bytes >= 2 * 1024 * 1024 }

    init(_ image: CGImage, scale: CGFloat) {
        self.image = image
        self.scale = scale
        let (size, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        // Cap individual estimates so summing the five history slots cannot overflow.
        bytes = overflow ? Int.max / 8 : min(size, Int.max / 8)
    }

    func start(_ finish: @escaping @MainActor @Sendable (PinImageCompression, Data?) -> Void) {
        Self.queue.async { [weak self] in
            guard let self else { return }
            let data = ClipboardStore.encodePNG(self.image, scale: self.scale)
            DispatchQueue.main.async { [weak self] in
                if let self { finish(self, data) }
            }
        }
    }
}
