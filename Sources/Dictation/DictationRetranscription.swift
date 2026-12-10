// DictationRetranscription.swift
// Transcribe again: run local STT over a saved take's kept audio file and
// replace that entry's text in its day file.

@preconcurrency import AVFoundation
import Foundation

/// Re-transcribes one saved dictation from its kept audio file.
///
/// File-based only: the audio is decoded with `AVAudioFile` and
/// `AVAudioConverter`. Nothing here builds an `AVAudioEngine` or touches an
/// input node, so a Bluetooth headset set as the default input is never
/// opened (and never flips into call mode). The caller passes the
/// transcriber, so the model and its busy rules stay with `STTRouter`.
enum DictationRetranscription {
    enum Failure: Error, Equatable {
        /// The entry predates Entry IDs, so it can't be targeted safely.
        case missingEntryID
        /// The audio file couldn't be decoded.
        case unreadableAudio
        /// The model heard no words; the old text stays.
        case noWords

        var message: String {
            switch self {
            case .missingEntryID:
                return "This dictation was saved by an older version and can't be transcribed again."
            case .unreadableAudio:
                return "Transcripted couldn't read this dictation's audio. It may have been moved or deleted."
            case .noWords:
                return "Transcripted didn't hear any words this time, so the original text was kept."
            }
        }
    }

    /// Decodes `audioURL`, transcribes it, cleans the text the way a live take
    /// is cleaned, and rewrites the entry. Returns the rewrite result; the day
    /// file is untouched when this throws.
    static func run(
        entry: SavedDictationEntry,
        audioURL: URL,
        cleanupEnabled: Bool,
        loadSamples: @escaping @Sendable (URL) throws -> [Float] = loadSamples16k,
        transcribe: ([Float]) async throws -> String
    ) async throws -> DictationEntryTextRewrite.Result {
        guard let entryID = entry.entryID, !entryID.isEmpty else { throw Failure.missingEntryID }
        let samples: [Float]
        do {
            samples = try await Task.detached(priority: .userInitiated) {
                try loadSamples(audioURL)
            }.value
        } catch {
            throw Failure.unreadableAudio
        }
        guard !samples.isEmpty else { throw Failure.unreadableAudio }

        let raw = try await transcribe(samples)
        let text = cleanedText(raw, cleanupEnabled: cleanupEnabled)
        guard !text.isEmpty else { throw Failure.noWords }

        let url = entry.url
        let createdAt = entry.createdAt
        return try await Task.detached(priority: .userInitiated) {
            try DictationTranscriptStore.replaceEntryText(
                entryID: entryID,
                in: url,
                with: text,
                createdAt: createdAt
            )
        }.value
    }

    /// Same cleanup rule as a live take: filler cleanup when it's on, else
    /// just trimmed.
    static func cleanedText(
        _ raw: String,
        cleanupEnabled: Bool,
        protectedTerms: Set<String> = Set(CustomDictionaryPreferences.entries().map(\.replacement))
    ) -> String {
        if cleanupEnabled {
            return DictationFillerCleanupPolicy.clean(raw, protectedTerms: protectedTerms).text
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Frames decoded per read. Keeps a long take from holding the whole file
    /// decoded, the converted copy and the returned array at once.
    static let loadChunkFrameCount: AVAudioFrameCount = 65_536

    /// What `loadSamples16k` reads frames from. `AVAudioFile` in the app; a
    /// test can stand in a reader that fails the way a given macOS does.
    protocol FrameReader: AnyObject {
        var processingFormat: AVAudioFormat { get }
        /// Frames the header promises. A cut-off file holds fewer.
        var length: AVAudioFramePosition { get }
        var framePosition: AVAudioFramePosition { get set }
        func read(into buffer: AVAudioPCMBuffer, frameCount frames: AVAudioFrameCount) throws
    }

    /// 16 kHz mono Float32 samples from an audio file (M4A, WAV or CAF).
    @Sendable
    static func loadSamples16k(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        return try loadSamples16k(reading: file, framesOnDisk: pcmFramesOnDisk(file))
    }

    /// 16 kHz mono Float32 samples from `reader`.
    ///
    /// Reads in chunks and appends straight into the returned array, so the
    /// peak is about one copy of the 16 kHz result instead of three
    /// whole-file buffers. Input already in 16 kHz mono Float32 skips the
    /// converter (it would only copy). The samples are the same, bit for bit,
    /// as decoding the whole file in one read and one conversion.
    ///
    /// `framesOnDisk` is how many frames the file really holds when that's
    /// known (uncompressed audio). A cut-off recording, such as a recovery
    /// WAV from a crash, promises more in its header than it holds; reading
    /// stops at the frames that are there instead of running into the cut,
    /// which macOS 26 fails as a read error rather than a short read. Any
    /// read that fails before that point still throws.
    static func loadSamples16k(
        reading reader: some FrameReader,
        framesOnDisk: AVAudioFramePosition?
    ) throws -> [Float] {
        let inputFormat = reader.processingFormat
        let promisedFrames = AVAudioFramePosition(AVAudioFrameCount(clamping: reader.length))
        let totalFrames = max(0, min(promisedFrames, framesOnDisk ?? promisedFrames))
        guard totalFrames > 0,
              let input = AVAudioPCMBuffer(
                  pcmFormat: inputFormat,
                  frameCapacity: AVAudioFrameCount(min(AVAudioFramePosition(loadChunkFrameCount), totalFrames))
              ) else { return [] }

        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else {
            throw Failure.unreadableAudio
        }
        let source = ChunkedFileInput(
            reader: reader,
            buffer: input,
            remainingFrames: totalFrames,
            endIsOnDisk: framesOnDisk.map { $0 < promisedFrames } ?? false
        )

        if inputFormat == outputFormat {
            var samples: [Float] = []
            samples.reserveCapacity(Int(totalFrames))
            while let chunk = try source.nextChunk() {
                guard let channel = chunk.floatChannelData?[0] else { throw Failure.unreadableAudio }
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(chunk.frameLength)))
            }
            return samples
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw Failure.unreadableAudio
        }
        converter.downmix = true
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let outputChunkCapacity = AVAudioFrameCount(Double(input.frameCapacity) * ratio) + 4_096
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputChunkCapacity) else {
            throw Failure.unreadableAudio
        }
        var samples: [Float] = []
        samples.reserveCapacity(Int(Double(totalFrames) * ratio) + 4_096)
        while true {
            output.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                source.provide(inputStatus)
            }
            if let readError = source.readError { throw readError }
            guard status != .error, conversionError == nil,
                  let channel = output.floatChannelData?[0] else {
                throw Failure.unreadableAudio
            }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            // .haveData means the output chunk filled with more to come.
            if status != .haveData { break }
        }
        return samples
    }

    /// Frames an uncompressed file really holds: the bytes after its audio
    /// data offset, divided by the frame size, and never more than its header
    /// promises. Nil for compressed audio (M4A), where bytes don't map to
    /// frames, or when the file can't be measured; the header's count is
    /// used then.
    static func pcmFramesOnDisk(_ file: AVAudioFile) -> AVAudioFramePosition? {
        let description = file.fileFormat.streamDescription.pointee
        guard description.mFormatID == kAudioFormatLinearPCM, description.mBytesPerFrame > 0,
              let fileBytes = (try? file.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
            return nil
        }
        var audioFile: AudioFileID?
        guard AudioFileOpenURL(file.url as CFURL, .readPermission, 0, &audioFile) == noErr,
              let audioFile else {
            return nil
        }
        defer { AudioFileClose(audioFile) }
        var dataOffset: Int64 = 0
        var size = UInt32(MemoryLayout<Int64>.size)
        guard AudioFileGetProperty(audioFile, kAudioFilePropertyDataOffset, &size, &dataOffset) == noErr,
              dataOffset >= 0, Int64(fileBytes) >= dataOffset else {
            return nil
        }
        let frames = (Int64(fileBytes) - dataOffset) / Int64(description.mBytesPerFrame)
        return min(frames, file.length)
    }

    /// Feeds the file to `convert(to:)` one chunk at a time, reusing one
    /// buffer. The SDK marks the input block `@Sendable`, but the converter
    /// calls it synchronously on this thread, so the buffer and counters never
    /// cross threads. The converter asks for the next chunk only after it has
    /// used the last one, so reusing the buffer is safe.
    private final class ChunkedFileInput<Reader: FrameReader>: @unchecked Sendable {
        /// `eofErr`: what `AVAudioFile.read` throws when no frames are left.
        static var endOfFileStatus: Int { -39 }

        let reader: Reader
        let buffer: AVAudioPCMBuffer
        var remainingFrames: AVAudioFramePosition
        var readError: Error?
        /// The last frame to read is the counted end of the data on disk (a
        /// cut-off uncompressed file), not the header's.
        let endIsOnDisk: Bool

        init(reader: Reader, buffer: AVAudioPCMBuffer, remainingFrames: AVAudioFramePosition, endIsOnDisk: Bool) {
            self.reader = reader
            self.buffer = buffer
            self.remainingFrames = remainingFrames
            self.endIsOnDisk = endIsOnDisk
        }

        /// The next chunk, or nil at the end of the file. A compressed file
        /// whose header claims more frames than it holds ends where its audio
        /// ends: on macOS 27 `read` throws end-of-file there instead of
        /// returning zero frames, and that's a normal end, not a bad file.
        func nextChunk() throws -> AVAudioPCMBuffer? {
            guard remainingFrames > 0 else { return nil }
            let wanted = AVAudioFrameCount(min(AVAudioFramePosition(buffer.frameCapacity), remainingFrames))
            buffer.frameLength = 0
            do {
                try autoreleasepool {
                    try reader.read(into: buffer, frameCount: wanted)
                }
            } catch let error as NSError where Self.isEndOfFileError(error) {
                remainingFrames = 0
                return buffer.frameLength > 0 ? buffer : nil
            } catch let error as NSError
                where endIsOnDisk && wanted == remainingFrames && buffer.frameLength == wanted
                && Self.isNoDetailError(error) {
                // The last read of a cut-off file came back whole, ending
                // exactly at the counted end of its data, and macOS 26 still
                // reported the missing tail as a failure. Every frame asked
                // for is here, so this is the end, not a broken file.
                remainingFrames = 0
                return buffer
            }
            guard buffer.frameLength > 0 else {
                remainingFrames = 0
                return nil
            }
            remainingFrames -= AVAudioFramePosition(buffer.frameLength)
            return buffer
        }

        /// `eofErr` (-39). macOS 26 fails a read that runs into a cut-off
        /// file's missing data with no error detail, but the same no-detail
        /// failure can come from a file that breaks partway, and treating it
        /// as the end would save a take as just its opening words. So it ends
        /// the audio only at the counted end of an uncompressed file's data.
        private static func isEndOfFileError(_ error: NSError) -> Bool {
            error.domain == NSOSStatusErrorDomain && error.code == endOfFileStatus
        }

        /// What Swift throws when an Objective-C call returns NO without an
        /// error ("nilError").
        private static func isNoDetailError(_ error: NSError) -> Bool {
            error.domain == "Foundation._GenericObjCError" && error.code == 0
        }

        /// The converter's input block. A read error ends the stream and is
        /// rethrown by the caller once `convert(to:)` returns.
        func provide(_ inputStatus: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            do {
                if let chunk = try nextChunk() {
                    inputStatus.pointee = .haveData
                    return chunk
                }
            } catch {
                readError = error
            }
            inputStatus.pointee = .endOfStream
            return nil
        }
    }
}

extension AVAudioFile: DictationRetranscription.FrameReader {}
