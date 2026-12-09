import Foundation
import Accelerate

struct AudioSignalAnalysis: Equatable {
    let sampleCount: Int
    let sampleRate: Double
    let peak: Float
    let rms: Float
    let activeRatio: Double

    var durationSeconds: Double {
        guard AudioRecordingFormatPolicy.isUsableSampleRate(sampleRate) else { return 0 }
        return Double(sampleCount) / sampleRate
    }

    var activeDurationSeconds: Double {
        durationSeconds * activeRatio
    }

    var hasSpeechCandidate: Bool {
        peak >= 0.004 && rms >= 0.0005 && activeRatio >= 0.005 && activeDurationSeconds >= 0.20
    }

    var context: [String: String] {
        [
            "sample_count": "\(sampleCount)",
            "duration_s": String(format: "%.2f", durationSeconds),
            "peak": String(format: "%.5f", peak),
            "rms": String(format: "%.5f", rms),
            "active_ratio": String(format: "%.3f", activeRatio),
            "active_duration_s": String(format: "%.2f", activeDurationSeconds),
            "has_speech_candidate": "\(hasSpeechCandidate)",
        ]
    }
}

struct AudioNormalizationResult: Equatable {
    let samples: [Float]
    let analysis: AudioSignalAnalysis
    let gain: Float

    var wasNormalized: Bool {
        gain > 1.0001
    }
}

enum AudioSignalRecovery {
    static let parakeetSampleRate: Double = 16_000
    static let parakeetMinimumInferenceSamples = 16_000
    static let legacySpeechDetectionThreshold: Float = 0.010
    // This is a capture-health floor, not a speech detector. It is deliberately
    // lower than hasSpeechCandidate so quiet but valid microphone input is kept.
    static let minimumCapturePeak: Float = 0.0008
    static let minimumCaptureActiveDuration: Double = 0.20
    private static let captureFrameDuration: Double = 0.01
    private static let minimumCaptureFrameRMS: Float = 0.0001

    static func analyze(samples: [Float], sampleRate: Double) -> AudioSignalAnalysis {
        guard !samples.isEmpty, AudioRecordingFormatPolicy.isUsableSampleRate(sampleRate) else {
            return AudioSignalAnalysis(
                sampleCount: samples.count,
                sampleRate: sampleRate,
                peak: 0,
                rms: 0,
                activeRatio: 0
            )
        }

        let count = samples.count
        var peak: Float = 0
        var sumOfSquares: Double = 0
        var activeCount = 0

        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_maxmgv(base, 1, &peak, vDSP_Length(count))

            let chunkSize = 65_536
            var offset = 0
            while offset < count {
                let n = min(chunkSize, count - offset)
                var chunkSumSq: Float = 0
                vDSP_svesq(base + offset, 1, &chunkSumSq, vDSP_Length(n))
                sumOfSquares += Double(chunkSumSq)
                offset += n
            }

            let threshold = activeThreshold(forPeak: peak)
            if peak >= threshold {
                let posVec = SIMD4<Float>(repeating: threshold)
                let negVec = SIMD4<Float>(repeating: -threshold)
                let rawBase = UnsafeRawPointer(base)
                offset = 0
                while offset < count {
                    let chunkEnd = min(count, offset + chunkSize)
                    let vecEnd = offset + ((chunkEnd - offset) & ~3)
                    var acc = SIMD4<Int32>.zero
                    var idx = offset
                    while idx < vecEnd {
                        let v = rawBase.loadUnaligned(
                            fromByteOffset: idx &* MemoryLayout<Float>.stride,
                            as: SIMD4<Float>.self
                        )
                        let above = v .>= posVec
                        let below = v .<= negVec
                        let mask = above .| below
                        acc &-= SIMD4<Int32>(
                            mask[0] ? -1 : 0,
                            mask[1] ? -1 : 0,
                            mask[2] ? -1 : 0,
                            mask[3] ? -1 : 0
                        )
                        idx &+= 4
                    }
                    activeCount += Int(acc[0]) + Int(acc[1]) + Int(acc[2]) + Int(acc[3])
                    while idx < chunkEnd {
                        if abs(base[idx]) >= threshold { activeCount += 1 }
                        idx &+= 1
                    }
                    offset = chunkEnd
                }
            }
        }

        let rms = Float(sqrt(sumOfSquares / Double(count)))
        return AudioSignalAnalysis(
            sampleCount: count,
            sampleRate: sampleRate,
            peak: peak,
            rms: rms,
            activeRatio: Double(activeCount) / Double(count)
        )
    }

    /// Returns whether the finished microphone artifact contains a sustained,
    /// low-level capture signal. This deliberately does not claim that speech
    /// was spoken or understood; it only prevents an all-silent/one-buffer mic
    /// artifact from being saved as a healthy two-source meeting.
    static func hasUsableCaptureSignal(samples: [Float], sampleRate: Double) -> Bool {
        guard AudioRecordingFormatPolicy.isUsableSampleRate(sampleRate),
              samples.count >= Int(sampleRate * minimumCaptureActiveDuration) else {
            return false
        }

        // Only frames that are both above the RMS floor and reach the capture
        // peak count, so the signal has to be sustained: one click in a dead
        // mic's hiss is one short frame, not 0.2 s of capture. Frames are 10 ms
        // so a click straddling a frame boundary adds at most two of them
        // (20 ms), however the frames happen to line up.
        let frameSize = max(1, Int(sampleRate * captureFrameDuration))
        let blockSize = frameSize * 256
        let totalCount = samples.count
        var activeDuration = 0.0
        return samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return false }
            var blockStart = 0
            while blockStart < totalCount {
                let blockEnd = min(totalCount, blockStart + blockSize)
                var blockPeak: Float = 0
                vDSP_maxmgv(base + blockStart, 1, &blockPeak, vDSP_Length(blockEnd - blockStart))
                if blockPeak >= minimumCapturePeak || !blockPeak.isFinite {
                    var start = blockStart
                    while start < blockEnd {
                        let end = min(blockEnd, start + frameSize)
                        let length = end - start
                        let framePtr = base + start
                        var framePeak: Float = 0
                        vDSP_maxmgv(framePtr, 1, &framePeak, vDSP_Length(length))
                        if framePeak >= minimumCapturePeak {
                            var meanSq: Float = 0
                            vDSP_measqv(framePtr, 1, &meanSq, vDSP_Length(length))
                            if sqrt(meanSq) >= minimumCaptureFrameRMS {
                                activeDuration += Double(length) / sampleRate
                                // Exit early only on a yes: a quiet start can't rule out
                                // louder audio later in the track.
                                if activeDuration >= minimumCaptureActiveDuration { return true }
                            }
                        }
                        start = end
                    }
                }
                blockStart = blockEnd
            }
            return false
        }
    }

    static func normalizeForSpeech(
        samples: [Float],
        sampleRate: Double,
        analysis: AudioSignalAnalysis? = nil,
        targetPeak: Float = 0.45,
        maxGain: Float = 12.0,
        minPeak: Float = 0.0008,
        ignoringSpikes: Bool = false
    ) -> AudioNormalizationResult {
        let resolvedAnalysis = analysis ?? analyze(samples: samples, sampleRate: sampleRate)
        // Issue #500: WebRTC-attenuated meeting mic audio routinely peaks below
        // the legacy hasSpeechCandidate gate (peak >= 0.004). The previous
        // short-circuit returned gain=1.0 for exactly the case we needed to
        // recover. Now we only bail when the buffer is essentially silence,
        // and otherwise let normalizationGain (clamped by maxGain) do its job.
        guard resolvedAnalysis.peak >= minPeak else {
            return AudioNormalizationResult(samples: samples, analysis: resolvedAnalysis, gain: 1.0)
        }

        // With `ignoringSpikes`, aim the gain at the spike-tolerant peak, not
        // the raw one. A single desk knock or mouse click sets the raw peak,
        // so the gain stays near 1 and a quiet voice next to it reaches STT as
        // quiet as it was captured. The click is clipped at +/-1 below.
        // Only the last-chance pass opts in for now: on normal meetings it can
        // also clip loud plosives or laughs, so it needs a corpus A/B first.
        let effectivePeak = ignoringSpikes
            ? spikeTolerantPeak(samples: samples, sampleRate: sampleRate)
            : resolvedAnalysis.peak
        guard effectivePeak >= minPeak else {
            return AudioNormalizationResult(samples: samples, analysis: resolvedAnalysis, gain: 1.0)
        }
        let gain = max(1.0, min(maxGain, targetPeak / effectivePeak))
        guard gain > 1.0 else {
            return AudioNormalizationResult(samples: samples, analysis: resolvedAnalysis, gain: 1.0)
        }

        let count = samples.count
        let normalized = [Float](unsafeUninitializedCapacity: count) { dst, initializedCount in
            guard let dstBase = dst.baseAddress, count > 0 else {
                initializedCount = 0
                return
            }
            var scale = gain
            var low: Float = -1.0
            var high: Float = 1.0
            let chunkSize = 16_384
            samples.withUnsafeBufferPointer { src in
                guard let srcBase = src.baseAddress else { return }
                var offset = 0
                while offset < count {
                    let n = vDSP_Length(min(chunkSize, count - offset))
                    let d = dstBase + offset
                    vDSP_vsmul(srcBase + offset, 1, &scale, d, 1, n)
                    vDSP_vclip(d, 1, &low, &high, d, 1, n)
                    offset += chunkSize
                }
            }
            initializedCount = count
        }

        return AudioNormalizationResult(samples: normalized, analysis: resolvedAnalysis, gain: gain)
    }

    static func normalizeForSpeechInPlace(
        samples: inout [Float], sampleRate: Double, analysis: AudioSignalAnalysis? = nil
    ) {
        let resolvedAnalysis = analysis ?? analyze(samples: samples, sampleRate: sampleRate)
        let gain = normalizationGain(for: resolvedAnalysis)
        guard gain > 1.0 else { return }
        var scale = gain
        var low: Float = -1.0
        var high: Float = 1.0
        let chunkSize = 16_384
        samples.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return }
            let count = buffer.count
            var offset = 0
            while offset < count {
                let n = vDSP_Length(min(chunkSize, count - offset))
                let ptr = base + offset
                vDSP_vsmul(ptr, 1, &scale, ptr, 1, n)
                vDSP_vclip(ptr, 1, &low, &high, ptr, 1, n)
                offset += chunkSize
            }
        }
    }

    /// Frames per spike: a click or knock is a few milliseconds long, so it
    /// lands in one 20 ms frame, two at most when it straddles a boundary.
    static let spikeFrameDuration: Double = 0.020
    /// How many of the loudest frames to ignore when finding the level to
    /// normalize against. Speech fills many frames at a similar level, so
    /// skipping a few barely moves its peak; a handful of isolated clicks are
    /// skipped entirely.
    static let spikeFramesIgnored = 3

    /// The buffer's peak once its few loudest 20 ms frames are set aside.
    ///
    /// Returns the plain peak when the buffer has too few frames for that to
    /// mean anything. Never larger than the plain peak.
    static func spikeTolerantPeak(samples: [Float], sampleRate: Double) -> Float {
        guard !samples.isEmpty else { return 0 }
        let frameSize = AudioRecordingFormatPolicy.isUsableSampleRate(sampleRate)
            ? max(1, Int(sampleRate * spikeFrameDuration))
            : samples.count
        // Loudest frame peaks seen so far, largest first. Only the top
        // `spikeFramesIgnored + 1` matter, so this stays tiny.
        var loudest: [Float] = []
        let keep = spikeFramesIgnored + 1
        var frameCount = 0
        var start = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            while start < samples.count {
                let end = min(samples.count, start + frameSize)
                var framePeak: Float = 0
                vDSP_maxmgv(base + start, 1, &framePeak, vDSP_Length(end - start))
                frameCount += 1
                if loudest.count < keep || framePeak > loudest[loudest.count - 1] {
                    let insertAt = loudest.firstIndex(where: { framePeak > $0 }) ?? loudest.count
                    loudest.insert(framePeak, at: insertAt)
                    if loudest.count > keep { loudest.removeLast() }
                }
                start = end
            }
        }
        // With only a few frames there is no way to tell a spike from the
        // signal itself, so keep the old behavior.
        guard frameCount > keep * 2 else { return loudest.first ?? 0 }
        return loudest[keep - 1]
    }

    /// Frame length for the speech-modulation check. Syllables rise and fall
    /// over roughly 100-300 ms, so 30 ms frames resolve them.
    static let modulationFrameDuration: Double = 0.030
    /// A frame counts as loud when it sits this far above the buffer's quiet
    /// floor (4x amplitude, about 12 dB).
    static let modulationLoudness: Float = 4.0
    /// Loud frames must add up to at least this much audio.
    static let minimumModulatedDuration: Double = 0.30
    /// Loud frames must also clear this absolute level, so digital near-silence
    /// with a slightly noisier patch never counts.
    static let minimumModulatedFrameRMS: Float = 0.0004

    /// Whether the buffer rises and falls the way speech does.
    ///
    /// This is the gate for the last-chance pass that runs when the normal
    /// meeting pass found no words. It is deliberately stricter than
    /// `hasSpeechCandidate`: steady hum, a DC offset, a constant tone and
    /// digital silence all fail, because none of them get louder and quieter
    /// again. Speech passes, and so does some bursty noise such as typing,
    /// which is fine because the STT engine then returns no words for it.
    static func hasSpeechLikeModulation(samples: [Float], sampleRate: Double) -> Bool {
        !speechLikeModulatedSpans(samples: samples, sampleRate: sampleRate).isEmpty
    }

    /// Where the buffer rises like speech: runs of 30 ms frames that clear
    /// the same bar `hasSpeechLikeModulation` uses (4x the buffer's
    /// 20th-percentile frame, and at least `minimumModulatedFrameRMS`), as
    /// time ranges in seconds. Empty unless those frames add up to
    /// `minimumModulatedDuration`. The bar is relative to the buffer's own
    /// quiet floor, so quiet speech counts even under the fixed speech
    /// thresholds, and one loud knock or one louder voice doesn't raise it.
    static func speechLikeModulatedSpans(samples: [Float], sampleRate: Double) -> [(start: Double, end: Double)] {
        guard AudioRecordingFormatPolicy.isUsableSampleRate(sampleRate) else { return [] }
        let frameSize = max(1, Int(sampleRate * modulationFrameDuration))
        let frameCount = samples.count / frameSize
        let requiredLoudFrames = Int((minimumModulatedDuration / modulationFrameDuration).rounded(.up))
        guard frameCount >= requiredLoudFrames else { return [] }

        var frameRMS = [Float](repeating: 0, count: frameCount)
        var centered = [Float](repeating: 0, count: frameSize)
        let vLength = vDSP_Length(frameSize)
        samples.withUnsafeBufferPointer { pointer in
            guard let base = pointer.baseAddress else { return }
            centered.withUnsafeMutableBufferPointer { centeredBuf in
                guard let centeredBase = centeredBuf.baseAddress else { return }
                for frame in 0..<frameCount {
                    let frameStart = base + frame * frameSize
                    var mean: Float = 0
                    vDSP_meanv(frameStart, 1, &mean, vLength)
                    var negMean = -mean
                    vDSP_vsadd(frameStart, 1, &negMean, centeredBase, 1, vLength)
                    var meanSq: Float = 0
                    vDSP_measqv(centeredBase, 1, &meanSq, vLength)
                    frameRMS[frame] = sqrt(meanSq)
                }
            }
        }

        // The quiet floor is the 20th-percentile frame: pauses between words
        // and sentences, or the room tone under them.
        var sorted = frameRMS
        sorted.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_vsort(base, vDSP_Length(frameCount), 1)
        }
        let floor = sorted[min(frameCount - 1, frameCount / 5)]
        let loudThreshold = max(minimumModulatedFrameRMS, floor * modulationLoudness)

        let frameDuration = Double(frameSize) / sampleRate
        var spans: [(start: Double, end: Double)] = []
        var loudFrames = 0
        var runStart: Int?
        for frame in 0...frameCount {
            let loud = frame < frameCount && frameRMS[frame] >= loudThreshold
            if loud {
                loudFrames += 1
                if runStart == nil { runStart = frame }
            } else if let start = runStart {
                spans.append((start: Double(start) * frameDuration, end: Double(frame) * frameDuration))
                runStart = nil
            }
        }
        return loudFrames >= requiredLoudFrames ? spans : []
    }

    static func padForParakeet(samples: [Float]) -> [Float] {
        guard samples.count < parakeetMinimumInferenceSamples else { return samples }
        return samples + [Float](repeating: 0, count: parakeetMinimumInferenceSamples - samples.count)
    }

    static func normalizationGain(
        for analysis: AudioSignalAnalysis,
        targetPeak: Float = 0.45,
        maxGain: Float = 12.0,
        minPeak: Float = 0.0008
    ) -> Float {
        guard analysis.peak >= minPeak else { return 1.0 }
        return max(1.0, min(maxGain, targetPeak / analysis.peak))
    }

    static func speechDetectionThreshold(for analysis: AudioSignalAnalysis) -> Float {
        guard analysis.hasSpeechCandidate else {
            return min(legacySpeechDetectionThreshold, activeThreshold(forPeak: analysis.peak))
        }

        let peakBased = activeThreshold(forPeak: analysis.peak)
        let rmsBased = max(0.003, min(0.020, analysis.rms * 0.8))
        return min(legacySpeechDetectionThreshold, peakBased, rmsBased)
    }

    static func activeThreshold(forPeak peak: Float) -> Float {
        max(0.003, min(0.020, peak * 0.08))
    }
}
