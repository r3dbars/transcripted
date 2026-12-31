import Accelerate
import Foundation

struct DictationAudioAnalysis: Equatable {
    let sampleCount: Int
    let sampleRate: Double
    let peak: Float
    let rms: Float
    let activeRatio: Double

    var durationSeconds: Double {
        guard ParakeetAudioFormatReadinessPolicy.isUsableCaptureSampleRate(sampleRate) else { return 0 }
        return Double(sampleCount) / sampleRate
    }

    var activeDurationSeconds: Double {
        durationSeconds * activeRatio
    }

    var hasUsableSpeechSignal: Bool {
        peak >= 0.010 && rms >= 0.0015 && activeRatio >= 0.005 && activeDurationSeconds >= 0.20
    }

    var context: [String: String] {
        [
            "audio_duration_s": String(format: "%.2f", durationSeconds),
            "audio_peak": String(format: "%.5f", peak),
            "audio_rms": String(format: "%.5f", rms),
            "audio_active_ratio": String(format: "%.3f", activeRatio),
            "audio_active_duration_s": String(format: "%.2f", activeDurationSeconds),
            "audio_has_signal": "\(hasUsableSpeechSignal)",
        ]
    }
}

enum DictationAudioRecovery {
    static func analyze(samples: [Float], sampleRate: Double) -> DictationAudioAnalysis {
        guard !samples.isEmpty,
              ParakeetAudioFormatReadinessPolicy.isUsableCaptureSampleRate(sampleRate) else {
            return DictationAudioAnalysis(
                sampleCount: samples.count,
                sampleRate: sampleRate,
                peak: 0,
                rms: 0,
                activeRatio: 0
            )
        }

        var peak: Float = 0
        var sumOfSquares: Double = 0
        var activeCount = 0

        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let count = buffer.count
            vDSP_maxmgv(base, 1, &peak, vDSP_Length(count))

            // Chunk vDSP_svesq into a Double accumulator to keep SIMD throughput
            // without losing float precision on long takes.
            let chunkSize = 65_536
            var offset = 0
            while offset < count {
                let n = min(chunkSize, count - offset)
                var chunkSum: Float = 0
                vDSP_svesq(base + offset, 1, &chunkSum, vDSP_Length(n))
                sumOfSquares += Double(chunkSum)
                offset += n
            }

            let activityThreshold = activeThreshold(forPeak: peak)
            let posThresh = SIMD4<Float>(repeating: activityThreshold)
            let negThresh = SIMD4<Float>(repeating: -activityThreshold)
            let ones = SIMD4<Int32>(repeating: 1)
            let zeros = SIMD4<Int32>.zero
            var simdCounts0 = SIMD4<Int32>.zero
            var simdCounts1 = SIMD4<Int32>.zero
            var index = 0
            let limit8 = count & ~7
            while index < limit8 {
                let v0 = SIMD4<Float>(base[index], base[index + 1], base[index + 2], base[index + 3])
                let v1 = SIMD4<Float>(base[index + 4], base[index + 5], base[index + 6], base[index + 7])
                let m0 = (v0 .>= posThresh) .| (v0 .<= negThresh)
                let m1 = (v1 .>= posThresh) .| (v1 .<= negThresh)
                simdCounts0 &+= zeros.replacing(with: ones, where: m0)
                simdCounts1 &+= zeros.replacing(with: ones, where: m1)
                index += 8
            }
            let totalSimd = simdCounts0 &+ simdCounts1
            activeCount = Int(totalSimd[0]) + Int(totalSimd[1]) + Int(totalSimd[2]) + Int(totalSimd[3])
            while index < count {
                if abs(base[index]) >= activityThreshold { activeCount += 1 }
                index += 1
            }
        }

        let rms = Float(sqrt(sumOfSquares / Double(samples.count)))

        return DictationAudioAnalysis(
            sampleCount: samples.count,
            sampleRate: sampleRate,
            peak: peak,
            rms: rms,
            activeRatio: Double(activeCount) / Double(samples.count)
        )
    }

    /// Audio for one more try at a take that decoded to nothing, or nil when
    /// the take holds no speech-like sound. Focuses on the active part and
    /// boosts a quiet one. When that changes next to nothing, or leaves less
    /// than the model accepts, silence goes on both sides: the same samples
    /// would only repeat the same empty answer.
    static func retrySamples(
        from samples: [Float],
        sampleRate: Double,
        analysis: DictationAudioAnalysis? = nil
    ) -> [Float]? {
        let resolvedAnalysis = analysis ?? analyze(samples: samples, sampleRate: sampleRate)
        guard ParakeetAudioFormatReadinessPolicy.isUsableCaptureSampleRate(sampleRate) else { return nil }
        guard resolvedAnalysis.hasUsableSpeechSignal else { return nil }

        let threshold = activeThreshold(forPeak: resolvedAnalysis.peak)
        return samples.withUnsafeBufferPointer { buffer -> [Float]? in
            guard let base = buffer.baseAddress else { return nil }
            let count = buffer.count
            guard let firstActive = firstActiveIndex(base: base, count: count, threshold: threshold),
                  let lastActive = lastActiveIndex(base: base, count: count, threshold: threshold),
                  firstActive <= lastActive else {
                return nil
            }

            let padding = Int(sampleRate * 0.25)
            let start = max(0, firstActive - padding)
            let end = min(count, lastActive + padding + 1)
            let sliceCount = end - start
            guard sliceCount > 0 else { return nil }

            var focusedPeak: Float = 0
            vDSP_maxmgv(base + start, 1, &focusedPeak, vDSP_Length(sliceCount))
            guard focusedPeak > 0.0001 else { return nil }

            let gain = max(1.0, min(12.0, 0.45 / focusedPeak))
            let minimumSamples = TranscriptedConstants.parakeetMinimumInferenceSamples
            let barelyChanged = count - sliceCount < padding && gain < 1.1
            let silenceCount = barelyChanged || sliceCount < minimumSamples
                ? max(Int(sampleRate * 0.5), (minimumSamples - sliceCount + 1) / 2)
                : 0

            let focused: [Float]
            if gain > 1.0 {
                focused = [Float](unsafeUninitializedCapacity: sliceCount) { dst, initializedCount in
                    guard let dstBase = dst.baseAddress else {
                        initializedCount = 0
                        return
                    }
                    var gainValue = gain
                    var low: Float = -1.0
                    var high: Float = 1.0
                    let len = vDSP_Length(sliceCount)
                    vDSP_vsmul(base + start, 1, &gainValue, dstBase, 1, len)
                    vDSP_vclip(dstBase, 1, &low, &high, dstBase, 1, len)
                    initializedCount = sliceCount
                }
            } else {
                focused = Array(samples[start..<end])
            }

            guard silenceCount > 0 else { return focused }
            let silence = [Float](repeating: 0, count: silenceCount)
            return silence + focused + silence
        }
    }

    private static func firstActiveIndex(base: UnsafePointer<Float>, count: Int, threshold: Float) -> Int? {
        let posThresh = SIMD4<Float>(repeating: threshold)
        let negThresh = SIMD4<Float>(repeating: -threshold)
        var index = 0
        let limit4 = count & ~3
        while index < limit4 {
            let v = SIMD4<Float>(base[index], base[index + 1], base[index + 2], base[index + 3])
            if any((v .>= posThresh) .| (v .<= negThresh)) {
                for lane in 0..<4 where abs(base[index + lane]) >= threshold {
                    return index + lane
                }
            }
            index += 4
        }
        while index < count {
            if abs(base[index]) >= threshold { return index }
            index += 1
        }
        return nil
    }

    private static func lastActiveIndex(base: UnsafePointer<Float>, count: Int, threshold: Float) -> Int? {
        let posThresh = SIMD4<Float>(repeating: threshold)
        let negThresh = SIMD4<Float>(repeating: -threshold)
        var index = count
        while index >= 4 {
            let start = index - 4
            let v = SIMD4<Float>(base[start], base[start + 1], base[start + 2], base[start + 3])
            if any((v .>= posThresh) .| (v .<= negThresh)) {
                for lane in stride(from: 3, through: 0, by: -1) where abs(base[start + lane]) >= threshold {
                    return start + lane
                }
            }
            index = start
        }
        while index > 0 {
            index -= 1
            if abs(base[index]) >= threshold { return index }
        }
        return nil
    }

    private static func activeThreshold(forPeak peak: Float) -> Float {
        max(0.003, min(0.020, peak * 0.08))
    }
}

/// The second try for the engines behind `STTRouter`'s external path. Parakeet
/// runs its own inline, with its lease checks between the two decodes.
enum DictationEmptyRetry {
    struct Attempt: Equatable {
        let text: String
        /// Nil when the first try returned words.
        let outcome: DictationEmptyInferencePolicy.RetryOutcome?
    }

    /// Runs `transcribe`, then once more on `retrySamples` if it came back
    /// empty over speech-like sound. A second try that throws leaves the take
    /// empty rather than failed, so its audio is still offered; cancellation
    /// always gets through.
    static func run(
        samples: [Float],
        transcribe: ([Float]) async throws -> String,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> Attempt {
        let first = try await transcribe(samples)
        guard isEmpty(first) else { return Attempt(text: first, outcome: nil) }
        try Task.checkCancellation()
        guard let retrySamples = DictationAudioRecovery.retrySamples(
            from: samples,
            sampleRate: TranscriptedConstants.parakeetSampleRate
        ) else { return Attempt(text: first, outcome: .notAttempted) }
        do {
            let second = try await transcribe(retrySamples)
            return isEmpty(second)
                ? Attempt(text: first, outcome: .empty)
                : Attempt(text: second, outcome: .recovered)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            return Attempt(text: first, outcome: .failed)
        }
    }

    private static func isEmpty(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
