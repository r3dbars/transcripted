// SpeechLikeTrackScanner.swift
// Where a recorded track rises and falls like speech, read straight from disk
// in bounded windows at the file's own sample rate.
//
// The low-speech skip calls this right before it deletes a meeting, so a
// wrong "no speech" loses the person's recording. Every doubt therefore comes
// back as nil, which the caller treats as "keep": a file that won't open, an
// unusable format, an empty file, a read error, a read that makes no progress,
// or a frame total that doesn't match the file's length.

import Foundation
import AVFoundation
import Accelerate

/// What the scanner reads from. `AVAudioFile` in the app; tests wrap one to
/// fake a short or broken read.
protocol SpeechLikeScanSource: AnyObject {
    var length: AVAudioFramePosition { get }
    var processingFormat: AVAudioFormat { get }
    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws
}

extension AVAudioFile: SpeechLikeScanSource {}

enum SpeechLikeTrackScanner {
    typealias Span = (start: TimeInterval, end: TimeInterval)

    struct Scan {
        /// The track's length from its header.
        let duration: TimeInterval
        /// Speech-like stretches. Always empty when `duration` was over the
        /// scan limit, because nothing was read.
        let spans: [Span]
    }

    /// Audio is read, and the quiet floor is judged, in windows this long.
    /// Peak memory is one window of samples (about 11 MB for 48 kHz stereo).
    static let windowSeconds: Double = 30
    /// Syllables rise and fall over roughly 100-300 ms, so 30 ms frames
    /// resolve them.
    static let frameDuration: Double = 0.030
    /// Each window's quiet floor is its 5th-percentile frame: the pauses
    /// between words, or the room tone under them. Judged per window, so a
    /// fan that starts halfway through a long recording, or a noise floor
    /// that drifts, can't raise the bar for speech elsewhere. Low enough that
    /// a window half quiet talk, half louder fan still takes its floor from
    /// the pauses in the talk.
    static let floorPercentile: Double = 0.05
    /// Frames under this (about -100 dBFS) are digital silence: a dropout,
    /// a muted call, the start before the mic opened. They're left out of
    /// the floor, so a few seconds of zeros can't drop the bar to nothing
    /// and make the room tone around them count as speech.
    static let digitalSilenceFrameRMS: Float = 0.00001
    /// A frame is speech-like when it's this far over its window's floor
    /// (2.5x amplitude, about 8 dB)...
    static let loudnessOverFloor: Float = 2.5
    /// ...and over this absolute level, so digital near-silence with a
    /// slightly noisier patch never counts.
    static let minimumFrameRMS: Float = 0.0004
    /// A frame this loud (about -50 dBFS, the mic's lowest speech threshold)
    /// counts whatever its window's floor. Continuous or compressed speech
    /// barely dips between words, so it never clears its own floor by much;
    /// this keeps it. Steady noise this loud is kept too, on purpose: a fan
    /// or HVAC is skipped only when it's flat AND under this level.
    static let steadySpeechFrameRMS: Float = 0.003
    /// Speech-like frames must add up to at least this much audio.
    static let minimumSpeechLikeDuration: Double = 0.30

    /// Scans the track at `url`. Past `maximumDuration` it reads nothing and
    /// returns the length with no spans; the caller decides on length alone.
    static func scan(url: URL, maximumDuration: TimeInterval) -> Scan? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        return scan(file, maximumDuration: maximumDuration)
    }

    static func scan(_ source: SpeechLikeScanSource, maximumDuration: TimeInterval) -> Scan? {
        let format = source.processingFormat
        let sampleRate = format.sampleRate
        guard AudioRecordingFormatPolicy.isUsableSampleRate(sampleRate),
              format.channelCount > 0,
              source.length > 0 else { return nil }
        let duration = Double(source.length) / sampleRate
        guard duration <= maximumDuration else { return Scan(duration: duration, spans: []) }
        let frameSize = max(1, Int(sampleRate * frameDuration))
        guard let frameRMS = frameRMS(of: source, frameSize: frameSize) else { return nil }
        let spans = speechLikeSpans(frameRMS: frameRMS, frameDuration: Double(frameSize) / sampleRate)
        return Scan(duration: duration, spans: spans)
    }

    /// The centered RMS of every whole 30 ms frame, mixed down to mono,
    /// reading one window at a time. Nil on any read that fails, returns
    /// nothing, returns more than asked, or ends short of the file's length.
    static func frameRMS(of source: SpeechLikeScanSource, frameSize: Int) -> [Float]? {
        let format = source.processingFormat
        let channels = Int(format.channelCount)
        let framesPerWindow = max(1, Int((windowSeconds / frameDuration).rounded()))
        let chunk = AVAudioFrameCount(frameSize * framesPerWindow)
        guard channels > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return nil }

        // Samples of a partial frame carry over to the next read.
        var mono = [Float](repeating: 0, count: Int(chunk) + frameSize)
        var centered = [Float](repeating: 0, count: frameSize)
        var pending = 0
        var rms: [Float] = []
        rms.reserveCapacity(Int(source.length / Int64(frameSize)) + 1)
        var framesRead: Int64 = 0

        while framesRead < source.length {
            let asked = AVAudioFrameCount(min(Int64(chunk), source.length - framesRead))
            do {
                try source.read(into: buffer, frameCount: asked)
            } catch {
                return nil
            }
            let got = Int(buffer.frameLength)
            guard got > 0, got <= Int(asked), let channelData = buffer.floatChannelData else { return nil }

            mono.withUnsafeMutableBufferPointer { monoBuffer in
                guard let monoBase = monoBuffer.baseAddress else { return }
                let destination = monoBase + pending
                let count = vDSP_Length(got)
                destination.update(from: channelData[0], count: got)
                if channels > 1 {
                    for channel in 1..<channels {
                        vDSP_vadd(destination, 1, channelData[channel], 1, destination, 1, count)
                    }
                    var scale = 1 / Float(channels)
                    vDSP_vsmul(destination, 1, &scale, destination, 1, count)
                }
                let available = pending + got
                let wholeFrames = available / frameSize
                centered.withUnsafeMutableBufferPointer { centeredBuffer in
                    guard let centeredBase = centeredBuffer.baseAddress else { return }
                    let length = vDSP_Length(frameSize)
                    for frame in 0..<wholeFrames {
                        let start = monoBase + frame * frameSize
                        var mean: Float = 0
                        vDSP_meanv(start, 1, &mean, length)
                        var negativeMean = -mean
                        vDSP_vsadd(start, 1, &negativeMean, centeredBase, 1, length)
                        var meanSquare: Float = 0
                        vDSP_measqv(centeredBase, 1, &meanSquare, length)
                        rms.append(meanSquare.squareRoot())
                    }
                }
                pending = available - wholeFrames * frameSize
                if pending > 0 && wholeFrames > 0 {
                    monoBase.update(from: monoBase + wholeFrames * frameSize, count: pending)
                }
            }
            framesRead += Int64(got)
        }
        guard framesRead == source.length else { return nil }
        return rms
    }

    /// Runs of speech-like frames as time ranges. A frame counts when it
    /// clears its own window's bar (`loudnessOverFloor` times the window's
    /// floor, and `minimumFrameRMS`) or `steadySpeechFrameRMS`. A tail
    /// shorter than half a window joins the window before it, so a few
    /// seconds at the end don't get a floor of their own. Empty unless the
    /// frames add up to `minimumSpeechLikeDuration`.
    static func speechLikeSpans(frameRMS: [Float], frameDuration: Double) -> [Span] {
        let count = frameRMS.count
        let requiredFrames = Int((minimumSpeechLikeDuration / Self.frameDuration).rounded(.up))
        guard count >= requiredFrames else { return [] }
        let framesPerWindow = max(1, Int((windowSeconds / Self.frameDuration).rounded()))

        var speechLike = [Bool](repeating: false, count: count)
        var windowStart = 0
        while windowStart < count {
            var windowEnd = min(count, windowStart + framesPerWindow)
            if count - windowEnd < framesPerWindow / 2 { windowEnd = count }
            let audible = frameRMS[windowStart..<windowEnd].filter { $0 >= digitalSilenceFrameRMS }.sorted()
            let floor = audible.isEmpty
                ? 0
                : audible[min(audible.count - 1, Int(Double(audible.count) * floorPercentile))]
            let bar = max(minimumFrameRMS, floor * loudnessOverFloor)
            for frame in windowStart..<windowEnd {
                speechLike[frame] = frameRMS[frame] >= bar || frameRMS[frame] >= steadySpeechFrameRMS
            }
            windowStart = windowEnd
        }

        var spans: [Span] = []
        var total = 0
        var runStart: Int?
        for frame in 0...count {
            if frame < count && speechLike[frame] {
                total += 1
                if runStart == nil { runStart = frame }
            } else if let start = runStart {
                spans.append((start: Double(start) * frameDuration, end: Double(frame) * frameDuration))
                runStart = nil
            }
        }
        return total >= requiredFrames ? spans : []
    }
}
