import AVFoundation
import CCXCore
import CoreMedia
import CoreVideo
import Foundation
import os
import OSLog

public enum RecordingError: LocalizedError, Sendable {
    case unsupportedFormat
    case writerInitializationFailed(String)
    case writerStartFailed(String)
    case encoderInitializationFailed
    case encoderFinalizeFailed
    case noFramesCaptured

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat:
            CCXL10n.text("Unsupported recording format.", zh: "不支持的录屏格式。")
        case .writerInitializationFailed(let reason):
            CCXL10n.text("Could not initialize video writer: \(reason)", zh: "无法初始化视频写入器：\(reason)")
        case .writerStartFailed(let reason):
            CCXL10n.text("Could not start writing recording: \(reason)", zh: "无法开始写入录屏：\(reason)")
        case .encoderInitializationFailed:
            CCXL10n.text("Could not initialize GIF encoder.", zh: "无法初始化 GIF 编码器。")
        case .encoderFinalizeFailed:
            CCXL10n.text("Could not finalize GIF file.", zh: "无法生成 GIF 文件。")
        case .noFramesCaptured:
            CCXL10n.text("No video frames were captured.", zh: "未捕获到视频画面。")
        }
    }
}

/// Hardware-accelerated MP4 (H.264) and MOV (HEVC) writer with an optional mixed 48 kHz stereo AAC track.
///
/// Video and audio inputs are processed on dedicated serial queues (`videoQueue` and `audioQueue`)
/// so 60 fps VideoToolbox appends never contend with audio resampling or mixing, while a lightweight
/// `OSAllocatedUnfairLock` synchronizes shared `RecordingTimeline` and session-start state.
public final class VideoRecordingWriter: @unchecked Sendable {
    static let logger = Logger(subsystem: "com.lizhichaox.ccx", category: "VideoRecordingWriter")
    private static let maxH264Dimension = 4_096
    private static let maxVideoDimension = 8_192
    private static let maxFPS = 240
    static let maxPendingVideoFrames = 3
    private static let maxPendingAudioBuffers = 32
    static let micLevelThrottleInterval: TimeInterval = 0.06

    private struct PendingVideoFrame: Sendable {
        let pixelBuffer: UncheckedSendableBox<CVPixelBuffer>
        let pts: CMTime
        let epoch: UInt64
    }

    struct PendingAudioSample: Sendable {
        let sampleBuffer: UncheckedSendableBox<CMSampleBuffer>
        let source: RecordingAudioSource
        let epoch: UInt64
    }

    enum PendingAudioItem: Sendable {
        case sample(PendingAudioSample)
        case reset
    }

    private struct VideoGateState: Sendable {
        var items: [PendingVideoFrame] = []
        var hasPoppedFirstVideo = false
        var isDrainScheduled = false
        var isPaused = false
        var isAcceptingInput = true
        var isCancelled = false
        var pauseEpoch: UInt64 = 0
        var droppedVideoFrames = 0
        var onError: (@Sendable (Error) -> Void)?
        var didReportError = false
    }

    struct AudioGateState: Sendable {
        var items: [PendingAudioItem] = []
        var pendingSampleCount = 0
        var isDrainScheduled = false
        var isPaused = false
        var isAcceptingInput = true
        var isCancelled = false
        var pauseEpoch: UInt64 = 0
        var droppedAudioBuffers = 0
        var onMicrophoneLevel: (@Sendable (Float) -> Void)?
        var lastMicLevelTimestamp: TimeInterval = -.infinity
    }

    struct TimelineState: Sendable {
        var timeline = RecordingTimeline()
        var sessionStarted = false
        var pauseEpoch: UInt64 = 0
    }

    private let videoQueue = DispatchQueue(label: "com.lizhichaox.ccx.video-writer.video", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "com.lizhichaox.ccx.video-writer.audio", qos: .userInitiated)
    private let videoGate: OSAllocatedUnfairLock<VideoGateState>
    let audioGate = OSAllocatedUnfairLock<AudioGateState>(initialState: AudioGateState())
    let timelineLock = OSAllocatedUnfairLock<TimelineState>(initialState: TimelineState())

    private let outputURL: URL
    private let tempDirectoryURL: URL
    let expectsSystemAudio: Bool
    let expectsMicrophone: Bool
    private var hasAudioTrack: Bool { expectsSystemAudio || expectsMicrophone }

    let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let pixelAdaptor: AVAssetWriterInputPixelBufferAdaptor
    let audioInput: AVAssetWriterInput?

    // Exclusively owned by `videoQueue`.
    private var videoDrainScratch: [PendingVideoFrame] = []
    private var isFinished = false
    private var isFinalizing = false
    private let nominalFrameDuration: TimeInterval
    private var finishedSummary: (duration: TimeInterval, frameCount: Int)?
    private var finishedError: Error?
    private var pendingFinishContinuations: [CheckedContinuation<(duration: TimeInterval, frameCount: Int), Error>] = []
    private var frameCount = 0

    // Exclusively owned by `audioQueue`.
    var audioDrainScratch: [PendingAudioItem] = []
    let systemNormalizer = AudioSampleNormalizer()
    let micNormalizer = AudioSampleNormalizer()
    var singleSourceAudioScratch: [Float] = []
    var mixer = DualAudioMixer()
    var lastAppendedAudioPTS: CMTime?
    var isAudioStopped = false

    public var onError: (@Sendable (Error) -> Void)? {
        get { videoGate.withLock { $0.onError } }
        set { videoGate.withLock { $0.onError = newValue } }
    }

    public var onMicrophoneLevel: (@Sendable (Float) -> Void)? {
        get { audioGate.withLock { $0.onMicrophoneLevel } }
        set { audioGate.withLock { $0.onMicrophoneLevel = newValue } }
    }

    var droppedVideoFrameCountForTesting: Int {
        videoGate.withLock { $0.droppedVideoFrames }
    }

    var tempDirectoryURLForTesting: URL { tempDirectoryURL }
    var writerTemporaryDirectoryForTesting: URL? { writer.directoryForTemporaryFiles }

    public init(
        outputURL: URL,
        format: RecordingFormat,
        pixelSize: CGSize,
        fps: Int? = nil,
        capturesSystemAudio: Bool,
        capturesMicrophone: Bool,
        onError: (@Sendable (Error) -> Void)? = nil
    ) throws {
        guard let fileType = format.avFileType, let codec = format.videoCodec else {
            throw RecordingError.unsupportedFormat
        }
        guard pixelSize.width.isFinite, pixelSize.height.isFinite,
              pixelSize.width > 0, pixelSize.height > 0
        else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Invalid video dimensions.", zh: "视频尺寸无效。")
            )
        }

        self.outputURL = outputURL
        self.expectsSystemAudio = capturesSystemAudio
        self.expectsMicrophone = capturesMicrophone
        self.videoGate = OSAllocatedUnfairLock(initialState: VideoGateState(onError: onError))

        let maxDim = Double(codec == .h264 ? Self.maxH264Dimension : Self.maxVideoDimension)
        var scaledW = max(2.0, pixelSize.width.rounded())
        var scaledH = max(2.0, pixelSize.height.rounded())
        let largest = max(scaledW, scaledH)
        if largest > maxDim {
            let ratio = maxDim / largest
            scaledW = max(2.0, (scaledW * ratio).rounded())
            scaledH = max(2.0, (scaledH * ratio).rounded())
        }
        let rawW = Int(min(scaledW, maxDim))
        let rawH = Int(min(scaledH, maxDim))
        let width = max(2, rawW - rawW % 2)
        let height = max(2, rawH - rawH % 2)

        try RecordingFileSecurity.validateOutputURLForWriting(outputURL)
        let sessionTempDir = try RecordingFileSecurity.createPrivateTempSubdirectory(for: outputURL)
        var initSucceeded = false
        defer {
            if !initSucceeded {
                RecordingFileSecurity.removePrivateSubdirectoryIfPresent(at: sessionTempDir)
            }
        }
        self.tempDirectoryURL = sessionTempDir

        do {
            self.writer = try AVAssetWriter(outputURL: outputURL, fileType: fileType)
        } catch {
            throw RecordingError.writerInitializationFailed(error.localizedDescription)
        }
        writer.directoryForTemporaryFiles = sessionTempDir
        writer.shouldOptimizeForNetworkUse = (format == .mp4)

        let effectiveFPS = min(max(1, fps ?? format.targetFPS), Self.maxFPS)
        nominalFrameDuration = 1 / Double(effectiveFPS)
        let pixelCount = Double(width) * Double(height)
        let fpsScale = 0.45 + 0.55 * min(1.0, max(0.25, Double(effectiveFPS) / 60.0))
        let baseBitRate = Int(min(100_000_000.0, pixelCount * 9.0 * fpsScale))
        let targetBitRate = max(2_000_000, min(35_000_000, baseBitRate))
        // Disable B-frame reordering for real-time capture: lowers encoder latency and prevents
        // VFR/pause-gap timestamp reordering failures across hardware encoders.
        var compressionProperties: [String: Any] = [
            AVVideoAverageBitRateKey: format == .mov ? Int(Double(targetBitRate) * 0.78) : targetBitRate,
            AVVideoExpectedSourceFrameRateKey: effectiveFPS,
            AVVideoMaxKeyFrameIntervalKey: effectiveFPS * 2,
            AVVideoAllowFrameReorderingKey: false,
        ]
        if codec == .h264 {
            compressionProperties[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        let colorProperties: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colorProperties,
            AVVideoCompressionPropertiesKey: compressionProperties,
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(vInput) else {
            throw RecordingError.writerInitializationFailed(
                CCXL10n.text("Cannot add video input for requested dimensions.", zh: "当前尺寸无法添加视频轨道。")
            )
        }
        self.videoInput = vInput
        self.pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: nil
        )
        writer.add(vInput)

        if capturesSystemAudio || capturesMicrophone {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: Int(AudioSampleNormalizer.sampleRate),
                AVNumberOfChannelsKey: Int(AudioSampleNormalizer.channelCount),
                AVEncoderBitRateKey: 192_000,
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(aInput) else {
                throw RecordingError.writerInitializationFailed(
                    CCXL10n.text("Cannot add audio input to video writer.", zh: "无法添加音频轨道。")
                )
            }
            writer.add(aInput)
            self.audioInput = aInput
        } else {
            self.audioInput = nil
        }
        initSucceeded = true
    }

    deinit {
        if finishedSummary == nil {
            if writer.status == .writing {
                writer.cancelWriting()
            }
            RecordingFileSecurity.removeRegularFileIfPresent(at: outputURL)
        }
        RecordingFileSecurity.removePrivateSubdirectoryIfPresent(at: tempDirectoryURL)
    }

    public func start() throws {
        try videoQueue.sync {
            guard !isFinished, writer.status == .unknown else {
                throw RecordingError.writerStartFailed(
                    CCXL10n.text("Recording session has already started.", zh: "录制会话已开始。")
                )
            }
            guard writer.startWriting() else {
                let reason = writer.error?.localizedDescription
                    ?? CCXL10n.text("The video encoder could not start.", zh: "视频编码器无法启动。")
                RecordingFileSecurity.removeRegularFileIfPresent(at: outputURL)
                RecordingFileSecurity.removePrivateSubdirectoryIfPresent(at: tempDirectoryURL)
                throw RecordingError.writerStartFailed(reason)
            }
            RecordingFileSecurity.restrictFilePermissions(at: outputURL)
        }
    }

    public func appendVideo(pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard pts.isNumeric,
              CVPixelBufferGetWidth(pixelBuffer) > 0,
              CVPixelBufferGetHeight(pixelBuffer) > 0
        else {
            return
        }
        let boxed = UncheckedSendableBox(pixelBuffer)
        let shouldSchedule: Bool = videoGate.withLock { state in
            guard state.isAcceptingInput, !state.isPaused, !state.isCancelled else { return false }
            if state.items.count >= Self.maxPendingVideoFrames {
                let evictIdx = (!state.hasPoppedFirstVideo && state.items.count >= 2) ? 1 : 0
                state.items.remove(at: evictIdx)
                state.droppedVideoFrames += 1
            }
            state.items.append(PendingVideoFrame(pixelBuffer: boxed, pts: pts, epoch: state.pauseEpoch))
            if state.isDrainScheduled { return false }
            state.isDrainScheduled = true
            return true
        }
        if shouldSchedule {
            videoQueue.async { [weak self] in self?.drainPendingVideo() }
        }
    }

    public func appendAudio(sampleBuffer: CMSampleBuffer, source: RecordingAudioSource) {
        guard hasAudioTrack else { return }
        let boxed = UncheckedSendableBox(sampleBuffer)
        let shouldSchedule: Bool = audioGate.withLock { state in
            guard state.isAcceptingInput, !state.isPaused, !state.isCancelled else { return false }
            if state.pendingSampleCount >= Self.maxPendingAudioBuffers {
                if let evictIdx = state.items.firstIndex(where: {
                    if case .sample = $0 { return true }
                    return false
                }) {
                    state.items.remove(at: evictIdx)
                    state.pendingSampleCount -= 1
                    state.droppedAudioBuffers += 1
                }
            }
            state.items.append(.sample(PendingAudioSample(sampleBuffer: boxed, source: source, epoch: state.pauseEpoch)))
            state.pendingSampleCount += 1
            if state.isDrainScheduled { return false }
            state.isDrainScheduled = true
            return true
        }
        if shouldSchedule {
            audioQueue.async { [weak self] in self?.drainPendingAudio() }
        }
    }

    public func pause() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let isCancelled = videoGate.withLock { $0.isCancelled }
        guard !isCancelled else { return }

        let nextEpoch: UInt64 = timelineLock.withLock { state in
            state.pauseEpoch &+= 1
            state.timeline.pause(at: now)
            return state.pauseEpoch
        }

        videoGate.withLock { state in
            guard !state.isCancelled else { return }
            state.isPaused = true
            state.pauseEpoch = nextEpoch
            state.items.removeAll(keepingCapacity: true)
        }

        let audioResult: (shouldSchedule: Bool, micCallback: (@Sendable (Float) -> Void)?) = audioGate.withLock { state in
            guard !state.isCancelled else { return (false, nil) }
            state.isPaused = true
            state.pauseEpoch = nextEpoch
            state.items.removeAll(keepingCapacity: true)
            state.pendingSampleCount = 0
            let callback = state.onMicrophoneLevel
            guard hasAudioTrack else { return (false, callback) }
            state.items.append(.reset)
            if state.isDrainScheduled { return (false, callback) }
            state.isDrainScheduled = true
            return (true, callback)
        }
        audioResult.micCallback?(0)
        if audioResult.shouldSchedule {
            audioQueue.async { [weak self] in self?.drainPendingAudio() }
        }
    }

    public func resume() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let isCancelled = videoGate.withLock { $0.isCancelled }
        guard !isCancelled else { return }

        timelineLock.withLock { state in
            state.timeline.resume(at: now)
        }
        videoGate.withLock { state in
            guard !state.isCancelled else { return }
            state.isPaused = false
        }
        audioGate.withLock { state in
            guard !state.isCancelled else { return }
            state.isPaused = false
        }
    }

    public func finish() async throws -> (duration: TimeInterval, frameCount: Int) {
        let finishWallTime = CMClockGetTime(CMClockGetHostTimeClock())
        videoGate.withLock { $0.isAcceptingInput = false }
        audioGate.withLock { $0.isAcceptingInput = false }

        return try await withCheckedThrowingContinuation { continuation in
            videoQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: RecordingError.noFramesCaptured)
                    return
                }
                if let summary = self.finishedSummary {
                    continuation.resume(returning: summary)
                    return
                }
                if let error = self.finishedError {
                    continuation.resume(throwing: error)
                    return
                }
                if self.isFinalizing {
                    self.pendingFinishContinuations.append(continuation)
                    return
                }
                if self.isFinished {
                    continuation.resume(throwing: RecordingError.noFramesCaptured)
                    return
                }
                if self.videoGate.withLock({ $0.isCancelled }) {
                    self.isFinished = true
                    self.pendingFinishContinuations.append(continuation)
                    self.abortWriterAndRemoveArtifacts()
                    self.completeFinish(with: .failure(CancellationError()))
                    return
                }

                self.drainPendingVideo()
                if self.videoGate.withLock({ $0.isCancelled }) {
                    self.isFinished = true
                    self.pendingFinishContinuations.append(continuation)
                    self.abortWriterAndRemoveArtifacts()
                    self.completeFinish(with: .failure(CancellationError()))
                    return
                }

                self.isFinished = true
                self.isFinalizing = true
                self.pendingFinishContinuations.append(continuation)

                if self.hasAudioTrack {
                    self.audioQueue.async {
                        self.finishAudioOnAudioQueue()
                        self.videoQueue.async {
                            self.finalizeWriterOnVideoQueue(finishWallTime: finishWallTime)
                        }
                    }
                } else {
                    self.finalizeWriterOnVideoQueue(finishWallTime: finishWallTime)
                }
            }
        }
    }

    public func cancel() {
        markCancelledOnGates()
        if hasAudioTrack {
            audioQueue.async {
                self.stopAudioOnAudioQueue()
                self.videoQueue.async {
                    self.performCancelOnVideoQueue()
                }
            }
        } else {
            videoQueue.async {
                self.performCancelOnVideoQueue()
            }
        }
    }

    /// Synchronously cancels writing and removes the partial file and temp subdir before reusing `outputURL`.
    func cancelAndWait() {
        markCancelledOnGates()
        if hasAudioTrack {
            audioQueue.sync { stopAudioOnAudioQueue() }
        }
        videoQueue.sync { performCancelOnVideoQueue() }
    }

    private func markCancelledOnGates() {
        videoGate.withLock { state in
            state.isAcceptingInput = false
            state.isCancelled = true
            state.items.removeAll()
        }
        audioGate.withLock { state in
            state.isAcceptingInput = false
            state.isCancelled = true
            state.items.removeAll()
            state.pendingSampleCount = 0
        }
    }

    // MARK: - Video Queue Finalization & Teardown

    private func finalizeWriterOnVideoQueue(finishWallTime: CMTime) {
        guard finishedSummary == nil, finishedError == nil else { return }
        if videoGate.withLock({ $0.isCancelled }) {
            abortWriterAndRemoveArtifacts()
            completeFinish(with: .failure(CancellationError()))
            return
        }

        let (sessionStarted, mediaEnd, capturedDuration) = timelineLock.withLock { state in
            let mediaEnd = state.timeline.recordedDurationSeconds
            state.timeline.finish(at: finishWallTime)
            return (state.sessionStarted, mediaEnd, state.timeline.recordedDurationSeconds)
        }

        guard sessionStarted, frameCount > 0, writer.status != .failed else {
            let failure: Error = writer.error ?? RecordingError.noFramesCaptured
            abortWriterAndRemoveArtifacts()
            completeFinish(with: .failure(failure))
            return
        }

        let capturedFrames = frameCount
        // ScreenCaptureKit can stop delivering complete frames when the screen is static.
        // Extend sparse tails only. Let AVAssetWriter infer the last sample's duration otherwise.
        if capturedDuration > mediaEnd + nominalFrameDuration {
            writer.endSession(atSourceTime: CMTime(seconds: capturedDuration, preferredTimescale: 60_000))
        }
        videoInput.markAsFinished()

        let writerRef = UncheckedSendableBox(writer)
        writer.finishWriting {
            let status = writerRef.value.status
            let writerError = writerRef.value.error
            self.videoQueue.async {
                RecordingFileSecurity.removePrivateSubdirectoryIfPresent(at: self.tempDirectoryURL)
                if self.finishedSummary != nil || self.finishedError != nil {
                    if self.videoGate.withLock({ $0.isCancelled }) {
                        RecordingFileSecurity.removeRegularFileIfPresent(at: self.outputURL)
                    }
                    return
                }
                if self.videoGate.withLock({ $0.isCancelled }) {
                    RecordingFileSecurity.removeRegularFileIfPresent(at: self.outputURL)
                    self.completeFinish(with: .failure(CancellationError()))
                    return
                }
                if status == .completed {
                    RecordingFileSecurity.restrictFilePermissions(at: self.outputURL)
                    self.completeFinish(with: .success((capturedDuration, capturedFrames)))
                } else {
                    RecordingFileSecurity.removeRegularFileIfPresent(at: self.outputURL)
                    let error = writerError
                        ?? RecordingError.writerStartFailed(
                            CCXL10n.text("Failed to finalize video recording.", zh: "无法完成视频封装。")
                        )
                    self.completeFinish(with: .failure(error))
                }
            }
        }
    }

    private func performCancelOnVideoQueue() {
        if isFinalizing {
            abortWriterAndRemoveArtifacts()
            completeFinish(with: .failure(CancellationError()))
            return
        }
        guard !isFinished else { return }
        isFinished = true
        finishedError = CancellationError()
        abortWriterAndRemoveArtifacts()
    }

    private func abortWriterAndRemoveArtifacts() {
        if writer.status == .writing || writer.status == .unknown {
            writer.cancelWriting()
        }
        RecordingFileSecurity.removeRegularFileIfPresent(at: outputURL)
        RecordingFileSecurity.removePrivateSubdirectoryIfPresent(at: tempDirectoryURL)
    }

    private func completeFinish(with result: Result<(duration: TimeInterval, frameCount: Int), Error>) {
        isFinalizing = false
        switch result {
        case .success(let summary):
            finishedSummary = summary
        case .failure(let error):
            finishedError = error
        }
        let continuations = pendingFinishContinuations
        pendingFinishContinuations.removeAll()
        for continuation in continuations {
            continuation.resume(with: result)
        }
    }

    // MARK: - Video Queue Processing

    private func drainPendingVideo() {
        while true {
            videoDrainScratch.removeAll(keepingCapacity: true)
            videoGate.withLock { state in
                if state.isCancelled {
                    state.items.removeAll()
                    state.isDrainScheduled = false
                    return
                }
                swap(&videoDrainScratch, &state.items)
                if !videoDrainScratch.isEmpty {
                    state.hasPoppedFirstVideo = true
                } else {
                    state.isDrainScheduled = false
                }
            }
            if videoDrainScratch.isEmpty || isFinished {
                videoDrainScratch.removeAll(keepingCapacity: false)
                break
            }
            for frame in videoDrainScratch {
                if isFinished || videoGate.withLock({ $0.isCancelled }) {
                    break
                }
                processVideo(frame)
            }
            // Drop CVPixelBuffer references immediately while preserving backing capacity.
            videoDrainScratch.removeAll(keepingCapacity: true)
        }
    }

    private func processVideo(_ frame: PendingVideoFrame) {
        guard !isFinished else { return }
        if writer.status == .failed {
            reportWriterFailureIfNeeded()
            return
        }
        guard writer.status == .writing else { return }
        guard videoInput.isReadyForMoreMediaData else {
            videoGate.withLock { $0.droppedVideoFrames += 1 }
            return
        }

        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let decision: (adjustedPTS: CMTime, needsStartSession: Bool)? = timelineLock.withLock { state in
            guard frame.epoch == state.pauseEpoch else { return nil }
            guard let adjusted = state.timeline.acceptVideoPTS(frame.pts, wallTime: now) else { return nil }
            return (adjusted, !state.sessionStarted)
        }
        guard let decision else { return }

        if decision.needsStartSession {
            writer.startSession(atSourceTime: decision.adjustedPTS)
            timelineLock.withLock { $0.sessionStarted = true }
        }
        if pixelAdaptor.append(frame.pixelBuffer.value, withPresentationTime: decision.adjustedPTS) {
            frameCount += 1
        } else {
            reportWriterFailureIfNeeded()
            if writer.status != .failed {
                Self.logger.warning(
                    "Failed to append video frame at pts=\(decision.adjustedPTS.seconds) (status=\(self.writer.status.rawValue))"
                )
            }
        }
    }

    func reportWriterFailureIfNeeded() {
        guard writer.status == .failed else { return }
        let error = writer.error ?? RecordingError.writerStartFailed(
            CCXL10n.text("Video writer failed unexpectedly.", zh: "视频写入意外失败。")
        )
        let callback: (@Sendable (Error) -> Void)? = videoGate.withLock { state in
            guard !state.didReportError else { return nil }
            state.didReportError = true
            state.isAcceptingInput = false
            state.items.removeAll()
            return state.onError
        }
        if let callback {
            audioGate.withLock { state in
                state.isAcceptingInput = false
                state.items.removeAll()
                state.pendingSampleCount = 0
            }
            Self.logger.error("AVAssetWriter failed mid-recording: \(error.localizedDescription)")
            callback(error)
        }
    }
}
