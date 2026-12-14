import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Image Codec, File Persistence & Sizing Helpers

extension ClipboardStore {
    nonisolated static func estimatedMemoryBytes(pixelWidth: Int, pixelHeight: Int) -> Int {
        let (pixelBytes, overflow1) = pixelWidth.multipliedReportingOverflow(by: pixelHeight)
        let (rgbaBytes, overflow2) = pixelBytes.multipliedReportingOverflow(by: 4)
        if overflow1 || overflow2 {
            return Int.max / 4
        }
        return max(0, rgbaBytes)
    }

    nonisolated static func estimatedMemoryBytes(for image: CGImage) -> Int {
        let rgbaBytes = estimatedMemoryBytes(pixelWidth: image.width, pixelHeight: image.height)
        let (rowBytes, overflow3) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        if overflow3 {
            return max(0, rgbaBytes)
        }
        return max(0, max(rgbaBytes, rowBytes))
    }

    nonisolated static func estimatedDiskBackedMemoryBytes(thumbnail: CGImage) -> Int {
        let thumbBytes = estimatedMemoryBytes(for: thumbnail)
        let (total, overflow) = thumbBytes.addingReportingOverflow(diskBackedEntryOverheadBytes)
        return overflow ? Int.max / 4 : total
    }

    /// Trims leading/trailing whitespace and newlines on a slice and caps length to `maxPinTextLength`
    /// so multi-MB clipboard text payloads never trigger unbounded allocations or stalls.
    nonisolated static func trimmedPinText(from string: String, maxLength: Int = maxPinTextLength) -> String? {
        guard maxLength > 0 else { return nil }
        var start = string.startIndex
        let endLimit = string.endIndex
        while start < endLimit, string[start].isWhitespace || string[start].isNewline {
            string.formIndex(after: &start)
        }
        guard start < endLimit else { return nil }

        // Advance at most `maxLength` characters from the first non-whitespace character so
        // multi-MB blobs are bounded without ever scanning or copying the entire tail.
        var cappedEnd = start
        var count = 0
        while cappedEnd < endLimit, count < maxLength {
            string.formIndex(after: &cappedEnd)
            count += 1
        }
        var trimmedEnd = cappedEnd
        while trimmedEnd > start {
            let prev = string.index(before: trimmedEnd)
            if string[prev].isWhitespace || string[prev].isNewline {
                trimmedEnd = prev
            } else {
                break
            }
        }
        guard start < trimmedEnd else { return nil }
        return String(string[start..<trimmedEnd])
    }

    /// Maximum UTF-8 byte prefix inspected during `peekPinBadge()` so giant multi-MB clipboard
    /// text payloads are classified in bounded time and memory.
    internal nonisolated static let maxPeekStringBytes = 64 * 1024

    /// Classifies an already-materialized string into `.color`, `.text`, or `.empty` with
    /// bounded prefix scanning so multi-MB whitespace blobs never stall the main actor.
    internal nonisolated static func classifyTextBadge(
        from string: String,
        maxInspectUTF8Bytes: Int = maxPeekStringBytes
    ) -> ClipboardPinBadge {
        let totalUTF8 = string.utf8.count
        guard totalUTF8 > 0 else { return .empty }
        if totalUTF8 <= 4_096 {
            if let color = CCXColorSample.parseHex(string) {
                return .color(color)
            }
            return string.allSatisfy(\.isWhitespace) ? .empty : .text
        }
        let budget = max(4_096, maxInspectUTF8Bytes)
        var scannedBytes = 0
        for ch in string {
            if !ch.isWhitespace && !ch.isNewline {
                if totalUTF8 <= budget, let color = CCXColorSample.parseHex(string) {
                    return .color(color)
                }
                return .text
            }
            scannedBytes += ch.utf8.count
            if scannedBytes >= budget {
                return .empty
            }
        }
        return .empty
    }

    /// Classifies raw UTF-8 pasteboard bytes into `.color`, `.text`, or `.empty` without
    /// allocating a full `String` for giant multi-MB clipboard payloads.
    internal nonisolated static func classifyUTF8TextBadge(
        from data: Data,
        maxInspectBytes: Int = maxPeekStringBytes
    ) -> ClipboardPinBadge {
        guard !data.isEmpty else { return .empty }
        if data.count <= 4_096 {
            let decoded = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            return classifyTextBadge(from: decoded, maxInspectUTF8Bytes: maxInspectBytes)
        }

        let budget = max(4_096, maxInspectBytes)
        let limit = min(data.count, budget)
        return data.withUnsafeBytes { rawBuffer -> ClipboardPinBadge in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return .empty }
            var idx = 0
            while idx < limit {
                let byte = base[idx]
                if Self.isASCIIWhitespace(byte) {
                    idx += 1
                    continue
                }
                if byte < 0x80 {
                    // Printable/control ASCII non-whitespace: check if the entire buffer could be a
                    // padded HEX color (only plausible when total buffer fits within the inspect budget).
                    if data.count <= budget {
                        var tokenEnd = idx
                        while tokenEnd < data.count && !Self.isASCIIWhitespace(base[tokenEnd]) && (tokenEnd - idx) <= 10 {
                            tokenEnd += 1
                        }
                        let tokenLength = tokenEnd - idx
                        if tokenLength > 0 && tokenLength <= 10 {
                            var tailIdx = tokenEnd
                            var tailAllWhitespace = true
                            while tailIdx < data.count {
                                if !Self.isASCIIWhitespace(base[tailIdx]) {
                                    tailAllWhitespace = false
                                    break
                                }
                                tailIdx += 1
                            }
                            if tailAllWhitespace {
                                let tokenSlice = UnsafeBufferPointer(start: base.advanced(by: idx), count: tokenLength)
                                let tokenString = String(decoding: tokenSlice, as: UTF8.self)
                                if let color = CCXColorSample.parseHex(tokenString) {
                                    return .color(color)
                                }
                            }
                        }
                    }
                    return .text
                }

                // Multi-byte UTF-8 sequence (e.g. CJK text or Unicode whitespace such as U+3000):
                // decode a bounded 256-byte chunk aligned on a UTF-8 lead-byte boundary.
                var chunkEnd = min(limit, idx + 256)
                if chunkEnd < data.count {
                    // Trim any trailing incomplete UTF-8 multi-byte sequence (at most 3 bytes).
                    var back = chunkEnd
                    while back > idx && (base[back] & 0xC0) == 0x80 && (chunkEnd - back) < 4 {
                        back -= 1
                    }
                    if back > idx {
                        chunkEnd = back
                    }
                }
                let chunkLen = max(1, chunkEnd - idx)
                let slice = UnsafeBufferPointer(start: base.advanced(by: idx), count: chunkLen)
                let decoded = String(decoding: slice, as: UTF8.self)
                if decoded.contains(where: { !$0.isWhitespace && !$0.isNewline }) {
                    return .text
                }
                idx += chunkLen
            }
            return .empty
        }
    }

    private nonisolated static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    /// Encodes `image` as PNG data off or on the main actor.
    public nonisolated static func encodePNG(_ image: CGImage, scale: CGFloat = 1) -> Data? {
        encode(image, type: .png, scale: scale)
    }

    /// Atomically writes pre-encoded PNG data to `url`, refusing symlinks and non-regular destinations
    /// while preserving any existing file if writing fails.
    public nonisolated static func writePNGDataAtomically(_ data: Data, to url: URL) throws {
        do {
            try AtomicFileWriter.writeDataAtomically(data, to: url)
        } catch {
            throw ClipboardStoreError.writeFailed
        }
    }

    /// Atomically creates a new unique `.png` file inside `directory` without ever overwriting
    /// existing files or following symlinks, even under concurrent quick saves in the same second.
    public nonisolated static func writePNGDataExclusively(
        _ data: Data,
        in directory: URL,
        stem: String,
        maxSuffixAttempts: Int = 9_999
    ) throws -> URL {
        do {
            return try AtomicFileWriter.writeDataExclusively(
                data,
                in: directory,
                stem: stem,
                fileExtension: "png",
                maxSuffixAttempts: maxSuffixAttempts
            )
        } catch {
            throw ClipboardStoreError.writeFailed
        }
    }

    public func savePNG(_ image: CGImage, to url: URL) throws {
        guard let data = Self.encodePNG(image, scale: 1) else {
            throw ClipboardStoreError.encodingFailed
        }
        try Self.writePNGDataAtomically(data, to: url)
    }

    /// Safely reads a regular image file URL (rejecting FIFOs, device nodes, directories, and
    /// files exceeding `maxDecodeFileBytes`) and decodes it with decompression-bomb guards.
    nonisolated static func decodeImageFile(at url: URL) -> (CGImage, CGFloat)? {
        guard url.isFileURL else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              st.st_size <= Int64(maxDecodeFileBytes)
        else { return nil }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { buf in
                Darwin.read(fd, buf.baseAddress, buf.count)
            }
            if bytesRead > 0 {
                if data.count + bytesRead > maxDecodeFileBytes { return nil }
                data.append(chunk, count: bytesRead)
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return decode(data)
    }

    nonisolated static func convertImageDataToTIFF(_ pngData: Data, scale: CGFloat) -> Data? {
        guard let (image, _) = decode(pngData) else { return nil }
        return encode(image, type: .tiff, scale: scale)
    }

    nonisolated static func encode(_ image: CGImage, type: UTType, scale: CGFloat) -> Data? {
        autoreleasepool {
            guard image.width > 0, image.height > 0 else { return nil }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                data as CFMutableData, type.identifier as CFString, 1, nil
            ) else { return nil }
            let safeScale = (scale.isFinite && scale > 0) ? max(scale, 0.01) : 1
            let dpi = 72 * safeScale
            var properties: [CFString: Any] = [
                kCGImagePropertyDPIWidth: dpi,
                kCGImagePropertyDPIHeight: dpi,
            ]
            if type == .tiff {
                // Lossless LZW compression keeps Retina clipboard copies small and fast over IPC.
                properties[kCGImagePropertyTIFFDictionary] = [
                    kCGImagePropertyTIFFCompression: 5,
                ]
            }
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            return data as Data
        }
    }

    /// Inspect a persisted PNG without expanding it to a full RGBA bitmap for clipboard copies.
    nonisolated static func matchesHistoryPNG(_ data: Data, width: Int, height: Int) -> Bool {
        guard data.starts(with: pngSignature),
              data.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]),
              isSafeImageSize(width: width, height: height),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return false }
        return (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == width
            && (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue == height
    }

    /// Decodes image data with pixel-dimension/decompression-bomb guards and derives the
    /// pixel scale from its DPI metadata (72 DPI = 1x).
    nonisolated static func decode(_ data: Data) -> (CGImage, CGFloat)? {
        guard !data.isEmpty, data.count <= maxDecodeFileBytes else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            return nil
        }

        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let propWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let propHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              isSafeImageSize(width: propWidth, height: propHeight)
        else {
            return nil
        }

        guard let image = CGImageSourceCreateImageAtIndex(source, 0, sourceOptions),
              isSafeImageSize(width: image.width, height: image.height)
        else { return nil }

        var scale: CGFloat = 1
        if let dpi = (properties[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue,
           dpi.isFinite, dpi > 0 {
            let computed = (CGFloat(dpi) / 72 * 100).rounded() / 100
            if computed.isFinite {
                scale = min(max(computed, 1), 8)
            }
        }
        return (image, scale)
    }

    /// Generates a bounded thumbnail directly via ImageIO without decoding the full bitmap when possible.
    nonisolated static func inspectAndMakeThumbnail(
        from pngData: Data,
        maxPixelDimension: CGFloat = 160
    ) -> (thumbnail: CGImage?, pixelWidth: Int, pixelHeight: Int)? {
        guard !pngData.isEmpty, pngData.count <= maxDecodeFileBytes else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(pngData as CFData, sourceOptions),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let propWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let propHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              isSafeImageSize(width: propWidth, height: propHeight)
        else {
            return nil
        }
        // Ultra-tall scroll captures use a top-cropped thumbnail built from full decode in `loadAll`.
        if Double(propHeight) > Double(propWidth) * 2.5 {
            return (nil, propWidth, propHeight)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxPixelDimension.rounded())),
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary),
              thumbnail.width > 0,
              thumbnail.height > 0
        else {
            return nil
        }
        return (thumbnail, propWidth, propHeight)
    }

    private nonisolated static func isSafeImageSize(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0,
              width <= maxDecodeDimension,
              height <= maxDecodeDimension
        else { return false }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && pixels <= maxDecodePixels
    }
}
