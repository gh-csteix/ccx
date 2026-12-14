import AVFoundation
import CoreMedia
import Foundation
import OSLog

extension VideoRecordingWriter {
    // MARK: - Dedicated Audio Queue Processing

    func drainPendingAudio() {
        while true {
            audioDrainScratch.removeAll(keepingCapacity: true)
            audioGate.withLock { state in
                if state.isCancelled {
                    state.items.removeAll()
                    state.pendingSampleCount = 0
                    state.isDrainScheduled = false
                    return
                }
                swap(&audioDrainScratch, &state.items)
                state.pendingSampleCount = 0
                if audioDrainScratch.isEmpty {
                    state.isDrainScheduled = false
                }
            }
            if audioDrainScratch.isEmpty || isAudioStopped {
                audioDrainScratch.removeAll(keepingCapacity: false)
                break
            }
            for item in audioDrainScratch {
                if isAudioStopped || audioGate.withLock({ $0.isCancelled }) {
                    break
                }
                switch item {
                case .reset:
                    mixer.reset()
                    systemNormalizer.reset()
                    micNormalizer.reset()
                case .sample(let sample):
                    processAudio(sample)
                }
            }
            // Drop CMSampleBuffer references immediately while preserving backing capacity.
            audioDrainScratch.removeAll(keepingCapacity: true)
        }
    }

    func finishAudioOnAudioQueue() {
        guard !isAudioStopped else { return }
        if !audioGate.withLock({ $0.isCancelled }) {
            drainPendingAudio()
            let sessionStarted = timelineLock.withLock { $0.sessionStarted }
            if sessionStarted && expectsSystemAudio && expectsMicrophone {
                if let tail = mixer.flushSlice() {
                    appendMixedPCM(tail.samples, pts: tail.pts)
                }
            }
            if writer.status == .writing {
                audioInput?.markAsFinished()
            }
        }
        stopAudioOnAudioQueue()
    }

    func stopAudioOnAudioQueue() {
        isAudioStopped = true
        audioDrainScratch.removeAll(keepingCapacity: false)
        mixer.reset()
        systemNormalizer.reset()
        micNormalizer.reset()
        singleSourceAudioScratch.removeAll(keepingCapacity: false)
    }

    private func processAudio(_ sample: PendingAudioSample) {
        guard !isAudioStopped, let audioInput else { return }
        if writer.status == .failed {
            reportWriterFailureIfNeeded()
            return
        }
        guard writer.status == .writing else { return }

        let isDualSource = expectsSystemAudio && expectsMicrophone
        if !isDualSource && !audioInput.isReadyForMoreMediaData {
            return
        }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sample.sampleBuffer.value)
        let adjustedPTS: CMTime? = timelineLock.withLock { state in
            guard state.sessionStarted, sample.epoch == state.pauseEpoch else { return nil }
            return state.timeline.acceptAudioPTS(rawPTS, source: sample.source)
        }
        guard let adjustedPTS else { return }

        // Only run vDSP_rmsqv on microphone buffers when the 60 ms monotonic throttle window is open.
        let micLevelCallback: (@Sendable (Float) -> Void)?
        if sample.source == .microphone {
            let now = ProcessInfo.processInfo.systemUptime
            micLevelCallback = audioGate.withLock { state in
                guard let callback = state.onMicrophoneLevel,
                      now - state.lastMicLevelTimestamp >= Self.micLevelThrottleInterval
                else {
                    return nil
                }
                state.lastMicLevelTimestamp = now
                return callback
            }
        } else {
            micLevelCallback = nil
        }

        let activeNormalizer = (sample.source == .system) ? systemNormalizer : micNormalizer
        let samples = activeNormalizer.normalizeSlice(
            sample.sampleBuffer.value,
            computeLevel: micLevelCallback != nil
        )
        if let micLevelCallback {
            micLevelCallback(samples.isEmpty ? 0 : micNormalizer.lastNormalizedRMSLevel)
        }

        guard !samples.isEmpty else { return }

        if isDualSource {
            let emitted: (samples: ArraySlice<Float>, pts: CMTime)? = switch sample.source {
            case .system:
                mixer.pushSystemSlice(samples, pts: adjustedPTS)
            case .microphone:
                mixer.pushMicrophoneSlice(samples, pts: adjustedPTS)
            }
            if let chunk = emitted {
                appendMixedPCM(chunk.samples, pts: chunk.pts)
            }
        } else {
            let sanitized = DualAudioMixer.sanitize(samples, into: &singleSourceAudioScratch)
            if !sanitized.isEmpty {
                appendMixedPCM(sanitized, pts: adjustedPTS)
            }
        }
    }

    private func appendMixedPCM(_ samples: ArraySlice<Float>, pts: CMTime) {
        guard let audioInput, audioInput.isReadyForMoreMediaData else { return }
        if let prev = lastAppendedAudioPTS, pts <= prev {
            return
        }
        guard let pcmBuffer = DualAudioMixer.makePCMSampleBuffer(
            interleavedStereoFloat32: samples,
            pts: pts
        ) else {
            Self.logger.warning("Failed to build PCM sample buffer")
            return
        }
        if audioInput.append(pcmBuffer) {
            lastAppendedAudioPTS = pts
        } else {
            reportWriterFailureIfNeeded()
        }
    }
}
