import CoreGraphics
import Foundation

/// Incremental, sticky-bar-aware vertical scroll stitcher storing only newly revealed strip slices.
public final class ScrollImageStitcher {
    /// Default total pixel-area ceiling (~320 MB uncompressed RGBA) preventing OOM on 5K/6K displays.
    public static let defaultMaxTotalPixels = 80_000_000
    /// Hard safety ceilings preventing accidental OOM even under extreme caller configuration.
    public static let hardMaxTotalHeight = 65_536
    public static let hardMaxTotalPixels = 160_000_000

    public let maxTotalHeight: Int
    public let maxTotalPixels: Int
    public let maxAllowedMAD: Double

    public private(set) var width: Int = 0
    public private(set) var scale: CGFloat
    public private(set) var stitchedFrameCount: Int = 0
    public private(set) var isAtHeightLimit: Bool = false
    public private(set) var detectedStickyTop: Int = 0
    public private(set) var detectedStickyBottom: Int = 0
    public private(set) var detectedStickyLeft: Int = 0
    public private(set) var detectedStickyRight: Int = 0

    private var initialFrame: ScrollFrameBuffer?
    private var frontierFrame: ScrollFrameBuffer?
    private var outputColorSpace: CGColorSpace?
    private var cachedFrontierProfile: ColumnProfiles?
    private var committedSlices: [CGImage] = []
    private var currentSlicesHeight: Int = 0
    private var frontierRows = 0..<0
    private var matchingBottomInset: Int = 0
    private var sidebars: [ScrollSidebarOverlay] = []
    private var hasLockedSidebars: Bool = false
    internal private(set) var detectedRightScrollbarSpan: ScrollRightScrollbarSpan?
    private var cumulativeScrolledHeight: Int = 0
    private var framesSinceLastDynamicProbe: Int = 0
    private static let dynamicProbeInterval = 16

    internal var isRetainingInitialFrameForTesting: Bool { initialFrame != nil }
    internal private(set) var dynamicColumnRangeProbeCountForTesting: Int = 0
    internal private(set) var columnProfileRebuildCountForTesting: Int = 0
    internal var onDidCompositeSliceForTesting: ((_ index: Int, _ remainingRetainedSlices: Int) -> Void)?

    public var effectiveMaxTotalHeight: Int {
        guard width > 0 else { return maxTotalHeight }
        return min(maxTotalHeight, max(128, maxTotalPixels / width))
    }

    public var totalStitchedHeight: Int {
        if committedSlices.isEmpty {
            return initialFrame?.height ?? 0
        }
        return currentSlicesHeight + frontierRows.count
    }

    public init(
        scale: CGFloat = 2.0,
        maxTotalHeight: Int = 32_000,
        maxAllowedMAD: Double = 8.5,
        maxTotalPixels: Int = ScrollImageStitcher.defaultMaxTotalPixels
    ) {
        self.scale = scale.isFinite ? max(1, scale) : 2.0
        self.maxTotalHeight = min(max(128, maxTotalHeight), Self.hardMaxTotalHeight)
        self.maxAllowedMAD = maxAllowedMAD.isFinite ? max(0.5, maxAllowedMAD) : 8.5
        self.maxTotalPixels = min(max(65_536, maxTotalPixels), Self.hardMaxTotalPixels)
    }

    /// Releases all retained frame buffers and stitched slices to free memory immediately.
    public func clear() {
        width = 0
        initialFrame = nil
        frontierFrame = nil
        outputColorSpace = nil
        cachedFrontierProfile = nil
        committedSlices.removeAll()
        currentSlicesHeight = 0
        frontierRows = 0..<0
        detectedStickyTop = 0
        detectedStickyBottom = 0
        detectedStickyLeft = 0
        detectedStickyRight = 0
        matchingBottomInset = 0
        sidebars.removeAll()
        hasLockedSidebars = false
        detectedRightScrollbarSpan = nil
        cumulativeScrolledHeight = 0
        framesSinceLastDynamicProbe = 0
        dynamicColumnRangeProbeCountForTesting = 0
        columnProfileRebuildCountForTesting = 0
        stitchedFrameCount = 0
        isAtHeightLimit = false
    }

    public func seed(_ frame: ScrollFrameBuffer) {
        width = frame.width
        initialFrame = frame
        frontierFrame = frame
        outputColorSpace = frame.resolvedColorSpace()
        cachedFrontierProfile = nil
        committedSlices.removeAll()
        currentSlicesHeight = 0
        frontierRows = 0..<0
        detectedStickyTop = 0
        detectedStickyBottom = 0
        detectedStickyLeft = 0
        detectedStickyRight = 0
        matchingBottomInset = 0
        sidebars.removeAll()
        hasLockedSidebars = false
        detectedRightScrollbarSpan = nil
        cumulativeScrolledHeight = 0
        framesSinceLastDynamicProbe = 0
        dynamicColumnRangeProbeCountForTesting = 0
        columnProfileRebuildCountForTesting = 0
        stitchedFrameCount = 1
        isAtHeightLimit = frame.height >= effectiveMaxTotalHeight
    }

    /// Minimum accumulated downward scroll (in pixels) required before locking static sidebars.
    private static func sidebarLockMinScroll(for frameHeight: Int) -> Int {
        max(48, min(140, frameHeight / 8))
    }

    /// Processes the next frame in sequence. Returns `true` when new content was appended.
    @discardableResult
    public func append(_ frame: ScrollFrameBuffer) -> Bool {
        appendWithResult(frame) == .stitched
    }

    /// Processes the next frame in sequence and reports why a frame was accepted or rejected.
    @discardableResult
    public func appendWithResult(_ frame: ScrollFrameBuffer) -> ScrollAppendResult {
        guard !isAtHeightLimit else { return .atHeightLimit }
        guard let frontier = frontierFrame else {
            seed(frame)
            return .stitched
        }
        guard frame.width == frontier.width, frame.height == frontier.height else { return .dimensionMismatch }
        let frameHeight = frame.height

        if Self.isEssentiallyIdenticalFullFrame(previous: frontier, current: frame) {
            return .unchanged
        }

        if committedSlices.isEmpty {
            return appendFirstSlice(frame: frame, frontier: frontier, frameHeight: frameHeight)
        }

        // Keep sidebars anchored at the locked column range and handle any sticky top/bottom
        // chrome during matching. Composition uses only the verified overlap.
        let shouldProbeDynamic = framesSinceLastDynamicProbe >= Self.dynamicProbeInterval
        var probedDynamicThisFrame = false
        var evaluated = Self.evaluateFramePair(
            previous: frontier,
            current: frame,
            cachedPrevProfile: cachedFrontierProfile,
            stickyLeft: detectedStickyLeft,
            stickyRight: detectedStickyRight,
            lockedTop: detectedStickyTop,
            lockedBottom: matchingBottomInset,
            fallbackBottomCap: matchingBottomInset,
            maxAllowedMAD: maxAllowedMAD,
            hasLockedSidebars: hasLockedSidebars,
            shouldProbeDynamicRange: shouldProbeDynamic,
            onDynamicRangeProbe: {
                probedDynamicThisFrame = true
                self.dynamicColumnRangeProbeCountForTesting += 1
            },
            onColumnProfileRebuild: {
                self.columnProfileRebuildCountForTesting += 1
            }
        )
        if case .matched = evaluated {
            // Keep locked-sidebar match.
        } else if detectedStickyLeft > 0 || detectedStickyRight > 0 {
            evaluated = Self.evaluateFramePair(
                previous: frontier,
                current: frame,
                cachedPrevProfile: cachedFrontierProfile,
                stickyLeft: 0,
                stickyRight: 0,
                lockedTop: detectedStickyTop,
                lockedBottom: matchingBottomInset,
                fallbackBottomCap: matchingBottomInset,
                maxAllowedMAD: maxAllowedMAD,
                hasLockedSidebars: hasLockedSidebars,
                shouldProbeDynamicRange: true,
                onDynamicRangeProbe: {
                    probedDynamicThisFrame = true
                    self.dynamicColumnRangeProbeCountForTesting += 1
                },
                onColumnProfileRebuild: {
                    self.columnProfileRebuildCountForTesting += 1
                }
            )
        }
        framesSinceLastDynamicProbe = probedDynamicThisFrame ? 0 : (framesSinceLastDynamicProbe + 1)
        let match: ScrollMatchResult
        let currentProfile: ColumnProfiles
        switch evaluated {
        case let .matched(_, m, prof):
            match = m
            currentProfile = prof
        case .identical:
            return .unchanged
        case .misaligned:
            return .misaligned
        }

        let result = commitOverlap(previous: frontier, current: frame, dy: match.dy, profile: currentProfile)
        if result == .stitched, !hasLockedSidebars,
           cumulativeScrolledHeight >= Self.sidebarLockMinScroll(for: frameHeight), let initial = initialFrame {
            lockSidebars(Self.detectStaticSidebars(previous: initial, current: frame), from: initial)
            initialFrame = nil
        }
        return result
    }

    private func appendFirstSlice(
        frame: ScrollFrameBuffer,
        frontier: ScrollFrameBuffer,
        frameHeight: Int
    ) -> ScrollAppendResult {
        let cornerCap = Self.cornerSafeCap(width: frame.width, height: frameHeight)
        let tentativeSidebars = Self.detectStaticSidebars(previous: frontier, current: frame)
        var effectiveSidebars = tentativeSidebars

        var probedDynamicThisFrame = false
        var evaluated = Self.evaluateFramePair(
            previous: frontier,
            current: frame,
            cachedPrevProfile: cachedFrontierProfile,
            stickyLeft: tentativeSidebars.stickyLeft,
            stickyRight: tentativeSidebars.stickyRight,
            lockedTop: 0,
            lockedBottom: 0,
            fallbackBottomCap: cornerCap,
            maxAllowedMAD: maxAllowedMAD,
            hasLockedSidebars: false,
            shouldProbeDynamicRange: false,
            onDynamicRangeProbe: {
                probedDynamicThisFrame = true
                self.dynamicColumnRangeProbeCountForTesting += 1
            },
            onColumnProfileRebuild: {
                self.columnProfileRebuildCountForTesting += 1
            }
        )
        if case .matched = evaluated {
            // Keep tentative sidebar match.
        } else if tentativeSidebars.stickyLeft > 0 || tentativeSidebars.stickyRight > 0 {
            effectiveSidebars = ScrollSidebarBounds(stickyLeft: 0, stickyRight: 0)
            evaluated = Self.evaluateFramePair(
                previous: frontier,
                current: frame,
                cachedPrevProfile: cachedFrontierProfile,
                stickyLeft: 0,
                stickyRight: 0,
                lockedTop: 0,
                lockedBottom: 0,
                fallbackBottomCap: cornerCap,
                maxAllowedMAD: maxAllowedMAD,
                hasLockedSidebars: false,
                shouldProbeDynamicRange: true,
                onDynamicRangeProbe: {
                    probedDynamicThisFrame = true
                    self.dynamicColumnRangeProbeCountForTesting += 1
                },
                onColumnProfileRebuild: {
                    self.columnProfileRebuildCountForTesting += 1
                }
            )
        }
        framesSinceLastDynamicProbe = probedDynamicThisFrame ? 0 : 1
        let sticky: ScrollStickyBounds
        let match: ScrollMatchResult
        let currentProfile: ColumnProfiles
        switch evaluated {
        case let .matched(s, m, prof):
            sticky = s
            match = m
            currentProfile = prof
        case .identical:
            return .unchanged
        case .misaligned:
            return .misaligned
        }

        detectedStickyTop = sticky.stickyTop
        detectedStickyBottom = sticky.stickyBottom
        matchingBottomInset = max(sticky.stickyBottom, cornerCap)
        // A locked sidebar is authoritative over a visually similar scrollbar.
        let lockNow = match.dy >= Self.sidebarLockMinScroll(for: frameHeight)
        if lockNow {
            detectedStickyLeft = effectiveSidebars.stickyLeft
            detectedStickyRight = effectiveSidebars.stickyRight
        }
        let result = commitOverlap(previous: frontier, current: frame, dy: match.dy, profile: currentProfile)
        if result == .stitched, lockNow {
            lockSidebars(effectiveSidebars, from: frontier)
            initialFrame = nil
        }
        return result
    }

    private func commitOverlap(
        previous: ScrollFrameBuffer, current: ScrollFrameBuffer, dy: Int, profile: ColumnProfiles
    ) -> ScrollAppendResult {
        let usableBottom = previous.height - matchingBottomInset
        let overlapStart = detectedStickyTop + dy
        guard overlapStart < usableBottom else { return .misaligned }

        // The same document row appears at seam and seam - dy respectively. Joining in the
        // middle of their shared content keeps bottom-edge controls out of intermediate slices.
        let seam = overlapStart + (usableBottom - overlapStart) / 2
        let previousStart = frontierRows.lowerBound
        let nextStart = seam - dy
        let nextOffset = cumulativeScrolledHeight + dy
        let nextEnd = min(current.height, effectiveMaxTotalHeight - nextOffset)
        guard seam > previousStart, nextStart < nextEnd else { return .misaligned }

        updateDetectedRightScrollbar(previous: previous, current: current, stickyTop: detectedStickyTop,
                                     commitBottom: usableBottom, dy: dy)
        let span = detectedStickyRight == 0 ? detectedRightScrollbarSpan : nil
        guard let strip = previous.cropCGImage(
            yStart: previousStart,
            height: seam - previousStart,
            cleaningRightScrollbar: span,
            cleanFrameYStart: max(0, detectedStickyTop - 2),
            colorSpace: resolvedOutputColorSpace()
        ) else { return .misaligned }
        committedSlices.append(strip)
        currentSlicesHeight += strip.height
        frontierRows = nextStart..<nextEnd
        cumulativeScrolledHeight = nextOffset
        frontierFrame = current
        cachedFrontierProfile = profile
        stitchedFrameCount += 1
        isAtHeightLimit = totalStitchedHeight >= effectiveMaxTotalHeight
        return .stitched
    }

    private func frontierTail(forPreview: Bool = false) -> CGImage? {
        guard let frame = frontierFrame else { return nil }
        let span = detectedStickyRight == 0 ? detectedRightScrollbarSpan : nil
        let colorSpace = resolvedOutputColorSpace()
        if forPreview, span == nil {
            // The frame stays live throughout preview drawing, so the crop may share its storage.
            let fullImage = frame.cropCGImage(yStart: 0, height: frame.height, colorSpace: colorSpace)
            return fullImage?.cropping(to: CGRect(x: 0, y: frontierRows.lowerBound, width: width, height: frontierRows.count))
        }
        return frame.cropCGImage(
            yStart: frontierRows.lowerBound,
            height: frontierRows.count,
            cleaningRightScrollbar: span,
            cleanFrameYEnd: frame.height - max(0, detectedStickyBottom - 2),
            colorSpace: colorSpace
        )
    }

    private func lockSidebars(_ bounds: ScrollSidebarBounds, from frame: ScrollFrameBuffer) {
        hasLockedSidebars = true
        detectedStickyLeft = bounds.stickyLeft
        detectedStickyRight = bounds.stickyRight
        if detectedStickyRight > 0 { detectedRightScrollbarSpan = nil }
        guard let first = committedSlices.first else { return }
        let usableBottom = frame.height - matchingBottomInset
        for (x, width) in [(0, detectedStickyLeft), (frame.width - detectedStickyRight, detectedStickyRight)]
            where width > 0 {
            if let overlay = ScrollSidebarOverlay(frame: frame, x: x, width: width, stickyTop: detectedStickyTop,
                                                   firstSeam: first.height, usableBottom: usableBottom) {
                sidebars.append(overlay)
            }
        }
    }

    private func updateDetectedRightScrollbar(
        previous: ScrollFrameBuffer,
        current: ScrollFrameBuffer,
        stickyTop: Int,
        commitBottom: Int,
        dy: Int
    ) {
        guard detectedStickyRight == 0 else { return }
        guard let candidate = Self.detectRightScrollbarSpan(
            previous: previous,
            current: current,
            stickyTop: stickyTop,
            commitBottom: commitBottom,
            dy: dy,
            scale: scale
        ) else { return }

        if let existing = detectedRightScrollbarSpan {
            detectedRightScrollbarSpan = existing.merged(
                with: candidate,
                maxCleanWidth: Self.maxScrollbarCleanWidth(for: scale)
            )
        } else {
            detectedRightScrollbarSpan = candidate
        }
    }

    private func resolvedOutputColorSpace() -> CGColorSpace {
        if let outputColorSpace { return outputColorSpace }
        if let initial = initialFrame { return initial.resolvedColorSpace() }
        if let frontier = frontierFrame { return frontier.resolvedColorSpace() }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    private static func makeOutputContext(width: Int, height: Int, colorSpace: CGColorSpace) -> CGContext? {
        if let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: ScrollFrameBuffer.canonicalBitmapInfo.rawValue
        ) {
            return ctx
        }
        let fallback = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: fallback,
            bitmapInfo: ScrollFrameBuffer.canonicalBitmapInfo.rawValue
        )
    }

    /// Composites all committed slices into a single tall `CGImage` preserving full resolution.
    public func buildFinalImage() -> CGImage? {
        let colorSpace = resolvedOutputColorSpace()
        if committedSlices.isEmpty {
            return initialFrame?.cropCGImage(
                yStart: 0,
                height: initialFrame?.height ?? 0,
                colorSpace: colorSpace
            )
        }

        let totalHeight = totalStitchedHeight
        guard width > 0, totalHeight > 0 else { return nil }
        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: totalHeight)
        guard !pixelOverflow, pixelCount <= max(maxTotalPixels, width * 128) else { return nil }

        guard let context = Self.makeOutputContext(
            width: width,
            height: totalHeight,
            colorSpace: colorSpace
        ) else { return nil }
        context.interpolationQuality = .none

        // CoreGraphics origin is bottom-left (`y = 0` at bottom of stitched output).
        var cursorTopFromImageTop = 0
        for slice in committedSlices {
            let cgY = totalHeight - cursorTopFromImageTop - slice.height
            context.draw(slice, in: CGRect(x: 0, y: cgY, width: width, height: slice.height))
            cursorTopFromImageTop += slice.height
        }
        guard let tail = frontierTail() else { return nil }
        context.draw(tail, in: CGRect(x: 0, y: 0, width: width, height: tail.height))
        for sidebar in sidebars { sidebar.draw(in: context, totalHeight: totalHeight, stickyBottom: detectedStickyBottom) }
        return context.makeImage()
    }

    /// Consumes retained frame buffers and releases slices progressively inside per-slice
    /// autorelease pools as they are composited into the output context so peak RSS avoids
    /// simultaneously retaining raw frames, all slice buffers, and the final composite image.
    func consumeAndBuildFinalImage() -> CGImage? {
        defer { clear() }
        if committedSlices.isEmpty {
            guard let initial = initialFrame else { return nil }
            let colorSpace = resolvedOutputColorSpace()
            initialFrame = nil
            frontierFrame = nil
            cachedFrontierProfile = nil
            return initial.cropCGImage(yStart: 0, height: initial.height, colorSpace: colorSpace)
        }

        let targetWidth = width
        let totalHeight = totalStitchedHeight
        let colorSpace = resolvedOutputColorSpace()
        let stickyBottom = detectedStickyBottom
        let overlays = sidebars
        var cap = frontierTail()
        guard cap != nil else { return nil }
        var slices: [CGImage?] = committedSlices.map { $0 }

        // Release raw BGRA frame buffers and stitcher-owned references before allocating the large output context.
        initialFrame = nil
        frontierFrame = nil
        cachedFrontierProfile = nil
        committedSlices.removeAll(keepingCapacity: false)
        frontierRows = 0..<0
        sidebars.removeAll()

        guard targetWidth > 0, totalHeight > 0 else { return nil }
        let (pixelCount, pixelOverflow) = targetWidth.multipliedReportingOverflow(by: totalHeight)
        guard !pixelOverflow, pixelCount <= max(maxTotalPixels, targetWidth * 128) else { return nil }

        guard let context = Self.makeOutputContext(
            width: targetWidth,
            height: totalHeight,
            colorSpace: colorSpace
        ) else { return nil }
        context.interpolationQuality = .none

        var cursorTopFromImageTop = 0
        var remainingSlices = slices.count
        for index in slices.indices {
            autoreleasepool {
                guard let slice = slices[index] else { return }
                // Drop the array's strong reference before drawing so `slice` and its backing
                // `CGDataProvider` buffer release immediately when this autorelease pool exits.
                slices[index] = nil
                remainingSlices -= 1
                let sliceHeight = slice.height
                let cgY = totalHeight - cursorTopFromImageTop - sliceHeight
                context.draw(slice, in: CGRect(x: 0, y: cgY, width: targetWidth, height: sliceHeight))
                cursorTopFromImageTop += sliceHeight
            }
            onDidCompositeSliceForTesting?(index, remainingSlices)
        }
        slices.removeAll(keepingCapacity: false)

        if let bottomCap = cap {
            cap = nil
            autoreleasepool {
                context.draw(bottomCap, in: CGRect(x: 0, y: 0, width: targetWidth, height: bottomCap.height))
            }
        }

        for sidebar in overlays { sidebar.draw(in: context, totalHeight: totalHeight, stickyBottom: stickyBottom) }
        return context.makeImage()
    }

    /// Renders a lightweight live preview showing either the whole strip (when short) or the
    /// bottom-most trailing section so scrolling progress stays sharp in the HUD rail.
    public func buildPreviewImage(maxWidth: Int = 180, maxHeight: Int = 520) -> CGImage? {
        let totalHeight = totalStitchedHeight
        guard width > 0, totalHeight > 0, maxWidth > 0, maxHeight > 0 else { return nil }
        let safeMaxWidth = min(maxWidth, 4096)
        let safeMaxHeight = min(maxHeight, 4096)

        let targetWidth = min(safeMaxWidth, width)
        let scaleFactor = CGFloat(targetWidth) / CGFloat(width)
        guard scaleFactor.isFinite, scaleFactor > 0 else { return nil }
        let scaledFullHeight = CGFloat(totalHeight) * scaleFactor

        let visibleSourceStartY: Int
        let previewHeight: Int
        if scaledFullHeight <= CGFloat(safeMaxHeight) {
            visibleSourceStartY = 0
            previewHeight = max(1, min(safeMaxHeight, Int(scaledFullHeight.rounded())))
        } else {
            let rawWindowHeight = (CGFloat(safeMaxHeight) / scaleFactor).rounded(.up)
            let clampedWindowHeight = rawWindowHeight.isFinite
                ? min(max(rawWindowHeight, 1), CGFloat(totalHeight))
                : CGFloat(totalHeight)
            let sourceWindowHeight = Int(clampedWindowHeight)
            visibleSourceStartY = max(0, totalHeight - sourceWindowHeight)
            previewHeight = safeMaxHeight
        }

        let colorSpace = resolvedOutputColorSpace()
        guard let context = Self.makeOutputContext(
            width: targetWidth,
            height: previewHeight,
            colorSpace: colorSpace
        ) else { return nil }
        context.interpolationQuality = .low

        if committedSlices.isEmpty {
            if let initial = initialFrame,
               let img = initial.cropCGImage(yStart: 0, height: initial.height, colorSpace: colorSpace) {
                let topInVisible = -visibleSourceStartY
                let cgY = CGFloat(previewHeight) - (CGFloat(topInVisible + img.height) * scaleFactor)
                context.draw(
                    img,
                    in: CGRect(x: 0, y: cgY, width: CGFloat(targetWidth), height: CGFloat(img.height) * scaleFactor)
                )
            }
            return context.makeImage()
        }

        var cursorTop = 0
        let visibleEnd = totalHeight
        for slice in committedSlices {
            let sliceEnd = cursorTop + slice.height
            if sliceEnd > visibleSourceStartY, cursorTop < visibleEnd {
                let topInVisible = cursorTop - visibleSourceStartY
                let cgY = CGFloat(previewHeight) - (CGFloat(topInVisible + slice.height) * scaleFactor)
                context.draw(
                    slice,
                    in: CGRect(x: 0, y: cgY, width: CGFloat(targetWidth), height: CGFloat(slice.height) * scaleFactor)
                )
            }
            cursorTop = sliceEnd
        }
        guard let tail = frontierTail(forPreview: true) else { return nil }
        context.scaleBy(x: scaleFactor, y: scaleFactor)
        context.draw(tail, in: CGRect(x: 0, y: 0, width: width, height: tail.height))
        context.interpolationQuality = .none
        for sidebar in sidebars { sidebar.draw(in: context, totalHeight: totalHeight, stickyBottom: detectedStickyBottom) }
        return context.makeImage()
    }
}
