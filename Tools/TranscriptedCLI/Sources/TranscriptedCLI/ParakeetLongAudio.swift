#if canImport(FluidAudio)
import FluidAudio
import Foundation

extension AsrManager {
    /// FluidAudio repairs gaps *between* tokens. A blank first or last window
    /// has no second anchor, so check the uncovered ends separately. Packed
    /// turns and other single-window calls keep the original decoder path.
    func transcribeWithEdgeRecovery(
        _ samples: [Float], decoderState: inout TdtDecoderState
    ) async throws -> ASRResult {
        let result = try await transcribe(samples, decoderState: &decoderState)
        guard samples.count > ASRConstants.maxModelSamples,
              let tokens = result.tokenTimings, let first = tokens.first, let last = tokens.last
        else { return result }

        let rate = Double(ASRConstants.sampleRate)
        let start = min(samples.count, max(0, Int((first.startTime * rate).rounded(.down))))
        let end = min(samples.count, max(0, Int((last.endTime * rate).rounded(.up))))
        let head = try await recoverEdge(samples, range: max(0, start - ASRConstants.maxModelSamples)..<start)
        let tail = try await recoverEdge(samples, range: end..<min(samples.count, end + ASRConstants.maxModelSamples))
        guard head != nil || tail != nil else { return result }

        let parts = [head, result, tail].compactMap { $0 }
        let timings = parts.flatMap { $0.tokenTimings ?? [] }
        return ASRResult(
            text: parts.map(\.text).joined(separator: " "),
            confidence: timings.reduce(0) { $0 + $1.confidence } / Float(timings.count),
            duration: result.duration,
            processingTime: parts.reduce(0) { $0 + $1.processingTime },
            tokenTimings: timings
        )
    }

    private func recoverEdge(_ samples: [Float], range: Range<Int>) async throws -> ASRResult? {
        // Match FluidAudio's empty-window recovery floor and require at least
        // half a second of signal. Silence or one click isn't a missing sentence.
        let rate = ASRConstants.sampleRate
        guard range.count >= 2 * rate else { return nil }
        try Task.checkCancellation()
        let frame = ASRConstants.samplesPerEncoderFrame
        var active = 0
        for offset in stride(from: range.lowerBound, through: range.upperBound - frame, by: frame) {
            let energy = samples[offset..<(offset + frame)].reduce(Float.zero) { $0 + $1 * $1 }
            if energy > Float(frame) * 0.003 * 0.003 { active += frame }
            if active >= rate / 2 { break }
        }
        guard active >= rate / 2 else { return nil }

        // A retry is optional. Preserve the successful decode on model failure,
        // but never turn cancellation into a successful partial transcript.
        do {
            var state = try TdtDecoderState(decoderLayers: decoderLayerCount)
            let part = try await transcribe(Array(samples[range]), decoderState: &state)
            try Task.checkCancellation()
            guard part.confidence >= 0.7, let tokens = part.tokenTimings, tokens.count >= 2,
                  !part.text.isEmpty else { return nil }
            let shift = Double(range.lowerBound) / Double(rate)
            let limit = Double(range.upperBound) / Double(rate)
            let shifted = tokens.map {
                TokenTiming(token: $0.token, tokenId: $0.tokenId,
                            startTime: min(limit, shift + $0.startTime),
                            endTime: min(limit, shift + $0.endTime), confidence: $0.confidence)
            }
            return ASRResult(text: part.text, confidence: part.confidence, duration: part.duration,
                             processingTime: part.processingTime, tokenTimings: shifted)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }
}
#endif
