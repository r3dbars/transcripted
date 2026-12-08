import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Reduces independent acoustic-language observations, never transcript text.
/// WhisperKit 0.18 returns a winning token's natural-log probability, not a
/// full distribution; requiring agreement avoids inventing a runner-up margin.
struct MeetingLanguageDetectionPolicy {
    enum Outcome: Equatable {
        case detected(String)
        case uncertain
        case multilingual
    }

    static func confidentLanguage(code: String, logProbability: Float?, supportedCodes: Set<String>) -> String? {
        guard supportedCodes.contains(code), let logProbability,
              logProbability.isFinite, logProbability <= 0,
              exp(logProbability) >= 0.80 else { return nil }
        return code
    }

    static func resolve(_ observations: [String?]) -> Outcome {
        let confident = Set(observations.compactMap { $0 })
        if confident.count > 1 { return .multilingual }
        guard observations.count >= 2, observations.allSatisfy({ $0 != nil }),
              let code = confident.first else { return .uncertain }
        return .detected(code)
    }
}

/// The error that sends a saved-language retry to the settings fix. Its
/// "Select a Whisper model" wording is what `MeetingFailureKind` matches to show
/// that guidance instead of generic pipeline-failed copy.
enum TranscriptionLanguageModelErrors {
    /// A recording with a saved language reached a model that can't honor it.
    static func savedLanguageNeedsLanguageModel() -> NSError {
        NSError(domain: "STTRouter", code: 3, userInfo: [
            NSLocalizedDescriptionKey: "This recording has a saved language choice. Select a Whisper model in Settings to transcribe it in that language."
        ])
    }
}

/// Which language Cohere Nano is told to use. Nano guesses the language of
/// every call on its own, and guesses worst on the short turns meetings and
/// dictation are full of (a one-word reply can come back in another
/// language or script), so it gets a language whenever one is known.
enum CohereNanoLanguagePolicy {
    /// In order: the saved explicit language, which must be one Nano
    /// supports (otherwise the same actionable error as Parakeet, so the
    /// recording is kept for a retry rather than transcribed in the wrong
    /// language); the meeting's agreed detected language (nil when Nano
    /// can't write it); nil for a recording found to mix languages;
    /// otherwise `userHint`.
    static func languageCode(
        for language: TranscriptionLanguageContext?,
        userHint: String? = nil
    ) throws -> String? {
        let nano = TranscriptionModelChoice.cohereNano
        if let language {
            if case .explicit(let code) = language.selection {
                guard nano.supportsLanguage(code) else {
                    throw TranscriptionLanguageModelErrors.savedLanguageNeedsLanguageModel()
                }
                return code
            }
            switch language.resolution {
            case .detected:
                // A language Nano can't write is left to Nano's own detection,
                // never forced into the person's hint.
                guard let code = language.languageCode, nano.supportsLanguage(code) else { return nil }
                return code
            case .multilingual:
                return nil
            case .explicit, .automaticUncertain, .unsupported:
                break
            }
        }
        return userHint.flatMap { nano.supportsLanguage($0) ? $0 : nil }
    }

    /// The shared agreement rule, plus: when only some windows could be
    /// read and every readable one heard the same language, that language
    /// wins. Otherwise a one-language person's hint would force their
    /// language onto a recording that was heard in another one.
    static func resolve(_ observations: [String?]) -> MeetingLanguageDetectionPolicy.Outcome {
        let outcome = MeetingLanguageDetectionPolicy.resolve(observations)
        guard outcome == .uncertain else { return outcome }
        let heard = Set(observations.compactMap { $0 })
        guard heard.count == 1, let code = heard.first else { return outcome }
        return .detected(code)
    }

    /// A hint only for someone who uses one language: every Mac language,
    /// keyboard and saved meeting language reduces to the same code, and Nano
    /// supports it. Anyone with a second language keeps Nano's own detection.
    static func userLanguageHint(_ userLanguages: [String]) -> String? {
        let codes = Set(userLanguages.compactMap {
            TranscriptionModelPreferences.normalizedPrimaryLanguageCode(preferredLanguages: [$0])
        }.filter { $0 != TranscriptionLanguagePreferences.automaticValue })
        guard codes.count == 1, let code = codes.first,
              TranscriptionModelChoice.cohereNano.supportsLanguage(code) else { return nil }
        return code
    }

    /// One window's vote: the language Nano wrote it in, when the text is
    /// long enough to tell and confidently one of Nano's languages.
    /// `probability` is the text classifier's confidence, 0...1.
    static func observation(code: String?, probability: Double?, characterCount: Int) -> String? {
        guard characterCount >= 12, let code, let probability, probability > 0 else { return nil }
        let normalized = TranscriptionModelPreferences.normalizedPrimaryLanguageCode(preferredLanguages: [code]) ?? code
        return MeetingLanguageDetectionPolicy.confidentLanguage(
            code: normalized,
            logProbability: Float(log(probability)),
            supportedCodes: TranscriptionModelChoice.cohereNanoLanguageCodes
        )
    }
}
