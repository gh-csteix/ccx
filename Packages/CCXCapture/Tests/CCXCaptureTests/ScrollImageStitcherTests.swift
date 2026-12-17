import CCXCore
import CoreGraphics
import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import CCXCapture

@Suite("ScrollImageStitcher")
struct ScrollImageStitcherTests {
    /// Generates a deterministic full-document image with rich high-contrast horizontal and vertical texture
    /// per row, optional sticky top/bottom bars, optional blank region, and optional right-margin scrollbar.
    private func renderSyntheticDocument(
        width: Int,
        height: Int,
        stickyTop: Int = 0,
        stickyBottom: Int = 0,
        blankRange: Range<Int>? = nil,
        sparseAfter: Int? = nil
    ) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let inBlank = blankRange?.contains(y) ?? false
            for x in 0..<width {
                let idx = (y * width + x) * 4
                if inBlank || (y >= (sparseAfter ?? height) && x >= width / 8) {
                    bytes[idx] = 248
                    bytes[idx + 1] = 248
                    bytes[idx + 2] = 248
                    bytes[idx + 3] = 255
                    continue
                }
                // Deterministic pseudo-random textured pattern unique to doc row `y`.
                let block = y / 18
                let stripe = (x / 11 + y / 7 + (block * 7)) % 5
                let r: UInt8
                let g: UInt8
                let b: UInt8
                if stripe == 0 && x % 19 < 11 {
                    r = UInt8((y * 37 + x * 13) & 0xFF)
                    g = UInt8((y * 53 + block * 29) & 0xFF)
                    b = UInt8((y * 97 + x * 7) & 0xFF)
                } else {
                    let base = UInt8(180 + ((y * 3 + x) % 60))
                    r = base
                    g = base &- UInt8((y % 13) * 3)
                    b = 240
                }
                bytes[idx] = b
                bytes[idx + 1] = g
                bytes[idx + 2] = r
                bytes[idx + 3] = 255
            }
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
    }

    /// Extracts one viewport slice `[scrollY, scrollY + viewportHeight)` optionally compositing
    /// textured static navbar/footer chrome and an independent scrollbar in the right margin.
    private func renderViewport(
        from document: CGImage,
        scrollY: Int,
        viewportHeight: Int,
        stickyHeader: [UInt8]? = nil,
        stickyTop: Int = 0,
        stickyFooter: [UInt8]? = nil,
        stickyBottom: Int = 0,
        scrollbarThumbY: Int? = nil,
        floatingControls: Bool = false
    ) throws -> CGImage {
        let width = document.width
        let cropped = try #require(document.cropping(to: CGRect(x: 0, y: scrollY, width: width, height: viewportHeight)))
        guard let buf = ScrollFrameBuffer(cgImage: cropped) else {
            throw NSError(domain: "ScrollTest", code: 1)
        }
        var data = [UInt8](buf.bgraData)
        let bytesPerRow = buf.bytesPerRow

        if let stickyHeader, stickyTop > 0 {
            let count = stickyTop * bytesPerRow
            data.replaceSubrange(0..<count, with: stickyHeader.prefix(count))
        }
        if let stickyFooter, stickyBottom > 0 {
            let start = (viewportHeight - stickyBottom) * bytesPerRow
            let count = stickyBottom * bytesPerRow
            data.replaceSubrange(start..<(start + count), with: stickyFooter.prefix(count))
        }
        if floatingControls {
            let centerY = viewportHeight - 60
            for y in (centerY - 18)..<(centerY + 19) {
                for x in 0..<width {
                    let dx = x - width / 2
                    let dy = y - centerY
                    let inButton = dx * dx + dy * dy <= 18 * 18
                    if inButton || dy == -16 {
                        let pixel = y * bytesPerRow + x * 4
                        data[pixel] = 255
                        data[pixel + 1] = inButton ? 255 : 225
                        data[pixel + 2] = inButton ? 255 : 195
                    }
                }
            }
        }
        if let thumbY = scrollbarThumbY {
            let barXStart = max(0, width - 10)
            let barXEnd = max(barXStart, width - 3)
            for y in max(0, thumbY)..<min(viewportHeight, thumbY + 42) {
                for x in barXStart..<barXEnd {
                    let i = y * bytesPerRow + x * 4
                    data[i] = 90
                    data[i + 1] = 90
                    data[i + 2] = 95
                    data[i + 3] = 255
                }
            }
        }

        let provider = try #require(CGDataProvider(data: Data(data) as CFData))
        return try #require(CGImage(
            width: width,
            height: viewportHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
    }

    private func makeTexturedBarBytes(width: Int, height: Int, seed: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let cell = ((x / 10) + (y / 4) + seed) % 2 == 0
                bytes[i] = cell ? 45 : 225
                bytes[i + 1] = cell ? 185 : 65
                bytes[i + 2] = cell ? 235 : 30
                bytes[i + 3] = 255
            }
        }
        return bytes
    }

    private func maxPixelChannelDiff(_ a: CGImage, _ b: CGImage, ignoringRightMargin: Int = 0) throws -> Int {
        #expect(a.width == b.width)
        #expect(a.height == b.height)
        let bufA = try #require(ScrollFrameBuffer(cgImage: a))
        let bufB = try #require(ScrollFrameBuffer(cgImage: b))
        var maxDiff = 0
        let inspectWidth = max(1, a.width - ignoringRightMargin)
        bufA.bgraData.withUnsafeBytes { rawA in
            bufB.bgraData.withUnsafeBytes { rawB in
                let ptrA = rawA.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let ptrB = rawB.baseAddress!.assumingMemoryBound(to: UInt8.self)
                for y in 0..<a.height {
                    let rowBase = y * bufA.bytesPerRow
                    for x in 0..<inspectWidth {
                        let px = rowBase + x * 4
                        maxDiff = max(maxDiff, abs(Int(ptrA[px]) - Int(ptrB[px])))
                        maxDiff = max(maxDiff, abs(Int(ptrA[px + 1]) - Int(ptrB[px + 1])))
                        maxDiff = max(maxDiff, abs(Int(ptrA[px + 2]) - Int(ptrB[px + 2])))
                    }
                }
            }
        }
        return maxDiff
    }

    @Test func stitchesPureVerticalScrollSequencePixelExactly() throws {
        let width = 320
        let viewportH = 300
        let shifts = [0, 85, 210, 345, 510]
        let docHeight = shifts.last! + viewportH
        let doc = try renderSyntheticDocument(width: width, height: docHeight)

        let stitcher = ScrollImageStitcher(scale: 2)
        for offset in shifts {
            let frameImg = try renderViewport(from: doc, scrollY: offset, viewportHeight: viewportH)
            let frame = try #require(ScrollFrameBuffer(cgImage: frameImg))
            let accepted = stitcher.append(frame)
            #expect(accepted)
        }

        #expect(stitcher.stitchedFrameCount == shifts.count)
        #expect(stitcher.totalStitchedHeight == docHeight)
        let final = try #require(stitcher.buildFinalImage())
        #expect(final.width == width)
        #expect(final.height == docHeight)
        #expect(try maxPixelChannelDiff(final, doc) == 0)
    }

    @Test(arguments: [false, true])
    func joinsWithoutRepeatingBottomFloatingControlsOrLosingCoveredDocumentRows(controlVisibleAtEnd: Bool) throws {
        let viewportHeight = 420
        let offsets = [0, 53, 94, 150, 281, 324, 402]
        let document = try renderSyntheticDocument(width: 360, height: viewportHeight + offsets.last!)
        let stitcher = ScrollImageStitcher(scale: 1)
        for offset in offsets {
            let image = try renderViewport(
                from: document, scrollY: offset, viewportHeight: viewportHeight,
                floatingControls: controlVisibleAtEnd || offset != offsets.last
            )
            #expect(stitcher.append(try #require(ScrollFrameBuffer(cgImage: image))))
        }
        #expect(stitcher.totalStitchedHeight == document.height)
        let preview = try #require(stitcher.buildPreviewImage(maxWidth: document.width, maxHeight: document.height))
        let final = try #require(stitcher.consumeAndBuildFinalImage())
        let expected = try renderViewport(
            from: document, scrollY: 0, viewportHeight: document.height, floatingControls: controlVisibleAtEnd
        )
        #expect(try maxPixelChannelDiff(preview, expected) == 0)
        #expect(try maxPixelChannelDiff(final, expected) == 0)
    }

    @Test func findsExactScrollBetweenCoarseStepsOnThinRepeatedRows() throws {
        let width = 480, viewportHeight = 780, displacement = 142
        let height = viewportHeight + displacement
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: ScrollFrameBuffer.canonicalBitmapInfo.rawValue
        ))
        context.setFillColor(CGColor(gray: 0.97, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(gray: 0.2, alpha: 1))
        var seed: UInt32 = 124
        for y in stride(from: 0, to: height, by: 4) {
            for x in stride(from: 16, to: width - 16, by: 10) {
                seed = seed &* 1664525 &+ 1013904223
                if seed >> 31 != 0 {
                    context.fill(CGRect(x: x, y: y, width: 8, height: 1))
                }
            }
        }
        let page = try #require(context.makeImage())
        let first = try renderViewport(from: page, scrollY: 0, viewportHeight: viewportHeight)
        let next = try renderViewport(from: page, scrollY: displacement, viewportHeight: viewportHeight)
        let match = ScrollImageStitcher.estimateVerticalShift(
            previous: try #require(ScrollFrameBuffer(cgImage: first)),
            current: try #require(ScrollFrameBuffer(cgImage: next)), dynamicTop: 0, dynamicBottom: viewportHeight - 48
        )
        #expect(match?.dy == displacement)
    }

    @Test func keepsEveryRowOfALowContrastPhotoOnAWideBlankPage() throws {
        let width = 560, viewportHeight = 440, shift = 97
        let height = viewportHeight + shift
        var gray = [UInt8](repeating: 247, count: width * height)
        for y in 0..<height {
            for x in 48..<148 {
                let stripe = (x * 3 + y * 2 + (y / 47) * 11) / 14
                gray[y * width + x] = UInt8(212 + stripe % 18)
            }
        }
        let provider = try #require(CGDataProvider(data: Data(gray) as CFData))
        let page = try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let stitcher = ScrollImageStitcher(scale: 1)
        for offset in [0, shift] {
            let rect = CGRect(x: 0, y: offset, width: width, height: viewportHeight)
            let slice = try #require(page.cropping(to: rect))
            #expect(stitcher.append(try #require(ScrollFrameBuffer(cgImage: slice))))
        }
        let image = try #require(stitcher.buildFinalImage())
        try #require(image.height == height)
        #expect(try maxPixelChannelDiff(image, page) == 0)
    }

    @Test func tracksAJumpPastDenseTextIntoASparseViewport() throws {
        let doc = try renderSyntheticDocument(width: 640, height: 932, sparseAfter: 110)
        let previous = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: doc, scrollY: 0, viewportHeight: 820)))
        let current = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: doc, scrollY: 112, viewportHeight: 820)))
        let shift = ScrollImageStitcher.estimateVerticalShift(previous: previous, current: current, dynamicTop: 0, dynamicBottom: 772)
        #expect(shift?.dy == 112)
    }

    @Test func ignoresDuplicateAndUpwardScrollFrames() throws {
        let width = 300
        let viewportH = 260
        let doc = try renderSyntheticDocument(width: width, height: 800)

        let stitcher = ScrollImageStitcher(scale: 2)
        let f0 = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: doc, scrollY: 0, viewportHeight: viewportH)))
        let f1 = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: doc, scrollY: 120, viewportHeight: viewportH)))
        let fUp = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: doc, scrollY: 60, viewportHeight: viewportH)))
        let f2 = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: doc, scrollY: 230, viewportHeight: viewportH)))

        #expect(stitcher.append(f0))
        #expect(stitcher.append(f1))
        // Identical duplicate frame -> ignored.
        #expect(stitcher.append(f1) == false)
        // Upward scroll -> ignored (does not corrupt frontier).
        #expect(stitcher.append(fUp) == false)
        // Resuming downward continues seamlessly from f1.
        #expect(stitcher.append(f2))

        let expectedHeight = viewportH + 230
        #expect(stitcher.stitchedFrameCount == 3)
        #expect(stitcher.totalStitchedHeight == expectedHeight)
        let final = try #require(stitcher.buildFinalImage())
        let expectedDoc = try #require(doc.cropping(to: CGRect(x: 0, y: 0, width: width, height: expectedHeight)))
        #expect(try maxPixelChannelDiff(final, expectedDoc) == 0)
    }

    @Test func handlesStickyHeaderAndStickyFooterWithoutDuplication() throws {
        let width = 360
        let viewportH = 360
        let stickyTop = 48
        let stickyBottom = 40
        let headerBytes = makeTexturedBarBytes(width: width, height: stickyTop, seed: 3)
        let footerBytes = makeTexturedBarBytes(width: width, height: stickyBottom, seed: 11)
        let doc = try renderSyntheticDocument(width: width, height: 1100)

        let stitcher = ScrollImageStitcher(scale: 2)
        let offsets = [0, 90, 210, 320]
        for offset in offsets {
            let img = try renderViewport(
                from: doc,
                scrollY: offset,
                viewportHeight: viewportH,
                stickyHeader: headerBytes,
                stickyTop: stickyTop,
                stickyFooter: footerBytes,
                stickyBottom: stickyBottom
            )
            let buf = try #require(ScrollFrameBuffer(cgImage: img))
            #expect(stitcher.append(buf))
        }

        #expect(stitcher.detectedStickyTop >= stickyTop)
        #expect(stitcher.detectedStickyBottom >= stickyBottom)
        let expectedTotalHeight = viewportH + offsets.last!
        #expect(stitcher.totalStitchedHeight == expectedTotalHeight)
        let final = try #require(stitcher.buildFinalImage())
        #expect(final.height == expectedTotalHeight)
    }

    @Test func handlesMovingScrollbarInRightMargin() throws {
        let width = 360
        let viewportH = 300
        let shifts = [0, 75, 165, 255]
        let thumbPositions = [10, 65, 130, 195]
        let docHeight = shifts.last! + viewportH
        let doc = try renderSyntheticDocument(width: width, height: docHeight)

        let stitcher = ScrollImageStitcher(scale: 2)
        for (offset, thumbY) in zip(shifts, thumbPositions) {
            let img = try renderViewport(
                from: doc,
                scrollY: offset,
                viewportHeight: viewportH,
                scrollbarThumbY: thumbY
            )
            let buf = try #require(ScrollFrameBuffer(cgImage: img))
            #expect(stitcher.append(buf))
        }

        #expect(stitcher.totalStitchedHeight == docHeight)
        let final = try #require(stitcher.buildFinalImage())
        #expect(try maxPixelChannelDiff(final, doc, ignoringRightMargin: 36) == 0)
    }

    @Test func handlesBlankGapAndEnforcesMaxHeightCap() throws {
        let width = 320
        let viewportH = 300
        let doc = try renderSyntheticDocument(width: width, height: 1000, blankRange: 140..<280)

        let stitcher = ScrollImageStitcher(scale: 2, maxTotalHeight: 520)
        // Step across the blank gap using textured regions outside 140..<280.
        for offset in [0, 95, 185, 310] {
            let img = try renderViewport(from: doc, scrollY: offset, viewportHeight: viewportH)
            let buf = try #require(ScrollFrameBuffer(cgImage: img))
            stitcher.append(buf)
        }

        #expect(stitcher.isAtHeightLimit)
        #expect(stitcher.totalStitchedHeight == 520)
        let final = try #require(stitcher.buildFinalImage())
        #expect(final.height == 520)
        let expected = try #require(doc.cropping(to: CGRect(x: 0, y: 0, width: width, height: 520)))
        #expect(try maxPixelChannelDiff(final, expected) == 0)
    }

    @Test func buildsCompactPreviewImageWithinBounds() throws {
        let width = 400
        let viewportH = 300
        let doc = try renderSyntheticDocument(width: width, height: 1500)
        let stitcher = ScrollImageStitcher(scale: 2)
        for offset in stride(from: 0, through: 900, by: 150) {
            let img = try renderViewport(from: doc, scrollY: offset, viewportHeight: viewportH)
            stitcher.append(try #require(ScrollFrameBuffer(cgImage: img)))
        }
        let preview = try #require(stitcher.buildPreviewImage(maxWidth: 180, maxHeight: 520))
        #expect(preview.width <= 180)
        #expect(preview.height <= 520)
    }

    @Test func handlesFixedLeftSidebarRightTOCAndRoundedCornersWithoutArtifacts() throws {
        let width = 480
        let viewportH = 380
        let leftWidth = 84
        let rightWidth = 72
        let topBarH = 44
        let footerH = 36
        let cornerSize = 14
        let shifts = [0, 85, 175, 270]
        let docHeight = shifts.last! + viewportH
        let centerDoc = try renderSyntheticDocument(width: width, height: docHeight, blankRange: 170..<220)
        let centerBuf = try #require(ScrollFrameBuffer(cgImage: centerDoc))

        // Build clean fixed chrome bytes.
        let topBytes = makeTexturedBarBytes(width: width, height: topBarH, seed: 5)
        let footerBytes = makeTexturedBarBytes(width: width, height: footerH, seed: 9)

        func makeViewportFrame(offset: Int, stepIndex: Int) throws -> CGImage {
            var bytes = [UInt8](repeating: 255, count: width * viewportH * 4)
            let rowBytes = width * 4

            centerBuf.bgraData.withUnsafeBytes { raw in
                let src = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                for y in 0..<viewportH {
                    let srcRow = (offset + y) * centerBuf.bytesPerRow
                    let dstRow = y * rowBytes
                    for x in leftWidth..<(width - rightWidth) {
                        let sPx = srcRow + x * 4
                        let dPx = dstRow + x * 4
                        bytes[dPx] = src[sPx]
                        bytes[dPx + 1] = src[sPx + 1]
                        bytes[dPx + 2] = src[sPx + 2]
                        bytes[dPx + 3] = 255
                    }
                }
            }

            // Left sidebar (#F5F6F8 = BGR 248, 246, 245) + textured nav pills + 1px #D0D4DA divider at x=83.
            for y in 0..<viewportH {
                let row = y * rowBytes
                let inNavPill = (y % 28 >= 8 && y % 28 < 18) && y >= topBarH && y < viewportH - footerH
                for x in 0..<leftWidth {
                    let px = row + x * 4
                    if x == leftWidth - 1 {
                        bytes[px] = 218; bytes[px + 1] = 212; bytes[px + 2] = 208; bytes[px + 3] = 255
                    } else if inNavPill && x >= 14 && x < 68 {
                        let ink: UInt8 = ((x / 5 + y / 3) % 2 == 0) ? 70 : 190
                        bytes[px] = ink; bytes[px + 1] = ink; bytes[px + 2] = ink; bytes[px + 3] = 255
                    } else {
                        bytes[px] = 248; bytes[px + 1] = 246; bytes[px + 2] = 245; bytes[px + 3] = 255
                    }
                }
            }

            // Right TOC sidebar (#FFFFFF background + 1px divider + static items + subtle moving ScrollSpy pill).
            let tocStart = width - rightWidth
            let spyBandY = 92 + stepIndex * 18
            for y in 0..<viewportH {
                let row = y * rowBytes
                let inTocItem = (y >= topBarH + 16 && y <= 230) && (y % 20 >= 6 && y % 20 < 13)
                let inSpy = (y >= spyBandY && y < spyBandY + 12)
                for x in tocStart..<width {
                    let px = row + x * 4
                    if x == tocStart {
                        bytes[px] = 224; bytes[px + 1] = 220; bytes[px + 2] = 216; bytes[px + 3] = 255
                    } else if inSpy && x >= tocStart + 8 && x < tocStart + 11 {
                        bytes[px] = 16; bytes[px + 1] = 16; bytes[px + 2] = 16; bytes[px + 3] = 255
                    } else if inTocItem && x >= tocStart + 14 && x < width - 26 {
                        let ink: UInt8 = ((x / 4 + y / 2) % 2 == 0) ? 85 : 215
                        bytes[px] = ink; bytes[px + 1] = ink; bytes[px + 2] = ink; bytes[px + 3] = 255
                    } else {
                        bytes[px] = 255; bytes[px + 1] = 255; bytes[px + 2] = 255; bytes[px + 3] = 255
                    }
                }
            }

            // Static textured top navbar and bottom footer.
            bytes.replaceSubrange(0..<(topBarH * rowBytes), with: topBytes)
            let footerStartByte = (viewportH - footerH) * rowBytes
            bytes.replaceSubrange(footerStartByte..<(viewportH * rowBytes), with: footerBytes)

            // Moving right-edge overlay scrollbar.
            let thumbY = 60 + stepIndex * 50
            for y in thumbY..<min(viewportH - footerH, thumbY + 42) {
                for x in (width - 8)..<width {
                    let px = y * rowBytes + x * 4
                    bytes[px] = 80; bytes[px + 1] = 80; bytes[px + 2] = 80; bytes[px + 3] = 255
                }
            }

            // Rounded black bottom window corners stamped at bottom-left and bottom-right.
            for dy in 0..<cornerSize {
                let y = viewportH - cornerSize + dy
                for dx in 0...dy {
                    let bl = y * rowBytes + dx * 4
                    bytes[bl] = 0; bytes[bl + 1] = 0; bytes[bl + 2] = 0; bytes[bl + 3] = 255
                    let br = y * rowBytes + (width - 1 - dx) * 4
                    bytes[br] = 0; bytes[br + 1] = 0; bytes[br + 2] = 0; bytes[br + 3] = 255
                }
            }

            let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
            return try #require(CGImage(
                width: width,
                height: viewportH,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: rowBytes,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ))
        }

        let stitcher = ScrollImageStitcher(scale: 2)
        for (idx, offset) in shifts.enumerated() {
            let frameImg = try makeViewportFrame(offset: offset, stepIndex: idx)
            #expect(stitcher.append(try #require(ScrollFrameBuffer(cgImage: frameImg))))
        }

        #expect((76...94).contains(stitcher.detectedStickyLeft))
        #expect((64...88).contains(stitcher.detectedStickyRight))
        #expect(stitcher.detectedStickyTop >= topBarH)
        #expect(stitcher.detectedStickyBottom >= footerH)
        #expect(stitcher.totalStitchedHeight == docHeight)

        let final = try #require(stitcher.buildFinalImage())
        let finalBuf = try #require(ScrollFrameBuffer(cgImage: final))

        let initial = try makeViewportFrame(offset: 0, stepIndex: 0)
        let sidebarArea = CGRect(x: 0, y: topBarH, width: 70, height: viewportH - topBarH - 48)
        let initialSidebar = try #require(initial.cropping(to: sidebarArea))
        let finalSidebar = try #require(final.cropping(to: sidebarArea))
        #expect(try maxPixelChannelDiff(finalSidebar, initialSidebar) == 0)

        // Verify center scrolling columns match `centerDoc` pixel-for-pixel across `[topBarH, docHeight - footerH)`.
        finalBuf.bgraData.withUnsafeBytes { fRaw in
            centerBuf.bgraData.withUnsafeBytes { cRaw in
                let fPtr = fRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let cPtr = cRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                for y in topBarH..<(docHeight - footerH - 12) {
                    let fRow = y * finalBuf.bytesPerRow
                    let cRow = y * centerBuf.bytesPerRow
                    for x in (leftWidth + 8)..<(width - rightWidth - 8) {
                        let fp = fRow + x * 4
                        let cp = cRow + x * 4
                        #expect(fPtr[fp] == cPtr[cp])
                        #expect(fPtr[fp + 1] == cPtr[cp + 1])
                        #expect(fPtr[fp + 2] == cPtr[cp + 2])
                    }
                }

                // Verify extended left sidebar (rows 380 ..< docHeight - 48) is clean #F5F6F8 background
                // with preserved 1px #D0D4DA divider at x=83, and zero black corner notches in seams.
                for y in viewportH..<(docHeight - 48) {
                    let row = y * finalBuf.bytesPerRow
                    for x in 12..<76 {
                        let px = row + x * 4
                        #expect(fPtr[px] == 248 && fPtr[px + 1] == 246 && fPtr[px + 2] == 245)
                    }
                    let divPx = row + (leftWidth - 1) * 4
                    #expect(fPtr[divPx] == 218 && fPtr[divPx + 1] == 212 && fPtr[divPx + 2] == 208)

                    let blCheck = row + 2 * 4
                    #expect(fPtr[blCheck] > 200)
                    let brCheck = row + (width - 2) * 4
                    #expect(fPtr[brCheck] > 200)
                }
            }
        }
    }

    @Test func handlesRoundedWindowCornersWithoutStickyFooter() throws {
        let width = 360
        let viewportH = 320
        let cornerSize = 16
        let shifts = [0, 90, 185, 280]
        let docHeight = shifts.last! + viewportH
        let doc = try renderSyntheticDocument(width: width, height: docHeight)
        let docBuf = try #require(ScrollFrameBuffer(cgImage: doc))

        let stitcher = ScrollImageStitcher(scale: 2)
        for offset in shifts {
            let cropped = try #require(doc.cropping(to: CGRect(x: 0, y: offset, width: width, height: viewportH)))
            let buf = try #require(ScrollFrameBuffer(cgImage: cropped))
            var data = [UInt8](buf.bgraData)
            let rowBytes = buf.bytesPerRow
            for dy in 0..<cornerSize {
                let y = viewportH - cornerSize + dy
                for dx in 0...dy {
                    let bl = y * rowBytes + dx * 4
                    data[bl] = 0; data[bl + 1] = 0; data[bl + 2] = 0; data[bl + 3] = 255
                    let br = y * rowBytes + (width - 1 - dx) * 4
                    data[br] = 0; data[br + 1] = 0; data[br + 2] = 0; data[br + 3] = 255
                }
            }
            let provider = try #require(CGDataProvider(data: Data(data) as CFData))
            let img = try #require(CGImage(
                width: width,
                height: viewportH,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: rowBytes,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ))
            #expect(stitcher.append(try #require(ScrollFrameBuffer(cgImage: img))))
        }

        #expect(stitcher.detectedStickyBottom == 0)
        #expect(stitcher.totalStitchedHeight == docHeight)
        let final = try #require(stitcher.buildFinalImage())
        let finalBuf = try #require(ScrollFrameBuffer(cgImage: final))

        // Interior center matches ground truth cleanly, and no black corner notches exist above the final 48px.
        finalBuf.bgraData.withUnsafeBytes { fRaw in
            docBuf.bgraData.withUnsafeBytes { dRaw in
                let fPtr = fRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let dPtr = dRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                for y in 0..<(docHeight - 48) {
                    let fRow = y * finalBuf.bytesPerRow
                    let dRow = y * docBuf.bytesPerRow
                    for x in 24..<(width - 24) {
                        let fp = fRow + x * 4
                        let dp = dRow + x * 4
                        #expect(fPtr[fp] == dPtr[dp] && fPtr[fp + 1] == dPtr[dp + 1] && fPtr[fp + 2] == dPtr[dp + 2])
                    }
                    // Extreme bottom-left/bottom-right pixels in intermediate seams must not be stamped black (0,0,0).
                    let edgeL = fRow + 1 * 4
                    let edgeR = fRow + (width - 2) * 4
                    let nonBlackL = fPtr[edgeL] > 10 || fPtr[edgeL + 1] > 10 || fPtr[edgeL + 2] > 10
                    let nonBlackR = fPtr[edgeR] > 10 || fPtr[edgeR + 1] > 10 || fPtr[edgeR + 2] > 10
                    #expect(nonBlackL)
                    #expect(nonBlackR)
                }
            }
        }
    }

    @Test func handlesGradualMicroScrollWithSparseCardsAndFixedSidebars() throws {
        let width = 700
        let viewportH = 400
        let leftWidth = 120
        let rightWidth = 110
        let topBarH = 40
        let shifts = [0, 4, 10, 18, 30, 48, 72, 105, 150, 210, 280]
        let docHeight = shifts.last! + viewportH

        // Sparse white-background card webpage (similar to modern SaaS dashboards).
        var centerDoc = [UInt8](repeating: 255, count: width * docHeight * 4)
        for y in 0..<docHeight {
            let row = y * width * 4
            let cardIdx = y / 120
            let yInCard = y % 120
            if yInCard >= 10 && yInCard < 20 {
                let titleEnd = min(420, 220 + (cardIdx * 37) % 160)
                for x in 155..<titleEnd where (x / 5 + y / 2 + cardIdx) % 3 == 0 {
                    let px = row + x * 4
                    centerDoc[px] = 45; centerDoc[px + 1] = 45; centerDoc[px + 2] = 45; centerDoc[px + 3] = 255
                }
            } else if yInCard == 28 || yInCard == 96 {
                for x in 150..<550 {
                    let px = row + x * 4
                    centerDoc[px] = 220; centerDoc[px + 1] = 220; centerDoc[px + 2] = 220; centerDoc[px + 3] = 255
                }
            } else if yInCard > 28 && yInCard < 96 {
                let leftBorder = row + 150 * 4
                let rightBorder = row + 549 * 4
                centerDoc[leftBorder] = 220; centerDoc[leftBorder + 1] = 220; centerDoc[leftBorder + 2] = 220; centerDoc[leftBorder + 3] = 255
                centerDoc[rightBorder] = 220; centerDoc[rightBorder + 1] = 220; centerDoc[rightBorder + 2] = 220; centerDoc[rightBorder + 3] = 255
                if yInCard >= 44 && yInCard < 80 {
                    for x in 170..<530 {
                        let px = row + x * 4
                        centerDoc[px] = 246; centerDoc[px + 1] = 245; centerDoc[px + 2] = 244; centerDoc[px + 3] = 255
                    }
                    if yInCard >= 56 && yInCard < 66 {
                        for x in 240..<460 where (x / 4 + y / 2 + cardIdx) % 3 == 0 {
                            let px = row + x * 4
                            centerDoc[px] = 105; centerDoc[px + 1] = 105; centerDoc[px + 2] = 105; centerDoc[px + 3] = 255
                        }
                    }
                }
            }
        }

        let topBytes = makeTexturedBarBytes(width: width, height: topBarH, seed: 7)
        let rowBytes = width * 4

        func makeFrame(offset: Int) throws -> CGImage {
            var bytes = Array(centerDoc[(offset * rowBytes)..<((offset + viewportH) * rowBytes)])
            bytes.replaceSubrange(0..<(topBarH * rowBytes), with: topBytes)

            for y in topBarH..<viewportH {
                let row = y * rowBytes
                let inNav = (y % 26 >= 7 && y % 26 < 17)
                for x in 0..<leftWidth {
                    let px = row + x * 4
                    if x == leftWidth - 1 {
                        bytes[px] = 216; bytes[px + 1] = 212; bytes[px + 2] = 208; bytes[px + 3] = 255
                    } else if inNav && x >= 18 && x < 92 && (x / 5 + y / 3) % 2 == 0 {
                        bytes[px] = 85; bytes[px + 1] = 85; bytes[px + 2] = 85; bytes[px + 3] = 255
                    } else {
                        bytes[px] = 248; bytes[px + 1] = 246; bytes[px + 2] = 245; bytes[px + 3] = 255
                    }
                }
                let tocStart = width - rightWidth
                let inToc = (y >= topBarH + 14 && y <= 240) && (y % 22 >= 6 && y % 22 < 14)
                for x in tocStart..<width {
                    let px = row + x * 4
                    if x == tocStart {
                        bytes[px] = 224; bytes[px + 1] = 220; bytes[px + 2] = 216; bytes[px + 3] = 255
                    } else if inToc && x >= tocStart + 14 && x < width - 20 && (x / 4 + y / 2) % 2 == 0 {
                        bytes[px] = 95; bytes[px + 1] = 95; bytes[px + 2] = 95; bytes[px + 3] = 255
                    } else {
                        bytes[px] = 255; bytes[px + 1] = 255; bytes[px + 2] = 255; bytes[px + 3] = 255
                    }
                }
            }

            let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
            return try #require(CGImage(
                width: width,
                height: viewportH,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: rowBytes,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ))
        }

        let stitcher = ScrollImageStitcher(scale: 2)
        for offset in shifts {
            let img = try makeFrame(offset: offset)
            #expect(stitcher.append(try #require(ScrollFrameBuffer(cgImage: img))))
        }

        #expect(stitcher.totalStitchedHeight == docHeight)
        #expect((112...132).contains(stitcher.detectedStickyLeft))
        #expect((100...124).contains(stitcher.detectedStickyRight))

        let final = try #require(stitcher.buildFinalImage())
        let finalBuf = try #require(ScrollFrameBuffer(cgImage: final))
        finalBuf.bgraData.withUnsafeBytes { fRaw in
            centerDoc.withUnsafeBytes { cRaw in
                let fPtr = fRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let cPtr = cRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                for y in topBarH..<(docHeight - 48) {
                    let row = y * finalBuf.bytesPerRow
                    for x in 150..<550 {
                        let fp = row + x * 4
                        #expect(fPtr[fp] == cPtr[fp])
                        #expect(fPtr[fp + 1] == cPtr[fp + 1])
                        #expect(fPtr[fp + 2] == cPtr[fp + 2])
                    }
                }
                for y in viewportH..<(docHeight - 48) {
                    let row = y * finalBuf.bytesPerRow
                    for x in 12..<108 {
                        let px = row + x * 4
                        #expect(fPtr[px] == 248 && fPtr[px + 1] == 246 && fPtr[px + 2] == 245)
                    }
                }
            }
        }
    }

    @Test func handlesSparseDarkModePageWithSmallScrollsWithoutPeriodicJump() throws {
        let width = 640
        let viewportH = 400
        let leftWidth = 120
        let shifts = [0, 4, 10, 18, 30, 50, 80, 120, 180, 260]
        let docHeight = shifts.last! + viewportH

        var doc = [UInt8](repeating: 30, count: width * docHeight * 4)
        for i in stride(from: 3, to: doc.count, by: 4) { doc[i] = 255 }
        for y in 0..<docHeight {
            let row = y * width * 4
            let lineIdx = y / 44
            let inCodeLine = (y % 44) >= 14 && (y % 44) < 24
            if inCodeLine {
                let lineEnd = min(width - 40, 220 + (lineIdx * 67) % 320)
                for x in 150..<lineEnd where (x / 5 + y / 2 + lineIdx) % 2 == 0 {
                    let px = row + x * 4
                    doc[px] = 220; doc[px + 1] = 210; doc[px + 2] = 190
                }
            }
        }

        let rowBytes = width * 4
        func makeFrame(offset: Int) throws -> CGImage {
            var bytes = Array(doc[(offset * rowBytes)..<((offset + viewportH) * rowBytes)])
            for y in 0..<viewportH {
                let row = y * rowBytes
                let inItem = (y % 32 >= 9 && y % 32 < 20)
                for x in 0..<leftWidth {
                    let px = row + x * 4
                    if x == leftWidth - 1 {
                        bytes[px] = 64; bytes[px + 1] = 64; bytes[px + 2] = 64
                    } else if inItem && x >= 16 && x < 98 && (x / 5 + y / 3) % 2 == 0 {
                        bytes[px] = 175; bytes[px + 1] = 175; bytes[px + 2] = 175
                    } else {
                        bytes[px] = 22; bytes[px + 1] = 22; bytes[px + 2] = 22
                    }
                }
            }
            let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
            return try #require(CGImage(
                width: width,
                height: viewportH,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: rowBytes,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ))
        }

        let stitcher = ScrollImageStitcher(scale: 2)
        for offset in shifts {
            let img = try makeFrame(offset: offset)
            #expect(stitcher.append(try #require(ScrollFrameBuffer(cgImage: img))))
        }

        #expect(stitcher.totalStitchedHeight == docHeight)
        #expect((112...130).contains(stitcher.detectedStickyLeft))
    }

    @Test func reSeedOnDifferentDimensionFirstStreamFrameAllowsStitching() throws {
        let fallbackDoc = try renderSyntheticDocument(width: 320, height: 300)
        let fallbackBuf = try #require(ScrollFrameBuffer(cgImage: fallbackDoc))

        let streamDoc = try renderSyntheticDocument(width: 321, height: 600)
        let stitcher = ScrollImageStitcher(scale: 2)
        stitcher.seed(fallbackBuf)
        #expect(stitcher.width == 320)

        // First SCStream frame arrives with 321x300 (1px different from fallback crop):
        // re-seeding allows subsequent stream frames to stitch cleanly.
        let s0 = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: streamDoc, scrollY: 0, viewportHeight: 300)))
        stitcher.seed(s0)
        #expect(stitcher.width == 321)

        for offset in [70, 155, 240] {
            let sNext = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: streamDoc, scrollY: offset, viewportHeight: 300)))
            #expect(stitcher.append(sNext))
        }

        let expectedHeight = 300 + 240
        #expect(stitcher.totalStitchedHeight == expectedHeight)
        let final = try #require(stitcher.buildFinalImage())
        let expectedDoc = try #require(streamDoc.cropping(to: CGRect(x: 0, y: 0, width: 321, height: expectedHeight)))
        #expect(try maxPixelChannelDiff(final, expectedDoc) == 0)
    }

    @Test func pixelBudgetCapsTotalMemoryHDRSeedSucceedsAndPlanarPixelBufferRejected() throws {
        // 1. maxTotalPixels enforces a pixel-area ceiling independently of maxTotalHeight, and clear() frees state.
        let width = 400
        let viewportH = 300
        let doc = try renderSyntheticDocument(width: width, height: 1200)
        // 400 * 480 = 192,000 pixels -> effectiveMaxTotalHeight = 480 even though maxTotalHeight = 32,000.
        let stitcher = ScrollImageStitcher(scale: 2, maxTotalHeight: 32_000, maxTotalPixels: 192_000)
        for offset in [0, 100, 220, 340] {
            let img = try renderViewport(from: doc, scrollY: offset, viewportHeight: viewportH)
            stitcher.append(try #require(ScrollFrameBuffer(cgImage: img)))
        }
        #expect(stitcher.effectiveMaxTotalHeight == 480)
        #expect(stitcher.isAtHeightLimit)
        #expect(stitcher.totalStitchedHeight == 480)
        let final = try #require(stitcher.buildFinalImage())
        #expect(final.width == width && final.height == 480)

        stitcher.clear()
        #expect(stitcher.width == 0)
        #expect(stitcher.totalStitchedHeight == 0)
        #expect(stitcher.stitchedFrameCount == 0)

        // 2. Extended-range linear sRGB CGImage (HDR fallback) seeds cleanly into ScrollFrameBuffer.
        let extendedCS = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let hdrCtx = try #require(CGContext(
            data: nil,
            width: 64,
            height: 64,
            bitsPerComponent: 32,
            bytesPerRow: 0,
            space: extendedCS,
            bitmapInfo: CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        hdrCtx.setFillColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1)
        hdrCtx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let hdrImage = try #require(hdrCtx.makeImage())
        let hdrBuf = try #require(ScrollFrameBuffer(cgImage: hdrImage))
        #expect(hdrBuf.width == 64 && hdrBuf.height == 64)

        // 3. Valid non-planar BGRA CVPixelBuffer succeeds, while planar NV12 CVPixelBuffer is rejected cleanly.
        var bgraPB: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 48, kCVPixelFormatType_32BGRA, nil, &bgraPB) == kCVReturnSuccess)
        let validPB = try #require(bgraPB)
        let pbBuf = try #require(ScrollFrameBuffer(pixelBuffer: validPB))
        #expect(pbBuf.width == 64 && pbBuf.height == 48)

        var planarPB: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 64, 48, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &planarPB) == kCVReturnSuccess)
        #expect(ScrollFrameBuffer(pixelBuffer: try #require(planarPB)) == nil)
    }

    @MainActor
    @Test func scrollCaptureEngineEarlyCancelReturnsCleanlyAndDeallocates() async throws {
        let initial = try renderSyntheticDocument(width: 64, height: 64)
        let request = ScrollCaptureRequest(
            displayID: 1,
            displayFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
            localRect: CGRect(x: 100, y: 100, width: 64, height: 64),
            screenRect: CGRect(x: 100, y: 100, width: 64, height: 64),
            scale: 2,
            initialImage: initial
        )

        weak var weakEngine: ScrollCaptureEngine?
        do {
            let engine = ScrollCaptureEngine(request: request, fallbackInitialImage: initial)
            weakEngine = engine
            engine.onProgress = { _ in _ = engine }
            engine.onError = { _ in _ = engine }
            engine.cancel()
            try await engine.start(excludingWindowIDs: [])
            let finished = await engine.finishAndBuildImage()
            #expect(finished?.width == 64 && finished?.height == 64)
        }
        #expect(weakEngine == nil)
    }

    @MainActor
    @Test func userFacingSnapshotErrorsAndAutoScrollStepGuards() {
        let systemStopped = NSError(domain: SCStreamErrorDomain, code: SCStreamError.systemStoppedStream.rawValue)
        let userDeclined = NSError(domain: SCStreamErrorDomain, code: SCStreamError.userDeclined.rawValue)
        let genericOpaque = NSError(domain: "com.example.test", code: 99)

        CCXL10n.withLanguageForTesting(.en) {
            let noDisplaysMsg = ScreenSnapshotEngine.userFacingErrorMessage(for: ScreenSnapshotError.noDisplays)
            #expect(noDisplaysMsg == "No active display was found.")
            #expect(!ScreenSnapshotError.noDisplays.localizedDescription.contains("CCXCapture"))

            let captureFailedMsg = ScreenSnapshotEngine.userFacingErrorMessage(for: ScreenSnapshotError.captureFailed)
            #expect(captureFailedMsg == "Could not capture the screen. Please try again.")

            #expect(ScreenSnapshotEngine.userFacingErrorMessage(for: systemStopped) == "Screen capture was stopped by the system.")

            #expect(ScreenSnapshotEngine.isPermissionDeniedError(userDeclined))
            #expect(ScreenSnapshotEngine.userFacingErrorMessage(for: userDeclined) == "Screen Recording permission is required.")

            #expect(ScreenSnapshotEngine.userFacingErrorMessage(for: genericOpaque) == "Could not capture the screen. Please try again.")
        }

        CCXL10n.withLanguageForTesting(.zhHans) {
            #expect(ScreenSnapshotEngine.userFacingErrorMessage(for: ScreenSnapshotError.noDisplays) == "未找到可用显示器。")
            #expect(ScreenSnapshotEngine.userFacingErrorMessage(for: ScreenSnapshotError.captureFailed) == "无法截取屏幕，请重试。")
            #expect(ScreenSnapshotEngine.userFacingErrorMessage(for: systemStopped) == "屏幕捕获已被系统停止。")
            #expect(ScreenSnapshotEngine.userFacingErrorMessage(for: userDeclined) == "需要屏幕录制权限。")
            #expect(ScreenSnapshotEngine.userFacingErrorMessage(for: genericOpaque) == "无法截取屏幕，请重试。")
        }

        #expect(AutoScrollDriver.scrollStepLines(for: .nan) == 2)
        #expect(AutoScrollDriver.scrollStepLines(for: .infinity) == 2)
        #expect(AutoScrollDriver.scrollStepLines(for: -50) == 2)
        #expect(AutoScrollDriver.scrollStepLines(for: 900) == 5)
        #expect(AutoScrollDriver.scrollStepLines(for: 1e30) == 5)
        #expect(AutoScrollDriver.scrollTargetPoint(in: .null) == .zero)
        #expect(AutoScrollDriver.scrollTargetPoint(in: .infinite) == .zero)
    }

    @Test func stitcherReleasesInitialFrameAfterSidebarLockConsumesCleanlyAndGuardsPreviewBounds() throws {
        let width = 360
        let viewportH = 300
        let shifts = [0, 80, 170, 260, 355]
        let docHeight = shifts.last! + viewportH
        let doc = try renderSyntheticDocument(width: width, height: docHeight)

        let stitcher = ScrollImageStitcher(scale: 2)
        for (index, offset) in shifts.enumerated() {
            let img = try renderViewport(from: doc, scrollY: offset, viewportHeight: viewportH)
            let buf = try #require(ScrollFrameBuffer(cgImage: img))
            #expect(stitcher.append(buf))
            if index >= 1 {
                // Once cumulative scroll >= sidebarLockMinScroll and base slice is committed, initialFrame is released.
                #expect(!stitcher.isRetainingInitialFrameForTesting)
            }
        }

        // Unbounded public preview maxWidth/maxHeight clamp safely without trapping or OOM.
        let boundedPreview = try #require(stitcher.buildPreviewImage(maxWidth: .max, maxHeight: .max))
        #expect(boundedPreview.width <= 4096 && boundedPreview.height <= 4096)

        // Both non-mutating buildFinalImage() and peak-memory-saving consumeAndBuildFinalImage() match ground truth.
        let standardFinal = try #require(stitcher.buildFinalImage())
        #expect(try maxPixelChannelDiff(standardFinal, doc) == 0)

        let consumedFinal = try #require(stitcher.consumeAndBuildFinalImage())
        #expect(try maxPixelChannelDiff(consumedFinal, doc) == 0)
        #expect(stitcher.stitchedFrameCount == 0 && stitcher.totalStitchedHeight == 0)

        // Non-extracting pixelBuffer path (used after frame 0) copies padded BGRA rows cleanly without zero-fill.
        var paddedPB: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferBytesPerRowAlignmentKey as String: 256]
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            48,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &paddedPB
        ) == kCVReturnSuccess)
        let pb = try #require(paddedPB)
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<48 {
                for x in 0..<64 {
                    let px = y * bpr + x * 4
                    base[px] = UInt8((x + y) & 0xFF)
                    base[px + 1] = UInt8((x * 3) & 0xFF)
                    base[px + 2] = UInt8((y * 5) & 0xFF)
                    base[px + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let fastBuf = try #require(ScrollFrameBuffer(pixelBuffer: pb, extractColorSpace: false))
        #expect(fastBuf.width == 64 && fastBuf.height == 48)
        #expect(fastBuf.colorSpaceName == nil && fastBuf.iccProfileData == nil)
        fastBuf.bgraData.withUnsafeBytes { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            #expect(ptr[0] == 0 && ptr[1] == 0 && ptr[2] == 0)
            let lastPx = 47 * fastBuf.bytesPerRow + 63 * 4
            #expect(ptr[lastPx] == UInt8((63 + 47) & 0xFF))
            #expect(ptr[lastPx + 1] == UInt8((63 * 3) & 0xFF))
            #expect(ptr[lastPx + 2] == UInt8((47 * 5) & 0xFF))
        }
    }

    @Test func appendWithResultClassifiesOutcomesGuardsEstimateShiftMADAndEnforcesHardCeilings() throws {
        // 1. Hard safety ceilings and non-finite parameter defaults in init.
        let extreme = ScrollImageStitcher(
            scale: .nan,
            maxTotalHeight: 10_000_000,
            maxAllowedMAD: .infinity,
            maxTotalPixels: 10_000_000_000
        )
        #expect(extreme.scale == 2.0)
        #expect(extreme.maxTotalHeight == ScrollImageStitcher.hardMaxTotalHeight)
        #expect(extreme.maxAllowedMAD == 8.5)
        #expect(extreme.maxTotalPixels == ScrollImageStitcher.hardMaxTotalPixels)

        // 2. appendWithResult returns distinct ScrollAppendResult outcomes cleanly.
        let width = 320
        let viewportH = 300
        let doc = try renderSyntheticDocument(width: width, height: 900)
        let f0 = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: doc, scrollY: 0, viewportHeight: viewportH)))
        let f1 = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: doc, scrollY: 90, viewportHeight: viewportH)))
        let fUp = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: doc, scrollY: 30, viewportHeight: viewportH)))
        let f2 = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: doc, scrollY: 190, viewportHeight: viewportH)))
        let f3 = try #require(ScrollFrameBuffer(cgImage: try renderViewport(from: doc, scrollY: 290, viewportHeight: viewportH)))
        let differentWidthDoc = try renderSyntheticDocument(width: 240, height: viewportH)
        let fMismatch = try #require(ScrollFrameBuffer(cgImage: differentWidthDoc))

        let stitcher = ScrollImageStitcher(scale: 2, maxTotalHeight: 450)
        #expect(stitcher.appendWithResult(f0) == .stitched)
        #expect(stitcher.appendWithResult(f0) == .unchanged)
        #expect(stitcher.appendWithResult(f1) == .stitched)
        #expect(stitcher.appendWithResult(fUp) == .misaligned)
        #expect(stitcher.appendWithResult(fMismatch) == .dimensionMismatch)
        #expect(stitcher.appendWithResult(f2) == .stitched) // reaches height cap 450
        #expect(stitcher.isAtHeightLimit)
        #expect(stitcher.appendWithResult(f3) == .atHeightLimit)

        // 3. estimateVerticalShift safely rejects non-finite and non-positive maxAllowedMAD without trapping.
        for badMAD in [Double.nan, .infinity, -.infinity, 0.0, -5.0] {
            let result = ScrollImageStitcher.estimateVerticalShift(
                previous: f0,
                current: f1,
                dynamicTop: 0,
                dynamicBottom: viewportH,
                maxAllowedMAD: badMAD
            )
            #expect(result == nil)
        }
        let validMatch = ScrollImageStitcher.estimateVerticalShift(
            previous: f0,
            current: f1,
            dynamicTop: 0,
            dynamicBottom: viewportH,
            maxAllowedMAD: 8.5
        )
        #expect(validMatch?.dy == 90)
    }

    @Test func lockedPixelBufferFingerprintFilterDropsIdenticalAndBlinkingCursorAndDetectsSmallScroll() throws {
        let width = 640
        let height = 480
        let doc = try renderSyntheticDocument(width: width, height: height + 120)

        func makePaddedPixelBuffer(from image: CGImage) throws -> CVPixelBuffer {
            let source = try #require(ScrollFrameBuffer(cgImage: image))
            var pb: CVPixelBuffer?
            let attrs: [String: Any] = [kCVPixelBufferBytesPerRowAlignmentKey as String: 256]
            #expect(CVPixelBufferCreate(
                kCFAllocatorDefault,
                source.width,
                source.height,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &pb
            ) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
            let dstBase = try #require(CVPixelBufferGetBaseAddress(pixelBuffer)).assumingMemoryBound(to: UInt8.self)
            let dstBPR = CVPixelBufferGetBytesPerRow(pixelBuffer)
            source.bgraData.withUnsafeBytes { raw in
                guard let srcBase = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for y in 0..<source.height {
                    dstBase.advanced(by: y * dstBPR)
                        .update(from: srcBase.advanced(by: y * source.bytesPerRow), count: source.bytesPerRow)
                }
            }
            return pixelBuffer
        }

        let filter = ScrollPixelBufferFingerprintFilter()
        let pb0 = try makePaddedPixelBuffer(from: try renderViewport(from: doc, scrollY: 0, viewportHeight: height))

        // 1. First stream frame is always copied.
        guard case let .copied(frame0) = filter.copyFrameIfChanged(pixelBuffer: pb0, extractColorSpace: true) else {
            Issue.record("Expected first pixel buffer to be copied")
            return
        }
        #expect(frame0.width == width && frame0.height == height)
        #expect(filter.copiedFrameCount == 1 && filter.unchangedDropCount == 0)

        // 2. Identical frame drops directly from locked CVPixelBuffer with zero copy.
        guard case .unchanged = filter.copyFrameIfChanged(pixelBuffer: pb0, extractColorSpace: false) else {
            Issue.record("Expected identical pixel buffer to drop pre-copy")
            return
        }
        #expect(filter.copiedFrameCount == 1 && filter.unchangedDropCount == 1)

        // 3. Localized blinking text caret (2x18px) inside interior still drops with zero copy.
        CVPixelBufferLockBaseAddress(pb0, [])
        if let base = CVPixelBufferGetBaseAddress(pb0)?.assumingMemoryBound(to: UInt8.self) {
            let bpr = CVPixelBufferGetBytesPerRow(pb0)
            for y in 120..<138 {
                for x in 200..<202 {
                    let px = y * bpr + x * 4
                    base[px] ^= 0xFF
                    base[px + 1] ^= 0xFF
                    base[px + 2] ^= 0xFF
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb0, [])
        guard case .unchanged = filter.copyFrameIfChanged(pixelBuffer: pb0, extractColorSpace: false) else {
            Issue.record("Expected blinking caret toggle to drop pre-copy")
            return
        }
        #expect(filter.copiedFrameCount == 1 && filter.unchangedDropCount == 2)

        // 4. Right-edge overlay scrollbar fade (inside excluded marginRight) also drops with zero copy.
        CVPixelBufferLockBaseAddress(pb0, [])
        if let base = CVPixelBufferGetBaseAddress(pb0)?.assumingMemoryBound(to: UInt8.self) {
            let bpr = CVPixelBufferGetBytesPerRow(pb0)
            for y in 40..<360 {
                for x in (width - 10)..<(width - 2) {
                    let px = y * bpr + x * 4
                    base[px] = 200; base[px + 1] = 200; base[px + 2] = 200
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb0, [])
        guard case .unchanged = filter.copyFrameIfChanged(pixelBuffer: pb0, extractColorSpace: false) else {
            Issue.record("Expected edge overlay scrollbar change to drop pre-copy")
            return
        }
        #expect(filter.copiedFrameCount == 1 && filter.unchangedDropCount == 3)

        // 5. Real 4px vertical scroll is detected immediately and copied.
        let pbScrolled = try makePaddedPixelBuffer(from: try renderViewport(from: doc, scrollY: 4, viewportHeight: height))
        guard case let .copied(frame1) = filter.copyFrameIfChanged(pixelBuffer: pbScrolled, extractColorSpace: false) else {
            Issue.record("Expected 4px vertical scroll to be copied")
            return
        }
        #expect(frame1.width == width && frame1.height == height)
        #expect(filter.copiedFrameCount == 2 && filter.unchangedDropCount == 3)

        // 6. Invalid planar NV12 buffer returns `.invalid` without corrupting reference fingerprint.
        var planarPB: CVPixelBuffer?
        #expect(CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &planarPB
        ) == kCVReturnSuccess)
        guard case .invalid = filter.copyFrameIfChanged(pixelBuffer: try #require(planarPB), extractColorSpace: false) else {
            Issue.record("Expected planar buffer to be rejected as invalid")
            return
        }
        guard case .unchanged = filter.copyFrameIfChanged(pixelBuffer: pbScrolled, extractColorSpace: false) else {
            Issue.record("Expected repeated scrolled buffer to still match reference after invalid buffer")
            return
        }
        #expect(filter.unchangedDropCount == 4)

        // 7. Dimension change forces a copy and updates the reference.
        let smallDoc = try renderSyntheticDocument(width: 320, height: 240)
        let pbSmall = try makePaddedPixelBuffer(from: smallDoc)
        guard case let .copied(smallFrame) = filter.copyFrameIfChanged(pixelBuffer: pbSmall, extractColorSpace: false) else {
            Issue.record("Expected dimension change to be copied")
            return
        }
        #expect(smallFrame.width == 320 && smallFrame.height == 240)
        #expect(filter.copiedFrameCount == 3)
    }

    @Test func stitcherSkipsDynamicRangeAndProfileRebuildsWithoutSidebarsAndReleasesSlicesProgressively() throws {
        let width = 420
        let viewportH = 300
        let shifts = [0, 60, 120, 180, 240, 300, 360, 420, 480, 540, 600, 660]
        let docHeight = shifts.last! + viewportH
        let doc = try renderSyntheticDocument(width: width, height: docHeight)

        let stitcher = ScrollImageStitcher(scale: 2)
        for offset in shifts {
            let img = try renderViewport(from: doc, scrollY: offset, viewportHeight: viewportH)
            #expect(stitcher.append(try #require(ScrollFrameBuffer(cgImage: img))))
        }

        // Clean full-width scrolling without sidebars skips dynamicMatchingColumnRange and column profile rebuilds.
        #expect(stitcher.detectedStickyLeft == 0 && stitcher.detectedStickyRight == 0)
        #expect(stitcher.dynamicColumnRangeProbeCountForTesting == 0)
        #expect(stitcher.columnProfileRebuildCountForTesting == 0)
        #expect(stitcher.totalStitchedHeight == docHeight)

        // consumeAndBuildFinalImage releases slice buffers progressively one by one during compositing.
        var releaseTrace: [(index: Int, remaining: Int)] = []
        stitcher.onDidCompositeSliceForTesting = { index, remaining in
            releaseTrace.append((index, remaining))
        }
        let final = try #require(stitcher.consumeAndBuildFinalImage())
        #expect(try maxPixelChannelDiff(final, doc) == 0)
        #expect(releaseTrace.count == shifts.count - 1) // One committed strip per join, followed by the live tail.
        #expect(releaseTrace.first?.index == 0)
        #expect(releaseTrace.last?.remaining == 0)
        for pair in zip(releaseTrace, releaseTrace.dropFirst()) {
            #expect(pair.1.index == pair.0.index + 1)
            #expect(pair.1.remaining == pair.0.remaining - 1)
        }
        #expect(stitcher.stitchedFrameCount == 0 && stitcher.totalStitchedHeight == 0)
    }

    @Test func scrollBGRABufferPoolReusesBoundedBuffersAcrossFramesHandlesPaddingGeometryChangeAndDrain() throws {
        let width = 320
        let viewportH = 240
        let shifts = (0..<12).map { $0 * 48 }
        let docHeight = shifts.last! + viewportH
        let doc = try renderSyntheticDocument(width: width, height: docHeight)

        func makePaddedPixelBuffer(from image: CGImage) throws -> CVPixelBuffer {
            let source = try #require(ScrollFrameBuffer(cgImage: image))
            var pb: CVPixelBuffer?
            let attrs: [String: Any] = [kCVPixelBufferBytesPerRowAlignmentKey as String: 256]
            #expect(CVPixelBufferCreate(
                kCFAllocatorDefault,
                source.width,
                source.height,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &pb
            ) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
            let dstBase = try #require(CVPixelBufferGetBaseAddress(pixelBuffer)).assumingMemoryBound(to: UInt8.self)
            let dstBPR = CVPixelBufferGetBytesPerRow(pixelBuffer)
            source.bgraData.withUnsafeBytes { raw in
                guard let srcBase = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for y in 0..<source.height {
                    dstBase.advanced(by: y * dstBPR)
                        .update(from: srcBase.advanced(by: y * source.bytesPerRow), count: source.bytesPerRow)
                }
            }
            return pixelBuffer
        }

        let pool = ScrollBGRABufferPool(maxPooledBuffers: 3)
        let filter = ScrollPixelBufferFingerprintFilter(bufferPool: pool)
        let stitcher = ScrollImageStitcher(scale: 2)

        for (idx, offset) in shifts.enumerated() {
            try autoreleasepool {
                let pb = try makePaddedPixelBuffer(from: try renderViewport(from: doc, scrollY: offset, viewportHeight: viewportH))
                guard case let .copied(frame) = filter.copyFrameIfChanged(pixelBuffer: pb, extractColorSpace: idx == 0) else {
                    Issue.record("Expected distinct scrolled frame #\(idx) to be copied")
                    return
                }
                #expect(stitcher.append(frame))
            }
        }

        // Across 12 full frames, bounded reuse keeps raw allocations <= 3 and serves the rest from pool hits.
        #expect(filter.copiedFrameCount == shifts.count)
        #expect(pool.totalAllocationsForTesting <= 3)
        #expect(pool.poolHitsForTesting >= shifts.count - 3)
        #expect(pool.pooledCountForTesting <= 3)

        // Drain + close before finalizing releases idle buffers immediately and keeps stitched output pixel-exact.
        filter.drainBufferPool(close: true)
        #expect(pool.pooledCountForTesting == 0)
        let final = try #require(stitcher.consumeAndBuildFinalImage())
        #expect(try maxPixelChannelDiff(final, doc) == 0)
        #expect(pool.pooledCountForTesting == 0)

        // Geometry change evicts stale mismatched-size idle buffers and preserves exact pixels.
        let resizePool = ScrollBGRABufferPool(maxPooledBuffers: 3)
        let resizeFilter = ScrollPixelBufferFingerprintFilter(bufferPool: resizePool)
        try autoreleasepool {
            let pbA = try makePaddedPixelBuffer(from: try renderViewport(from: doc, scrollY: 0, viewportHeight: viewportH))
            guard case .copied = resizeFilter.copyFrameIfChanged(pixelBuffer: pbA, extractColorSpace: false) else {
                Issue.record("Expected initial geometry frame to copy")
                return
            }
        }
        #expect(resizePool.pooledCountForTesting == 1)

        var retainedSmallFrame: ScrollFrameBuffer?
        let smallDoc = try renderSyntheticDocument(width: 240, height: 180)
        let pbSmall = try makePaddedPixelBuffer(from: smallDoc)
        if case let .copied(smallFrame) = resizeFilter.copyFrameIfChanged(pixelBuffer: pbSmall, extractColorSpace: false) {
            retainedSmallFrame = smallFrame
        }
        let small = try #require(retainedSmallFrame)
        #expect(resizePool.pooledCountForTesting == 0)
        #expect(small.width == 240 && small.height == 180)

        // Closing while a frame is still retained keeps its bytes valid and prevents re-entry on release.
        resizeFilter.drainBufferPool(close: true)
        #expect(small.bgraData.count == 240 * 180 * 4)
        retainedSmallFrame = nil
        #expect(resizePool.pooledCountForTesting == 0)
    }

    /// Renders a realistic scrolling document with a clean right gutter (like Terminal/Antigravity/Safari),
    /// optional full-width horizontal divider lines, and dark/light theme support.
    private func renderGutteredDocument(
        width: Int,
        height: Int,
        gutterWidth: Int,
        bgColor: (r: UInt8, g: UInt8, b: UInt8),
        dividerRows: Set<Int> = [],
        dividerColor: (r: UInt8, g: UInt8, b: UInt8) = (170, 170, 175),
        rightBorderColor: (r: UInt8, g: UInt8, b: UInt8)? = nil
    ) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        let contentRight = max(0, width - gutterWidth)
        for y in 0..<height {
            let isDivider = dividerRows.contains(y)
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let color: (r: UInt8, g: UInt8, b: UInt8)
                if let border = rightBorderColor, x == width - 1 {
                    color = border
                } else if isDivider && x >= 12 {
                    color = dividerColor
                } else if x >= contentRight {
                    color = bgColor
                } else {
                    let block = y / 16
                    let stripe = (x / 9 + y / 6 + block * 5) % 4
                    if stripe == 0 && x % 17 < 10 {
                        color = (
                            UInt8((y * 41 + x * 11) & 0xFF),
                            UInt8((y * 29 + block * 37) & 0xFF),
                            UInt8((y * 67 + x * 7) & 0xFF)
                        )
                    } else {
                        color = bgColor
                    }
                }
                bytes[idx] = color.b
                bytes[idx + 1] = color.g
                bytes[idx + 2] = color.r
                bytes[idx + 3] = 255
            }
        }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
    }

    private func renderViewportWithCustomScrollbar(
        from document: CGImage,
        scrollY: Int,
        viewportHeight: Int,
        stickyHeader: [UInt8]? = nil,
        stickyTop: Int = 0,
        stickyFooter: [UInt8]? = nil,
        stickyBottom: Int = 0,
        scrollbarXRange: Range<Int>?,
        scrollbarYRange: Range<Int>?,
        scrollbarColor: (r: UInt8, g: UInt8, b: UInt8) = (110, 110, 115)
    ) throws -> CGImage {
        let width = document.width
        let cropped = try #require(document.cropping(to: CGRect(x: 0, y: scrollY, width: width, height: viewportHeight)))
        let buf = try #require(ScrollFrameBuffer(cgImage: cropped))
        var data = [UInt8](buf.bgraData)
        let bpr = buf.bytesPerRow

        if let xRange = scrollbarXRange, let yRange = scrollbarYRange {
            for y in max(0, yRange.lowerBound)..<min(viewportHeight, yRange.upperBound) {
                for x in max(0, xRange.lowerBound)..<min(width, xRange.upperBound) {
                    let i = y * bpr + x * 4
                    data[i] = scrollbarColor.b
                    data[i + 1] = scrollbarColor.g
                    data[i + 2] = scrollbarColor.r
                    data[i + 3] = 255
                }
            }
        }
        if let stickyHeader, stickyTop > 0 {
            let count = stickyTop * bpr
            data.replaceSubrange(0..<count, with: stickyHeader.prefix(count))
        }
        if let stickyFooter, stickyBottom > 0 {
            let start = (viewportHeight - stickyBottom) * bpr
            let count = stickyBottom * bpr
            data.replaceSubrange(start..<(start + count), with: stickyFooter.prefix(count))
        }

        let provider = try #require(CGDataProvider(data: Data(data) as CFData))
        return try #require(CGImage(
            width: width,
            height: viewportHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bpr,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
    }

    @Test func erasesOverlayScrollbarThumbGhostsInLightAndDarkModesWhilePreservingStickyChromeAndDividers() throws {
        // 1. Light-mode terminal/editor with sticky top header, sticky bottom footer, full-width dividers,
        //    and an overlay scrollbar thumb descending into the bottom slices (reproduces real-world artifact).
        let width = 480
        let viewportH = 380
        let stickyTop = 32
        let stickyBottom = 26
        let shifts = [0, 90, 180, 270, 360, 450, 540]
        let docHeight = shifts.last! + viewportH
        let dividerRows: Set<Int> = [140, 420, 680, 810]
        let doc = try renderGutteredDocument(
            width: width,
            height: docHeight,
            gutterWidth: 36,
            bgColor: (239, 239, 239),
            dividerRows: dividerRows,
            dividerColor: (165, 165, 170)
        )
        let header = makeTexturedBarBytes(width: width, height: stickyTop, seed: 3)
        let footer = makeTexturedBarBytes(width: width, height: stickyBottom, seed: 11)
        let barX = (width - 14)..<(width - 4) // 10px Retina overlay thumb, 4px right margin

        // Frame 0 has no overlay scrollbar (hidden before scroll); frames 1..6 show thumb descending to bottom.
        let thumbTops: [Int?] = [nil, 50, 105, 160, 210, 250, 274]
        let thumbHeight = 80

        let stitcher = ScrollImageStitcher(scale: 2)
        for (offset, thumbTop) in zip(shifts, thumbTops) {
            let yRange = thumbTop.map { $0..<min(viewportH - stickyBottom, $0 + thumbHeight) }
            let img = try renderViewportWithCustomScrollbar(
                from: doc,
                scrollY: offset,
                viewportHeight: viewportH,
                stickyHeader: header,
                stickyTop: stickyTop,
                stickyFooter: footer,
                stickyBottom: stickyBottom,
                scrollbarXRange: yRange != nil ? barX : nil,
                scrollbarYRange: yRange,
                scrollbarColor: (92, 92, 98)
            )
            let buf = try #require(ScrollFrameBuffer(cgImage: img))
            #expect(stitcher.append(buf))
        }

        let detected = try #require(stitcher.detectedRightScrollbarSpan)
        #expect(detected.thumbRange.lowerBound <= barX.lowerBound)
        #expect(detected.thumbRange.upperBound >= barX.upperBound)

        let expectedDoc = try renderViewportWithCustomScrollbar(
            from: doc,
            scrollY: 0,
            viewportHeight: docHeight,
            stickyHeader: header,
            stickyTop: stickyTop,
            stickyFooter: footer,
            stickyBottom: stickyBottom,
            scrollbarXRange: nil,
            scrollbarYRange: nil
        )
        let finalLight = try #require(stitcher.buildFinalImage())
        // Entire stitched image — INCLUDING right margin, dividers, sticky header & footer — is pixel-exact!
        let lightDiff = try maxPixelChannelDiff(finalLight, expectedDoc, ignoringRightMargin: 0)
        #expect(lightDiff == 0)

        let consumedLight = try #require(stitcher.consumeAndBuildFinalImage())
        let consumedDiff = try maxPixelChannelDiff(consumedLight, expectedDoc, ignoringRightMargin: 0)
        #expect(consumedDiff == 0)

        // 2. Dark-mode window with light translucent overlay scrollbar thumb.
        let darkDoc = try renderGutteredDocument(
            width: width,
            height: docHeight,
            gutterWidth: 36,
            bgColor: (28, 30, 34),
            dividerRows: dividerRows,
            dividerColor: (68, 72, 80)
        )
        let darkStitcher = ScrollImageStitcher(scale: 2)
        for (offset, thumbTop) in zip(shifts, [40, 88, 136, 184, 232, 266, 290]) {
            let img = try renderViewportWithCustomScrollbar(
                from: darkDoc,
                scrollY: offset,
                viewportHeight: viewportH,
                scrollbarXRange: barX,
                scrollbarYRange: thumbTop..<min(viewportH - 6, thumbTop + 76),
                scrollbarColor: (148, 152, 160)
            )
            let buf = try #require(ScrollFrameBuffer(cgImage: img))
            #expect(darkStitcher.append(buf))
        }
        #expect(darkStitcher.detectedRightScrollbarSpan != nil)
        let finalDark = try #require(darkStitcher.buildFinalImage())
        #expect(try maxPixelChannelDiff(finalDark, darkDoc, ignoringRightMargin: 0) == 0)
    }

    @Test func erasesFlushRightClassicScrollbarWhilePreservingWindowBorderAndAvoidsFalsePositives() throws {
        let width = 440
        let viewportH = 340
        let shifts = [0, 80, 160, 240, 320]
        let docHeight = shifts.last! + viewportH

        // 1. Classic scrollbar thumb flush against a 1px dark right window border (`width - 1`).
        let borderedDoc = try renderGutteredDocument(
            width: width,
            height: docHeight,
            gutterWidth: 34,
            bgColor: (246, 246, 248),
            rightBorderColor: (180, 180, 185)
        )
        let classicStitcher = ScrollImageStitcher(scale: 2)
        let classicBarX = (width - 13)..<(width - 1) // flush against 1px right border at `width - 1`
        for (offset, thumbTop) in zip(shifts, [20, 75, 130, 185, 240]) {
            let img = try renderViewportWithCustomScrollbar(
                from: borderedDoc,
                scrollY: offset,
                viewportHeight: viewportH,
                scrollbarXRange: classicBarX,
                scrollbarYRange: thumbTop..<min(viewportH - 4, thumbTop + 80),
                scrollbarColor: (128, 128, 132)
            )
            let buf = try #require(ScrollFrameBuffer(cgImage: img))
            #expect(classicStitcher.append(buf))
        }
        #expect(classicStitcher.detectedRightScrollbarSpan != nil)
        let finalClassic = try #require(classicStitcher.buildFinalImage())
        // Both the thumb erasure AND the 1px right window border preservation match ground truth!
        #expect(try maxPixelChannelDiff(finalClassic, borderedDoc, ignoringRightMargin: 0) == 0)

        // 2. Full-bleed richly textured scrolling content with NO scrollbar -> zero false positives.
        let fullBleedDoc = try renderSyntheticDocument(width: width, height: docHeight)
        let noBarStitcher = ScrollImageStitcher(scale: 2)
        for offset in shifts {
            let img = try renderViewport(from: fullBleedDoc, scrollY: offset, viewportHeight: viewportH)
            let buf = try #require(ScrollFrameBuffer(cgImage: img))
            #expect(noBarStitcher.append(buf))
        }
        #expect(noBarStitcher.detectedRightScrollbarSpan == nil)
        let finalNoBar = try #require(noBarStitcher.buildFinalImage())
        #expect(try maxPixelChannelDiff(finalNoBar, fullBleedDoc, ignoringRightMargin: 0) == 0)
    }

    @Test func preservesDisplayP3PixelsAcrossSlicesWithoutColorSeamWhenLaterFramesSkipColorSpaceExtraction() throws {
        let displayP3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let width = 360
        let viewportH = 260
        let shifts = [0, 80, 165, 250]
        let docHeight = shifts.last! + viewportH
        let gutterWidth = 36
        let contentRight = width - gutterWidth

        // Vivid Display P3 red `(255, 0, 0)` shifts dramatically (~21R / ~51G / ~35B) if mis-tagged as sRGB
        // and drawn into a Display P3 CGContext. Use it across both the wide background and right gutter
        // with deterministic textured rows in the interior so every scroll offset stitches accurately.
        var docBytes = [UInt8](repeating: 255, count: width * docHeight * 4)
        for y in 0..<docHeight {
            let rowBase = y * width * 4
            for x in 0..<width {
                let idx = rowBase + x * 4
                let block = y / 16
                let stripe = (x / 11 + y / 7 + block * 5) % 5
                if x < contentRight, x >= 40, stripe == 0, x % 17 < 10 {
                    docBytes[idx] = UInt8((y * 67 + x * 7) & 0xFF)
                    docBytes[idx + 1] = UInt8((y * 29 + block * 37) & 0xFF)
                    docBytes[idx + 2] = UInt8((y * 41 + x * 11) & 0xFF)
                } else {
                    // Vivid Display P3 red in canonical 32BGRA: B=0, G=0, R=255, X=255.
                    docBytes[idx] = 0
                    docBytes[idx + 1] = 0
                    docBytes[idx + 2] = 255
                }
                docBytes[idx + 3] = 255
            }
        }
        let docProvider = try #require(CGDataProvider(data: Data(docBytes) as CFData))
        let p3Doc = try #require(CGImage(
            width: width,
            height: docHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: displayP3,
            bitmapInfo: ScrollFrameBuffer.canonicalBitmapInfo,
            provider: docProvider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))

        func makeP3PixelBuffer(
            scrollY: Int,
            scrollbarXRange: Range<Int>? = nil,
            scrollbarYRange: Range<Int>? = nil
        ) throws -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            let attrs: [String: Any] = [kCVPixelBufferBytesPerRowAlignmentKey as String: 256]
            #expect(CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                viewportH,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &pb
            ) == kCVReturnSuccess)
            let pixelBuffer = try #require(pb)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferCGColorSpaceKey, displayP3, .shouldPropagate)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
            let dstBase = try #require(CVPixelBufferGetBaseAddress(pixelBuffer)).assumingMemoryBound(to: UInt8.self)
            let dstBPR = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let srcBPR = width * 4
            docBytes.withUnsafeBytes { raw in
                guard let srcBase = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for y in 0..<viewportH {
                    dstBase.advanced(by: y * dstBPR)
                        .update(from: srcBase.advanced(by: (scrollY + y) * srcBPR), count: srcBPR)
                }
            }
            if let xRange = scrollbarXRange, let yRange = scrollbarYRange {
                for y in max(0, yRange.lowerBound)..<min(viewportH, yRange.upperBound) {
                    for x in max(0, xRange.lowerBound)..<min(width, xRange.upperBound) {
                        let px = y * dstBPR + x * 4
                        dstBase[px] = 95
                        dstBase[px + 1] = 95
                        dstBase[px + 2] = 100
                        dstBase[px + 3] = 255
                    }
                }
            }
            return pixelBuffer
        }

        // 1. Standard crop path: Frame 0 extracts Display P3, Frames 1..3 skip ICC extraction (`extractColorSpace: false`).
        let stitcher = ScrollImageStitcher(scale: 2)
        for (idx, offset) in shifts.enumerated() {
            let pb = try makeP3PixelBuffer(scrollY: offset)
            let frame = try #require(ScrollFrameBuffer(pixelBuffer: pb, extractColorSpace: idx == 0))
            if idx == 0 {
                #expect(frame.colorSpaceName == (CGColorSpace.displayP3 as String))
            } else {
                #expect(frame.colorSpaceName == nil && frame.iccProfileData == nil)
            }
            #expect(stitcher.append(frame))
        }

        let preview = try #require(stitcher.buildPreviewImage(maxWidth: width, maxHeight: docHeight))
        #expect(preview.colorSpace?.name == CGColorSpace.displayP3)
        let final = try #require(stitcher.buildFinalImage())
        #expect(final.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try maxPixelChannelDiff(final, p3Doc) == 0)

        // Spot-check vivid P3 red pixels across Slice 0, Slice 1, Slice 2, and frontier tail (zero color seam).
        let finalBuf = try #require(ScrollFrameBuffer(cgImage: final))
        finalBuf.bgraData.withUnsafeBytes { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            for y in [20, 180, 290, 460] {
                let px = y * finalBuf.bytesPerRow + 12 * 4
                #expect(ptr[px] == 0 && ptr[px + 1] == 0 && ptr[px + 2] == 255)
            }
        }

        let consumed = try #require(stitcher.consumeAndBuildFinalImage())
        #expect(consumed.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try maxPixelChannelDiff(consumed, p3Doc) == 0)

        // 2. Scrollbar-cleaned crop overload also inherits Display P3 on Frames 1..3 with `extractColorSpace: false`.
        let barStitcher = ScrollImageStitcher(scale: 2)
        let barX = (width - 14)..<(width - 4)
        for (idx, (offset, thumbTop)) in zip(shifts, [20, 75, 130, 175]).enumerated() {
            let pb = try makeP3PixelBuffer(
                scrollY: offset,
                scrollbarXRange: barX,
                scrollbarYRange: thumbTop..<min(viewportH - 6, thumbTop + 60)
            )
            let frame = try #require(ScrollFrameBuffer(pixelBuffer: pb, extractColorSpace: idx == 0))
            #expect(barStitcher.append(frame))
        }
        #expect(barStitcher.detectedRightScrollbarSpan != nil)
        let cleanedFinal = try #require(barStitcher.buildFinalImage())
        #expect(cleanedFinal.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try maxPixelChannelDiff(cleanedFinal, p3Doc, ignoringRightMargin: 0) == 0)
        let cleanedConsumed = try #require(barStitcher.consumeAndBuildFinalImage())
        #expect(cleanedConsumed.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try maxPixelChannelDiff(cleanedConsumed, p3Doc, ignoringRightMargin: 0) == 0)
    }
}
