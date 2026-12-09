import Foundation

func testTranscriptionModelPreferences() {
    runSuite("User-facing STT choices are Parakeet V3, Whisper Large V3 Turbo, Cohere Nano and Cohere Transcribe 2B") {
        assertEqual(TranscriptionModelPreferences.defaultModel, .parakeetTDTv3)
        assertEqual(TranscriptionModelChoice.allCases, [
            .parakeetTDTv3,
            .whisperLargeV3Turbo,
            .parakeetUltraExperimental,
            .cohereNano,
            .cohereTranscribe2B,
        ])
        assertEqual(TranscriptionModelChoice.parakeetTDTv3.parakeetVariant, .v3)
        assertEqual(TranscriptionModelChoice.parakeetUltraExperimental.parakeetVariant, .ultra)
        assertNil(TranscriptionModelChoice.whisperLargeV3Turbo.parakeetVariant)
        assertNil(TranscriptionModelChoice.cohereNano.parakeetVariant)
        assertNil(TranscriptionModelChoice.cohereTranscribe2B.parakeetVariant)
        assertEqual(TranscriptionModelChoice.cohereNano.cohereVariant, .nano)
        assertEqual(TranscriptionModelChoice.cohereTranscribe2B.cohereVariant, .transcribe2B)

        let visibleWithoutLocalInstall = TranscriptionModelChoice.allCases.filter { model in
            TranscriptionModelVisibilityPolicy.isVisible(
                model,
                selectedModel: .parakeetTDTv3,
                physicalMemoryBytes: 16 << 30,
                isLocallyInstalled: { _ in false }
            )
        }
        assertEqual(
            visibleWithoutLocalInstall,
            [.parakeetTDTv3, .whisperLargeV3Turbo, .cohereNano, .cohereTranscribe2B],
            "normal installs on a 16 GB Mac see Parakeet, Whisper, Cohere Nano and Cohere Transcribe 2B, never Ultra"
        )
    }

    runSuite("Parakeet Ultra is an experimental v3-shaped model that is never downloaded") {
        let ultra = ParakeetModelVariant.ultra
        assertTrue(ultra.isLocalInstallOnly)
        assertFalse(ParakeetModelVariant.v3.isLocalInstallOnly)
        assertEqual(ultra.jointModelName, ParakeetModelVariant.v3.jointModelName)
        assertEqual(ultra.requiredModelDirectoryNames, ParakeetModelVariant.v3.requiredModelDirectoryNames)
        assertEqual(ultra.requiredFileNames, ParakeetModelVariant.v3.requiredFileNames + ["transcripted-model.json"],
            "an Ultra folder without the install marker is not Ultra")
        // FluidAudio resolves <parent>/parakeet-tdt-0.6b-v3, so the leaf must
        // keep that name while the parent carries Ultra's identity.
        assertEqual(ultra.localInstallRelativePath, "parakeet-ultra/parakeet-tdt-0.6b-v3")
        assertNil(ParakeetModelVariant.v3.localInstallRelativePath)
        assertEqual(TranscriptionModelPreferences.defaultModel, .parakeetTDTv3, "Ultra is opt-in only")
    }

    runSuite("The model picker hides Ultra until it is installed") {
        let installed: (ParakeetModelVariant) -> Bool = { _ in true }
        let missing: (ParakeetModelVariant) -> Bool = { _ in false }
        for model in TranscriptionModelChoice.allCases
        where model != .parakeetUltraExperimental && model != .cohereTranscribe2B {
            assertTrue(TranscriptionModelVisibilityPolicy.isVisible(
                model, selectedModel: .parakeetTDTv3, physicalMemoryBytes: 8 << 30, isLocallyInstalled: missing
            ), "\(model.rawValue) is always offered, even on an 8 GB Mac")
        }
        assertFalse(TranscriptionModelVisibilityPolicy.isVisible(
            .parakeetUltraExperimental, selectedModel: .parakeetTDTv3, isLocallyInstalled: missing
        ))
        assertTrue(TranscriptionModelVisibilityPolicy.isVisible(
            .parakeetUltraExperimental, selectedModel: .parakeetTDTv3, isLocallyInstalled: installed
        ))
        assertTrue(TranscriptionModelVisibilityPolicy.isVisible(
            .parakeetUltraExperimental, selectedModel: .parakeetUltraExperimental, isLocallyInstalled: missing
        ), "a selected model stays listed so the picker never goes blank")
    }

    runSuite("Cohere Transcribe 2B is offered only on Macs with 16 GB of memory or more") {
        func visible(_ memory: UInt64, selected: TranscriptionModelChoice = .parakeetTDTv3) -> Bool {
            TranscriptionModelVisibilityPolicy.isVisible(
                .cohereTranscribe2B, selectedModel: selected, physicalMemoryBytes: memory, isLocallyInstalled: { _ in false }
            )
        }
        assertEqual(TranscriptionModelVisibilityPolicy.cohereTranscribe2BMinimumMemoryGB, 16)
        assertFalse(visible(8 << 30), "an 8 GB Mac doesn't see the 2B")
        assertFalse(visible((16 << 30) - 1), "just under 16 GB hides it")
        assertTrue(visible(16 << 30), "a 16 GB Mac (reported as exactly 16 GiB) sees it")
        assertTrue(visible(128 << 30), "a big-memory Mac sees it")
        assertTrue(visible(8 << 30, selected: .cohereTranscribe2B),
                   "a Mac under the line that already has it selected (synced or managed prefs) still sees its choice")
        for model in [TranscriptionModelChoice.cohereNano, .parakeetTDTv3, .whisperLargeV3Turbo] {
            assertTrue(TranscriptionModelVisibilityPolicy.isVisible(
                model, selectedModel: .cohereTranscribe2B, physicalMemoryBytes: 8 << 30, isLocallyInstalled: { _ in false }
            ), "\(model.rawValue) stays offered so someone on the 2B can move off it")
        }
    }

    runSuite("Cohere Transcribe 2B refuses to load under 16 GB with a message that says what to do") {
        let refusal = TranscriptionModelVisibilityPolicy.cohereLoadRefusal(for: .transcribe2B, physicalMemoryBytes: 8 << 30)
        assertNotNil(refusal, "a selection that reached an 8 GB Mac (synced, managed or picked before the gate) doesn't load")
        assertTrue(refusal?.contains("16 GB") == true, refusal ?? "")
        assertTrue(refusal?.contains("Cohere Nano") == true, "it names a model that works here: \(refusal ?? "")")
        assertNil(TranscriptionModelVisibilityPolicy.cohereLoadRefusal(for: .transcribe2B, physicalMemoryBytes: 16 << 30))
        assertNil(TranscriptionModelVisibilityPolicy.cohereLoadRefusal(for: .nano, physicalMemoryBytes: 8 << 30),
                  "Nano has no memory gate")
    }

    runSuite("A Cohere download must leave room for recordings on the same disk") {
        let gib: Int64 = 1 << 30
        let twoB = CohereModelVariant.transcribe2B
        assertFalse(twoB.hasRoomToDownload(remainingBytes: 2 * gib, freeBytes: 2 * gib + gib / 2),
                    "a 2B download that only just fits would leave the next meeting no room")
        assertTrue(twoB.hasRoomToDownload(remainingBytes: 2 * gib, freeBytes: 4 * gib))
        assertFalse(CohereModelVariant.nano.hasRoomToDownload(remainingBytes: gib / 2, freeBytes: gib),
                    "Nano keeps a headroom too")
        assertTrue(CohereModelVariant.nano.hasRoomToDownload(remainingBytes: gib / 2, freeBytes: 2 * gib))
        assertTrue(twoB.hasRoomToDownload(remainingBytes: 0, freeBytes: 0), "nothing left to download needs no room")
        assertTrue(twoB.hasRoomToDownload(remainingBytes: 2 * gib, freeBytes: nil), "a volume that won't say isn't blocked")
    }

    runSuite("The 2B's picker copy says what it's for and what it costs") {
        let summary = TranscriptionModelChoice.cohereTranscribe2B.summary
        assertTrue(summary.contains("non-English and mixed-language speech in those languages"),
                   "the accuracy claim stays inside its 14 languages: \(summary)")
        assertTrue(summary.contains("Slower"), summary)
        assertTrue(summary.contains("16 GB+"), summary)
        assertTrue(summary.contains("Cohere's most accurate model"),
                   "the accuracy claim is Cohere's own, against Nano, not every Voice model: \(summary)")
        assertFalse(summary.contains("most accurate model here"),
                    "no flat claim over Whisper and Parakeet: it ties Nano on English meetings")
    }

    runSuite("TranscriptionModelPreferences defaults to Parakeet") {
        let suiteName = "TranscriptionModelPreferencesTests.default.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        assertEqual(
            TranscriptionModelPreferences.preferredModel(userDefaults: defaults),
            .parakeetTDTv3,
            "Parakeet should be the out-of-box preferred model"
        )
    }

    runSuite("TranscriptionModelPreferences stores a Whisper preference") {
        let suiteName = "TranscriptionModelPreferencesTests.whisper.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        TranscriptionModelPreferences.setPreferredModel(.whisperLargeV3Turbo, userDefaults: defaults)

        assertEqual(
            TranscriptionModelPreferences.preferredModel(userDefaults: defaults),
            .whisperLargeV3Turbo,
            "users should be able to save Whisper Large V3 Turbo"
        )
    }

    runSuite("TranscriptionModelPreferences stores a Cohere Transcribe 2B preference") {
        let suiteName = "TranscriptionModelPreferencesTests.cohere2b.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        TranscriptionModelPreferences.setPreferredModel(.cohereTranscribe2B, userDefaults: defaults)

        assertEqual(
            TranscriptionModelPreferences.preferredModel(userDefaults: defaults),
            .cohereTranscribe2B,
            "users should be able to save Cohere Transcribe 2B"
        )
    }

    runSuite("TranscriptionModelPreferences migrates every retired stored model ID to its successor") {
        let suiteName = "TranscriptionModelPreferencesTests.migrate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let expectedMigrations: [(legacyRawValue: String, expected: TranscriptionModelChoice)] = [
            ("parakeet-tdt-v2", .parakeetTDTv3),
            ("apple-speech", .parakeetTDTv3),
            ("parakeet-ultra", .parakeetTDTv3),
            ("nemotron-streaming-0.6b", .parakeetTDTv3),
            ("whisper-large-v3", .whisperLargeV3Turbo),
        ]

        for (legacyRawValue, expected) in expectedMigrations {
            let iterSuite = "TranscriptionModelPreferencesTests.migrate.\(legacyRawValue).\(UUID().uuidString)"
            let iterDefaults = UserDefaults(suiteName: iterSuite)!
            defer { iterDefaults.removePersistentDomain(forName: iterSuite) }

            iterDefaults.set(legacyRawValue, forKey: "transcription-model-preference")
            assertEqual(
                TranscriptionModelPreferences.migratedModel(
                    forStoredRawValue: legacyRawValue,
                    languageRawValue: "auto",
                    preferredLanguages: ["en-US"]
                ),
                expected,
                "legacy rawValue '\(legacyRawValue)' should explicitly map to \(expected.rawValue)"
            )
            assertEqual(
                TranscriptionModelPreferences.preferredModel(
                    userDefaults: iterDefaults,
                    preferredLanguages: ["en-US"]
                ),
                expected,
                "stored '\(legacyRawValue)' must seamlessly migrate to \(expected.rawValue)"
            )
            assertEqual(
                TranscriptionModelPreferences.didMigrateFromParakeetV2(userDefaults: iterDefaults),
                legacyRawValue == "parakeet-tdt-v2",
                "only parakeet-tdt-v2 migration should set the Parakeet V2 cache reclamation flag"
            )
        }
    }

    runSuite("TranscriptionModelPreferences migrates apple-speech to Whisper Turbo for any explicit language or non-European locale") {
        // Explicit non-Parakeet language (ja) migrates to Whisper Large V3 Turbo even on an English Mac.
        assertEqual(
            TranscriptionModelPreferences.migratedModel(
                forStoredRawValue: "apple-speech",
                languageRawValue: "ja",
                preferredLanguages: ["en-US"]
            ),
            .whisperLargeV3Turbo,
            "apple-speech with explicit Japanese meeting language must migrate to Whisper Large V3 Turbo"
        )

        // Explicit European languages (de, es) also migrate to Whisper Large V3 Turbo because
        // STTRouter rejects Parakeet V3 + .explicit language on recovered imports and retries.
        assertEqual(
            TranscriptionModelPreferences.migratedModel(
                forStoredRawValue: "apple-speech",
                languageRawValue: "de",
                preferredLanguages: ["en-US"]
            ),
            .whisperLargeV3Turbo,
            "apple-speech with explicit German meeting language must migrate to Whisper Large V3 Turbo"
        )
        assertEqual(
            TranscriptionModelPreferences.migratedModel(
                forStoredRawValue: "apple-speech",
                languageRawValue: "es",
                preferredLanguages: ["en-US"]
            ),
            .whisperLargeV3Turbo,
            "apple-speech with explicit Spanish meeting language must migrate to Whisper Large V3 Turbo"
        )

        // Auto meeting language on a Japanese Mac migrates to Whisper Large V3 Turbo.
        assertEqual(
            TranscriptionModelPreferences.migratedModel(
                forStoredRawValue: "apple-speech",
                languageRawValue: "auto",
                preferredLanguages: ["ja-JP"]
            ),
            .whisperLargeV3Turbo,
            "apple-speech with auto language on a Japanese Mac must migrate to Whisper Large V3 Turbo"
        )

        // Auto meeting language on an English Mac migrates to Parakeet V3.
        assertEqual(
            TranscriptionModelPreferences.migratedModel(
                forStoredRawValue: "apple-speech",
                languageRawValue: "auto",
                preferredLanguages: ["en-US"]
            ),
            .parakeetTDTv3,
            "apple-speech with auto language on an English Mac should migrate to Parakeet V3"
        )

        // First read persists the migrated choice so a later Mac locale change never flips it silently.
        let suiteName = "TranscriptionModelPreferencesTests.appleSpeechPersist.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("apple-speech", forKey: "transcription-model-preference")
        TranscriptionLanguagePreferences.setPreferredLanguageCode("ja", userDefaults: defaults)
        assertEqual(
            TranscriptionModelPreferences.preferredModel(userDefaults: defaults, preferredLanguages: ["en-US"]),
            .whisperLargeV3Turbo,
            "stored apple-speech with saved Japanese meeting language should migrate to Whisper Large V3 Turbo"
        )
        assertEqual(
            defaults.string(forKey: "transcription-model-preference"),
            TranscriptionModelChoice.whisperLargeV3Turbo.rawValue,
            "migrated model must be persisted on first read"
        )

        let autoSuiteName = "TranscriptionModelPreferencesTests.appleSpeechAutoPersist.\(UUID().uuidString)"
        let autoDefaults = UserDefaults(suiteName: autoSuiteName)!
        defer { autoDefaults.removePersistentDomain(forName: autoSuiteName) }

        autoDefaults.set("apple-speech", forKey: "transcription-model-preference")
        assertEqual(
            TranscriptionModelPreferences.preferredModel(userDefaults: autoDefaults, preferredLanguages: ["ja-JP"]),
            .whisperLargeV3Turbo,
            "stored apple-speech with auto language on a Japanese Mac should migrate to Whisper Large V3 Turbo"
        )
        assertEqual(
            autoDefaults.string(forKey: "transcription-model-preference"),
            TranscriptionModelChoice.whisperLargeV3Turbo.rawValue,
            "locale-based apple-speech migration must persist on first read"
        )
        assertEqual(
            TranscriptionModelPreferences.preferredModel(userDefaults: autoDefaults, preferredLanguages: ["en-US"]),
            .whisperLargeV3Turbo,
            "a later Mac locale change must not flip the persisted migrated model"
        )
    }

    runSuite("TranscriptionModelPreferences ignores unknown saved values") {
        let suiteName = "TranscriptionModelPreferencesTests.unknown.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        for invalid in ["not-a-real-model", "", "parakeet", "whisper-large-v3-turbo "] {
            defaults.set(invalid, forKey: "transcription-model-preference")
            assertNil(
                TranscriptionModelPreferences.migratedModel(forStoredRawValue: invalid),
                "unknown stored value '\(invalid)' should not match a migration entry"
            )
            assertEqual(
                TranscriptionModelPreferences.preferredModel(userDefaults: defaults),
                .parakeetTDTv3,
                "unknown saved model identifier '\(invalid)' should fall back to Parakeet V3"
            )
        }
    }

    runSuite("TranscriptionModelPreferences handles retired value in argumentDomain without notification, overwrite, or recursion") {
        let suiteName = "TranscriptionModelPreferencesTests.argDomain.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let originalArgDomain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer {
            defaults.setVolatileDomain(originalArgDomain, forName: UserDefaults.argumentDomain)
            defaults.removePersistentDomain(forName: suiteName)
        }

        defaults.set(TranscriptionModelChoice.whisperLargeV3Turbo.rawValue, forKey: "transcription-model-preference")
        var argDomain = originalArgDomain
        argDomain["transcription-model-preference"] = "parakeet-tdt-v2"
        defaults.setVolatileDomain(argDomain, forName: UserDefaults.argumentDomain)

        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .transcriptionModelPreferenceDidChange,
            object: nil,
            queue: nil
        ) { _ in
            notificationCount += 1
            // Re-entering preferredModel() mimics STTRouter's observer and would
            // recurse infinitely if preferredModel() posted the notification.
            _ = TranscriptionModelPreferences.preferredModel(userDefaults: defaults)
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        assertEqual(
            TranscriptionModelPreferences.preferredModel(userDefaults: defaults),
            .parakeetTDTv3,
            "retired value in argumentDomain must still resolve to its migrated successor"
        )
        assertEqual(notificationCount, 0, "migrating on read must not post transcriptionModelPreferenceDidChange")
        assertFalse(
            TranscriptionModelPreferences.didMigrateFromParakeetV2(userDefaults: defaults),
            "transient argumentDomain override must not persist the Parakeet V2 migration flag"
        )

        let persistent = defaults.persistentDomain(forName: suiteName) ?? [:]
        assertEqual(
            persistent["transcription-model-preference"] as? String,
            TranscriptionModelChoice.whisperLargeV3Turbo.rawValue,
            "retired value in argumentDomain must not overwrite the persistent domain"
        )
    }

    runSuite("A saved Cohere Nano choice reads back as Cohere Nano and is not rewritten") {
        withModelTestDefaults { defaults in
            defaults.set("cohere-nano", forKey: "transcription-model-preference")
            assertEqual(TranscriptionModelPreferences.preferredModel(userDefaults: defaults), .cohereNano)
            assertEqual(defaults.string(forKey: "transcription-model-preference"), "cohere-nano",
                        "reading the preference must not rewrite a valid Nano choice")
            let models = TranscriptionModelPreferences.preferredModels(userDefaults: defaults)
            assertEqual(models.dictation, .cohereNano)
            assertEqual(models.meeting, .cohereNano)
        }
    }

    runSuite("A downloaded 1.1.83 Nano opt-in keeps Nano for dictation and preserves the prior meeting model") {
        let priorModels: [(String?, TranscriptionModelChoice)] = [
            (nil, .parakeetTDTv3),
            ("parakeet-tdt-v3", .parakeetTDTv3),
            ("whisper-large-v3-turbo", .whisperLargeV3Turbo),
            ("parakeet-ultra-experimental", .parakeetUltraExperimental),
            ("whisper-large-v3", .whisperLargeV3Turbo),
        ]
        for (stored, meeting) in priorModels {
            withModelTestDefaults { defaults in
                defaults.set(stored, forKey: "transcription-model-preference")
                defaults.set(true, forKey: TranscriptionModelPreferences.legacyCohereNanoSwitchKey)
                let result = TranscriptionModelPreferences.migrateLegacyCohereNanoSwitch(
                    userDefaults: defaults, cohereNanoIsDownloaded: { true }
                )
                assertEqual(result, .selectedCohereNanoForDictation)
                let models = TranscriptionModelPreferences.preferredModels(userDefaults: defaults)
                assertEqual(models.dictation, .cohereNano)
                assertEqual(models.meeting, meeting, "prior model: \(stored ?? "default")")
                assertNil(defaults.object(forKey: TranscriptionModelPreferences.legacyCohereNanoSwitchKey))
                assertEqual(
                    TranscriptionModelPreferences.migrateLegacyCohereNanoSwitch(
                        userDefaults: defaults, cohereNanoIsDownloaded: { false }
                    ),
                    .notNeeded
                )
                let nextLaunch = TranscriptionModelPreferences.preferredModels(userDefaults: defaults)
                assertEqual(nextLaunch.dictation, .cohereNano)
                assertEqual(nextLaunch.meeting, meeting)
            }
        }
    }

    runSuite("The old Nano switch without the download keeps the person's model") {
        withModelTestDefaults { defaults in
            defaults.set("whisper-large-v3-turbo", forKey: "transcription-model-preference")
            defaults.set(true, forKey: TranscriptionModelPreferences.legacyCohereNanoSwitchKey)
            let result = TranscriptionModelPreferences.migrateLegacyCohereNanoSwitch(
                userDefaults: defaults, cohereNanoIsDownloaded: { false }
            )
            assertEqual(result, .keptModel(.whisperLargeV3Turbo))
            let models = TranscriptionModelPreferences.preferredModels(userDefaults: defaults)
            assertEqual(models.dictation, .whisperLargeV3Turbo, "no Nano files, no Nano selection")
            assertEqual(models.meeting, .whisperLargeV3Turbo)
            assertEqual(defaults.string(forKey: "transcription-model-preference"), "whisper-large-v3-turbo")
            assertNil(defaults.object(forKey: TranscriptionModelPreferences.legacyCohereNanoSwitchKey))
        }
    }

    runSuite("A meeting language unsupported by Nano stays available in Whisper while dictation uses Nano") {
        withModelTestDefaults { defaults in
            defaults.set("whisper-large-v3-turbo", forKey: "transcription-model-preference")
            defaults.set("ru", forKey: TranscriptionLanguagePreferences.preferenceKey)
            defaults.set(true, forKey: TranscriptionModelPreferences.legacyCohereNanoSwitchKey)
            let result = TranscriptionModelPreferences.migrateLegacyCohereNanoSwitch(
                userDefaults: defaults, cohereNanoIsDownloaded: { true }
            )
            assertEqual(result, .selectedCohereNanoForDictation)
            let models = TranscriptionModelPreferences.preferredModels(userDefaults: defaults)
            assertEqual(models.dictation, .cohereNano)
            assertEqual(models.meeting, .whisperLargeV3Turbo)
            let language = TranscriptionLanguagePreferences.preferredLanguageCode(userDefaults: defaults)
            assertEqual(language, "ru")
            assertTrue(models.meeting.supportsLanguage(language))
        }
    }

    runSuite("The old Nano switch, off, leaves the model alone and is removed") {
        withModelTestDefaults { defaults in
            defaults.set("whisper-large-v3-turbo", forKey: "transcription-model-preference")
            defaults.set(false, forKey: TranscriptionModelPreferences.legacyCohereNanoSwitchKey)
            let result = TranscriptionModelPreferences.migrateLegacyCohereNanoSwitch(
                userDefaults: defaults, cohereNanoIsDownloaded: { true }
            )
            assertEqual(result, .keptModel(.whisperLargeV3Turbo))
            let models = TranscriptionModelPreferences.preferredModels(userDefaults: defaults)
            assertEqual(models.dictation, .whisperLargeV3Turbo)
            assertEqual(models.meeting, .whisperLargeV3Turbo)
            assertNil(defaults.object(forKey: TranscriptionModelPreferences.legacyCohereNanoSwitchKey))
        }
    }

    runSuite("Without the old Nano switch, dictation and meetings share the Voice model") {
        let priorModels: [(String?, TranscriptionModelChoice)] = [
            (nil, .parakeetTDTv3),
            ("whisper-large-v3-turbo", .whisperLargeV3Turbo),
        ]
        for (stored, expected) in priorModels {
            withModelTestDefaults { defaults in
                defaults.set(stored, forKey: "transcription-model-preference")
                let before = defaults.dictionaryRepresentation()
                assertEqual(
                    TranscriptionModelPreferences.migrateLegacyCohereNanoSwitch(
                        userDefaults: defaults, cohereNanoIsDownloaded: { true }
                    ),
                    .notNeeded
                )
                assertTrue(NSDictionary(dictionary: before).isEqual(to: defaults.dictionaryRepresentation()),
                           "no legacy key, no writes")
                let models = TranscriptionModelPreferences.preferredModels(userDefaults: defaults)
                assertEqual(models.dictation, expected)
                assertEqual(models.meeting, expected)
            }
        }
    }

    runSuite("A later Voice model choice applies to both surfaces, including an explicit pick of Nano") {
        let choices: [TranscriptionModelChoice] = [.parakeetTDTv3, .cohereNano]
        for choice in choices {
            withModelTestDefaults { defaults in
                defaults.set(true, forKey: TranscriptionModelPreferences.legacyCohereNanoSwitchKey)
                TranscriptionModelPreferences.migrateLegacyCohereNanoSwitch(
                    userDefaults: defaults, cohereNanoIsDownloaded: { true }
                )
                TranscriptionModelPreferences.setPreferredModel(choice, userDefaults: defaults)
                assertEqual(
                    TranscriptionModelPreferences.migrateLegacyCohereNanoSwitch(
                        userDefaults: defaults, cohereNanoIsDownloaded: { true }
                    ),
                    .notNeeded
                )
                let models = TranscriptionModelPreferences.preferredModels(userDefaults: defaults)
                assertEqual(models.dictation, choice)
                assertEqual(models.meeting, choice)
            }
        }
    }

    runSuite("The old Nano switch never overwrites a model forced by a launch argument") {
        let suiteName = "TranscriptionModelPreferencesTests.nanoForced.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let originalArgDomain = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer {
            defaults.setVolatileDomain(originalArgDomain, forName: UserDefaults.argumentDomain)
            defaults.removePersistentDomain(forName: suiteName)
        }
        var argDomain = originalArgDomain
        argDomain["transcription-model-preference"] = "whisper-large-v3-turbo"
        defaults.setVolatileDomain(argDomain, forName: UserDefaults.argumentDomain)
        defaults.set(true, forKey: TranscriptionModelPreferences.legacyCohereNanoSwitchKey)

        let result = TranscriptionModelPreferences.migrateLegacyCohereNanoSwitch(
            userDefaults: defaults, cohereNanoIsDownloaded: { true }
        )
        assertEqual(result, .keptModel(.whisperLargeV3Turbo))
        let models = TranscriptionModelPreferences.preferredModels(userDefaults: defaults)
        assertEqual(models.dictation, .whisperLargeV3Turbo)
        assertEqual(models.meeting, .whisperLargeV3Turbo)
        let persistent = defaults.persistentDomain(forName: suiteName) ?? [:]
        assertNil(persistent["transcription-model-preference"] as? String,
                  "nothing is written under the forced value")
    }

    runSuite("No model treats auto as a language it supports") {
        for model in TranscriptionModelChoice.allCases {
            assertFalse(model.supportsLanguage("auto"), "\(model.rawValue): auto is not a language")
        }
    }
}

private func withModelTestDefaults(_ test: (UserDefaults) -> Void) {
    let name = "TranscriptionModelPreferencesTests.nano.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    test(defaults)
}
