import Foundation
@preconcurrency import AVFoundation
import Accelerate
import FluidAudio

// MARK: - Shared Pipeline Stages

extension Transcription {

    nonisolated static func longestAudioDuration(micURL: URL?, systemURL: URL) throws -> TimeInterval {
        let systemDuration: TimeInterval
        do {
            systemDuration = try audioDuration(at: systemURL)
        } catch {
            // A corrupt system track is recoverable when the microphone track
            // survived. Do not fail before the decode fallback above can route
            // the meeting through the microphone-only path.
            if let micURL, let micDuration = try? audioDuration(at: micURL) {
                return micDuration
            }
            throw error
        }

        var durations = [systemDuration]
        if let micURL, let micDuration = try? audioDuration(at: micURL) {
            durations.append(micDuration)
        }
        return durations.max() ?? 0
    }

    /// Loads one track as 16 kHz mono, keeping a load failure as a value so
    /// the caller can resample both tracks at once and still handle each
    /// failure on its own. nil when there is no track.
    nonisolated static func loadResampledTrack(url: URL?) -> Result<[Float], Error>? {
        guard let url else { return nil }
        // The caller times both loads together; don't record each one too.
        return MeetingPipelineTimings.$current.withValue(nil) {
            Result { try AudioResampler.loadAndResample(url: url, targetRate: 16000) }
        }
    }

    nonisolated static func audioDuration(at url: URL) throws -> TimeInterval {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.processingFormat.sampleRate
    }

    /// Transcribes one batch from `SpeechSegmentBatcher`: several segments in
    /// one packed call when the engine supports it, else one call each.
    /// Returns one text per segment, in order. A packed call that fails for
    /// any reason other than cancellation falls back to one call per segment,
    /// so packing can make a meeting faster but never lose it.
    nonisolated static func transcribeSegmentBatch(
        _ segments: [[Float]],
        engine: any SpeechToTextEngine,
        source: AudioSource,
        language: TranscriptionLanguageContext
    ) async throws -> [String] {
        if segments.count > 1 {
            do {
                if let texts = try await engine.transcribePackedSegments(segments, source: source, language: language),
                   texts.count == segments.count {
                    return texts
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                AppLogger.transcription.warning("Packed speech-to-text call failed; transcribing segments one by one", [
                    "segments": "\(segments.count)",
                    "errorType": "\(type(of: error))"
                ])
            }
        }
        var texts: [String] = []
        texts.reserveCapacity(segments.count)
        for samples in segments {
            try Task.checkCancellation()
            texts.append(try await engine.transcribeSegment(samples: samples, source: source, language: language))
        }
        return texts
    }

    nonisolated static func isExplicitNoSpeechError(_ error: Error) -> Bool {
        if let diarizationError = error as? DiarizationResultError,
           case .noSpeechDetected = diarizationError {
            return true
        }
        if let pipelineError = error as? PipelineError,
           case .noSpeechDetected = pipelineError {
            return true
        }
        return false
    }

    // MARK: - Utterance Merging

    /// Merge consecutive utterances from the same speaker when the time gap between them
    /// is smaller than `maxGap` seconds. This produces cleaner transcripts by joining
    /// fragments that the diarizer split mid-sentence.
    ///
    /// A `maxDuration` cap prevents runaway merges — even if the speaker and gap criteria
    /// are met, an utterance won't grow beyond this many seconds of continuous speech.
    ///
    /// `interruptingSegments` are diarized turns (after speaker-id remap) that may
    /// not have been transcribed — the pipeline skips slices under 1 s for STT.
    /// A different speaker occupying `(current.end, next.start)` blocks the merge
    /// so a dropped 0.3 s interjection still keeps the two sides as two turns.
    nonisolated static func mergeConsecutiveUtterances(
        _ utterances: [TranscriptionUtterance],
        maxGap: Double,
        maxDuration: Double = 30.0,
        interruptingSegments: [SpeakerSegment] = []
    ) -> [TranscriptionUtterance] {
        guard utterances.count > 1 else { return utterances }

        var merged: [TranscriptionUtterance] = []
        var current = utterances[0]
        var checkedGap = false
        var gapIndex: GapInterruptionIndex?

        func gapHasOtherSpeaker(speakerId: Int, from start: Double, to end: Double) -> Bool {
            guard !interruptingSegments.isEmpty, end > start else { return false }
            // A single query or a small list is cheaper to scan than to index.
            if !checkedGap || interruptingSegments.count <= 32 {
                checkedGap = true
                return interruptingSegments.contains { segment in
                    segment.speakerId != speakerId && segment.startTime < end && segment.endTime > start
                }
            }
            if gapIndex == nil {
                gapIndex = GapInterruptionIndex(segments: interruptingSegments)
            }
            return gapIndex?.hasOtherSpeaker(speakerId: speakerId, from: start, to: end) ?? false
        }

        for next in utterances.dropFirst() {
            let sameSpeaker = current.speakerId == next.speakerId
                && current.channel == next.channel
            let smallGap = (next.start - current.end) < maxGap
            let withinDurationCap = (next.end - current.start) <= maxDuration
            if sameSpeaker && smallGap && withinDurationCap
                && !gapHasOtherSpeaker(speakerId: current.speakerId, from: current.end, to: next.start) {
                // Merge: extend current to cover both, join text
                current = TranscriptionUtterance(
                    start: current.start,
                    end: next.end,
                    channel: current.channel,
                    speakerId: current.speakerId,
                    persistentSpeakerId: current.persistentSpeakerId ?? next.persistentSpeakerId,
                    matchSimilarity: current.matchSimilarity ?? next.matchSimilarity,
                    transcript: current.transcript.trimmingCharacters(in: .whitespaces)
                        + " " + next.transcript.trimmingCharacters(in: .whitespaces)
                )
            } else {
                merged.append(current)
                current = next
            }
        }
        merged.append(current)
        return merged
    }

    private struct GapInterruptionIndex {
        private struct Prefix {
            let start: Double
            let furthestSpeaker: Int
            let furthestEnd: Double
            let furthestOtherEnd: Double
        }

        private let prefixes: [Prefix]

        init(segments: [SpeakerSegment]) {
            // A NaN timestamp could never match the original strict comparisons.
            let ordered = segments.filter { !$0.startTime.isNaN && !$0.endTime.isNaN }
                .sorted { $0.startTime < $1.startTime }
            var furthestSpeaker = ordered.first?.speakerId ?? 0
            var furthestEnd = -Double.infinity
            var furthestOtherEnd = -Double.infinity
            prefixes = ordered.map { segment in
                // Keep the two furthest ends from distinct speakers. A query
                // excludes at most one speaker, so one of these ends suffices.
                if segment.endTime > furthestEnd {
                    if segment.speakerId != furthestSpeaker {
                        furthestOtherEnd = furthestEnd
                        furthestSpeaker = segment.speakerId
                    }
                    furthestEnd = segment.endTime
                } else if segment.speakerId != furthestSpeaker {
                    furthestOtherEnd = max(furthestOtherEnd, segment.endTime)
                }
                return Prefix(
                    start: segment.startTime,
                    furthestSpeaker: furthestSpeaker,
                    furthestEnd: furthestEnd,
                    furthestOtherEnd: furthestOtherEnd
                )
            }
        }

        // Find the last prefix whose segments start before the open gap ends.
        func hasOtherSpeaker(speakerId: Int, from start: Double, to end: Double) -> Bool {
            var lower = 0
            var upper = prefixes.count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if prefixes[middle].start < end {
                    lower = middle + 1
                } else {
                    upper = middle
                }
            }
            guard lower > 0 else { return false }
            let prefix = prefixes[lower - 1]
            let otherEnd = prefix.furthestSpeaker == speakerId ? prefix.furthestOtherEnd : prefix.furthestEnd
            return otherEnd > start
        }
    }

    // MARK: - Silence-Based Speech Segmentation

    struct PreparedMicSegment {
        let samples: [Float]
        let analysis: AudioSignalAnalysis
        let gain: Float
        let paddedSampleCount: Int
    }

    nonisolated static func prepareMicSegmentForTranscription(
        samples: [Float],
        sampleRate: Double,
        maxGain: Float = 12.0,
        ignoringSpikes: Bool = false
    ) -> PreparedMicSegment? {
        guard !samples.isEmpty,
              AudioRecordingFormatPolicy.isUsableSampleRate(sampleRate) else { return nil }

        let analysis = AudioSignalRecovery.analyze(samples: samples, sampleRate: sampleRate)
        if samples.count < AudioSignalRecovery.parakeetMinimumInferenceSamples, !analysis.hasSpeechCandidate {
            return nil
        }

        let normalization = AudioSignalRecovery.normalizeForSpeech(
            samples: samples,
            sampleRate: sampleRate,
            analysis: analysis,
            maxGain: maxGain,
            ignoringSpikes: ignoringSpikes
        )
        let padded = AudioSignalRecovery.padForParakeet(samples: normalization.samples)

        return PreparedMicSegment(
            samples: padded,
            analysis: analysis,
            gain: normalization.gain,
            paddedSampleCount: padded.count - normalization.samples.count
        )
    }

    /// A time range representing a speech segment in the audio.
    struct SpeechSegment {
        let start: Double   // seconds
        let end: Double     // seconds
        var recoveredQuietSpeech = false
    }

    /// Detect speech segments by finding silence gaps in the audio.
    /// Computes RMS energy per frame and splits at gaps where energy drops
    /// below threshold for at least `minSilenceDuration`.
    ///
    /// - Parameters:
    ///   - samples: 16kHz mono Float32 audio samples
    ///   - sampleRate: Sample rate (16000)
    ///   - analysis: `AudioSignalRecovery.analyze` of these exact samples, when
    ///     the caller already has it. It's only a shortcut: one that doesn't
    ///     match the buffer's length and rate is ignored and recomputed.
    /// - Returns: Array of speech segments with start/end times
    nonisolated static func detectSpeechSegments(
        samples: [Float],
        sampleRate: Double,
        analysis precomputedAnalysis: AudioSignalAnalysis? = nil,
        recoverQuietMicSpeech: Bool = false
    ) -> [SpeechSegment] {
        guard !samples.isEmpty,
              AudioRecordingFormatPolicy.isUsableSampleRate(sampleRate) else { return [] }

        let frameSamples = Int(sampleRate * 0.025)  // 25ms frames (400 samples at 16kHz)
        let hopSamples = Int(sampleRate * 0.010)    // 10ms hop
        let analysis: AudioSignalAnalysis
        if let precomputedAnalysis,
           precomputedAnalysis.sampleCount == samples.count,
           precomputedAnalysis.sampleRate == sampleRate {
            analysis = precomputedAnalysis
        } else {
            analysis = AudioSignalRecovery.analyze(samples: samples, sampleRate: sampleRate)
        }
        let silenceThreshold = AudioSignalRecovery.speechDetectionThreshold(for: analysis)
        let minSilenceDuration: Double = 0.4        // 400ms gap to split
        let minSegmentDuration: Double = 0.5        // Don't create segments shorter than this

        // Compute RMS energy per frame
        let totalFrames = max(1, (samples.count - frameSamples) / hopSamples + 1)
        var levels = [Float](repeating: 0, count: totalFrames)

        samples.withUnsafeBufferPointer { ptr in
            // Security: guard against nil baseAddress (empty buffer) before pointer arithmetic
            guard let baseAddr = ptr.baseAddress else { return }
            for i in 0..<totalFrames {
                let start = i * hopSamples
                let end = min(start + frameSamples, samples.count)
                let count = end - start
                guard count > 0 else { continue }

                var sumSquares: Float = 0
                vDSP_dotpr(baseAddr + start, 1,
                           baseAddr + start, 1,
                           &sumSquares,
                           vDSP_Length(count))
                let rms = sqrt(sumSquares / Float(count))
                levels[i] = rms
            }
        }

        // Find speech regions: contiguous voiced frames, split at silence gaps
        var segments: [SpeechSegment] = []
        var speechStart: Int? = nil
        var silenceFrameCount = 0
        let minSilenceFrames = Int(minSilenceDuration / 0.010)

        for i in 0..<totalFrames {
            if levels[i] >= silenceThreshold {
                if speechStart == nil {
                    speechStart = i
                }
                silenceFrameCount = 0
            } else {
                silenceFrameCount += 1
                if let start = speechStart, silenceFrameCount >= minSilenceFrames {
                    // End of speech region — segment boundary
                    let segStart = Double(start * hopSamples) / sampleRate
                    let segEnd = Double((i - silenceFrameCount + 1) * hopSamples) / sampleRate
                    if segEnd - segStart >= minSegmentDuration {
                        segments.append(SpeechSegment(start: segStart, end: segEnd))
                    }
                    speechStart = nil
                }
            }
        }

        // Close final segment
        if let start = speechStart {
            let segStart = Double(start * hopSamples) / sampleRate
            let segEnd = Double(samples.count) / sampleRate
            if segEnd - segStart >= minSegmentDuration {
                segments.append(SpeechSegment(start: segStart, end: segEnd))
            }
        }

        // A loud turn can set the threshold for the entire recording. Only
        // look for separate, quieter utterances when the normal pass found
        // speech. Preserve its boundaries and the existing whole-track fallback.
        if recoverQuietMicSpeech, !segments.isEmpty {
            let quiet = quietMicSegments(
                levels: levels, samples: samples, sampleRate: sampleRate,
                hop: hopSamples, gap: minSilenceFrames, threshold: silenceThreshold
            )
            if !quiet.isEmpty {
                segments.append(contentsOf: quiet)
                segments.sort { $0.start < $1.start }
            }
        }

        // Fallback: if no segments detected (very quiet recording or constant noise),
        // treat the entire track as one segment
        if segments.isEmpty {
            segments.append(SpeechSegment(start: 0, end: Double(samples.count) / sampleRate))
        }

        return segments
    }

    /// A second pass at a lower RMS floor, only for short regions separated
    /// by 400 ms of quiet. A single normal-level frame disqualifies the whole
    /// region so a quiet lead-in or tail cannot duplicate an existing turn.
    nonisolated private static func quietMicSegments(
        levels: [Float], samples: [Float], sampleRate: Double,
        hop: Int, gap: Int, threshold: Float
    ) -> [SpeechSegment] {
        let floor: Float = 0.0008
        var result: [SpeechSegment] = []
        var start = 0
        var last = -1
        var peak: Float = 0
        var active = 0
        for i in 0...levels.count {
            if i < levels.count, levels[i] >= floor {
                if active == 0 { start = i }
                active += 1
                peak = max(peak, levels[i])
                last = i
                continue
            }
            guard active > 0, i == levels.count || i - last >= gap else { continue }
            defer { active = 0; peak = 0 }
            let lo = start * hop
            let hi = (last + 1) * hop
            let duration = Double(hi - lo) / sampleRate
            guard peak < threshold, peak >= 0.002,
                  (0.5...8).contains(duration), Double(active * hop) >= 0.30 * sampleRate,
                  sampleRate == 16_000 else { continue }
            let candidate = Array(samples[lo..<hi])
            guard AudioSignalRecovery.hasSpeechLikeModulation(samples: candidate, sampleRate: sampleRate),
                  hasVoicedFrames(candidate) else { continue }
            // Preserve soft consonants around the detected vowels.
            let pad = Int(0.15 * sampleRate)
            result.append(SpeechSegment(
                start: Double(max(0, lo - pad)) / sampleRate,
                end: Double(min(samples.count, hi + pad)) / sampleRate,
                recoveredQuietSpeech: true
            ))
        }
        return result
    }

    /// Reject intermittent broadband noise that also passes the modulation
    /// check. Look for at least 240 ms of periodic energy in 30 ms frames.
    /// At 16 kHz, lags of 40...200 samples cover pitches of 400...80 Hz.
    nonisolated private static func hasVoicedFrames(_ samples: [Float]) -> Bool {
        let size = 480
        var frame = [Float](repeating: 0, count: size)
        // Require a changing pitch as well. A pulsed tone can have both
        // strong modulation and a strong but fixed periodic component.
        var firstLag: Int?
        var varyingFrames = 0
        var voiced = 0
        for offset in stride(from: 0, through: samples.count - size, by: size) {
            let mean = samples[offset..<(offset + size)].reduce(0, +) / Float(size)
            for i in frame.indices { frame[i] = samples[offset + i] - mean }
            let energy = frame.reduce(Float.zero) { $0 + $1 * $1 }
            guard energy >= Float(size) * 0.0008 * 0.0008 else { continue }
            let period = frame.withUnsafeBufferPointer { buffer -> Int? in
                guard let base = buffer.baseAddress else { return nil }
                var best = 0.55 * energy
                var period: Int?
                for lag in stride(from: 40, through: 200, by: 2) {
                    var correlation: Float = 0
                    vDSP_dotpr(base, 1, base + lag, 1, &correlation, vDSP_Length(size - lag))
                    if correlation > best {
                        best = correlation
                        period = lag
                    }
                }
                return period
            }
            guard let period else { continue }
            if firstLag == nil { firstLag = period }
            if let firstLag, abs(firstLag - period) >= 6 { varyingFrames += 1 }
            voiced += 1
            if voiced >= 8 && varyingFrames >= 3 { return true }
        }
        return false
    }
}
