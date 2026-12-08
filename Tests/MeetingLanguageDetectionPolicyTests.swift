import Foundation

func testMeetingLanguageDetectionPolicy() {
    runSuite("Acoustic detection uses log probabilities, rejecting invalid or weak evidence") {
        let supported: Set<String> = ["en", "fi"]
        assertEqual(MeetingLanguageDetectionPolicy.confidentLanguage(code: "fi", logProbability: log(0.95), supportedCodes: supported), "fi")
        assertNil(MeetingLanguageDetectionPolicy.confidentLanguage(code: "fi", logProbability: log(0.60), supportedCodes: supported))
        assertNil(MeetingLanguageDetectionPolicy.confidentLanguage(code: "fi", logProbability: 0.95, supportedCodes: supported))
        assertNil(MeetingLanguageDetectionPolicy.confidentLanguage(code: "fi", logProbability: .nan, supportedCodes: supported))
        assertNil(MeetingLanguageDetectionPolicy.confidentLanguage(code: "fi", logProbability: -.infinity, supportedCodes: supported))
        assertNil(MeetingLanguageDetectionPolicy.confidentLanguage(code: "fi", logProbability: nil, supportedCodes: supported))
        assertNil(MeetingLanguageDetectionPolicy.confidentLanguage(code: "xx", logProbability: 0, supportedCodes: supported))
    }
    runSuite("A meeting locks only consistent independent confident windows") {
        assertEqual(MeetingLanguageDetectionPolicy.resolve([]), .uncertain)
        assertEqual(MeetingLanguageDetectionPolicy.resolve(["fi"]), .uncertain)
        assertEqual(MeetingLanguageDetectionPolicy.resolve(["fi", "fi"]), .detected("fi"))
        assertEqual(MeetingLanguageDetectionPolicy.resolve(["fi", "fi", "fi"]), .detected("fi"))
        assertEqual(MeetingLanguageDetectionPolicy.resolve(["fi", nil]), .uncertain)
        assertEqual(MeetingLanguageDetectionPolicy.resolve(["fi", "fi", nil]), .uncertain, "One weak sample prevents locking even when two others agree")
        assertEqual(MeetingLanguageDetectionPolicy.resolve(["fi", "en"]), .multilingual)
        assertEqual(MeetingLanguageDetectionPolicy.resolve(["fi", nil, "en"]), .multilingual)
        assertEqual(MeetingLanguageDetectionPolicy.resolve([nil, nil]), .uncertain)
        assertEqual(MeetingLanguageDetectionPolicy.resolve(["en", "en"]), .detected("en"), "A later job is independent of the earlier Finnish job")
    }

    runSuite("Nano gets a language hint only from someone who uses one Nano language") {
        let hint = CohereNanoLanguagePolicy.userLanguageHint
        assertEqual(hint(["en-US", "en-GB"]), "en", "two English regions are still one language")
        assertEqual(hint(["en"]), "en")
        assertEqual(hint(["fr-FR"]), "fr")
        assertEqual(hint(["zh-Hans-CN", "zh-Hant-TW"]), "zh", "script and region variants reduce to zh")
        assertEqual(hint(["pt-BR", "pt-PT", "pt"]), "pt")
        assertEqual(hint(["en-US", "auto"]), "en", "a saved Auto meeting language is not a second language")
        assertNil(hint(["en-US", "fr-FR"]), "a second language keeps Nano's own detection")
        assertNil(hint(["ja-JP", "en-US", "ja"]), "order doesn't matter; any second language drops the hint")
        assertNil(hint(["ru-RU"]), "Russian isn't a Nano language")
        assertNil(hint(["hi-IN", "hi"]), "Hindi isn't a Nano language")
        assertNil(hint(["en-US", "ru-RU"]), "an unsupported second language still drops the hint")
        assertNil(hint([]), "no languages, no hint")
        for code in ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"] {
            assertEqual(hint([code]), code, "\(code) is one of Nano's 14 languages")
        }
    }

    runSuite("An English-only Mac importing a Spanish interview with one unreadable window still detects Spanish") {
        let resolve = CohereNanoLanguagePolicy.resolve
        assertEqual(resolve(["es", "es", nil]), .detected("es"), "one too-short window doesn't force the person's English")
        assertEqual(resolve(["es", nil, nil]), .detected("es"), "every readable window agreed on Spanish")
        assertEqual(resolve([nil, "es"]), .detected("es"))
        assertEqual(resolve(["en", "en"]), .detected("en"))
        assertEqual(resolve(["es"]), .detected("es"))
        assertEqual(resolve(["es", "fr"]), .multilingual, "disagreeing windows are a mixed meeting")
        assertEqual(resolve(["es", nil, "fr"]), .multilingual)
        assertEqual(resolve([nil, nil]), .uncertain, "nothing readable, nothing detected")
        assertEqual(resolve([nil]), .uncertain)
        assertEqual(resolve([]), .uncertain)

        // End to end: what the detected language does to the code Nano is told.
        func nanoCode(_ outcome: MeetingLanguageDetectionPolicy.Outcome, hint: String?) -> String? {
            let context: TranscriptionLanguageContext
            switch outcome {
            case .detected(let code):
                context = TranscriptionLanguageContext(selection: .automatic, languageCode: code, resolution: .detected)
            case .multilingual:
                context = TranscriptionLanguageContext(selection: .automatic, languageCode: nil, resolution: .multilingual)
            case .uncertain:
                context = TranscriptionLanguageContext(selection: .automatic, languageCode: nil, resolution: .automaticUncertain)
            }
            return try? CohereNanoLanguagePolicy.languageCode(for: context, userHint: hint)
        }
        assertEqual(nanoCode(resolve(["es", "es", nil]), hint: "en"), "es", "the English hint doesn't override detected Spanish")
        assertEqual(nanoCode(resolve([nil, nil]), hint: "en"), "en", "with nothing readable the hint still fills in")
    }

    runSuite("A Nano text-language vote counts only long, confident text in a Nano language") {
        let vote = CohereNanoLanguagePolicy.observation
        assertEqual(vote("fr", 0.95, 40), "fr")
        assertEqual(vote("en-US", 0.95, 40), "en", "a region-tagged code votes as its language")
        assertEqual(vote("zh-Hans", 0.99, 40), "zh")
        assertEqual(vote("de", 0.95, 12), "de", "twelve characters is enough to tell")
        assertNil(vote("de", 0.95, 11), "under twelve characters is too short to tell")
        assertNil(vote("de", 0.95, 0))
        assertNil(vote(nil, 0.95, 40), "no language, no vote")
        assertNil(vote("de", nil, 40), "no confidence, no vote")
        assertNil(vote("de", 0, 40), "zero confidence is no vote")
        assertNil(vote("de", 0.5, 40), "a coin-flip guess is not confident")
        assertNil(vote("ru", 0.99, 40), "Russian isn't a Nano language")
        assertNil(vote("hi", 0.99, 40), "Hindi isn't a Nano language")
    }
}
