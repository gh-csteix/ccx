import CCXCore
import CoreGraphics
import CoreVideo
import Foundation
import os

/// Canonical `32BGRA` (little-endian `[B, G, R, X]`) frame buffer with precomputed horizontal
/// row signatures and gradient energy for fast, low-allocation vertical scroll stitching.
public struct ScrollFrameBuffer: Sendable {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let bgraData: Data
    public let colorSpaceName: String?
    public let iccProfileData: Data?

    let marginLeft: Int
    let marginRight: Int
    let signatureWidth: Int
    /// Flattened `height * signatureWidth` 8-bit luma samples in top-down row order.
    let rowSignatures: [UInt8]
    /// Horizontal luma gradient energy per row across `signatureWidth` interior samples.
    let rowEnergy: [Int32]
    /// Combined horizontal + vertical luma contrast per row across interior samples.
    let rowContrast: [Int32]

    private static let signatureSampleLimit = 64
    public static let maxFrameDimension = 16_384
    public static let maxFrameBytes = 256 * 1024 * 1024

    /// Canonical bitmap info matching `kCVPixelFormatType_32BGRA` on macOS (little-endian `arm64` and `x86_64`).
    nonisolated static var canonicalBitmapInfo: CGBitmapInfo {
        CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
    }

    private static func checkedFrameByteLayout(width: Int, height: Int) -> (bytesPerRow: Int, byteCount: Int)? {
        guard width >= 4, height >= 8, width <= maxFrameDimension, height <= maxFrameDimension else { return nil }
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow else { return nil }
        let (byteCount, countOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !countOverflow, byteCount > 0, byteCount <= maxFrameBytes else { return nil }
        return (bytesPerRow, byteCount)
    }

    private static func resolvedOutputRGBColorSpace(for colorSpace: CGColorSpace?) -> CGColorSpace {
        if let space = colorSpace, space.model == .rgb {
            if space.supportsOutput && !CGColorSpaceUsesExtendedRange(space) && !CGColorSpaceUsesITUR_2100TF(space) {
                return space
            }
            if let displayP3 = CGColorSpace(name: CGColorSpace.displayP3) {
                return displayP3
            }
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// Initializes a canonical buffer directly from a ScreenCaptureKit `kCVPixelFormatType_32BGRA`
    /// `CVPixelBuffer`, releasing the read-only pixel buffer lock before returning.
    public init?(pixelBuffer: CVPixelBuffer) {
        self.init(pixelBuffer: pixelBuffer, extractColorSpace: true)
    }

    init?(pixelBuffer: CVPixelBuffer, extractColorSpace: Bool) {
        guard let locked = Self.validatedPixelBuffer(pixelBuffer) else { return nil }
        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess, let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }

        let copied: (data: Data, colorSpaceName: String?, iccProfileData: Data?)?
        if Self.validateLockedBackingStore(
            pixelBuffer: pixelBuffer,
            height: locked.height,
            dstBytesPerRow: locked.bytesPerRow
        ) != nil {
            let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let data = Self.copyLockedBGRA(
                baseAddress: baseAddress,
                height: locked.height,
                srcBytesPerRow: srcBytesPerRow,
                dstBytesPerRow: locked.bytesPerRow,
                byteCount: locked.byteCount
            )
            let (colorSpaceName, iccProfileData) = Self.extractColorSpaceMetadata(
                from: pixelBuffer,
                extractColorSpace: extractColorSpace
            )
            copied = (data, colorSpaceName, iccProfileData)
        } else {
            copied = nil
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)

        guard let copied else { return nil }
        self.init(
            width: locked.width,
            height: locked.height,
            bytesPerRow: locked.bytesPerRow,
            bgraData: copied.data,
            colorSpaceName: copied.colorSpaceName,
            iccProfileData: copied.iccProfileData
        )
    }

    static func validatedPixelBuffer(
        _ pixelBuffer: CVPixelBuffer
    ) -> (width: Int, height: Int, bytesPerRow: Int, byteCount: Int)? {
        guard !CVPixelBufferIsPlanar(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard let layout = checkedFrameByteLayout(width: width, height: height) else { return nil }
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        return (width, height, layout.bytesPerRow, layout.byteCount)
    }

    static func validateLockedBackingStore(
        pixelBuffer: CVPixelBuffer,
        height: Int,
        dstBytesPerRow: Int
    ) -> Int? {
        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard srcBytesPerRow >= dstBytesPerRow else { return nil }
        // Validate that reading all rows stays strictly inside the backing allocation.
        let dataSize = CVPixelBufferGetDataSize(pixelBuffer)
        let (leadingRowsBytes, leadingOverflow) = srcBytesPerRow.multipliedReportingOverflow(by: height - 1)
        guard !leadingOverflow else { return nil }
        let (requiredSrcBytes, totalOverflow) = leadingRowsBytes.addingReportingOverflow(dstBytesPerRow)
        guard !totalOverflow, requiredSrcBytes <= dataSize else { return nil }
        return srcBytesPerRow
    }

    static func copyLockedBGRA(
        baseAddress: UnsafeMutableRawPointer,
        height: Int,
        srcBytesPerRow: Int,
        dstBytesPerRow: Int,
        byteCount: Int,
        bufferPool: ScrollBGRABufferPool? = nil
    ) -> Data {
        let fill: (UnsafeMutableRawPointer) -> Void = { rawStorage in
            if srcBytesPerRow == dstBytesPerRow {
                rawStorage.copyMemory(from: baseAddress, byteCount: byteCount)
            } else {
                for y in 0..<height {
                    rawStorage.advanced(by: y * dstBytesPerRow)
                        .copyMemory(from: baseAddress.advanced(by: y * srcBytesPerRow), byteCount: dstBytesPerRow)
                }
            }
        }
        if let bufferPool {
            return bufferPool.makeCopiedData(byteCount: byteCount, fill: fill)
        }
        // Avoid zero-filling 10–25 MB before immediately overwriting every byte at 20 Hz.
        if srcBytesPerRow == dstBytesPerRow {
            return Data(bytes: baseAddress, count: byteCount)
        }
        let rawStorage = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        fill(rawStorage)
        return Data(bytesNoCopy: rawStorage, count: byteCount, deallocator: .custom { ptr, _ in
            ptr.deallocate()
        })
    }

    static func extractColorSpaceMetadata(
        from pixelBuffer: CVPixelBuffer,
        extractColorSpace: Bool
    ) -> (colorSpaceName: String?, iccProfileData: Data?) {
        guard extractColorSpace else { return (nil, nil) }
        let attachedCS = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferCGColorSpaceKey, nil)
        let rawCGCS: CGColorSpace? = attachedCS.flatMap { raw in
            CFGetTypeID(raw) == CGColorSpace.typeID ? unsafeDowncast(raw, to: CGColorSpace.self) : nil
        }
        let cgCS = rawCGCS.map { resolvedOutputRGBColorSpace(for: $0) }
        let colorSpaceName = cgCS?.name as String?
        let iccProfileData = cgCS?.name == nil ? (cgCS?.copyICCData() as Data?) : nil
        return (colorSpaceName, iccProfileData)
    }

    static func makeFromCopiedBGRA(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        bgraData: Data,
        colorSpaceName: String?,
        iccProfileData: Data?
    ) -> ScrollFrameBuffer {
        ScrollFrameBuffer(
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            bgraData: bgraData,
            colorSpaceName: colorSpaceName,
            iccProfileData: iccProfileData
        )
    }

    /// Renders `cgImage` into the canonical `32BGRA` layout used at runtime by `SCStream`.
    public init?(cgImage: CGImage) {
        let width = cgImage.width
        let height = cgImage.height
        guard let layout = Self.checkedFrameByteLayout(width: width, height: height) else { return nil }

        let bytesPerRow = layout.bytesPerRow
        var data = Data(count: layout.byteCount)
        let preferredCS = Self.resolvedOutputRGBColorSpace(for: cgImage.colorSpace)
        let fallbackCS = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        var usedCS = preferredCS
        let rendered: Bool = data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress else { return false }
            let context: CGContext?
            if let primary = CGContext(
                data: ptr,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: preferredCS,
                bitmapInfo: Self.canonicalBitmapInfo.rawValue
            ) {
                context = primary
            } else if let secondary = CGContext(
                data: ptr,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: fallbackCS,
                bitmapInfo: Self.canonicalBitmapInfo.rawValue
            ) {
                usedCS = fallbackCS
                context = secondary
            } else {
                context = nil
            }
            guard let context else { return false }
            context.interpolationQuality = .none
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        self.init(
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            bgraData: data,
            colorSpaceName: usedCS.name as String?,
            iccProfileData: usedCS.name == nil ? (usedCS.copyICCData() as Data?) : nil
        )
    }

    private init(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        bgraData: Data,
        colorSpaceName: String?,
        iccProfileData: Data?
    ) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.bgraData = bgraData
        self.colorSpaceName = colorSpaceName
        self.iccProfileData = iccProfileData

        // Exclude window chrome/overlay scrollbars along edges when wide enough.
        let mLeft = width >= 120 ? min(24, width / 12) : 0
        let mRight = width >= 120 ? min(36, width / 8) : 0
        self.marginLeft = mLeft
        self.marginRight = mRight

        let interiorWidth = max(1, width - mLeft - mRight)
        let sigWidth = min(Self.signatureSampleLimit, interiorWidth)
        self.signatureWidth = sigWidth

        var sampleOffsets = [Int](repeating: 0, count: sigWidth)
        for i in 0..<sigWidth {
            let col = mLeft + (i * interiorWidth) / sigWidth
            sampleOffsets[i] = min(max(col, 0), width - 1) * 4
        }

        var signatures = [UInt8](repeating: 0, count: height * sigWidth)
        var horizEnergies = [Int32](repeating: 0, count: height)
        var combinedContrast = [Int32](repeating: 0, count: height)

        bgraData.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var prevRowFirstOffset = 0
            for y in 0..<height {
                let rowBase = y * bytesPerRow
                let sigBase = y * sigWidth
                var prevLuma = 0
                var hEnergy: Int32 = 0
                var vEnergy: Int32 = 0
                for i in 0..<sigWidth {
                    let px = rowBase + sampleOffsets[i]
                    let b = Int(ptr[px])
                    let g = Int(ptr[px + 1])
                    let r = Int(ptr[px + 2])
                    let luma = (77 * r + 150 * g + 29 * b) >> 8
                    let lumaByte = UInt8(clamping: luma)
                    signatures[sigBase + i] = lumaByte
                    if i > 0 {
                        hEnergy += Int32(abs(luma - prevLuma))
                    }
                    if y > 0 {
                        vEnergy += Int32(abs(luma - Int(signatures[prevRowFirstOffset + i])))
                    }
                    prevLuma = luma
                }
                horizEnergies[y] = hEnergy
                combinedContrast[y] = hEnergy + vEnergy
                prevRowFirstOffset = sigBase
            }
        }

        self.rowSignatures = signatures
        self.rowEnergy = horizEnergies
        self.rowContrast = combinedContrast
    }

    func resolvedColorSpace() -> CGColorSpace {
        if let colorSpaceName, let cs = CGColorSpace(name: colorSpaceName as CFString) {
            return cs
        }
        if let iccProfileData, let cs = CGColorSpace(iccData: iccProfileData as CFData) {
            return cs
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// Creates a compact `CGImage` containing only rows `[yStart, yStart + sliceHeight)`.
    public func cropCGImage(
        yStart: Int,
        height sliceHeight: Int,
        colorSpace: CGColorSpace? = nil
    ) -> CGImage? {
        guard sliceHeight > 0, yStart >= 0, yStart <= height, sliceHeight <= height - yStart else { return nil }
        let (byteStart, startOverflow) = yStart.multipliedReportingOverflow(by: bytesPerRow)
        let (byteEnd, endOverflow) = (yStart + sliceHeight).multipliedReportingOverflow(by: bytesPerRow)
        guard !startOverflow, !endOverflow, byteStart >= 0, byteEnd <= bgraData.count else { return nil }
        let sliceData = (byteStart == 0 && byteEnd == bgraData.count)
            ? bgraData
            : bgraData.subdata(in: byteStart..<byteEnd)
        guard let provider = CGDataProvider(data: sliceData as CFData) else { return nil }
        return CGImage(
            width: width,
            height: sliceHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace ?? resolvedColorSpace(),
            bitmapInfo: Self.canonicalBitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// Verified downward vertical displacement (`dy > 0`) between two scroll frames.
public struct ScrollMatchResult: Equatable, Sendable {
    public let dy: Int
    public let mad: Double

    public init(dy: Int, mad: Double) {
        self.dy = dy
        self.mad = mad
    }
}

/// Static header/footer thickness detected across two frames.
public struct ScrollStickyBounds: Equatable, Sendable {
    public let stickyTop: Int
    public let stickyBottom: Int
    public let isIdenticalFrame: Bool

    public init(stickyTop: Int, stickyBottom: Int, isIdenticalFrame: Bool) {
        self.stickyTop = stickyTop
        self.stickyBottom = stickyBottom
        self.isIdenticalFrame = isIdenticalFrame
    }
}

/// Static left/right sidebar widths detected across two frames.
public struct ScrollSidebarBounds: Equatable, Sendable {
    public let stickyLeft: Int
    public let stickyRight: Int

    public init(stickyLeft: Int, stickyRight: Int) {
        self.stickyLeft = stickyLeft
        self.stickyRight = stickyRight
    }
}

/// Detailed outcome of attempting to stitch a new scroll frame.
public enum ScrollAppendResult: Equatable, Sendable {
    case stitched
    case unchanged
    case misaligned
    case atHeightLimit
    case dimensionMismatch
}

/// Bounded, thread-safe pool of raw BGRA frame buffers reused across 20 Hz scroll capture frames
/// to eliminate repeated 10–25 MB allocation and page-fault churn while keeping memory strictly bounded.
internal final class ScrollBGRABufferPool: Sendable {
    static let defaultMaxPooledBuffers = 3

    private struct BufferEntry: Sendable {
        let pointer: UncheckedSendableBox<UnsafeMutableRawPointer>
        let byteCount: Int
    }

    private struct State: Sendable {
        var idleBuffers: [BufferEntry] = []
        var isClosed = false
        var totalAllocations = 0
        var poolHits = 0
    }

    private let maxPooledBuffers: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(maxPooledBuffers: Int = ScrollBGRABufferPool.defaultMaxPooledBuffers) {
        self.maxPooledBuffers = max(1, maxPooledBuffers)
    }

    deinit {
        drain(close: true)
    }

    internal var totalAllocationsForTesting: Int {
        state.withLock { $0.totalAllocations }
    }

    internal var poolHitsForTesting: Int {
        state.withLock { $0.poolHits }
    }

    internal var pooledCountForTesting: Int {
        state.withLock { $0.idleBuffers.count }
    }

    /// Acquires a buffer of `byteCount` bytes, populates it before wrapping in `Data`, and returns
    /// a `Data` whose custom deallocator recycles the buffer back to the pool once unreferenced.
    func makeCopiedData(byteCount: Int, fill: (UnsafeMutableRawPointer) -> Void) -> Data {
        guard byteCount > 0 else { return Data() }
        let pointer = acquire(byteCount: byteCount)
        fill(pointer)
        return Data(bytesNoCopy: pointer, count: byteCount, deallocator: .custom { [weak self] ptr, count in
            if let self {
                self.recycle(pointer: ptr, byteCount: count)
            } else {
                ptr.deallocate()
            }
        })
    }

    /// Releases all currently idle pooled buffers. Passing `close: true` prevents in-flight buffers
    /// from re-entering the pool when they finish, returning memory directly to the OS.
    func drain(close: Bool = false) {
        let toFree: [BufferEntry] = state.withLock { state in
            if close {
                state.isClosed = true
            }
            let existing = state.idleBuffers
            state.idleBuffers.removeAll(keepingCapacity: false)
            return existing
        }
        for entry in toFree {
            entry.pointer.value.deallocate()
        }
    }

    private func acquire(byteCount: Int) -> UnsafeMutableRawPointer {
        let (reused, staleToFree): (UncheckedSendableBox<UnsafeMutableRawPointer>?, [BufferEntry]) = state.withLock { state in
            if let matchIdx = state.idleBuffers.lastIndex(where: { $0.byteCount == byteCount }) {
                let entry = state.idleBuffers.remove(at: matchIdx)
                state.poolHits += 1
                return (entry.pointer, [])
            }
            let stale = state.idleBuffers
            state.idleBuffers.removeAll(keepingCapacity: false)
            state.totalAllocations += 1
            return (nil, stale)
        }
        for entry in staleToFree {
            entry.pointer.value.deallocate()
        }
        if let reused {
            return reused.value
        }
        return UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
    }

    private func recycle(pointer: UnsafeMutableRawPointer, byteCount: Int) {
        let boxed = UncheckedSendableBox(pointer)
        let shouldDeallocate: Bool = state.withLock { state in
            guard !state.isClosed, state.idleBuffers.count < maxPooledBuffers else {
                return true
            }
            if let existing = state.idleBuffers.first, existing.byteCount != byteCount {
                return true
            }
            state.idleBuffers.append(BufferEntry(pointer: boxed, byteCount: byteCount))
            return false
        }
        if shouldDeallocate {
            pointer.deallocate()
        }
    }
}

/// Zero-allocation pre-copy change filter operating directly on a locked `CVPixelBuffer` base
/// address on `streamQueue`.
///
/// Computes a compact sampled-row RGB fingerprint across the interior content columns and rejects
/// identical frames or tiny localized blinking-cursor toggles BEFORE allocating and copying a full
/// 10–25 MB `ScrollFrameBuffer`.
internal final class ScrollPixelBufferFingerprintFilter {
    enum CopyDecision {
        case copied(ScrollFrameBuffer)
        case unchanged
        case invalid
    }

    private static let maxSampleRows = 64
    private static let maxSampleCols = 32
    /// Per-channel delta (0...255) above which a sampled pixel counts as visually changed.
    private static let sampleChangeThreshold = 10
    /// Tolerate at most a tiny localized toggle (such as a blinking text caret spanning 1–2 rows × 1–2 cols).
    private static let maxLocalizedChangedRows = 2
    private static let maxLocalizedChangedColsPerRow = 2
    private static let maxLocalizedTotalChangedSamples = 4
    private static let maxLocalizedMeanChannelDiff: Double = 1.0

    private let bufferPool: ScrollBGRABufferPool
    private var hasReference = false
    private var referenceWidth = 0
    private var referenceHeight = 0
    private var referenceSampleRows = 0
    private var referenceSampleCols = 0
    private var referenceBytes: [UInt8] = []
    private var scratchBytes: [UInt8] = []

    internal private(set) var unchangedDropCount = 0
    internal private(set) var copiedFrameCount = 0
    internal var bufferPoolForTesting: ScrollBGRABufferPool { bufferPool }

    init(bufferPool: ScrollBGRABufferPool = ScrollBGRABufferPool()) {
        self.bufferPool = bufferPool
    }

    func drainBufferPool(close: Bool = false) {
        bufferPool.drain(close: close)
    }

    func copyFrameIfChanged(
        pixelBuffer: CVPixelBuffer,
        extractColorSpace: Bool
    ) -> CopyDecision {
        guard let layout = ScrollFrameBuffer.validatedPixelBuffer(pixelBuffer) else {
            return .invalid
        }
        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess, let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return .invalid
        }

        let width = layout.width
        let height = layout.height
        guard let srcBytesPerRow = ScrollFrameBuffer.validateLockedBackingStore(
            pixelBuffer: pixelBuffer,
            height: height,
            dstBytesPerRow: layout.bytesPerRow
        ) else {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
            return .invalid
        }

        // Sample interior content columns so fading overlay scrollbars near window edges do not
        // defeat idle frame rejection while real scrolling across the viewport is detected immediately.
        let mLeft = width >= 120 ? min(24, width / 12) : 0
        let mRight = width >= 120 ? min(36, width / 8) : 0
        let interiorWidth = max(1, width - mLeft - mRight)
        let sampleRows = min(Self.maxSampleRows, height)
        let sampleCols = min(Self.maxSampleCols, interiorWidth)
        let expectedCount = sampleRows * sampleCols * 3
        if scratchBytes.count != expectedCount {
            scratchBytes = [UInt8](repeating: 0, count: expectedCount)
        }

        let srcPtr = baseAddress.assumingMemoryBound(to: UInt8.self)
        scratchBytes.withUnsafeMutableBufferPointer { dst in
            guard let dstPtr = dst.baseAddress else { return }
            var writeIdx = 0
            for ry in 0..<sampleRows {
                let y = (ry * height) / sampleRows
                let rowBase = y * srcBytesPerRow
                for cx in 0..<sampleCols {
                    let x = min(mLeft + (cx * interiorWidth) / sampleCols, width - 1)
                    let px = rowBase + x * 4
                    dstPtr[writeIdx] = srcPtr[px]
                    dstPtr[writeIdx + 1] = srcPtr[px + 1]
                    dstPtr[writeIdx + 2] = srcPtr[px + 2]
                    writeIdx += 3
                }
            }
        }

        if hasReference,
           referenceWidth == width,
           referenceHeight == height,
           referenceSampleRows == sampleRows,
           referenceSampleCols == sampleCols,
           referenceBytes.count == expectedCount,
           isUnchangedComparedToReference(sampleRows: sampleRows, sampleCols: sampleCols) {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
            unchangedDropCount += 1
            return .unchanged
        }

        let copiedData = ScrollFrameBuffer.copyLockedBGRA(
            baseAddress: baseAddress,
            height: height,
            srcBytesPerRow: srcBytesPerRow,
            dstBytesPerRow: layout.bytesPerRow,
            byteCount: layout.byteCount,
            bufferPool: bufferPool
        )
        let (colorSpaceName, iccProfileData) = ScrollFrameBuffer.extractColorSpaceMetadata(
            from: pixelBuffer,
            extractColorSpace: extractColorSpace
        )
        CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)

        swap(&referenceBytes, &scratchBytes)
        hasReference = true
        referenceWidth = width
        referenceHeight = height
        referenceSampleRows = sampleRows
        referenceSampleCols = sampleCols
        copiedFrameCount += 1

        let frame = ScrollFrameBuffer.makeFromCopiedBGRA(
            width: width,
            height: height,
            bytesPerRow: layout.bytesPerRow,
            bgraData: copiedData,
            colorSpaceName: colorSpaceName,
            iccProfileData: iccProfileData
        )
        return .copied(frame)
    }

    private func isUnchangedComparedToReference(sampleRows: Int, sampleCols: Int) -> Bool {
        var changedRows = 0
        var totalChangedSamples = 0
        var totalChannelDiff = 0
        var isChanged = false

        referenceBytes.withUnsafeBufferPointer { refBuf in
            scratchBytes.withUnsafeBufferPointer { curBuf in
                guard let refPtr = refBuf.baseAddress, let curPtr = curBuf.baseAddress else { return }
                var idx = 0
                for _ in 0..<sampleRows {
                    var rowChangedCols = 0
                    for _ in 0..<sampleCols {
                        let db = abs(Int(refPtr[idx]) - Int(curPtr[idx]))
                        let dg = abs(Int(refPtr[idx + 1]) - Int(curPtr[idx + 1]))
                        let dr = abs(Int(refPtr[idx + 2]) - Int(curPtr[idx + 2]))
                        let maxDiff = max(db, max(dg, dr))
                        totalChannelDiff += db + dg + dr
                        if maxDiff > Self.sampleChangeThreshold {
                            rowChangedCols += 1
                            totalChangedSamples += 1
                        }
                        idx += 3
                    }
                    if rowChangedCols > 0 {
                        changedRows += 1
                        if rowChangedCols > Self.maxLocalizedChangedColsPerRow
                            || changedRows > Self.maxLocalizedChangedRows
                            || totalChangedSamples > Self.maxLocalizedTotalChangedSamples {
                            isChanged = true
                            return
                        }
                    }
                }
            }
        }

        if isChanged { return false }
        let meanChannelDiff = Double(totalChannelDiff) / Double(max(1, referenceBytes.count))
        return meanChannelDiff <= Self.maxLocalizedMeanChannelDiff
    }
}
