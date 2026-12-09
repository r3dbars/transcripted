import Accelerate
import AVFoundation
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

protocol MeetingAudioFileConverting {
    func convertWAVToM4A(sourceURL: URL, destinationURL: URL) async throws
}

protocol MeetingAudioFileValidating {
    func isUsableAudioFile(at url: URL, fileManager: FileManager) -> Bool
    func isCompleteReplacement(at url: URL, for sourceURL: URL, fileManager: FileManager) -> Bool
}

protocol MeetingAudioPlaybackMixing {
    func createPlaybackWAV(
        microphoneURL: URL,
        systemURL: URL,
        destinationURL: URL,
        fileManager: FileManager
    ) async throws
}

struct AVFoundationMeetingAudioConverter: MeetingAudioFileConverting {
    func convertWAVToM4A(sourceURL: URL, destinationURL: URL) async throws {
        let asset = AVURLAsset(url: sourceURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw MeetingAudioStorageError.exportSessionUnavailable
        }

        session.shouldOptimizeForNetworkUse = false

        try await session.export(to: destinationURL, as: .m4a)
    }
}

struct AVFoundationMeetingAudioPlaybackMixer: MeetingAudioPlaybackMixing {
    private static let chunkFrames: AVAudioFrameCount = 65_536
    private static let systemGain: Float = 0.95
    private static let microphoneGain: Float = 0.90

    func createPlaybackWAV(
        microphoneURL: URL,
        systemURL: URL,
        destinationURL: URL,
        fileManager: FileManager
    ) async throws {
        try mix(
            microphoneURL: microphoneURL,
            systemURL: systemURL,
            destinationURL: destinationURL,
            fileManager: fileManager
        )
    }

    private func mix(
        microphoneURL: URL,
        systemURL: URL,
        destinationURL: URL,
        fileManager: FileManager
    ) throws {
        let microphoneFile = try AVAudioFile(forReading: microphoneURL)
        let systemFile = try AVAudioFile(forReading: systemURL)
        let microphoneFormat = microphoneFile.processingFormat
        let systemFormat = systemFile.processingFormat

        let outputChannelCount = max(
            1,
            Int(max(microphoneFormat.channelCount, systemFormat.channelCount))
        )
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: systemFormat.sampleRate,
            channels: AVAudioChannelCount(outputChannelCount),
            interleaved: false
        ) else {
            throw MeetingAudioStorageError.mixBufferAllocationFailed
        }

        try? fileManager.removeItem(at: destinationURL)
        do {
            let outputFile = try AVAudioFile(
                forWriting: destinationURL,
                settings: outputFormat.settings,
                commonFormat: outputFormat.commonFormat,
                interleaved: outputFormat.isInterleaved
            )

            var microphoneDone = false
            var systemDone = false
            let microphoneReader = try MixInputReader(file: microphoneFile, outputFormat: outputFormat)
            let systemReader = try MixInputReader(file: systemFile, outputFormat: outputFormat)
            guard let outputBuffer = AVAudioPCMBuffer(
                pcmFormat: outputFormat,
                frameCapacity: Self.chunkFrames
            ) else {
                throw MeetingAudioStorageError.mixBufferAllocationFailed
            }

            while !microphoneDone || !systemDone {
                try autoreleasepool {
                    let microphoneBuffer = try microphoneReader.read(maximumFrames: Self.chunkFrames)
                    let systemBuffer = try systemReader.read(maximumFrames: Self.chunkFrames)

                    microphoneDone = microphoneBuffer == nil
                    systemDone = systemBuffer == nil

                    let frameCount = max(
                        Int(microphoneBuffer?.frameLength ?? 0),
                        Int(systemBuffer?.frameLength ?? 0)
                    )
                    guard frameCount > 0 else { return }

                    outputBuffer.frameLength = AVAudioFrameCount(frameCount)

                    mix(
                        microphoneBuffer: microphoneBuffer,
                        systemBuffer: systemBuffer,
                        outputBuffer: outputBuffer,
                        frameCount: frameCount,
                        outputChannelCount: outputChannelCount
                    )
                    try outputFile.write(from: outputBuffer)
                }
            }

            fileManager.restrictFileToOwnerOnly(at: destinationURL)
        } catch {
            try? fileManager.removeItem(at: destinationURL)
            throw error
        }
    }

    private func mix(
        microphoneBuffer: AVAudioPCMBuffer?,
        systemBuffer: AVAudioPCMBuffer?,
        outputBuffer: AVAudioPCMBuffer,
        frameCount: Int,
        outputChannelCount: Int
    ) {
        // Relative loudness cannot distinguish speaker bleed from independent
        // microphone speech. Keep both tracks, including quiet and overlapping
        // speech, at stable gains rather than gating entire blocks of the mic.
        // Buffer properties are read once per chunk, not per sample.
        let system = MixChunkView(systemBuffer), microphone = MixChunkView(microphoneBuffer)
        let output = MixChunkView(outputBuffer)
        guard let out = output.data else { return }
        let writable = max(0, min(frameCount, output.frameLength))
        guard writable > 0 else { return }
        withExtendedLifetime((microphoneBuffer, systemBuffer, outputBuffer)) {
            if !output.isInterleaved && !system.isInterleaved && !microphone.isInterleaved {
                let sysGainScalar = Self.systemGain
                let micGainScalar = Self.microphoneGain
                let sysGainVec = SIMD4<Float>(repeating: sysGainScalar)
                let micGainVec = SIMD4<Float>(repeating: micGainScalar)
                let lowVec = SIMD4<Float>(repeating: -0.98)
                let highVec = SIMD4<Float>(repeating: 0.98)
                let sysCount = system.data != nil ? min(writable, system.frameLength) : 0
                let micCount = microphone.data != nil ? min(writable, microphone.frameLength) : 0
                let activeCount = max(sysCount, micCount)

                for channel in 0..<outputChannelCount {
                    let dst = out[min(channel, output.channelCount - 1)]
                    if sysCount > 0 && micCount > 0, let sysData = system.data, let micData = microphone.data {
                        let sysPtr = sysData[system.channelCount == 1 ? 0 : min(channel, system.channelCount - 1)]
                        let micPtr = micData[microphone.channelCount == 1 ? 0 : min(channel, microphone.channelCount - 1)]
                        let overlap = min(sysCount, micCount)
                        let simdEnd = overlap & ~3
                        var i = 0
                        while i < simdEnd {
                            let s = SIMD4<Float>(sysPtr[i], sysPtr[i + 1], sysPtr[i + 2], sysPtr[i + 3])
                            let m = SIMD4<Float>(micPtr[i], micPtr[i + 1], micPtr[i + 2], micPtr[i + 3])
                            // Exact IEEE-754 multiply-then-add (no FMA) and NaN-safe clamp.
                            let mixed = (s * sysGainVec) + (m * micGainVec)
                            let clamped = pointwiseMin(highVec, pointwiseMax(lowVec, mixed))
                            dst[i] = clamped[0]
                            dst[i + 1] = clamped[1]
                            dst[i + 2] = clamped[2]
                            dst[i + 3] = clamped[3]
                            i += 4
                        }
                        while i < overlap {
                            dst[i] = limited((sysPtr[i] * sysGainScalar) + (micPtr[i] * micGainScalar))
                            i += 1
                        }
                        if sysCount > overlap {
                            Self.scaleAndClampPlanar(src: sysPtr + overlap, dst: dst + overlap, count: sysCount - overlap, gain: sysGainScalar, gainVec: sysGainVec, lowVec: lowVec, highVec: highVec)
                        } else if micCount > overlap {
                            Self.scaleAndClampPlanar(src: micPtr + overlap, dst: dst + overlap, count: micCount - overlap, gain: micGainScalar, gainVec: micGainVec, lowVec: lowVec, highVec: highVec)
                        }
                    } else if sysCount > 0, let sysData = system.data {
                        let sysPtr = sysData[system.channelCount == 1 ? 0 : min(channel, system.channelCount - 1)]
                        Self.scaleAndClampPlanar(src: sysPtr, dst: dst, count: sysCount, gain: sysGainScalar, gainVec: sysGainVec, lowVec: lowVec, highVec: highVec)
                    } else if micCount > 0, let micData = microphone.data {
                        let micPtr = micData[microphone.channelCount == 1 ? 0 : min(channel, microphone.channelCount - 1)]
                        Self.scaleAndClampPlanar(src: micPtr, dst: dst, count: micCount, gain: micGainScalar, gainVec: micGainVec, lowVec: lowVec, highVec: highVec)
                    }
                    if activeCount < writable {
                        vDSP_vclr(dst + activeCount, 1, vDSP_Length(writable - activeCount))
                    }
                }
                return
            }

            for channel in 0..<outputChannelCount {
                let destination = min(channel, output.channelCount - 1)
                for frame in 0..<writable {
                    let mixedSample = (system.sample(channel: channel, frame: frame) * Self.systemGain)
                        + (microphone.sample(channel: channel, frame: frame) * Self.microphoneGain)
                    if output.isInterleaved {
                        out[0][frame * output.channelCount + destination] = limited(mixedSample)
                    } else {
                        out[destination][frame] = limited(mixedSample)
                    }
                }
            }
        }
    }

    /// Plain-pointer view of one chunk's buffer; only valid while `mix` holds the buffers.
    private struct MixChunkView {
        let data: UnsafePointer<UnsafeMutablePointer<Float>>?
        let frameLength: Int
        let channelCount: Int
        let isInterleaved: Bool

        init(_ buffer: AVAudioPCMBuffer?) {
            guard let buffer, let channelData = buffer.floatChannelData else {
                (data, frameLength, channelCount, isInterleaved) = (nil, 0, 1, false)
                return
            }
            data = UnsafePointer(channelData)
            frameLength = Int(buffer.frameLength)
            channelCount = max(1, Int(buffer.format.channelCount))
            isInterleaved = buffer.format.isInterleaved
        }

        @inline(__always) func sample(channel: Int, frame: Int) -> Float {
            guard let data, frame >= 0, frame < frameLength else { return 0 }
            let sourceChannel = channelCount == 1 ? 0 : min(channel, channelCount - 1)
            return isInterleaved ? data[0][frame * channelCount + sourceChannel] : data[sourceChannel][frame]
        }
    }

    private func limited(_ sample: Float) -> Float {
        min(0.98, max(-0.98, sample))
    }

    private static func scaleAndClampPlanar(
        src: UnsafePointer<Float>,
        dst: UnsafeMutablePointer<Float>,
        count: Int,
        gain: Float,
        gainVec: SIMD4<Float>,
        lowVec: SIMD4<Float>,
        highVec: SIMD4<Float>
    ) {
        let simdEnd = count & ~3
        var i = 0
        while i < simdEnd {
            let v = SIMD4<Float>(src[i], src[i + 1], src[i + 2], src[i + 3])
            let clamped = pointwiseMin(highVec, pointwiseMax(lowVec, v * gainVec))
            dst[i] = clamped[0]
            dst[i + 1] = clamped[1]
            dst[i + 2] = clamped[2]
            dst[i + 3] = clamped[3]
            i += 4
        }
        while i < count {
            dst[i] = min(0.98, max(-0.98, src[i] * gain))
            i += 1
        }
    }

    private final class MixInputReader {
        private let file: AVAudioFile
        private let outputFormat: AVAudioFormat
        private let converter: AVAudioConverter?
        private var directReadBuffer: AVAudioPCMBuffer?
        private var convertedOutputBuffer: AVAudioPCMBuffer?
        private var sourceBuffer: AVAudioPCMBuffer?
        private var reusableConverterInput: ConverterInput?
        private var didReachInputEnd = false
        private var didReachOutputEnd = false

        init(file: AVAudioFile, outputFormat: AVAudioFormat) throws {
            self.file = file
            self.outputFormat = outputFormat
            if Self.formatsMatch(file.processingFormat, outputFormat) {
                self.converter = nil
            } else {
                guard let converter = AVAudioConverter(from: file.processingFormat, to: outputFormat) else {
                    throw MeetingAudioStorageError.unsupportedPlaybackMixFormat
                }
                self.converter = converter
            }
        }

        func read(maximumFrames: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
            guard !didReachOutputEnd else { return nil }
            guard let converter else {
                return try readDirect(maximumFrames: maximumFrames)
            }
            return try readConverted(maximumFrames: maximumFrames, converter: converter)
        }

        private func readDirect(maximumFrames: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
            let remainingFrames = file.length - file.framePosition
            guard remainingFrames > 0 else {
                didReachOutputEnd = true
                return nil
            }

            let framesToRead = min(AVAudioFramePosition(maximumFrames), remainingFrames)
            guard framesToRead > 0 else { return nil }
            let needed = AVAudioFrameCount(framesToRead)
            let buffer: AVAudioPCMBuffer
            if let existing = directReadBuffer, existing.frameCapacity >= needed {
                buffer = existing
            } else {
                guard let allocated = AVAudioPCMBuffer(
                    pcmFormat: outputFormat,
                    frameCapacity: max(needed, maximumFrames)
                ) else {
                    return nil
                }
                directReadBuffer = allocated
                buffer = allocated
            }
            buffer.frameLength = 0

            try file.read(into: buffer, frameCount: needed)
            if buffer.frameLength == 0 {
                didReachOutputEnd = true
                return nil
            }
            return buffer
        }

        private func readConverted(
            maximumFrames: AVAudioFrameCount,
            converter: AVAudioConverter
        ) throws -> AVAudioPCMBuffer? {
            let outputBuffer: AVAudioPCMBuffer
            if let existing = convertedOutputBuffer, existing.frameCapacity >= maximumFrames {
                outputBuffer = existing
            } else {
                guard let allocated = AVAudioPCMBuffer(
                    pcmFormat: outputFormat,
                    frameCapacity: maximumFrames
                ) else {
                    throw MeetingAudioStorageError.mixBufferAllocationFailed
                }
                convertedOutputBuffer = allocated
                outputBuffer = allocated
            }
            outputBuffer.frameLength = 0

            var conversionError: NSError?
            let input: ConverterInput
            if let existing = reusableConverterInput {
                existing.sourceReadError = nil
                input = existing
            } else {
                let created = ConverterInput(reader: self)
                reusableConverterInput = created
                input = created
            }
            let status = converter.convert(to: outputBuffer, error: &conversionError) { packetCount, outStatus in
                let reader = input.reader
                if reader.didReachInputEnd {
                    outStatus.pointee = .endOfStream
                    return nil
                }

                do {
                    let sourceBuffer = try reader.readSourceBuffer(maximumFrames: packetCount)
                    guard let sourceBuffer else {
                        reader.didReachInputEnd = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return sourceBuffer
                } catch {
                    input.sourceReadError = error as NSError
                    outStatus.pointee = .noDataNow
                    return nil
                }
            }

            if let failure = input.sourceReadError ?? conversionError {
                throw failure
            }

            switch status {
            case .haveData, .inputRanDry:
                if outputBuffer.frameLength > 0 {
                    return outputBuffer
                }
                return try read(maximumFrames: maximumFrames)
            case .endOfStream:
                didReachOutputEnd = true
                return outputBuffer.frameLength > 0 ? outputBuffer : nil
            case .error:
                throw MeetingAudioStorageError.unsupportedPlaybackMixFormat
            @unknown default:
                throw MeetingAudioStorageError.unsupportedPlaybackMixFormat
            }
        }

        /// What the converter's input block reads and writes. This is a mix
        /// file reader, not a real-time callback: `convert(to:error:withInputFrom:)`
        /// runs the block synchronously on the calling thread and never after
        /// it returns, so only that one call touches this. It's
        /// `@unchecked Sendable` because the macOS 26 SDK types the block as
        /// sendable (the macOS 27 SDK marks it non-sendable and non-escaping).
        private final class ConverterInput: @unchecked Sendable {
            unowned let reader: MixInputReader
            var sourceReadError: NSError?

            init(reader: MixInputReader) {
                self.reader = reader
            }
        }

        private func readSourceBuffer(maximumFrames: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
            let remainingFrames = file.length - file.framePosition
            guard remainingFrames > 0 else { return nil }

            let framesToRead = min(AVAudioFramePosition(maximumFrames), remainingFrames)
            guard framesToRead > 0 else { return nil }
            let needed = AVAudioFrameCount(framesToRead)
            let buffer: AVAudioPCMBuffer
            if let existing = sourceBuffer, existing.frameCapacity >= needed {
                buffer = existing
            } else {
                guard let allocated = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat,
                    frameCapacity: max(needed, maximumFrames)
                ) else {
                    return nil
                }
                sourceBuffer = allocated
                buffer = allocated
            }
            buffer.frameLength = 0

            try file.read(into: buffer, frameCount: needed)
            return buffer.frameLength > 0 ? buffer : nil
        }

        private static func formatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
            lhs.commonFormat == rhs.commonFormat
                && lhs.sampleRate == rhs.sampleRate
                && lhs.channelCount == rhs.channelCount
                && lhs.isInterleaved == rhs.isInterleaved
        }
    }
}

struct AVFoundationMeetingAudioValidator: MeetingAudioFileValidating {
    func isUsableAudioFile(at url: URL, fileManager: FileManager) -> Bool {
        guard hasNonEmptyFile(at: url, fileManager: fileManager),
              let file = try? AVAudioFile(forReading: url) else {
            return false
        }

        return file.length > 0 && file.fileFormat.sampleRate > 0
    }

    /// A decodable fragment is not a safe replacement for the only full WAV.
    /// Compare durations (sample rates can differ after export), preserve the
    /// channel count, and decode the tail before authorizing source deletion.
    func isCompleteReplacement(at url: URL, for sourceURL: URL, fileManager: FileManager) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]),
              values.isSymbolicLink == false,
              hasNonEmptyFile(at: url, fileManager: fileManager),
              let source = try? AVAudioFile(forReading: sourceURL),
              let replacement = try? AVAudioFile(forReading: url),
              source.length > 0, replacement.length > 0,
              source.processingFormat.sampleRate > 0, replacement.processingFormat.sampleRate > 0,
              source.processingFormat.channelCount == replacement.processingFormat.channelCount else { return false }
        let sourceDuration = Double(source.length) / source.processingFormat.sampleRate
        let replacementDuration = Double(replacement.length) / replacement.processingFormat.sampleRate
        // AAC priming/padding may shift duration by a few codec frames; never
        // use a percentage tolerance that grows with a multi-hour meeting.
        let tolerance = max(0.05, 2_048 / replacement.processingFormat.sampleRate)
        guard sourceDuration.isFinite, replacementDuration.isFinite,
              abs(sourceDuration - replacementDuration) <= tolerance else { return false }
        let tailFrames = AVAudioFrameCount(min(replacement.length, 4_096))
        guard let tail = AVAudioPCMBuffer(pcmFormat: replacement.processingFormat, frameCapacity: tailFrames) else { return false }
        do {
            replacement.framePosition = replacement.length - AVAudioFramePosition(tailFrames)
            try replacement.read(into: tail, frameCount: tailFrames)
            return tail.frameLength == tailFrames
        } catch { return false }
    }

    private func hasNonEmptyFile(at url: URL, fileManager: FileManager) -> Bool {
        guard fileManager.fileExists(atPath: url.path) else { return false }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        return values?.isRegularFile == true && (values?.fileSize ?? 0) > 0
    }
}

enum MeetingAudioStorageError: Error {
    case exportSessionUnavailable
    case conversionFailed
    case emptyConvertedFile
    case unsupportedPlaybackMixFormat
    case mixBufferAllocationFailed
}

struct MeetingAudioStorageMaintenanceResult: Equatable {
    let scannedDirectories: Int
    let convertedFiles: Int
    let prunedDirectories: Int
    let createdPlaybackMixes: Int

    init(
        scannedDirectories: Int,
        convertedFiles: Int,
        prunedDirectories: Int,
        createdPlaybackMixes: Int = 0
    ) {
        self.scannedDirectories = scannedDirectories
        self.convertedFiles = convertedFiles
        self.prunedDirectories = prunedDirectories
        self.createdPlaybackMixes = createdPlaybackMixes
    }

    var changedArtifacts: Bool {
        convertedFiles > 0 || prunedDirectories > 0 || createdPlaybackMixes > 0
    }
}

struct FailedMeetingAudioCompressionCandidate: Equatable {
    let id: UUID
    let micAudioURL: URL
    let systemAudioURL: URL?
}

struct FailedMeetingAudioCompressionUpdate: Equatable {
    let id: UUID
    let micAudioURL: URL
    let systemAudioURL: URL?
}

struct FailedMeetingAudioCompressionResult: Equatable {
    let scannedEntries: Int
    let convertedFiles: Int
    let updatedEntries: Int
}

struct MeetingAudioMaintenanceFailure: Equatable {
    let operation: String
    let errorDomain: String
    let errorCode: Int
}
