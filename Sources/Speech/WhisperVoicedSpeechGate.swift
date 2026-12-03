// WhisperVoicedSpeechGate.swift
// Keeps Whisper from writing text for audio that has no voice in it.
//
// Whisper makes up confident text for silence, room tone, breaths and
// clicks: "Kiitos." in Finnish, "you" or "Thank you." in English, "..." in
// most languages. Its own signals don't catch it. Pinned WhisperKit 0.18
// never fills in the no-speech probability (it's always 0), and the made-up
// lines decode with an average log probability around -0.1, better than a lot
// of real speech, so a log-probability floor can't tell them apart.
//
// So the gate looks at the audio. Spoken words have voiced sounds (vowels,
// and consonants like m, n, l, j) that repeat at the speaker's pitch,
// 70-500 Hz, and hold that pitch for tens of milliseconds. Room tone, hiss,
// breaths, keyboard clicks and digital silence can line up for a frame or
// three by chance, but not for a steady run. A segment without one run of
// `minimumVoicedRun` steady-pitch frames has no voice in it.
//
// The measure is a normalized autocorrelation, so it doesn't care how loud
// the audio is. That matters because the meeting mic path boosts quiet
// segments up to 12x before STT. Zero padding carries no evidence either way.
// A steady tone in the pitch range (electrical hum with strong harmonics)
// does count as voiced; it gets the old behavior, never worse.

import Accelerate
import Foundation

enum WhisperVoicedSpeechGate {
    static let sampleRate: Double = 16_000
    /// Frame compared against itself one pitch period later (20 ms).
    static let frameSamples = 320
    /// Frames start every 10 ms.
    static let hopSamples = 160
    /// Shortest pitch period: 500 Hz.
    static let minimumLag = 32
    /// Longest pitch period: 70 Hz.
    static let maximumLag = 228
    /// Correlation at the pitch period for a frame to count as voiced.
    static let voicedCorrelation: Float = 0.7
    /// How far the pitch period may drift from one frame to the next and
    /// still be the same voice.
    static let pitchDriftTolerance: Float = 0.15
    /// Consecutive steady-pitch frames that make a segment voiced: 60 ms of
    /// audio. Over 90 minutes of synthetic room tone, hiss, rumble, breaths
    /// and typing the longest chance run was 2 frames. On real meeting audio
    /// (AMI headset mix) every annotated turn over 2 s passed, 98% of 1-2 s
    /// turns and 85% of turns under 0.5 s; most of the rest were backchannels
    /// Whisper wrote nothing for.
    static let minimumVoicedRun = 5
    /// Samples needed to evaluate one complete minimum-length pitch run.
    /// Decoder-window evidence borrows this much boundary context so cutting
    /// a short real word in half cannot make both halves look unvoiced.
    static let minimumVoicedSupportSamples = frameSamples + maximumLag + 1
        + (minimumVoicedRun - 1) * hopSamples
    /// Frames quieter than this after filtering carry no evidence either way:
    /// zero padding, or a fade into digital silence.
    static let minimumFrameRMS: Float = 0.000_05

    /// Whether `samples` (16 kHz mono) hold a voice. Stops reading at the
    /// first run long enough to say yes.
    static func hasVoicedSpeech(_ samples: [Float]) -> Bool {
        longestVoicedRun(samples, stopAt: minimumVoicedRun) >= minimumVoicedRun
    }

    /// A decoder window can borrow its input without copying the entire window.
    static func hasVoicedSpeech(_ samples: ArraySlice<Float>) -> Bool {
        longestVoicedRun(samples, stopAt: minimumVoicedRun) >= minimumVoicedRun
    }

    /// Audio filtered and scanned per block, so an hour-long segment costs
    /// a few hundred kilobytes, not a filtered copy of the whole thing.
    static let blockSamples = 160_000
    /// Give the existing five-frame early stop a chance after half a second
    /// of input, before filtering and summing the rest of the first block.
    private static let firstScanSamples = 8_000

    /// Longest run of consecutive voiced frames with a steady pitch, counting
    /// no further than `stopAt`.
    static func longestVoicedRun(_ samples: [Float], stopAt: Int = .max) -> Int {
        longestVoicedRun(samples[...], stopAt: stopAt)
    }

    private static func longestVoicedRun(_ samples: ArraySlice<Float>, stopAt: Int) -> Int {
        guard samples.count >= frameSamples + maximumLag + 1, stopAt > 0 else { return 0 }

        // Exact digital silence leaves every filter and frame at zero. A
        // nonzero final sample rules it out without a second pass over speech.
        if samples.last == 0 && !samples.contains(where: { $0 != 0 }) { return 0 }

        // Band-pass to 120 Hz-1 kHz. The high-pass (run twice for a steep
        // edge) drops room rumble and DC, which otherwise line up into a
        // fake long pitch period. A low voice's fundamental goes with it, but
        // its harmonics repeat at the same period, so the pitch peak stays.
        // The low-pass drops hiss, which would bury that peak in a noisy room.
        var filterDelay = [Float](repeating: 0, count: 2 * filterSectionCount + 2)
        var scan = RunScan(stopAt: stopAt)
        // Filtered audio from the next unscanned frame's start onward.
        var pending: [Float] = []
        pending.reserveCapacity(min(samples.count, blockSamples) + frameSamples + maximumLag + 1)
        var squareSums: [Double] = []
        squareSums.reserveCapacity(min(samples.count, blockSamples) + frameSamples + maximumLag + 2)
        var blockStart = samples.startIndex
        while blockStart < samples.endIndex, scan.longest < stopAt {
            let blockEnd = min(samples.endIndex, blockStart + blockSamples)
            let carriedSamples = pending.count
            let probePrefix = blockStart == samples.startIndex && stopAt == minimumVoicedRun
                && blockEnd - blockStart > firstScanSamples
            let initialEnd = probePrefix ? blockStart + firstScanSamples : blockEnd
            pending.append(contentsOf: samples[blockStart..<initialEnd])
            ensureSquareSumsCapacity(&squareSums, count: pending.count + 1)
            var frameStart = 0
            var filteredEnd = carriedSamples
            var summedEnd = 0
            if probePrefix {
                applyBandPassFilter(to: &pending, range: 0..<firstScanSamples, delay: &filterDelay)
                accumulateSquares(in: pending, range: 0..<firstScanSamples, sums: &squareSums)
                frameStart = scan.scanFrames(in: pending, sums: squareSums, from: 0, through: firstScanSamples)
                if scan.longest >= stopAt { return scan.longest }
                pending.append(contentsOf: samples[initialEnd..<blockEnd])
                ensureSquareSumsCapacity(&squareSums, count: pending.count + 1)
                filteredEnd = firstScanSamples
                summedEnd = firstScanSamples
            }
            applyBandPassFilter(to: &pending, range: filteredEnd..<pending.count, delay: &filterDelay)
            // Resume with the same filter state, frame grid, and squared-energy
            // prefix sum the full block would have used.
            accumulateSquares(in: pending, range: summedEnd..<pending.count, sums: &squareSums)
            let nextFrame = scan.scanFrames(in: pending, sums: squareSums, from: frameStart, through: pending.count)
            pending.removeFirst(nextFrame)
            blockStart = blockEnd
        }
        return scan.longest
    }

    private static func ensureSquareSumsCapacity(_ sums: inout [Double], count: Int) {
        if sums.count < count {
            sums.append(contentsOf: repeatElement(0, count: count - sums.count))
        }
        sums[0] = 0
    }

    private static func accumulateSquares(in buffer: [Float], range: Range<Int>, sums: inout [Double]) {
        guard !range.isEmpty else { return }
        // Running sum of squares, so each lag's energy is one subtraction.
        buffer.withUnsafeBufferPointer { src in
            sums.withUnsafeMutableBufferPointer { dst in
                guard let srcBase = src.baseAddress, let dstBase = dst.baseAddress else { return }
                var running = dstBase[range.lowerBound]
                for index in range {
                    let sample = srcBase[index]
                    running += Double(sample * sample)
                    dstBase[index + 1] = running
                }
            }
        }
    }

    /// Run-length state carried from one block to the next.
    private struct RunScan {
        let stopAt: Int
        var longest = 0
        var run = 0
        var previousLag = 0
        var correlations = [Float](repeating: 0, count: maximumLag + 2)
        var dots = [Float](repeating: 0, count: lagWindowCount)

        init(stopAt: Int) {
            self.stopAt = stopAt
        }

        /// Scans every whole frame in `buffer`, which starts at a frame
        /// boundary, and returns where the next frame starts.
        mutating func scanFrames(in buffer: [Float], sums: [Double], from frameStart: Int, through end: Int) -> Int {
            var start = frameStart
            buffer.withUnsafeBufferPointer { pointer in
                sums.withUnsafeBufferPointer { sumsPointer in
                    guard let base = pointer.baseAddress, let sumsBase = sumsPointer.baseAddress else { return }
                    while start + frameSamples + maximumLag + 1 <= end, longest < stopAt {
                        defer { start += hopSamples }
                        let energy = sumsBase[start + frameSamples] - sumsBase[start]
                        let rms = Float((energy / Double(frameSamples)).squareRoot())
                        guard rms >= minimumFrameRMS,
                              let lag = pitchLag(
                                  base: base,
                                  start: start,
                                  energy: energy,
                                  sumsBase: sumsBase,
                                  dots: &dots,
                                  correlations: &correlations
                              ) else {
                            run = 0
                            continue
                        }
                        let drift = abs(Float(lag - previousLag))
                        if run > 0, drift <= pitchDriftTolerance * Float(previousLag) {
                            run += 1
                        } else {
                            run = 1
                        }
                        previousLag = lag
                        longest = max(longest, run)
                    }
                }
            }
            return start
        }
    }

    private static let lagWindowStart = minimumLag - 1
    private static let lagWindowEnd = maximumLag + 1
    private static let lagWindowCount = lagWindowEnd - lagWindowStart + 1
    private static let minimumCorrelationSquaredMargin = Double(voicedCorrelation) * Double(voicedCorrelation) * 0.999

    /// The frame's pitch period: the lag of the strongest peak in its
    /// normalized autocorrelation between the shortest and longest period,
    /// or nil when no peak reaches `voicedCorrelation`. Noise that only
    /// decays from lag 0 has no peak.
    private static func pitchLag(
        base: UnsafePointer<Float>,
        start: Int,
        energy: Double,
        sumsBase: UnsafePointer<Double>,
        dots: inout [Float],
        correlations: inout [Float]
    ) -> Int? {
        guard energy > 0 else { return nil }
        let frame = base + start
        let lagStart = lagWindowStart
        let lagCount = lagWindowCount
        let minRatioSq = minimumCorrelationSquaredMargin

        return dots.withUnsafeMutableBufferPointer { dotsBuffer -> Int? in
            guard let dotsPtr = dotsBuffer.baseAddress else { return nil }
            // Single SIMD cross-correlation across all 199 candidate lags.
            vDSP_conv(
                frame + lagStart, 1,
                frame, 1,
                dotsPtr, 1,
                vDSP_Length(lagCount),
                vDSP_Length(frameSamples)
            )

            // Fast pass: check whether any candidate lag clears the squared
            // correlation floor before writing `correlations` or taking sqrts.
            let shiftedBase = sumsBase + start + lagStart
            let threshEnergy = minRatioSq * energy
            var hasCandidate = false
            for offset in 0..<lagCount {
                let dot = dotsPtr[offset]
                if dot > 0 {
                    let shiftedEnergy = shiftedBase[offset + frameSamples] - shiftedBase[offset]
                    let dotD = Double(dot)
                    if dotD * dotD >= threshEnergy * shiftedEnergy {
                        hasCandidate = true
                        break
                    }
                }
            }
            guard hasCandidate else { return nil }

            return correlations.withUnsafeMutableBufferPointer { corrBuffer -> Int? in
                guard let corrPtr = corrBuffer.baseAddress else { return nil }
                for offset in 0..<lagCount {
                    let dot = dotsPtr[offset]
                    let lag = lagStart + offset
                    if dot > 0 {
                        let shiftedEnergy = shiftedBase[offset + frameSamples] - shiftedBase[offset]
                        let denomSq = energy * shiftedEnergy
                        let dotD = Double(dot)
                        if denomSq > 0, dotD * dotD >= minRatioSq * denomSq {
                            corrPtr[lag] = Float(dotD / denomSq.squareRoot())
                        } else {
                            corrPtr[lag] = 0
                        }
                    } else {
                        corrPtr[lag] = 0
                    }
                }

                var bestLag: Int?
                var bestValue = voicedCorrelation
                for lag in minimumLag...maximumLag {
                    let value = corrPtr[lag]
                    if value >= bestValue, value >= corrPtr[lag - 1], value >= corrPtr[lag + 1] {
                        bestValue = value
                        bestLag = lag
                    }
                }
                return bestLag
            }
        }
    }

    private static let filterSectionCount = 3

    /// Three cascaded RBJ biquads (2x 120 Hz high-pass, 1x 1 kHz low-pass,
    /// Q = 1/sqrt(2)) compiled into one Accelerate setup. Read-only after init.
    private nonisolated(unsafe) static let bandPassSetup: vDSP_biquad_Setup = {
        let coefficients: [Double] =
            biquadHighPassCoefficients(cutoff: 120)
            + biquadHighPassCoefficients(cutoff: 120)
            + biquadLowPassCoefficients(cutoff: 1_000)
        guard let setup = vDSP_biquad_CreateSetup(coefficients, vDSP_Length(filterSectionCount)) else {
            preconditionFailure("Failed to create vDSP_biquad setup")
        }
        return setup
    }()

    private static func biquadTerms(_ cutoff: Double) -> (cosine: Double, alpha: Double) {
        let omega = 2 * Double.pi * cutoff / sampleRate
        return (cos(omega), sin(omega) / 2.0.squareRoot())
    }

    private static func biquadLowPassCoefficients(cutoff: Double) -> [Double] {
        let (cosine, alpha) = biquadTerms(cutoff)
        let a0 = 1 + alpha
        return [
            (1 - cosine) / 2 / a0,
            (1 - cosine) / a0,
            (1 - cosine) / 2 / a0,
            -2 * cosine / a0,
            (1 - alpha) / a0,
        ]
    }

    private static func biquadHighPassCoefficients(cutoff: Double) -> [Double] {
        let (cosine, alpha) = biquadTerms(cutoff)
        let a0 = 1 + alpha
        return [
            (1 + cosine) / 2 / a0,
            -(1 + cosine) / a0,
            (1 + cosine) / 2 / a0,
            -2 * cosine / a0,
            (1 - alpha) / a0,
        ]
    }

    private static func applyBandPassFilter(to samples: inout [Float], range: Range<Int>, delay: inout [Float]) {
        let count = range.count
        guard count > 0 else { return }
        samples.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let slice = base + range.lowerBound
            vDSP_biquad(bandPassSetup, &delay, slice, 1, slice, 1, vDSP_Length(count))
        }
    }
}
