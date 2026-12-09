import Foundation

func testTranscriptionLanguagePreferences() {
    runSuite("Meeting language defaults to Auto without persisting or changing the model") {
        withLanguageTestDefaults { defaults in
            let before = defaults.dictionaryRepresentation()
            assertEqual(TranscriptionLanguagePreferences.preferredLanguageCode(userDefaults: defaults), "auto")
            for model in TranscriptionModelChoice.allCases {
                assertEqual(TranscriptionLanguagePreferences.effectiveLanguageCode(for: model, userDefaults: defaults), "auto")
            }
            assertNil(defaults.object(forKey: TranscriptionLanguagePreferences.preferenceKey))
            assertTrue(NSDictionary(dictionary: before).isEqual(to: defaults.dictionaryRepresentation()))
        }
    }

    runSuite("Meeting language stores Finnish and restores it when returning to Whisper") {
        withLanguageTestDefaults { defaults in
            let modelBefore = TranscriptionModelPreferences.preferredModel(userDefaults: defaults)
            assertTrue(TranscriptionLanguagePreferences.setPreferredLanguageCode("fi", userDefaults: defaults))
            assertEqual(defaults.string(forKey: TranscriptionLanguagePreferences.preferenceKey), "fi")
            assertEqual(TranscriptionLanguagePreferences.preferredLanguageCode(userDefaults: defaults), "fi")
            assertEqual(TranscriptionModelPreferences.preferredModel(userDefaults: defaults), modelBefore)
            for model in TranscriptionModelChoice.allCases {
                assertEqual(
                    TranscriptionLanguagePreferences.effectiveLanguageCode(for: model, userDefaults: defaults),
                    model.supportsLanguage("fi") ? "fi" : "auto",
                    "\(model.rawValue) gets Finnish only if it can be told Finnish"
                )
                assertEqual(TranscriptionLanguagePreferences.preferredLanguageCode(userDefaults: defaults), "fi")
            }
            assertEqual(
                TranscriptionLanguagePreferences.effectiveLanguageCode(for: .whisperLargeV3Turbo, userDefaults: defaults),
                "fi"
            )
            assertEqual(
                TranscriptionLanguagePreferences.effectiveLanguageCode(for: .parakeetTDTv3, userDefaults: defaults),
                "auto"
            )
            assertEqual(
                TranscriptionLanguagePreferences.effectiveLanguageCode(for: .cohereNano, userDefaults: defaults),
                "auto",
                "Finnish isn't a Nano language, so Nano detects instead"
            )
            assertEqual(TranscriptionLanguagePreferences.displayName(for: "fi"), "Finnish")
        }
    }

    runSuite("Meeting language catalog has one readable name per pinned Whisper code") {
        let languages = TranscriptionLanguagePreferences.supportedLanguages
        assertEqual(languages.count, 100)
        assertEqual(Set(languages.map(\.code)).count, languages.count)
        assertEqual(Set(languages.map(\.code)), TranscriptionLanguageSelection.supportedCodes,
                    "The UI must advertise exactly the Core language catalog")
        assertEqual(Set(languages.map(\.title)).count, languages.count)
        for language in languages {
            assertEqual(language.id, language.code)
            assertTrue(language.title.count > language.code.count)
            assertEqual(TranscriptionLanguagePreferences.displayName(for: language.code), language.title)
            assertTrue(TranscriptionLanguagePreferences.isSupportedPreference(language.code))
        }
        assertFalse(languages.contains { $0.code == "auto" })
        assertEqual(TranscriptionLanguagePreferences.displayName(for: "auto"), "Auto")
    }

    runSuite("Every advertised meeting language can be persisted and used by Whisper") {
        withLanguageTestDefaults { defaults in
            for language in TranscriptionLanguagePreferences.supportedLanguages {
                assertTrue(TranscriptionLanguagePreferences.setPreferredLanguageCode(language.code, userDefaults: defaults))
                assertEqual(TranscriptionLanguagePreferences.preferredLanguageCode(userDefaults: defaults), language.code)
                assertEqual(
                    TranscriptionLanguagePreferences.effectiveLanguageCode(for: .whisperLargeV3Turbo, userDefaults: defaults),
                    language.code
                )
            }
        }
    }

    runSuite("Unknown meeting language preferences fall back safely without rewriting storage") {
        withLanguageTestDefaults { defaults in
            for invalid in ["", "FI", "en-US", "Finnish", "not-a-language", " fi "] {
                defaults.set(invalid, forKey: TranscriptionLanguagePreferences.preferenceKey)
                assertEqual(TranscriptionLanguagePreferences.preferredLanguageCode(userDefaults: defaults), "auto")
                assertEqual(
                    TranscriptionLanguagePreferences.effectiveLanguageCode(for: .whisperLargeV3Turbo, userDefaults: defaults),
                    "auto"
                )
                assertEqual(defaults.string(forKey: TranscriptionLanguagePreferences.preferenceKey), invalid)
                assertFalse(TranscriptionLanguagePreferences.isSupportedPreference(invalid))
                assertEqual(TranscriptionLanguagePreferences.displayName(for: invalid), "Auto")
            }
        }
    }

    runSuite("Invalid selection cannot overwrite a saved meeting language") {
        withLanguageTestDefaults { defaults in
            TranscriptionLanguagePreferences.setPreferredLanguageCode("fi", userDefaults: defaults)
            assertFalse(TranscriptionLanguagePreferences.setPreferredLanguageCode("not-a-language", userDefaults: defaults))
            assertEqual(TranscriptionLanguagePreferences.preferredLanguageCode(userDefaults: defaults), "fi")
            assertTrue(TranscriptionLanguagePreferences.setPreferredLanguageCode("auto", userDefaults: defaults))
            assertEqual(TranscriptionLanguagePreferences.preferredLanguageCode(userDefaults: defaults), "auto")
        }
    }

    runSuite("Meeting language snapshot remains a value when future preferences change") {
        withLanguageTestDefaults { defaults in
            TranscriptionLanguagePreferences.setPreferredLanguageCode("fi", userDefaults: defaults)
            let snapshot = TranscriptionLanguagePreferences.effectiveLanguageCode(for: .whisperLargeV3Turbo, userDefaults: defaults)
            TranscriptionLanguagePreferences.setPreferredLanguageCode("de", userDefaults: defaults)
            assertEqual(snapshot, "fi")
            assertEqual(
                TranscriptionLanguagePreferences.effectiveLanguageCode(for: .whisperLargeV3Turbo, userDefaults: defaults),
                "de"
            )
        }
    }

    runSuite("Cohere Nano and Cohere Transcribe 2B offer exactly their 14 languages; Whisper offers all; Parakeet none") {
        let cohereCodes: Set<String> = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]
        for model in [TranscriptionModelChoice.cohereNano, .cohereTranscribe2B] {
            let languages = TranscriptionLanguagePreferences.languages(for: model)
            assertEqual(Set(languages.map(\.code)), cohereCodes)
            assertEqual(languages.count, cohereCodes.count, "no \(model.rawValue) language is listed twice")
            for language in languages {
                assertEqual(language.title, TranscriptionLanguagePreferences.displayName(for: language.code),
                            "\(language.code) uses the catalog title")
            }
        }
        assertEqual(TranscriptionLanguagePreferences.languages(for: .whisperLargeV3Turbo),
                    TranscriptionLanguagePreferences.supportedLanguages)
        assertEqual(TranscriptionLanguagePreferences.languages(for: .parakeetTDTv3), [])
        assertEqual(TranscriptionLanguagePreferences.languages(for: .parakeetUltraExperimental), [])
    }

    runSuite("A saved meeting language reaches Cohere models only when they can do it") {
        let effective = TranscriptionLanguagePreferences.effectiveLanguageCode(for:preferredLanguageCode:)
        for model in [TranscriptionModelChoice.cohereNano, .cohereTranscribe2B] {
            assertEqual(effective(model, "ja"), "ja")
            assertEqual(effective(model, "hi"), "auto", "Hindi isn't a Cohere language, so \(model.rawValue) detects")
        }
        assertEqual(effective(.whisperLargeV3Turbo, "hi"), "hi", "Whisper keeps Hindi")
        for parakeet in [TranscriptionModelChoice.parakeetTDTv3, .parakeetUltraExperimental] {
            for code in ["ja", "hi", "en", "auto"] {
                assertEqual(effective(parakeet, code), "auto", "Parakeet is always automatic (\(code))")
            }
        }
    }

    runSuite("Transcribe again in… on Cohere models offers Auto-detect, then only Cohere's languages") {
        for model in [TranscriptionModelChoice.cohereNano, .cohereTranscribe2B] {
            let items = MeetingLanguageMenu.items(for: model)
            assertEqual(items.first, MeetingLanguageMenu.Item(code: "auto", title: "Auto-detect"))
            let codes = Set(TranscriptionLanguagePreferences.languages(for: model).map(\.code))
            assertEqual(Set(items.dropFirst().map(\.code)), codes)
            assertEqual(items.count, codes.count + 1)
            assertFalse(items.dropFirst().contains { $0.code == "hi" }, "Hindi is not offered on \(model.rawValue)")
        }
        assertEqual(MeetingLanguageMenu.items(for: .parakeetTDTv3).map(\.code), ["auto"],
                    "Parakeet gets Auto-detect alone")
    }

    runSuite("Nano is told a saved language only when it supports it, and refuses one it doesn't") {
        func context(_ raw: String) -> TranscriptionLanguageContext {
            let selection = TranscriptionLanguageSelection(rawValue: raw)!
            let code: String? = raw == "auto" ? nil : raw
            return TranscriptionLanguageContext(
                selection: selection,
                languageCode: code,
                resolution: raw == "auto" ? .automaticUncertain : .explicit
            )
        }
        assertEqual(nanoLanguage(nil), .code(nil), "no context, Nano detects")
        assertEqual(nanoLanguage(context("auto")), .code(nil), "Auto means Nano detects")
        assertEqual(nanoLanguage(context("fr")), .code("fr"))

        let expected = TranscriptionLanguageModelErrors.savedLanguageNeedsLanguageModel()
        switch nanoLanguage(context("hi")) {
        case .code(let code):
            assertTrue(false, "Hindi must throw, not transcribe as \(String(describing: code))")
        case .error(let error):
            let nsError = error as NSError
            assertEqual(nsError.domain, expected.domain)
            assertEqual(nsError.code, expected.code)
            assertEqual(nsError.localizedDescription, expected.localizedDescription,
                        "the person sees the same settings fix as Parakeet")
        }
    }

    runSuite("Nano's language: saved choice, then the meeting's detected language, then the person's one language") {
        let auto = TranscriptionLanguageSelection.automatic
        func detected(_ code: String) -> TranscriptionLanguageContext {
            TranscriptionLanguageContext(selection: auto, languageCode: code, resolution: .detected)
        }
        let uncertain = TranscriptionLanguageContext(selection: auto, languageCode: nil, resolution: .automaticUncertain)
        let mixed = TranscriptionLanguageContext(selection: auto, languageCode: nil, resolution: .multilingual)
        let savedFrench = TranscriptionLanguageContext(selection: .explicit(code: "fr"), languageCode: "fr", resolution: .explicit)
        let savedRussian = TranscriptionLanguageContext(selection: .explicit(code: "ru"), languageCode: "ru", resolution: .explicit)

        assertEqual(nanoLanguage(savedFrench, hint: "de"), .code("fr"), "a saved language beats the person's hint")
        assertEqual(nanoLanguage(detected("ja"), hint: "en"), .code("ja"), "the meeting's detected language beats the hint")
        assertEqual(nanoLanguage(detected("ja")), .code("ja"))
        assertEqual(nanoLanguage(detected("ru"), hint: "en"), .code(nil), "a detected language Nano can't write is never replaced by the hint")
        assertEqual(nanoLanguage(mixed, hint: "en"), .code(nil), "a mixed-language meeting lets Nano detect per turn")
        assertEqual(nanoLanguage(mixed), .code(nil))
        assertEqual(nanoLanguage(uncertain, hint: "en"), .code("en"), "no agreed language, so the hint fills in")
        assertEqual(nanoLanguage(nil, hint: "es"), .code("es"), "no context at all, so the hint fills in")
        assertEqual(nanoLanguage(uncertain, hint: "ru"), .code(nil), "an unsupported hint is never sent to Nano")
        assertEqual(nanoLanguage(nil, hint: "ru"), .code(nil))
        assertEqual(nanoLanguage(uncertain), .code(nil))

        let expected = TranscriptionLanguageModelErrors.savedLanguageNeedsLanguageModel()
        for hint in [nil, "en"] as [String?] {
            switch nanoLanguage(savedRussian, hint: hint) {
            case .code(let code):
                assertTrue(false, "saved Russian must throw, not transcribe as \(String(describing: code))")
            case .error(let error):
                assertEqual(error.domain, expected.domain)
                assertEqual(error.code, expected.code)
                assertEqual(error.localizedDescription, expected.localizedDescription,
                            "a hint never papers over a saved language Nano can't do")
            }
        }
    }

    runSuite("The pick-a-model message names Cohere only for languages Cohere models can do") {
        let french = TranscriptionLanguagePreferences.modelGuidance(forLanguage: "fr")
        assertTrue(french.contains("Whisper"), french)
        assertTrue(french.contains("Cohere"), french)
        assertTrue(french.contains(TranscriptionLanguagePreferences.displayName(for: "fr")), french)
        assertTrue(french.contains("French"), french)

        let russian = TranscriptionLanguagePreferences.modelGuidance(forLanguage: "ru")
        assertTrue(russian.contains("Whisper"), russian)
        assertFalse(russian.contains("Cohere"), "Cohere models can't do Russian, so they aren't offered: \(russian)")
        assertTrue(russian.contains("Russian"), russian)
    }
}

private enum NanoLanguageOutcome: Equatable {
    case code(String?)
    case error(NSError)
}

private func nanoLanguage(_ context: TranscriptionLanguageContext?, hint: String? = nil) -> NanoLanguageOutcome {
    do {
        return .code(try CohereNanoLanguagePolicy.languageCode(for: context, userHint: hint))
    } catch {
        return .error(error as NSError)
    }
}

private func withLanguageTestDefaults(_ test: (UserDefaults) -> Void) {
    let name = "TranscriptionLanguagePreferencesTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    test(defaults)
}
