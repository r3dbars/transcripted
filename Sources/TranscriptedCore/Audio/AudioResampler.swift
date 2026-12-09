// AudioResampler.swift
// Resamples Float32 mono audio from native sample rate to 16kHz for local speech processing.
// Pure Swift — linear interpolation, no dependencies.
// Ported from the earlier app-side AudioResampler.

import Foundation
import AVFoundation
import Accelerate

public enum AudioResampler {

    /// Resample mono Float32 audio from `inputRate` to `outputRate`.
    /// Uses linear interpolation — sufficient for speech (bandwidth << Nyquist at 16kHz).
    public static func resample(_ samples: [Float], from inputRate: Double, to outputRate: Double = 16000) -> [Float] {
        guard inputRate != outputRate, !samples.isEmpty else { return samples }
        guard AudioRecordingFormatPolicy.isUsableSampleRate(inputRate),
              AudioRecordingFormatPolicy.isUsableSampleRate(outputRate) else {
            return samples
        }

        let ratio = inputRate / outputRate
        let rawOutputCount = Double(samples.count) / ratio
        guard rawOutputCount.isFinite, rawOutputCount > 0, rawOutputCount <= Double(Int.max) else {
            return []
        }
        let outputCount = Int(rawOutputCount)
        guard outputCount > 0 else { return [] }

        var output = [Float](repeating: 0, count: outputCount)
        for i in 0..<outputCount {
            let srcIndex = Double(i) * ratio
            let lo = Int(srcIndex)
            let hi = min(lo + 1, samples.count - 1)
            let frac = Float(srcIndex - Double(lo))
            output[i] = samples[lo] + frac * (samples[hi] - samples[lo])
        }
        return output
    }

    /// Antialiased conversion for stopped in-memory microphone recordings.
    /// Feed bounded chunks and drain to end-of-stream so filter tails and short
    /// recordings survive. Each caller owns a converter per native-rate segment.
    public static func resampleForSpeech(_ samples: [Float], from inputRate: Double, to outputRate: Double = 16000) throws -> [Float] {
        guard AudioRecordingFormatPolicy.isUsableSampleRate(inputRate),
              AudioRecordingFormatPolicy.isUsableSampleRate(outputRate) else {
            throw SpeechConversionError.invalidFormat
        }
        guard !samples.isEmpty, inputRate != outputRate else { return samples }
        let expectedCount = Double(samples.count) * outputRate / inputRate
        guard expectedCount.isFinite, expectedCount < Double(Int.max),
              let sourceFormat = AVAudioFormat(standardFormatWithSampleRate: inputRate, channels: 1),
              let targetFormat = AVAudioFormat(standardFormatWithSampleRate: outputRate, channels: 1),
              let converter = AVAudioConverter(from: sourceFormat, to: targetFormat),
              let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: 4096),
              let destination = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 4096) else {
            throw SpeechConversionError.invalidFormat
        }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        var offset = 0
        var output: [Float] = []
        output.reserveCapacity(Int(expectedCount))
        while true {
            var conversionError: NSError?
            let previousOffset = offset
            let status = converter.convert(to: destination, error: &conversionError) { requestedFrames, inputStatus in
                guard offset < samples.count else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                let count = min(Int(requestedFrames), Int(source.frameCapacity), samples.count - offset)
                source.frameLength = AVAudioFrameCount(count)
                samples.withUnsafeBufferPointer { values in
                    source.floatChannelData![0].update(from: values.baseAddress! + offset, count: count)
                }
                offset += count
                inputStatus.pointee = .haveData
                return source
            }
            if let conversionError { throw conversionError }
            guard status != .error else { throw SpeechConversionError.conversionFailed }
            output.append(contentsOf: UnsafeBufferPointer(start: destination.floatChannelData![0], count: Int(destination.frameLength)))
            if status == .endOfStream { break }
            guard destination.frameLength > 0 || offset > previousOffset else {
                throw SpeechConversionError.noProgress
            }
        }
        return output
    }

    private enum SpeechConversionError: Error {
        case invalidFormat, conversionFailed, noProgress
    }

    /// Load a WAV file and return mono Float32 samples at the file's native sample rate.
    /// Converts stereo to mono by averaging channels.
    public static func loadWAV(url: URL) throws -> (samples: [Float], sampleRate: Double) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(min(file.length, 65_536))

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw NSError(domain: "AudioResampler", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create audio buffer"
            ])
        }

        let channelCount = Int(format.channelCount)
        guard channelCount > 0 else {
            throw NSError(domain: "AudioResampler", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Audio file has no readable channels"
            ])
        }

        // AVAudioFile may return fewer frames than requested before EOF,
        // including a partial final PCM block. Drain successive reads instead
        // of treating the first short read as the entire recording.
        var samples: [Float] = []
        samples.reserveCapacity(reservedSampleCount(forEstimatedFrames: Int(file.length)))
        var monoScratch = channelCount > 1 ? [Float](repeating: 0, count: Int(frameCount)) : []
        var channelDivisor = Float(channelCount)
        while file.framePosition < file.length {
            // One pool per read: AVAudioFile's autoreleased temporaries are
            // freed per chunk, not when the whole recording is loaded.
            try autoreleasepool {
                try file.read(into: buffer)
                let frameLength = Int(buffer.frameLength)
                guard frameLength > 0 else {
                    throw NSError(domain: "AudioResampler", code: 10, userInfo: [
                        NSLocalizedDescriptionKey: "Audio file read made no progress before end of file"
                    ])
                }
                guard let floatData = buffer.floatChannelData else {
                    throw NSError(domain: "AudioResampler", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "Failed to get float channel data"
                    ])
                }

                if channelCount == 1 {
                    samples.append(contentsOf: UnsafeBufferPointer(start: floatData[0], count: frameLength))
                } else {
                    // Average all channels to mono for each returned frame.
                    let n = vDSP_Length(frameLength)
                    monoScratch.withUnsafeMutableBufferPointer { monoBuf in
                        guard let dst = monoBuf.baseAddress else { return }
                        if channelCount == 2 {
                            vDSP_vadd(floatData[0], 1, floatData[1], 1, dst, 1, n)
                        } else {
                            dst.update(from: floatData[0], count: frameLength)
                            for ch in 1..<channelCount {
                                vDSP_vadd(dst, 1, floatData[ch], 1, dst, 1, n)
                            }
                        }
                        vDSP_vsdiv(dst, 1, &channelDivisor, dst, 1, n)
                        samples.append(contentsOf: UnsafeBufferPointer(start: dst, count: frameLength))
                    }
                }
            }
        }

        return (samples, format.sampleRate)
    }

    /// Capacity to reserve for a decode whose frame count is only an
    /// estimate. `AVAudioFile.length` is exact for PCM but not for AAC/MP3
    /// (priming and VBR drift), and one sample past the reservation doubles
    /// a whole-meeting array (about 220 MB per hour at 16 kHz) while the old
    /// copy is still live. The headroom is never written for an exact
    /// estimate, so its pages stay untouched; the samples are unchanged.
    static func reservedSampleCount(forEstimatedFrames frames: Int) -> Int {
        guard frames > 0 else { return 0 }
        return frames + max(4_096, frames / 100)
    }

    /// Load a WAV file and return mono Float32 samples resampled to 16kHz.
    /// Uses AVAudioConverter for hardware-accelerated resampling with anti-aliasing.
    public static func loadAndResample(url: URL, targetRate: Double = 16000) throws -> [Float] {
        return try MeetingPipelineTimings.measure(.resample) {
            try convertToMono(url: url, targetRate: targetRate)
        }
    }

    /// Hardware-accelerated resampling via AVAudioConverter.
    /// Handles channel mixing (stereo→mono) and sample rate conversion in one pass
    /// using Apple's polyphase anti-aliasing filter (vDSP under the hood).
    ///
    /// Uses a single convert() call with a streaming input block that reads chunks
    /// from the file on demand. This avoids the AVAudioConverter terminal state bug
    /// where signaling .endOfStream between chunks causes the converter to stop
    /// processing subsequent data.
    private static func convertToMono(url: URL, targetRate: Double) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let srcFormat = file.processingFormat

        // Guard against empty audio files (e.g., mic device thrashing during recording)
        guard file.length > 0 else {
            throw PipelineError.emptyAudioFile
        }
        guard file.length <= Int64(AVAudioFrameCount.max) else {
            throw NSError(domain: "AudioResampler", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "Audio file is too large to resample safely"
            ])
        }
        guard AudioRecordingFormatPolicy.isUsableSampleRate(srcFormat.sampleRate),
              AudioRecordingFormatPolicy.isUsableSampleRate(targetRate),
              srcFormat.channelCount > 0 else {
            throw NSError(domain: "AudioResampler", code: 8, userInfo: [
                NSLocalizedDescriptionKey: "Audio file has an invalid sample rate or channel count"
            ])
        }
        let srcFrames = AVAudioFrameCount(file.length)

        // Short-circuit if already at target format
        if srcFormat.sampleRate == targetRate && srcFormat.channelCount == 1 {
            return try loadWAV(url: url).samples
        }

        guard let dstFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetRate,
            channels: 1,
            interleaved: false
        ) else {
            throw NSError(domain: "AudioResampler", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create target audio format (\(targetRate)Hz mono)"
            ])
        }

        guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            throw NSError(domain: "AudioResampler", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create AVAudioConverter (\(srcFormat.sampleRate)Hz \(srcFormat.channelCount)ch → \(targetRate)Hz mono)"
            ])
        }

        let ratio = targetRate / srcFormat.sampleRate
        let totalDstFrameCount = Double(srcFrames) * ratio + 64
        guard totalDstFrameCount.isFinite,
              totalDstFrameCount > 0,
              totalDstFrameCount <= Double(AVAudioFrameCount.max),
              totalDstFrameCount * Double(MemoryLayout<Float>.stride) <= Double(UInt32.max) else {
            throw NSError(domain: "AudioResampler", code: 9, userInfo: [
                NSLocalizedDescriptionKey: "Converted audio frame count is unsafe"
            ])
        }

        let outputCapacity = Int(totalDstFrameCount)
        var output = [Float]()
        output.reserveCapacity(reservedSampleCount(forEstimatedFrames: outputCapacity))

        // Read chunks from the file on demand inside the input block.
        // The converter calls this block repeatedly until we signal .endOfStream,
        // keeping the converter in a continuous state (no terminal state between chunks).
        let chunkDuration: Double = 30.0  // seconds per read
        let chunkFrames = min(srcFrames, AVAudioFrameCount(srcFormat.sampleRate * chunkDuration))
        let outputChunkFrames = AVAudioFrameCount(targetRate * 30.0)
        guard let dstBuffer = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outputChunkFrames) else {
            throw NSError(domain: "AudioResampler", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create destination audio buffer"
            ])
        }
        guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: chunkFrames) else {
            throw NSError(domain: "AudioResampler", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Buffer allocation failed during resampling at frame 0/\(file.length)"
            ])
        }

        var inputBlockError: Error?
        var didSignalEndOfStream = false
        // One pool per 30 s output chunk, so converter and file-read
        // temporaries are freed as the recording streams through.
        while try autoreleasepool(invoking: { () throws -> Bool in
            dstBuffer.frameLength = 0

            var conversionError: NSError?
            let status = converter.convert(to: dstBuffer, error: &conversionError) { _, outStatus in
                guard !didSignalEndOfStream else {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                guard file.framePosition < file.length else {
                    didSignalEndOfStream = true
                    outStatus.pointee = .endOfStream
                    return nil
                }

                let framesToRead = min(chunkFrames, AVAudioFrameCount(file.length - file.framePosition))
                srcBuffer.frameLength = 0

                do {
                    try file.read(into: srcBuffer, frameCount: framesToRead)
                } catch {
                    inputBlockError = error
                    didSignalEndOfStream = true
                    outStatus.pointee = .endOfStream
                    return nil
                }

                outStatus.pointee = .haveData
                return srcBuffer
            }

            if status == .error, let conversionError {
                throw conversionError
            }

            if let inputBlockError { throw inputBlockError }

            if dstBuffer.frameLength > 0 {
                guard let floatData = dstBuffer.floatChannelData else {
                    throw NSError(domain: "AudioResampler", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "Failed to get float channel data from converted buffer"
                    ])
                }
                output.append(contentsOf: UnsafeBufferPointer(start: floatData[0], count: Int(dstBuffer.frameLength)))
            }

            return !(didSignalEndOfStream && dstBuffer.frameLength == 0)
        }) {}

        // Validate output length — catch silent truncation from converter issues
        let expectedMinFrames = Int(Double(srcFrames) * ratio * 0.9)
        if output.count < expectedMinFrames {
            AppLogger.transcription.warning("Audio resampling produced fewer frames than expected", [
                "expected": "\(expectedMinFrames)", "actual": "\(output.count)", "source": url.lastPathComponent
            ])
        }

        return output
    }

    /// Extract a time slice from samples array.
    /// Returns samples between startTime and endTime (in seconds) at the given sample rate.
    public static func extractSlice(
        from samples: [Float],
        sampleRate: Double,
        startTime: Double,
        endTime: Double
    ) -> [Float] {
        guard AudioRecordingFormatPolicy.isUsableSampleRate(sampleRate),
              startTime.isFinite,
              endTime.isFinite else {
            return []
        }
        let rawStartSample = startTime * sampleRate
        let rawEndSample = endTime * sampleRate
        guard rawStartSample.isFinite,
              rawEndSample.isFinite,
              rawStartSample >= Double(Int.min),
              rawEndSample >= Double(Int.min),
              rawStartSample <= Double(Int.max),
              rawEndSample <= Double(Int.max) else {
            return []
        }
        let startSample = max(0, Int(rawStartSample))
        let endSample = min(samples.count, Int(rawEndSample))
        guard startSample < endSample else { return [] }
        return Array(samples[startSample..<endSample])
    }
}
