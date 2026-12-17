import CoreGraphics
import Foundation

/// Column bounds of a detected dynamic right-edge scrollbar thumb (overlay or classic).
internal struct ScrollRightScrollbarSpan: Equatable, Sendable {
    /// Core motion-inconsistent columns occupied by the scrollbar thumb (`thumbRange.lowerBound..<thumbRange.upperBound`).
    let thumbRange: Range<Int>
    /// Expanded repair range including edge anti-aliasing padding (`cleanRange.lowerBound..<cleanRange.upperBound`).
    let cleanRange: Range<Int>

    func merged(with other: ScrollRightScrollbarSpan, maxCleanWidth: Int) -> ScrollRightScrollbarSpan {
        let overlaps = thumbRange.lowerBound <= other.thumbRange.upperBound + 2
            && other.thumbRange.lowerBound <= thumbRange.upperBound + 2
        guard overlaps else { return self }
        let mergedThumb = min(thumbRange.lowerBound, other.thumbRange.lowerBound)
            ..< max(thumbRange.upperBound, other.thumbRange.upperBound)
        let mergedClean = min(cleanRange.lowerBound, other.cleanRange.lowerBound)
            ..< max(cleanRange.upperBound, other.cleanRange.upperBound)
        guard mergedClean.count <= maxCleanWidth else { return self }
        return ScrollRightScrollbarSpan(thumbRange: mergedThumb, cleanRange: mergedClean)
    }
}

extension ScrollImageStitcher {
    /// Maximum clean width allowed when merging hover-expanded overlay scrollbars.
    static func maxScrollbarCleanWidth(for scale: CGFloat) -> Int {
        let safeScale = scale.isFinite ? max(1, scale) : 2.0
        return max(18, Int((safeScale * 18).rounded()))
    }

    /// Detects a dynamic right-edge scrollbar thumb (overlay or classic) by finding an isolated,
    /// vertically smooth narrow column strip near the right edge whose pixels fail the verified
    /// upward scroll displacement `dy` across `(previous, current)`.
    ///
    /// Returns `nil` when no scrollbar is present (full-bleed images, right-aligned text, tables,
    /// or static 1–2px window borders), guaranteeing zero modification to non-scrollbar captures.
    static func detectRightScrollbarSpan(
        previous: ScrollFrameBuffer,
        current: ScrollFrameBuffer,
        stickyTop: Int,
        commitBottom: Int,
        dy: Int,
        scale: CGFloat
    ) -> ScrollRightScrollbarSpan? {
        let width = previous.width
        let height = previous.height
        guard width == current.width,
              height == current.height,
              width >= 200,
              height >= 120,
              dy >= 4
        else { return nil }

        let overlapStart = max(0, stickyTop)
        let overlapEnd = min(height, commitBottom) - dy
        let overlapHeight = overlapEnd - overlapStart
        guard overlapHeight >= 24 else { return nil }

        let safeScale = scale.isFinite ? max(1, scale) : 2.0
        let scanWidth = min(max(16, Int((safeScale * 20).rounded())), width / 8)
        guard scanWidth >= 12 else { return nil }
        let scanStartX = width - scanWidth

        let minThumbWidth = max(3, Int((safeScale * 2.5).rounded()))
        let maxThumbWidth = max(14, Int((safeScale * 16).rounded()))
        let maxRightInset = max(16, Int((safeScale * 12).rounded()))

        let rowStep = max(1, overlapHeight / 512)
        let sampleCount = (overlapHeight + rowStep - 1) / rowStep
        guard sampleCount >= 8 else { return nil }

        let minRunPixels = max(8, min(20, dy))
        let minRunSamples = max(4, (minRunPixels + rowStep - 1) / rowStep)
        let minTotalPixels = max(10, min(24, dy))
        let minTotalSamples = max(5, (minTotalPixels + rowStep - 1) / rowStep)

        var isCandidate = [Bool](repeating: false, count: scanWidth)

        previous.bgraData.withUnsafeBytes { prevRaw in
            current.bgraData.withUnsafeBytes { currRaw in
                guard let prevPtr = prevRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let currPtr = currRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return }

                let prevBytes = previous.bytesPerRow
                let currBytes = current.bytesPerRow

                for col in 0..<scanWidth {
                    let xOff = (scanStartX + col) * 4
                    var mismatchCount = 0
                    var currentRun = 0
                    var maxRun = 0
                    var adjacentMismatchPairs = 0
                    var smoothPairs = 0
                    var prevSampleWasMismatch = false
                    var lastCurrB = 0, lastCurrG = 0, lastCurrR = 0
                    var lastPrevB = 0, lastPrevG = 0, lastPrevR = 0

                    var y = overlapStart
                    while y < overlapEnd {
                        let cPx = y * currBytes + xOff
                        let pPx = (y + dy) * prevBytes + xOff

                        let cB = Int(currPtr[cPx])
                        let cG = Int(currPtr[cPx + 1])
                        let cR = Int(currPtr[cPx + 2])
                        let pB = Int(prevPtr[pPx])
                        let pG = Int(prevPtr[pPx + 1])
                        let pR = Int(prevPtr[pPx + 2])

                        let motionDiff = max(abs(cB - pB), max(abs(cG - pG), abs(cR - pR)))
                        if motionDiff >= 10 {
                            mismatchCount += 1
                            currentRun += 1
                            if currentRun > maxRun { maxRun = currentRun }
                            if prevSampleWasMismatch {
                                adjacentMismatchPairs += 1
                                let currVert = max(
                                    abs(cB - lastCurrB),
                                    max(abs(cG - lastCurrG), abs(cR - lastCurrR))
                                )
                                let prevVert = max(
                                    abs(pB - lastPrevB),
                                    max(abs(pG - lastPrevG), abs(pR - lastPrevR))
                                )
                                if min(currVert, prevVert) <= 10 {
                                    smoothPairs += 1
                                }
                            }
                            prevSampleWasMismatch = true
                        } else {
                            currentRun = 0
                            prevSampleWasMismatch = false
                        }

                        lastCurrB = cB; lastCurrG = cG; lastCurrR = cR
                        lastPrevB = pB; lastPrevG = pG; lastPrevR = pR
                        y += rowStep
                    }

                    if mismatchCount >= minTotalSamples,
                       maxRun >= minRunSamples,
                       adjacentMismatchPairs == 0 || smoothPairs * 100 >= adjacentMismatchPairs * 70 {
                        isCandidate[col] = true
                    }
                }
            }
        }

        // Locate the rightmost contiguous candidate strip (allowing at most a 1px interior gap).
        guard let lastCol = isCandidate.lastIndex(of: true) else { return nil }
        var firstCol = lastCol
        while firstCol > 0 {
            if isCandidate[firstCol - 1] {
                firstCol -= 1
            } else if firstCol >= 2 && isCandidate[firstCol - 2] {
                firstCol -= 2
            } else {
                break
            }
        }

        let thumbL = scanStartX + firstCol
        let thumbR = scanStartX + lastCol + 1
        let thumbWidth = thumbR - thumbL

        // Require an isolated narrow bar near the right edge with motion-coherent pixels to its left.
        guard thumbWidth >= minThumbWidth,
              thumbWidth <= maxThumbWidth,
              firstCol >= 2,
              width - thumbR <= maxRightInset
        else { return nil }

        let pad = max(1, Int(safeScale.rounded()))
        let cleanL = max(3, max(scanStartX, thumbL - pad))
        let cleanR: Int
        if thumbR >= width {
            cleanR = width
        } else if thumbR == width - 1 {
            // Preserve a static 1px window border at `width - 1`.
            cleanR = width - 1
        } else {
            cleanR = min(width - 1, thumbR + pad)
        }
        guard cleanR > cleanL else { return nil }

        return ScrollRightScrollbarSpan(
            thumbRange: thumbL..<thumbR,
            cleanRange: cleanL..<cleanR
        )
    }
}

extension ScrollFrameBuffer {
    /// Crops rows `[yStart, yStart + sliceHeight)` into a `CGImage`, optionally repairing a detected
    /// right-edge scrollbar column span across rows `[cleanFrameYStart, cleanFrameYEnd)`.
    func cropCGImage(
        yStart: Int,
        height sliceHeight: Int,
        cleaningRightScrollbar span: ScrollRightScrollbarSpan?,
        cleanFrameYStart: Int = 0,
        cleanFrameYEnd: Int? = nil,
        colorSpace: CGColorSpace? = nil
    ) -> CGImage? {
        guard let span else {
            return cropCGImage(yStart: yStart, height: sliceHeight, colorSpace: colorSpace)
        }
        guard sliceHeight > 0, yStart >= 0, yStart <= height, sliceHeight <= height - yStart else { return nil }
        let (byteStart, startOverflow) = yStart.multipliedReportingOverflow(by: bytesPerRow)
        let (byteEnd, endOverflow) = (yStart + sliceHeight).multipliedReportingOverflow(by: bytesPerRow)
        guard !startOverflow, !endOverflow, byteStart >= 0, byteEnd <= bgraData.count else { return nil }

        let effectiveCleanStart = max(yStart, cleanFrameYStart)
        let effectiveCleanEnd = min(yStart + sliceHeight, cleanFrameYEnd ?? (yStart + sliceHeight))
        guard effectiveCleanEnd > effectiveCleanStart,
              span.cleanRange.lowerBound >= 3,
              span.cleanRange.upperBound <= width
        else {
            return cropCGImage(yStart: yStart, height: sliceHeight, colorSpace: colorSpace)
        }

        // Make an independent mutable copy of just this slice so the source buffer stays unmodified.
        var sliceData = Data(bgraData[byteStart..<byteEnd])
        let localStartRow = effectiveCleanStart - yStart
        let localEndRow = effectiveCleanEnd - yStart
        let cleanL = span.cleanRange.lowerBound
        let cleanR = span.cleanRange.upperBound
        let cleanW = cleanR - cleanL
        let hasRightMargin = cleanR < width
        let rightRefX = cleanR
        let rowBytes = bytesPerRow

        sliceData.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }

            for localY in localStartRow..<localEndRow {
                let rowBase = localY * rowBytes

                // Median of 3 pixels immediately left of `cleanL` resists single-pixel noise.
                let l0 = rowBase + (cleanL - 3) * 4
                let l1 = rowBase + (cleanL - 2) * 4
                let l2 = rowBase + (cleanL - 1) * 4

                let bL = Self.median3(ptr[l0], ptr[l1], ptr[l2])
                let gL = Self.median3(ptr[l0 + 1], ptr[l1 + 1], ptr[l2 + 1])
                let rL = Self.median3(ptr[l0 + 2], ptr[l1 + 2], ptr[l2 + 2])

                let leftSpread = max(
                    Self.channelSpread3(ptr[l0], ptr[l1], ptr[l2]),
                    max(
                        Self.channelSpread3(ptr[l0 + 1], ptr[l1 + 1], ptr[l2 + 1]),
                        Self.channelSpread3(ptr[l0 + 2], ptr[l1 + 2], ptr[l2 + 2])
                    )
                )

                if hasRightMargin {
                    let rOff = rowBase + rightRefX * 4
                    let bR = ptr[rOff]
                    let gR = ptr[rOff + 1]
                    let rR = ptr[rOff + 2]
                    let lrDiff = max(
                        abs(Int(bL) - Int(bR)),
                        max(abs(Int(gL) - Int(gR)), abs(Int(rL) - Int(rR)))
                    )

                    if lrDiff <= 14 {
                        // Both sides of the overlay scrollbar share the same row background/divider:
                        // linearly interpolate cleanly across the scrollbar strip.
                        let denom = max(1, cleanW + 1)
                        for dx in 0..<cleanW {
                            let num = dx + 1
                            let dst = rowBase + (cleanL + dx) * 4
                            ptr[dst] = UInt8(clamping: (Int(bL) * (denom - num) + Int(bR) * num + denom / 2) / denom)
                            ptr[dst + 1] = UInt8(clamping: (Int(gL) * (denom - num) + Int(gR) * num + denom / 2) / denom)
                            ptr[dst + 2] = UInt8(clamping: (Int(rL) * (denom - num) + Int(rR) * num + denom / 2) / denom)
                            ptr[dst + 3] = 255
                        }
                        continue
                    }
                }

                // Fallback for flush-right classic scrollbars or when a 1px window border sits at `cleanR`:
                // when the 3px immediately left of the scrollbar are uniform gutter/track background,
                // fill the scrollbar strip cleanly (including rounded top/bottom caps).
                guard leftSpread <= 12 else { continue }
                for dx in 0..<cleanW {
                    let dst = rowBase + (cleanL + dx) * 4
                    ptr[dst] = bL
                    ptr[dst + 1] = gL
                    ptr[dst + 2] = rL
                    ptr[dst + 3] = 255
                }
            }
        }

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

    @inline(__always)
    private static func median3(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 {
        if a <= b {
            if b <= c { return b }
            return a <= c ? c : a
        } else {
            if a <= c { return a }
            return b <= c ? c : b
        }
    }

    @inline(__always)
    private static func channelSpread3(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> Int {
        Int(max(a, max(b, c))) - Int(min(a, min(b, c)))
    }
}
