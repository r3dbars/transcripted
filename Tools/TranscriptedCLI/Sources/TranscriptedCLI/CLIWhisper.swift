#if TRANSCRIPTEDCLI_WITH_MEETING_IMPORT
import Foundation
import enum Tokenizers.AutoTokenizer
import protocol Tokenizers.Tokenizer
@preconcurrency import WhisperKit

struct CLIWhisper {
    private let pipe: WhisperKit
    private let language: String?

    static func load(root: URL, language: String?) async throws -> CLIWhisper {
        let model = TranscriptionModelChoice.whisperLargeV3Turbo
        let base = root.appendingPathComponent("cache/whisperkit")
        let repo = "argmaxinc/whisperkit-coreml"
        guard let variant = model.whisperKitModelName else { throw CLISpeechSelection.missing(model) }
        let folder = base.appendingPathComponent("models/\(repo)/openai_whisper-\(variant)")
        let components = ["MelSpectrogram", "AudioEncoder", "TextDecoder"]
        guard components.allSatisfy({
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("\($0).mlmodelc").path)
        }) else { throw CLISpeechSelection.missing(model) }

        // WhisperKit 0.18's download:false covers weights only. Even a malformed
        // cached tokenizer triggers a Hub request unless we supply one before load.
        let tokenizerFolder = base.appendingPathComponent("models/openai/whisper-large-v3")
        do {
            let tokenizer = try await AutoTokenizer.from(modelFolder: tokenizerFolder)
            let config = WhisperKitConfig(
                model: variant, downloadBase: base, modelRepo: repo, modelFolder: folder.path,
                verbose: false, logLevel: .error, prewarm: false, load: false, download: false
            )
            let pipe = try await WhisperKit(config)
            pipe.tokenizer = try LocalWhisperTokenizer(tokenizer)
            // Injecting the tokenizer skips WhisperKit's multilingual detection.
            pipe.textDecoder.isModelMultilingual = true
            try await pipe.loadModels()
            return CLIWhisper(pipe: pipe, language: language)
        } catch {
            try Task.checkCancellation()
            throw CLISpeechSelection.missing(model)
        }
    }

    /// A short word may straddle two segments. Match the app's boundary
    /// context and keep text if Whisper supplied no usable timestamp.
    static func isSilentPhrase(_ text: String, start: Double, end: Double, samples: [Float]) -> Bool {
        guard start >= 0, end > start, end <= Double(samples.count) / 16_000,
              WhisperHallucinationFilter.isSilenceHallucination(text) else { return false }
        let context = WhisperVoicedSpeechGate.minimumVoicedSupportSamples
        let lower = max(0, Int(start * 16_000) - context)
        let upper = min(samples.count, Int(end * 16_000) + context)
        return !WhisperVoicedSpeechGate.hasVoicedSpeech(samples[lower..<upper])
    }

    func transcribe(_ samples: [Float]) async throws -> CLISpeechResult {
        // Keep the decoder's segment timestamps for JSON and subtitles. Its
        // sliding windows keep offsets in the original 16 kHz recording.
        let options = DecodingOptions(
            task: .transcribe, language: language, temperature: 0, detectLanguage: language == nil,
            skipSpecialTokens: true, withoutTimestamps: false, windowClipTime: 0, concurrentWorkerCount: 1
        )
        let results = try await pipe.transcribe(audioArray: samples, decodeOptions: options)
        let duration = Double(samples.count) / 16_000
        var segments: [TranscribeSegment] = []
        var text = ""
        for segment in results.flatMap(\.segments) {
            let line = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let start = min(duration, max(0, Double(segment.start)))
            let end = min(duration, max(start, Double(segment.end)))
            if Self.isSilentPhrase(line, start: Double(segment.start), end: Double(segment.end), samples: samples) {
                continue
            }
            text += segment.text
            segments.append(TranscribeSegment(text: line, startSeconds: start, endSeconds: end))
        }
        return CLISpeechResult(text: text.trimmingCharacters(in: .whitespacesAndNewlines), segments: segments)
    }
}

/// WhisperKit's own wrapper has an internal initializer. Bind the special
/// tokens from the locally loaded vocabulary, without a remote fallback.
private struct LocalWhisperTokenizer: WhisperTokenizer {
    let tokenizer: any Tokenizer
    let specialTokens: SpecialTokens
    let allLanguageTokens: Set<Int>

    init(_ tokenizer: any Tokenizer) throws {
        func id(_ token: String) throws -> Int {
            guard let value = tokenizer.convertTokenToId(token) else {
                throw CLISpeechSelection.missing(.whisperLargeV3Turbo)
            }
            return value
        }
        self.tokenizer = tokenizer
        specialTokens = try SpecialTokens(
            endToken: id("<|endoftext|>"), englishToken: id("<|en|>"), noSpeechToken: id("<|nospeech|>"),
            noTimestampsToken: id("<|notimestamps|>"), specialTokenBegin: id("<|endoftext|>"),
            startOfPreviousToken: id("<|startofprev|>"), startOfTranscriptToken: id("<|startoftranscript|>"),
            timeTokenBegin: id("<|0.00|>"), transcribeToken: id("<|transcribe|>"),
            translateToken: id("<|translate|>"), whitespaceToken: id("Ġ")
        )
        allLanguageTokens = Set(Constants.languages.values.compactMap { tokenizer.convertTokenToId("<|\($0)|>") })
    }

    func encode(text: String) -> [Int] { tokenizer.encode(text: text) }
    func decode(tokens: [Int]) -> String { tokenizer.decode(tokens: tokens) }
    func convertTokenToId(_ token: String) -> Int? { tokenizer.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { tokenizer.convertIdToToken(id) }

    // The CLI uses segment timestamps only, never word alignment.
    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        ([decode(tokens: tokenIds)], [tokenIds])
    }
}
#endif
