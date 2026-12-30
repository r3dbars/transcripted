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
        let head = try await probeWindow(samples, range: max(0, start - ASRConstants.maxModelSamples)..<start)
        let tail = try await probeWindow(samples, range: end..<min(samples.count, end + ASRConstants.maxModelSamples))
        let parts = [head, result, tail].compactMap { $0 }
        var timings = parts.flatMap { $0.tokenTimings ?? [] }
        let headCount = head?.tokenTimings?.count ?? 0
        let primary = headCount..<(headCount + tokens.count)
        // A standalone window may begin without a SentencePiece space.
        for index in [primary.lowerBound, primary.upperBound] where index > 0 && index < timings.count {
            let token = timings[index]
            if !token.token.hasPrefix(" ") {
                timings[index] = TokenTiming(token: " " + token.token, tokenId: token.tokenId,
                                             startTime: token.startTime, endTime: token.endTime,
                                             confidence: token.confidence)
            }
        }
        var processingTime = parts.reduce(0) { $0 + $1.processingTime }

        // FluidAudio can return both copies even before gap repair. Its public
        // result has no internal join markers. Verify suspects against a single
        // window of the original audio, never by deleting repeated text alone.
        let overlaps = ParakeetOverlap.find(in: timings, primary: primary)
        for overlap in overlaps.reversed() {
            let center = min(samples.count, max(0, Int(timings[overlap.join].startTime * rate)))
            // A short decode can confidently skip the phrase altogether.
            // Vary the window boundaries, keeping each below the model limit.
            var checks: [(text: String, confidence: Float)] = []
            for seconds in [3, 5, 7] {
                let radius = seconds * ASRConstants.sampleRate
                let range = max(0, center - radius)..<min(samples.count, center + radius)
                guard let check = try await probeWindow(samples, range: range, minimumConfidence: 0) else { continue }
                processingTime += check.processingTime
                checks.append((check.text, check.confidence))
            }
            if overlap.confirmed(by: checks) {
                timings.removeSubrange(overlap.drop)
            }
        }
        if parts.count == 1 && timings.count == tokens.count { return result }
        return ASRResult(
            text: timings.map(\.token).joined().trimmingCharacters(in: .whitespaces),
            confidence: timings.reduce(0) { $0 + $1.confidence } / Float(timings.count),
            duration: result.duration,
            processingTime: processingTime,
            tokenTimings: timings
        )
    }

    private func probeWindow(
        _ samples: [Float], range: Range<Int>, minimumConfidence: Float = 0.7
    ) async throws -> ASRResult? {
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
            guard part.confidence >= minimumConfidence, let tokens = part.tokenTimings, tokens.count >= 2,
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

/// Token ranges keep the rendered text, subtitle tokens and their times in sync.
struct ParakeetOverlap {
    let join: Int
    let drop: Range<Int>
    private let phrase: [String]
    private let context: [String]

    private static func key(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
    }

    /// Missing context is inconclusive. Two windows must agree and a
    /// single decode that hears the repetition vetoes the edit.
    func confirmed(by checks: [(text: String, confidence: Float)]) -> Bool {
        var agreements = 0
        for (text, confidence) in checks {
            let words = text.split(whereSeparator: \.isWhitespace).map { Self.key(String($0)) }
            let hits = words.indices.filter { words[$0...].starts(with: phrase) }
            if hits.count > 1 { return false }
            if confidence >= 0.7, hits.count == 1, words.indices.contains(where: { words[$0...].starts(with: context) }) {
                agreements += 1
            }
        }
        return agreements >= 2
    }

    static func find(in tokens: [TokenTiming], primary: Range<Int>) -> [Self] {
        // FluidAudio replaces SentencePiece word starts with a leading space.
        let starts = tokens.indices.filter {
            $0 == 0 || tokens[$0].token.first == " "
        } + [tokens.count]
        let words = zip(starts, starts.dropFirst()).map { start, end in
            key(tokens[start..<end].map(\.token).joined())
        }
        var matches: [Self] = []
        var i = 0
        while i < words.count {
            let limit = min(10, (words.count - i) / 2)
            var next = i + 1
            for length in stride(from: limit, through: 1, by: -1) {
                let mid = i + length, end = mid + length
                // Internal windows overlap by two seconds. FluidAudio v3
                // searches up to 4 s before its first ~13 s stride. Allow
                // two encoder frames of timing slack at that earliest seam.
                let join = starts[mid]
                guard tokens[join].startTime - tokens[starts[i]].startTime <= 2,
                      !words[i].isEmpty, words[i..<mid].elementsEqual(words[mid..<end])
                else { continue }
                let first = starts[i]..<join, second = join..<starts[end]
                if join != primary.lowerBound && join != primary.upperBound {
                    // Spare hesitations and confidently spoken repetitions.
                    guard length > 1, tokens[join].startTime >= 8.8,
                          primary.contains(first.lowerBound), second.upperBound <= primary.upperBound,
                          tokens[first.lowerBound..<second.upperBound].contains(where: { $0.confidence < 0.85 })
                    else { continue }
                }
                let left = words[max(0, i - 2)..<mid]
                let right = words[end..<min(words.count, end + 2)]
                matches.append(Self(
                    join: join, drop: join == primary.lowerBound ? first : second,
                    phrase: Array(words[i..<mid]), context: Array(left) + Array(right)
                ))
                next = end
                break
            }
            i = next
        }
        return matches
    }
}
#endif
