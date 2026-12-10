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

    /// 16 kHz mono Float32 samples from an audio file (M4A or WAV).
    ///
    /// Reads the file in chunks and appends straight into the returned array,
    /// so the peak is about one copy of the 16 kHz result instead of three
    /// whole-file buffers. A file already in 16 kHz mono Float32 skips the
    /// converter (it would only copy). The samples are the same, bit for bit,
    /// as decoding the whole file in one read and one conversion.
    @Sendable
    static func loadSamples16k(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let inputFormat = file.processingFormat
        let totalFrames = AVAudioFramePosition(AVAudioFrameCount(clamping: file.length))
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
        let source = ChunkedFileInput(file: file, buffer: input, remainingFrames: totalFrames)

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

    /// Feeds the file to `convert(to:)` one chunk at a time, reusing one
    /// buffer. The SDK marks the input block `@Sendable`, but the converter
    /// calls it synchronously on this thread, so the buffer and counters never
    /// cross threads. The converter asks for the next chunk only after it has
    /// used the last one, so reusing the buffer is safe.
    private final class ChunkedFileInput: @unchecked Sendable {
        /// `eofErr`: what `AVAudioFile.read` throws when no frames are left.
        static let endOfFileStatus = -39

        let file: AVAudioFile
        let buffer: AVAudioPCMBuffer
        var remainingFrames: AVAudioFramePosition
        var readError: Error?

        init(file: AVAudioFile, buffer: AVAudioPCMBuffer, remainingFrames: AVAudioFramePosition) {
            self.file = file
            self.buffer = buffer
            self.remainingFrames = remainingFrames
        }

        /// The next chunk, or nil at the end of the file. A file whose header
        /// claims more frames than it holds (a cut-off recording) ends where
        /// its audio ends: `read` throws end-of-file there instead of
        /// returning zero frames, and that's a normal end, not a bad file.
        func nextChunk() throws -> AVAudioPCMBuffer? {
            guard remainingFrames > 0 else { return nil }
            let wanted = AVAudioFrameCount(min(AVAudioFramePosition(buffer.frameCapacity), remainingFrames))
            buffer.frameLength = 0
            do {
                try autoreleasepool {
                    try file.read(into: buffer, frameCount: wanted)
                }
            } catch let error as NSError where Self.isEndOfFileError(error) {
                remainingFrames = 0
                return buffer.frameLength > 0 ? buffer : nil
            }
            guard buffer.frameLength > 0 else {
                remainingFrames = 0
                return nil
            }
            remainingFrames -= AVAudioFramePosition(buffer.frameLength)
            return buffer
        }

        /// `eofErr` (-39), or ObjC's nil-error bridge that older macOS
        /// `AVAudioFile.read` builds raise at a truncated CAF's EOF.
        private static func isEndOfFileError(_ error: NSError) -> Bool {
            (error.domain == NSOSStatusErrorDomain && error.code == endOfFileStatus)
                || (error.domain == "Foundation._GenericObjCError" && error.code == 0)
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
