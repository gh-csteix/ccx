import AppKit
import ApplicationServices
import CCXCore
import CoreMedia
import CoreVideo
import Foundation
import os
import OSLog
import ScreenCaptureKit

/// Non-fatal stitching guidance surfaced to the Scroll Capture HUD when user scrolling cannot align.
public enum ScrollCaptureGuidance: Equatable, Sendable {
    case none
    case scrollSlower
}

/// Live progress delivered on the main actor during a scrolling screenshot session.
public struct ScrollCaptureProgress: Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let frameCount: Int
    public let previewImage: CGImage?
    public let reachedLimit: Bool
    public let guidance: ScrollCaptureGuidance

    public init(
        pixelWidth: Int,
        pixelHeight: Int,
        frameCount: Int,
        previewImage: CGImage?,
        reachedLimit: Bool,
        guidance: ScrollCaptureGuidance = .none
    ) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.frameCount = frameCount
        self.previewImage = previewImage
        self.reachedLimit = reachedLimit
        self.guidance = guidance
    }
}

/// Captures frames from a fixed display rectangle via `SCStream` and incrementally
/// stitches newly revealed vertical slices off the main thread.
@MainActor
public final class ScrollCaptureEngine {
    private static let logger = Logger(subsystem: "com.lizhichaox.ccx", category: "ScrollCaptureEngine")

    public var onProgress: ((ScrollCaptureProgress) -> Void)?
    public var onError: ((Error) -> Void)?

    private let request: ScrollCaptureRequest
    private let fallbackInitialImage: CGImage
    private let worker: ScrollStitchWorker
    private var stream: SCStream?
    private var streamOutput: StreamOutputHandler?
    private let streamQueue = DispatchQueue(label: "com.lizhichaox.ccx.scroll-stream", qos: .userInitiated)
    private var isStarted = false
    private var isStopped = false
    private var hasStoppedStreamForLimit = false

    internal var isStoppedForTesting: Bool { isStopped }
    internal var hasStoppedStreamForLimitForTesting: Bool { hasStoppedStreamForLimit }
    internal var workerForTesting: ScrollStitchWorker { worker }
    internal var onStopStreamForTesting: (() -> Void)?

    public convenience init(request: ScrollCaptureRequest, fallbackInitialImage: CGImage, generatesPreview: Bool = true) {
        self.init(request: request, fallbackInitialImage: fallbackInitialImage, generatesPreview: generatesPreview, maxTotalHeight: 32_000)
    }

    internal init(request: ScrollCaptureRequest, fallbackInitialImage: CGImage, generatesPreview: Bool = true, maxTotalHeight: Int) {
        self.request = request
        self.fallbackInitialImage = fallbackInitialImage
        self.worker = ScrollStitchWorker(scale: request.scale, generatesPreview: generatesPreview, maxTotalHeight: maxTotalHeight)
    }

    /// Enables or disables live preview thumbnail generation on the stitch worker.
    public func setGeneratesPreview(_ enabled: Bool) {
        worker.setGeneratesPreview(enabled)
    }

    public func start(excludingWindowIDs: Set<CGWindowID>) async throws {
        guard !isStopped, !isStarted else { return }
        isStarted = true

        await worker.seedInitial(cgImage: fallbackInitialImage)
        guard !isStopped else { return }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !isStopped else { return }
        guard let display = content.displays.first(where: { $0.displayID == request.displayID }) else {
            throw ScreenSnapshotError.noDisplays
        }

        let excludedWindows = excludingWindowIDs.isEmpty
            ? []
            : content.windows.filter { excludingWindowIDs.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)

        let rawLocal = request.localRect.standardized
        let displayBounds = CGRect(origin: .zero, size: request.displayFrame.size)
        let intersected = rawLocal.intersection(displayBounds)
        let effectiveLocal = (!intersected.isNull && intersected.width >= 1 && intersected.height >= 1)
            ? intersected
            : rawLocal

        let config = SCStreamConfiguration()
        // SCStreamConfiguration.sourceRect uses top-left origin in display points.
        config.sourceRect = CGRect(
            x: effectiveLocal.minX,
            y: max(0, request.displayFrame.height - effectiveLocal.maxY),
            width: effectiveLocal.width,
            height: effectiveLocal.height
        )
        config.width = max(2, fallbackInitialImage.width)
        config.height = max(2, fallbackInitialImage.height)
        config.captureResolution = .best
        config.scalesToFit = false
        config.showsCursor = false
        config.capturesAudio = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 20)
        config.queueDepth = 3

        let handler = makeStreamOutputHandler()

        let candidateStream = SCStream(filter: filter, configuration: config, delegate: handler)
        try candidateStream.addStreamOutput(handler, type: .screen, sampleHandlerQueue: streamQueue)

        do {
            try await candidateStream.startCapture()
        } catch {
            try? candidateStream.removeStreamOutput(handler, type: .screen)
            handler.drainBufferPool(close: true)
            throw error
        }

        // Guard against `cancel()`, `finishAndBuildImage()`, or a height-limit stop racing while `startCapture()` was in flight.
        guard !isStopped, !hasStoppedStreamForLimit else {
            try? candidateStream.removeStreamOutput(handler, type: .screen)
            try? await candidateStream.stopCapture()
            handler.drainBufferPool(close: true)
            return
        }

        self.stream = candidateStream
        self.streamOutput = handler

        let initialProgress = await worker.currentProgress(preview: true)
        guard !isStopped else { return }
        emitProgress(initialProgress)
    }

    public func finishAndBuildImage() async -> CGImage? {
        guard !isStopped else { return fallbackInitialImage }
        isStopped = true
        onProgress = nil
        onError = nil
        let activeStream = stream
        let activeOutput = streamOutput
        stream = nil
        streamOutput = nil
        if let activeStream {
            if let activeOutput {
                try? activeStream.removeStreamOutput(activeOutput, type: .screen)
            }
            try? await activeStream.stopCapture()
        }
        // Release idle pooled BGRA frame buffers before `finalizeImage()` allocates the output context.
        activeOutput?.drainBufferPool(close: true)
        return await worker.finalizeImage() ?? fallbackInitialImage
    }

    public func cancel() {
        // Always cancel the stitch worker even if `finishAndBuildImage()` already set `isStopped`.
        worker.cancel()
        onProgress = nil
        onError = nil
        guard !isStopped else { return }
        isStopped = true
        detachAndStopStreamAsync()
    }

    internal func startWithTestingOutput(bufferPool: ScrollBGRABufferPool = ScrollBGRABufferPool()) async -> StreamOutputHandler {
        await worker.seedInitial(cgImage: fallbackInitialImage)
        let handler = makeStreamOutputHandler(bufferPool: bufferPool)
        streamOutput = handler
        return handler
    }

    private func makeStreamOutputHandler(bufferPool: ScrollBGRABufferPool = ScrollBGRABufferPool()) -> StreamOutputHandler {
        StreamOutputHandler(
            worker: worker,
            bufferPool: bufferPool,
            onProgress: { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, !self.isStopped else { return }
                    self.emitProgress(progress)
                }
            },
            onStreamError: { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.handleStreamError(error)
                }
            }
        )
    }

    internal func handleStreamError(_ error: Error) {
        guard !isStopped, !hasStoppedStreamForLimit else { return }
        if worker.hasReachedHeightLimit {
            stopActiveStreamForHeightLimit()
            return
        }
        Self.logger.error("Scroll stream stopped with error")
        onError?(error)
    }

    private func detachAndStopStreamAsync() {
        let activeStream = stream
        let activeOutput = streamOutput
        stream = nil
        streamOutput = nil
        if let activeStream {
            if let activeOutput {
                try? activeStream.removeStreamOutput(activeOutput, type: .screen)
            }
            let streamBox = UncheckedSendableBox(activeStream)
            Task.detached {
                try? await streamBox.value.stopCapture()
            }
        }
        activeOutput?.drainBufferPool(close: true)
    }

    private func stopActiveStreamForHeightLimit() {
        guard !hasStoppedStreamForLimit else { return }
        hasStoppedStreamForLimit = true
        detachAndStopStreamAsync()
        onStopStreamForTesting?()
    }

    private func emitProgress(_ progress: ScrollCaptureProgress) {
        if progress.reachedLimit {
            stopActiveStreamForHeightLimit()
        }
        onProgress?(progress)
    }
}

// MARK: - Serial Stitch Worker

/// Serial off-main stitcher owning `ScrollImageStitcher` on `queue`, with lock-protected
/// slot reservation so `StreamOutputHandler` drops backpressured frames before copying pixels.
internal final class ScrollStitchWorker: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.lizhichaox.ccx", category: "ScrollStitchWorker")

    private struct GateState: Sendable {
        var inFlightCount = 0
        var isCancelled = false
        var reachedHeightLimit = false
        var generatesPreview: Bool
    }

    private static let previewMinInterval: TimeInterval = 1.0 / 12.0

    private let queue = DispatchQueue(label: "com.lizhichaox.ccx.scroll-stitch", qos: .userInitiated)
    private let gate: OSAllocatedUnfairLock<GateState>
    private let stitcher: ScrollImageStitcher
    private var hasReceivedStreamFrame = false
    private var consecutiveMisalignedCount = 0
    private var lastPreviewUptime: TimeInterval = 0

    var hasReachedHeightLimit: Bool {
        gate.withLock { $0.reachedHeightLimit }
    }

    init(scale: CGFloat, generatesPreview: Bool = true, maxTotalHeight: Int = 32_000) {
        self.stitcher = ScrollImageStitcher(scale: scale, maxTotalHeight: maxTotalHeight)
        self.gate = OSAllocatedUnfairLock(initialState: GateState(generatesPreview: generatesPreview))
    }

    func setGeneratesPreview(_ enabled: Bool) {
        gate.withLock { $0.generatesPreview = enabled }
    }

    func seedInitial(cgImage: CGImage) async {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                if let self, !self.cancelled(), let frame = ScrollFrameBuffer(cgImage: cgImage) {
                    self.hasReceivedStreamFrame = false
                    self.consecutiveMisalignedCount = 0
                    self.lastPreviewUptime = 0
                    self.stitcher.seed(frame)
                    let atLimit = self.stitcher.isAtHeightLimit
                    self.gate.withLock { $0.reachedHeightLimit = atLimit }
                }
                continuation.resume()
            }
        }
    }

    func currentProgress(preview: Bool) async -> ScrollCaptureProgress {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: ScrollCaptureProgress(
                        pixelWidth: 0, pixelHeight: 0, frameCount: 0, previewImage: nil, reachedLimit: false
                    ))
                    return
                }
                continuation.resume(returning: self.makeProgress(includePreview: preview))
            }
        }
    }

    /// Reserves an in-flight stitching slot before allocating/copying `CVPixelBuffer` bytes.
    func tryReserveSlot() -> Bool {
        gate.withLock { state in
            guard !state.isCancelled, !state.reachedHeightLimit, state.inFlightCount < 2 else { return false }
            state.inFlightCount += 1
            return true
        }
    }

    /// Releases a previously reserved slot if `ScrollFrameBuffer` creation failed.
    func releaseReservedSlot() {
        gate.withLock { state in
            state.inFlightCount = max(0, state.inFlightCount - 1)
        }
    }

    func enqueueReserved(_ frame: ScrollFrameBuffer, onUpdate: @escaping @Sendable (ScrollCaptureProgress) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.releaseReservedSlot() }
            guard !self.cancelled() else { return }

            if !self.hasReceivedStreamFrame {
                self.hasReceivedStreamFrame = true
                if self.stitcher.stitchedFrameCount <= 1 {
                    let previousSize = (self.stitcher.width, self.stitcher.totalStitchedHeight)
                    self.stitcher.seed(frame)
                    let atLimit = self.stitcher.isAtHeightLimit
                    self.gate.withLock { $0.reachedHeightLimit = atLimit }
                    if atLimit || (self.stitcher.width, self.stitcher.totalStitchedHeight) != previousSize {
                        let progress = self.makeProgress(includePreview: true, forcePreview: true)
                        onUpdate(progress)
                    }
                    return
                }
            }

            switch self.stitcher.appendWithResult(frame) {
            case .stitched:
                self.consecutiveMisalignedCount = 0
                if self.stitcher.isAtHeightLimit {
                    self.gate.withLock { $0.reachedHeightLimit = true }
                }
                let progress = self.makeProgress(includePreview: true, forcePreview: self.stitcher.isAtHeightLimit)
                onUpdate(progress)
            case .unchanged:
                self.consecutiveMisalignedCount = 0
            case .atHeightLimit:
                self.consecutiveMisalignedCount = 0
                self.gate.withLock { $0.reachedHeightLimit = true }
                let progress = self.makeProgress(includePreview: false, guidance: .none)
                onUpdate(progress)
            case .misaligned, .dimensionMismatch:
                self.consecutiveMisalignedCount += 1
                if self.consecutiveMisalignedCount == 3 {
                    let progress = self.makeProgress(includePreview: false, guidance: .scrollSlower)
                    onUpdate(progress)
                }
            }
        }
    }

    func finalizeImage() async -> CGImage? {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, !self.cancelled() else {
                    continuation.resume(returning: nil)
                    return
                }
                let finalImage = self.stitcher.consumeAndBuildFinalImage()
                continuation.resume(returning: finalImage)
            }
        }
    }

    func cancel() {
        gate.withLock { $0.isCancelled = true }
        queue.async { [weak self] in
            self?.stitcher.clear()
        }
    }

    private func cancelled() -> Bool {
        gate.withLock { $0.isCancelled }
    }

    private func makeProgress(
        includePreview: Bool,
        forcePreview: Bool = false,
        guidance: ScrollCaptureGuidance = .none
    ) -> ScrollCaptureProgress {
        let shouldRenderPreview: Bool
        if includePreview && gate.withLock({ $0.generatesPreview }) {
            let now = ProcessInfo.processInfo.systemUptime
            if forcePreview || lastPreviewUptime == 0 || (now - lastPreviewUptime) >= Self.previewMinInterval {
                lastPreviewUptime = now
                shouldRenderPreview = true
            } else {
                shouldRenderPreview = false
            }
        } else {
            shouldRenderPreview = false
        }
        return ScrollCaptureProgress(
            pixelWidth: stitcher.width,
            pixelHeight: stitcher.totalStitchedHeight,
            frameCount: stitcher.stitchedFrameCount,
            previewImage: shouldRenderPreview ? stitcher.buildPreviewImage() : nil,
            reachedLimit: stitcher.isAtHeightLimit,
            guidance: guidance
        )
    }
}

// MARK: - SCStream Handler

/// Bridges ScreenCaptureKit callbacks directly onto `ScrollStitchWorker` without bouncing frames through `@MainActor`.
internal final class StreamOutputHandler: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let worker: ScrollStitchWorker
    private let onProgress: @Sendable (ScrollCaptureProgress) -> Void
    private let onStreamError: @Sendable (Error) -> Void
    /// Serialized on `streamQueue`: only extract ICC/color-space metadata on the first stream frame.
    private var hasExtractedColorSpace = false
    /// Serialized on `streamQueue`: pre-copy sampled-row fingerprint filter rejecting idle/blinking-cursor
    /// frames directly on the locked `CVPixelBuffer` with zero BGRA allocation or copy.
    private let fingerprintFilter: ScrollPixelBufferFingerprintFilter

    internal var copiedFrameCountForTesting: Int { fingerprintFilter.copiedFrameCount }

    init(
        worker: ScrollStitchWorker,
        bufferPool: ScrollBGRABufferPool = ScrollBGRABufferPool(),
        onProgress: @escaping @Sendable (ScrollCaptureProgress) -> Void,
        onStreamError: @escaping @Sendable (Error) -> Void
    ) {
        self.worker = worker
        self.fingerprintFilter = ScrollPixelBufferFingerprintFilter(bufferPool: bufferPool)
        self.onProgress = onProgress
        self.onStreamError = onStreamError
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete
        else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        processPixelBuffer(pixelBuffer)
    }

    internal func processPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        guard worker.tryReserveSlot() else { return }
        switch fingerprintFilter.copyFrameIfChanged(
            pixelBuffer: pixelBuffer,
            extractColorSpace: !hasExtractedColorSpace
        ) {
        case let .copied(frame):
            hasExtractedColorSpace = true
            worker.enqueueReserved(frame, onUpdate: onProgress)
        case .unchanged, .invalid:
            worker.releaseReservedSlot()
        }
    }

    func drainBufferPool(close: Bool = true) {
        fingerprintFilter.drainBufferPool(close: close)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        onStreamError(error)
    }

    internal func simulateStreamErrorForTesting(_ error: any Error) {
        onStreamError(error)
    }
}

// MARK: - Accessibility Auto-Scroll Driver

/// Synthesizes discrete wheel-line scroll events over the capture region while avoiding
/// floating HUD chrome, and stops automatically once pixel height stalls or the user takes over.
@MainActor
public final class AutoScrollDriver {
    private struct LoopTaskHandle: Sendable {
        let id: UUID
        let task: Task<Void, Never>
    }

    public var onStateChanged: ((Bool) -> Void)?
    public var onReachedBottom: (() -> Void)?
    public var onAccessibilityRequired: (() -> Void)?

    public private(set) var isRunning = false

    private let trustChecker: @Sendable () -> Bool
    private let pointerLocationProvider: @MainActor () -> CGPoint
    private let pointerWarper: @MainActor (CGPoint) -> Void
    private let scrollPoster: @MainActor (CGPoint, Int32) -> Void
    private let startDelay: TimeInterval
    private let tickInterval: TimeInterval

    private let loopTaskLock = OSAllocatedUnfairLock<LoopTaskHandle?>(initialState: nil)
    private var captureScreenRect: CGRect = .zero
    private var targetAppKitPoint: CGPoint = .zero
    private var targetQuartzPoint: CGPoint = .zero
    private var lastObservedHeight = 0
    private var stalledTicks = 0
    private var graceTicksRemaining = 0

    private static let initialGraceTicks = 2
    private static let maxStalledTicks = 12
    private static let pointerTakeoverThreshold: CGFloat = 40

    internal var activeLoopTaskForTesting: Task<Void, Never>? {
        loopTaskLock.withLock { $0?.task }
    }

    internal var isAccessibilityTrusted: Bool {
        trustChecker()
    }

    public init(
        trustChecker: (@Sendable () -> Bool)? = nil,
        pointerLocationProvider: (@MainActor () -> CGPoint)? = nil,
        pointerWarper: (@MainActor (CGPoint) -> Void)? = nil,
        scrollPoster: (@MainActor (CGPoint, Int32) -> Void)? = nil,
        startDelay: TimeInterval = 0.12,
        tickInterval: TimeInterval = 0.18
    ) {
        self.trustChecker = trustChecker ?? { AXIsProcessTrusted() }
        self.pointerLocationProvider = pointerLocationProvider ?? { NSEvent.mouseLocation }
        self.pointerWarper = pointerWarper ?? { Self.defaultWarpPointer(to: $0) }
        self.scrollPoster = scrollPoster ?? { Self.defaultPostScroll(at: $0, lines: $1) }
        self.startDelay = startDelay
        self.tickInterval = tickInterval
    }

    deinit {
        let task = loopTaskLock.withLock { handle -> Task<Void, Never>? in
            let current = handle?.task
            handle = nil
            return current
        }
        task?.cancel()
    }

    public static func scrollTargetPoint(in captureScreenRect: CGRect, avoiding hudFrame: CGRect? = nil) -> CGPoint {
        guard isFinitePositiveRect(captureScreenRect) else { return .zero }
        let rect = captureScreenRect.standardized
        let center = CGPoint(x: rect.midX, y: rect.midY)
        guard let hudFrame, isFinitePositiveRect(hudFrame) else {
            return center
        }

        let paddedHUD = hudFrame.standardized.insetBy(dx: -10, dy: -10)
        guard paddedHUD.contains(center) else {
            return center
        }

        let aboveBand = rect.maxY - paddedHUD.maxY
        let belowBand = paddedHUD.minY - rect.minY
        if aboveBand >= 24 || belowBand >= 24 {
            if aboveBand >= belowBand {
                return CGPoint(x: rect.midX, y: paddedHUD.maxY + aboveBand * 0.5)
            }
            return CGPoint(x: rect.midX, y: rect.minY + belowBand * 0.5)
        }

        let leftBand = paddedHUD.minX - rect.minX
        let rightBand = rect.maxX - paddedHUD.maxX
        if leftBand >= 24 || rightBand >= 24 {
            if leftBand >= rightBand {
                return CGPoint(x: rect.minX + leftBand * 0.5, y: rect.midY)
            }
            return CGPoint(x: paddedHUD.maxX + rightBand * 0.5, y: rect.midY)
        }

        return center
    }

    public static func scrollStepLines(for captureHeight: CGFloat) -> Int32 {
        guard captureHeight.isFinite, captureHeight > 0 else { return 2 }
        let clamped = min(max((captureHeight / 180).rounded(), 2), 5)
        return Int32(clamped)
    }

    private static func isFinitePositiveRect(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite
            && rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
            && rect.size.width != 0 && rect.size.height != 0
    }

    public func start(
        captureScreenRect: CGRect,
        primaryScreenHeight: CGFloat,
        currentPixelHeight: Int,
        avoiding hudFrame: CGRect? = nil
    ) {
        guard !isRunning else { return }
        guard Self.isFinitePositiveRect(captureScreenRect), primaryScreenHeight.isFinite else { return }
        guard trustChecker() else {
            onAccessibilityRequired?()
            return
        }

        let rect = captureScreenRect.standardized
        self.captureScreenRect = rect
        self.lastObservedHeight = currentPixelHeight
        self.stalledTicks = 0
        self.graceTicksRemaining = Self.initialGraceTicks
        self.targetAppKitPoint = Self.scrollTargetPoint(in: rect, avoiding: hudFrame)
        self.targetQuartzPoint = CoordinateConverter.appKitToQuartz(
            targetAppKitPoint,
            primaryScreenHeight: primaryScreenHeight
        )

        isRunning = true
        onStateChanged?(true)

        let stepLines = Self.scrollStepLines(for: rect.height)
        let clampedDelay = startDelay.isFinite ? min(max(startDelay, 0), 60) : 0
        let clampedTick = tickInterval.isFinite ? min(max(tickInterval, 0.001), 60) : 0.18
        let delayNanoseconds = UInt64((clampedDelay * 1_000_000_000).rounded())
        let intervalNanoseconds = UInt64((clampedTick * 1_000_000_000).rounded())

        if clampedDelay <= 0 {
            pointerWarper(targetQuartzPoint)
        }

        // Keep `self` weak across every `Task.sleep` suspension so dropping the driver while
        // sleeping allows immediate deallocation and loop cancellation in `deinit`.
        let runID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                self?.clearLoopTask(matching: runID)
            }
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
                guard !Task.isCancelled else { return }
                let shouldContinue = { () -> Bool in
                    guard let driver = self, driver.isRunning else { return false }
                    driver.pointerWarper(driver.targetQuartzPoint)
                    return true
                }()
                guard shouldContinue else { return }
            }

            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
                guard !Task.isCancelled else { break }
                let shouldContinue = { () -> Bool in
                    guard let driver = self, driver.isRunning else { return false }
                    driver.tick(stepLines: stepLines)
                    return driver.isRunning
                }()
                if !shouldContinue { break }
            }
        }

        let previousTask = loopTaskLock.withLock { handle -> Task<Void, Never>? in
            let existing = handle?.task
            handle = LoopTaskHandle(id: runID, task: task)
            return existing
        }
        previousTask?.cancel()
    }

    public func notifyHeightAdvanced(_ newHeight: Int) {
        if newHeight > lastObservedHeight {
            lastObservedHeight = newHeight
            stalledTicks = 0
        }
    }

    public func stop() {
        let wasRunning = isRunning
        let existingTask = loopTaskLock.withLock { handle -> Task<Void, Never>? in
            let current = handle?.task
            handle = nil
            return current
        }
        existingTask?.cancel()
        isRunning = false
        if wasRunning {
            onStateChanged?(false)
        }
    }

    private func clearLoopTask(matching runID: UUID) {
        loopTaskLock.withLock { handle in
            if handle?.id == runID {
                handle = nil
            }
        }
    }

    private func tick(stepLines: Int32) {
        guard isRunning else { return }

        let inGracePeriod = graceTicksRemaining > 0
        let currentPointer = pointerLocationProvider()
        let pointerDistance = hypot(
            currentPointer.x - targetAppKitPoint.x,
            currentPointer.y - targetAppKitPoint.y
        )
        let pointerDisplaced = !captureScreenRect.contains(currentPointer)
            || pointerDistance > Self.pointerTakeoverThreshold

        if inGracePeriod {
            graceTicksRemaining -= 1
            if pointerDisplaced {
                // Re-assert pointer position while click release and warp suppression settle.
                pointerWarper(targetQuartzPoint)
            }
        } else if pointerDisplaced {
            stop()
            return
        }

        scrollPoster(targetQuartzPoint, stepLines)

        if !inGracePeriod {
            stalledTicks += 1
            if stalledTicks >= Self.maxStalledTicks {
                stop()
                onReachedBottom?()
            }
        }
    }

    private static func defaultWarpPointer(to quartzPoint: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        CGWarpMouseCursorPosition(quartzPoint)
        if let moved = CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: quartzPoint,
            mouseButton: .left
        ) {
            moved.post(tap: .cgSessionEventTap)
        }
    }

    private static func defaultPostScroll(at quartzPoint: CGPoint, lines: Int32) {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0
        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .line,
            wheelCount: 1,
            wheel1: -lines,
            wheel2: 0,
            wheel3: 0
        ) else { return }
        event.location = quartzPoint
        event.post(tap: .cgSessionEventTap)
    }
}
