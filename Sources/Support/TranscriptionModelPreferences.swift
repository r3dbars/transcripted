import Foundation

/// App-owned model identity; conversion to FluidAudio stays at the Speech boundary.
enum ParakeetModelVariant: String, CaseIterable, Sendable {
    case v3
    /// Moondream's Parakeet Ultra: a retrained parakeet-tdt-0.6b-v3 with the
    /// same architecture and tokenizer, so FluidAudio loads it as v3. There is
    /// no hosted Core ML build, so it is never downloaded or bundled; it only
    /// exists once scripts/models/parakeet-ultra has converted and installed it.
    case ultra

    /// Marker the Ultra install script writes last. It sits inside the folder
    /// FluidAudio loads, so a FluidAudio "delete and re-download v3" recovery
    /// removes it, and a folder without it is never treated as Ultra.
    static let localInstallMarkerFileName = "transcripted-model.json"

    var directoryName: String { "parakeet-tdt-0.6b-\(rawValue)" }
    var jointModelName: String { "JointDecisionv3.mlmodelc" }
    var requiredModelDirectoryNames: [String] {
        ["Encoder.mlmodelc", jointModelName, "Decoder.mlmodelc", "Preprocessor.mlmodelc"]
    }
    var requiredFileNames: [String] {
        // FluidAudio v0.17.0: ModelNames.swift and AsrModels.getRequiredModels
        // define the compiled model set. Recheck this contract when changing
        // the dependency version.
        switch self {
        case .v3:
            return ["config.json", "parakeet_v3_vocab.json", "parakeet_vocab.json"]
        case .ultra:
            return ["config.json", "parakeet_v3_vocab.json", "parakeet_vocab.json", Self.localInstallMarkerFileName]
        }
    }

    /// Experimental models installed by a local script: never downloaded
    /// (FluidAudio would fetch stock v3 instead) and never bundled.
    var isLocalInstallOnly: Bool { self == .ultra }

    /// Where a local-install-only model lives under Transcripted's models
    /// folder. FluidAudio's AsrModels.load(from:) resolves
    /// `<parent>/parakeet-tdt-0.6b-v3`, so the leaf keeps the v3 folder name
    /// and the parent folder carries the identity.
    var localInstallRelativePath: String? {
        switch self {
        case .v3: return nil
        case .ultra: return "parakeet-ultra/parakeet-tdt-0.6b-v3"
        }
    }
}

/// App-owned identity for Cohere Transcribe 2 models run by the bundled
/// transcribe.cpp Metal runtime. Both share the same 14 languages and native
/// engine; only one variant stays loaded in Metal memory at a time.
enum CohereModelVariant: String, CaseIterable, Identifiable, Sendable {
    case nano = "cohere-nano"
    case transcribe2B = "cohere-transcribe-2b"

    var id: String { rawValue }

    /// Folder under `<AppSupport>/cache/`. Keep `"cohere-nano"` unchanged so
    /// existing downloads stay valid across upgrades.
    var cacheFolderName: String { rawValue }

    var modelChoice: TranscriptionModelChoice {
        switch self {
        case .nano: return .cohereNano
        case .transcribe2B: return .cohereTranscribe2B
        }
    }

    /// Free space a download must leave behind. These downloads start as
    /// soon as the model is picked, and meeting audio, dictation audio and
    /// the capture library usually share the volume, so a download that
    /// only just fits could cut the next recording short.
    var downloadHeadroomBytes: Int64 {
        switch self {
        case .nano: return 1 << 30
        case .transcribe2B: return 2 << 30
        }
    }

    /// Whether a download of `remainingBytes` leaves `downloadHeadroomBytes`
    /// free. A volume that won't say how much is free is let through, like
    /// the store's own check.
    func hasRoomToDownload(remainingBytes: Int64, freeBytes: Int64?) -> Bool {
        guard remainingBytes > 0, let freeBytes else { return true }
        return freeBytes - remainingBytes >= downloadHeadroomBytes
    }
}

enum TranscriptionModelChoice: String, CaseIterable, Identifiable {
    case parakeetTDTv3 = "parakeet-tdt-v3"
    case whisperLargeV3Turbo = "whisper-large-v3-turbo"
    case parakeetUltraExperimental = "parakeet-ultra-experimental"
    /// Cohere Transcribe 2.0 Nano (456M), run by the bundled transcribe.cpp
    /// runtime. Its weights download only after someone picks it.
    case cohereNano = "cohere-nano"
    /// Cohere Transcribe 2.0 (2B), run by the bundled transcribe.cpp runtime.
    /// Its weights download only after someone picks it.
    case cohereTranscribe2B = "cohere-transcribe-2b"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .parakeetTDTv3:
            return "Parakeet TDT V3"
        case .whisperLargeV3Turbo:
            return "Whisper Large V3 Turbo"
        case .parakeetUltraExperimental:
            return "Parakeet Ultra (Experimental)"
        case .cohereNano:
            return "Cohere Nano"
        case .cohereTranscribe2B:
            return "Cohere Transcribe 2B"
        }
    }

    var shortTitle: String {
        switch self {
        case .parakeetTDTv3:
            return "Parakeet V3"
        case .whisperLargeV3Turbo:
            return "Whisper Turbo"
        case .parakeetUltraExperimental:
            return "Parakeet Ultra"
        case .cohereNano:
            return "Cohere Nano"
        case .cohereTranscribe2B:
            return "Cohere 2B"
        }
    }

    var summary: String {
        switch self {
        case .parakeetTDTv3:
            return "Default multilingual local model for dictation and meetings."
        case .whisperLargeV3Turbo:
            return "Local Whisper with broad language coverage."
        case .parakeetUltraExperimental:
            // CC-BY-4.0 attribution for Moondream's weights.
            return "Experimental. Moondream's retrained Parakeet V3 (Parakeet Ultra, CC-BY-4.0), converted to run on this Mac."
        case .cohereNano:
            return "Cohere Labs' Transcribe 2.0 Nano (Apache-2.0), run on this Mac in 14 languages."
        case .cohereTranscribe2B:
            // Cohere's published results put the 2B ahead of Nano mostly on
            // non-English and code-switched speech; on English meetings our
            // bench found them tied. No claim against Whisper's languages.
            return "Cohere Labs' Transcribe 2.0 2B (Apache-2.0) in 14 languages. Cohere's most accurate model, best on non-English and mixed-language speech in those languages. Slower and needs more memory (\(TranscriptionModelVisibilityPolicy.cohereTranscribe2BMinimumMemoryGB) GB+)."
        }
    }

    var isWhisper: Bool {
        switch self {
        case .parakeetTDTv3, .parakeetUltraExperimental, .cohereNano, .cohereTranscribe2B:
            return false
        case .whisperLargeV3Turbo:
            return true
        }
    }

    var isCohere: Bool {
        cohereVariant != nil
    }

    var cohereVariant: CohereModelVariant? {
        switch self {
        case .cohereNano: return .nano
        case .cohereTranscribe2B: return .transcribe2B
        case .parakeetTDTv3, .whisperLargeV3Turbo, .parakeetUltraExperimental: return nil
        }
    }

    /// Whisper and Cohere models can transcribe a meeting in a chosen
    /// language; Parakeet is always automatic.
    var supportsMeetingLanguageChoice: Bool {
        supportedLanguageCodes != nil
    }

    /// Languages this model can be told to transcribe in, or nil when it
    /// only detects on its own. Whisper takes every code in
    /// `TranscriptionLanguagePreferences.supportedLanguages`.
    var supportedLanguageCodes: Set<String>? {
        switch self {
        case .parakeetTDTv3, .parakeetUltraExperimental:
            return nil
        case .whisperLargeV3Turbo:
            return TranscriptionLanguagePreferences.supportedLanguageCodes
        case .cohereNano, .cohereTranscribe2B:
            return Self.cohereNanoLanguageCodes
        }
    }

    /// Whether a saved explicit language can be honored by this model.
    func supportsLanguage(_ code: String) -> Bool {
        supportedLanguageCodes?.contains(code) ?? false
    }

    /// The 14 languages shared by Cohere Transcribe 2.0 Nano and 2.0 (2B)
    /// GGUFs (`transcribe_capabilities.languages` at revisions e964315c and
    /// c5ee570b). The native runtime rejects any other hint with
    /// TRANSCRIBE_ERR_UNSUPPORTED_LANGUAGE.
    static let cohereNanoLanguageCodes: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
    ]

    var engineName: String {
        switch self {
        case .parakeetTDTv3, .parakeetUltraExperimental:
            return "parakeet"
        case .whisperLargeV3Turbo:
            return "whisper"
        case .cohereNano:
            return "cohere_nano"
        case .cohereTranscribe2B:
            return "cohere_transcribe_2b"
        }
    }

    /// Historical engine identifiers from retired models so older saved
    /// transcripts still show the model that made them.
    private static let legacyEngineShortTitles: [String: String] = [
        "parakeet_v2_local": "Parakeet V2",
        "whisper_large_v3_local": "Whisper",
        "apple_speech_local": "Apple Speech",
    ]

    /// Short model name for a saved transcript's `transcription_engine` id,
    /// or nil for an id this build doesn't know.
    static func shortTitle(forTranscriptionEngineIdentifier identifier: String) -> String? {
        allCases.first { $0.transcriptionEngineIdentifier == identifier }?.shortTitle
            ?? legacyEngineShortTitles[identifier]
    }

    var transcriptionEngineIdentifier: String {
        switch self {
        case .parakeetTDTv3:
            return "parakeet_local"
        case .whisperLargeV3Turbo:
            return "whisper_large_v3_turbo_local"
        case .parakeetUltraExperimental:
            return "parakeet_ultra_local"
        case .cohereNano:
            return "cohere_nano_local"
        case .cohereTranscribe2B:
            return "cohere_transcribe_2b_local"
        }
    }

    var transcriptionEngineDisplayName: String {
        switch self {
        case .parakeetTDTv3:
            return "Parakeet"
        case .whisperLargeV3Turbo:
            return "Whisper Large V3 Turbo"
        case .parakeetUltraExperimental:
            return "Parakeet Ultra"
        case .cohereNano:
            return "Cohere Nano"
        case .cohereTranscribe2B:
            return "Cohere Transcribe 2B"
        }
    }

    var whisperKitModelName: String? {
        switch self {
        case .parakeetTDTv3, .parakeetUltraExperimental, .cohereNano, .cohereTranscribe2B:
            return nil
        case .whisperLargeV3Turbo:
            return "large-v3-v20240930_turbo_632MB"
        }
    }

    var approximateDownloadSize: String {
        switch self {
        case .parakeetTDTv3:
            return "~600 MB"
        case .whisperLargeV3Turbo:
            return "~632 MB"
        case .parakeetUltraExperimental:
            // Installed locally by the conversion script, never downloaded.
            return "~600 MB"
        case .cohereNano:
            return "~528 MB"
        case .cohereTranscribe2B:
            return "~2.4 GB"
        }
    }

    var parakeetVariant: ParakeetModelVariant? {
        switch self {
        case .parakeetTDTv3: return .v3
        case .parakeetUltraExperimental: return .ultra
        case .whisperLargeV3Turbo, .cohereNano, .cohereTranscribe2B: return nil
        }
    }
}

/// Experimental script-installed models stay out of the picker until they are
/// installed, so nobody can pick a model that cannot load. Cohere
/// Transcribe 2B is offered only on Macs with enough unified memory. The
/// current choice always stays listed so the picker never shows a blank
/// selection.
enum TranscriptionModelVisibilityPolicy {
    /// Cohere Transcribe 2B's threshold. Measured on Apple Silicon
    /// (2026-12-09, through the bundled bridge), a loaded 2B session holds
    /// about 3-3.5 GB of unified memory: its 2.24 GB of weights are
    /// memory-mapped and read in place by the GPU, so the process footprint
    /// alone (~0.4 GB on a 25 min meeting) hides most of it. Add the
    /// meeting's speaker models (1-2 GB), macOS (3-4 GB) and a call app and
    /// browser, and an 8 GB Mac runs out; at 16 GB it's about a fifth of
    /// memory. Nano (~1 GB) has no gate and matched the 2B's English meeting
    /// accuracy in that bench.
    static let cohereTranscribe2BMinimumMemoryGB = 16

    static func isVisible(
        _ model: TranscriptionModelChoice,
        selectedModel: TranscriptionModelChoice,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        isLocallyInstalled: (ParakeetModelVariant) -> Bool
    ) -> Bool {
        if model == selectedModel { return true }
        if model == .cohereTranscribe2B {
            return hasMemoryForCohereTranscribe2B(physicalMemoryBytes: physicalMemoryBytes)
        }
        guard let variant = model.parakeetVariant, variant.isLocalInstallOnly else { return true }
        return isLocallyInstalled(variant)
    }

    static func hasMemoryForCohereTranscribe2B(physicalMemoryBytes: UInt64) -> Bool {
        // macOS reports a 16 GB Mac as exactly 16 GiB.
        physicalMemoryBytes >= UInt64(cohereTranscribe2BMinimumMemoryGB) << 30
    }

    /// Why `variant` must not load on this Mac, or nil when it may. The
    /// picker gate alone isn't enough: a selection synced or managed from a
    /// bigger Mac, or picked before the gate, still reaches the loader. That
    /// selection stays as it is (it's someone's explicit choice and may be
    /// right on their other Mac) and shows this as the model's failure,
    /// rather than loading anyway or quietly running another model.
    static func cohereLoadRefusal(
        for variant: CohereModelVariant,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> String? {
        guard variant == .transcribe2B,
              !hasMemoryForCohereTranscribe2B(physicalMemoryBytes: physicalMemoryBytes)
        else { return nil }
        return "\(variant.modelChoice.title) needs a Mac with \(cohereTranscribe2BMinimumMemoryGB) GB of memory or more. Pick \(TranscriptionModelChoice.cohereNano.title) or \(TranscriptionModelChoice.parakeetTDTv3.title) in Voice model."
    }
}

enum TranscriptionModelPreferences {
    static let defaultModel: TranscriptionModelChoice = .parakeetTDTv3

    private static let preferredModelKey = "transcription-model-preference"
    static let migratedFromParakeetV2Key = "transcription-migrated-from-parakeet-v2"

    static func didMigrateFromParakeetV2(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: migratedFromParakeetV2Key)
    }

    /// ISO 639-1 codes for the 25 European languages supported by Parakeet TDT V3.
    static let parakeetTDTv3SupportedLanguageCodes: Set<String> = [
        "bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr",
        "hr", "hu", "it", "lt", "lv", "mt", "nl", "pl", "pt", "ro",
        "ru", "sk", "sl", "sv", "uk",
    ]

    /// Extracts the normalized lowercase ISO 639-1 language code from the first
    /// entry in `preferredLanguages` (e.g. `"ja-JP"` -> `"ja"`, `"zh-Hans-CN"` -> `"zh"`).
    static func normalizedPrimaryLanguageCode(
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> String? {
        guard let first = preferredLanguages.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !first.isEmpty else {
            return nil
        }
        if let code = Locale(identifier: first).language.languageCode?.identifier,
           !code.isEmpty {
            return code.lowercased()
        }
        return first
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map { String($0).lowercased() }
    }

    private static func normalizedExplicitLanguageCode(_ rawValue: String?) -> String? {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty,
              trimmed != TranscriptionLanguagePreferences.automaticValue else {
            return nil
        }
        return normalizedPrimaryLanguageCode(preferredLanguages: [trimmed]) ?? trimmed
    }

    /// Resolves a stored preference rawValue to an active model choice,
    /// migrating retired choices to their closest supported successor:
    /// - `whisper-large-v3` -> `.whisperLargeV3Turbo`
    /// - `apple-speech` -> `.whisperLargeV3Turbo` when any explicit saved
    ///   meeting language is configured (since `STTRouter` rejects Parakeet V3
    ///   with `.explicit` language on recovered imports and failed-meeting
    ///   retries) or when the Mac's primary language is outside Parakeet V3's
    ///   25 supported languages; otherwise `.parakeetTDTv3`
    /// - retired Parakeet V2 / legacy `parakeet-ultra` / Nemotron -> `.parakeetTDTv3`
    static func migratedModel(
        forStoredRawValue rawValue: String,
        languageRawValue: String? = nil,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> TranscriptionModelChoice? {
        if let model = TranscriptionModelChoice(rawValue: rawValue) {
            return model
        }
        switch rawValue {
        case "whisper-large-v3":
            return .whisperLargeV3Turbo
        case "apple-speech":
            if normalizedExplicitLanguageCode(languageRawValue) != nil {
                return .whisperLargeV3Turbo
            }
            if let primaryLanguage = normalizedPrimaryLanguageCode(preferredLanguages: preferredLanguages),
               !parakeetTDTv3SupportedLanguageCodes.contains(primaryLanguage) {
                return .whisperLargeV3Turbo
            }
            return .parakeetTDTv3
        case "parakeet-tdt-v2", "parakeet-ultra", "nemotron-streaming-0.6b":
            return .parakeetTDTv3
        default:
            return nil
        }
    }

    /// Retired stored raw values migrate once to their closest supported model
    /// and persist the migrated choice so a later Mac locale change never flips
    /// the user's model silently; unknown raw values fall back to the default model.
    /// Writes directly without posting `.transcriptionModelPreferenceDidChange`,
    /// and skips writing when the key is profile-forced or overridden via
    /// `UserDefaults.argumentDomain`.
    static func preferredModel(
        userDefaults: UserDefaults = .standard,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> TranscriptionModelChoice {
        guard let rawValue = userDefaults.string(forKey: preferredModelKey) else {
            return defaultModel
        }
        if let active = TranscriptionModelChoice(rawValue: rawValue) {
            return active
        }
        let savedLanguage = TranscriptionLanguagePreferences.preferredLanguageCode(userDefaults: userDefaults)
        guard let migrated = migratedModel(
            forStoredRawValue: rawValue,
            languageRawValue: savedLanguage,
            preferredLanguages: preferredLanguages
        ) else {
            return defaultModel
        }
        let isManagedOrArgumentOverride = userDefaults.objectIsForced(forKey: preferredModelKey)
            || userDefaults.volatileDomain(forName: UserDefaults.argumentDomain)[preferredModelKey] != nil
        if !isManagedOrArgumentOverride {
            userDefaults.set(migrated.rawValue, forKey: preferredModelKey)
            if rawValue == "parakeet-tdt-v2" {
                userDefaults.set(true, forKey: migratedFromParakeetV2Key)
            }
        }
        return migrated
    }

    /// 1.1.83 offered Cohere Nano as a separate dictation switch
    /// (`dictation-cohere-nano-enabled`). Since 1.1.84 Nano is a Voice model,
    /// so someone who had the switch on gets Nano selected, once. It only
    /// moves them when the verified download is still there (otherwise they
    /// keep their model rather than face a surprise 528 MB download), never
    /// over a profile-forced or launch-argument model, and never when their
    /// current model honors a saved meeting language Nano can't (that switch
    /// would quietly turn their meetings to Auto-detect). The old switch is
    /// removed either way so it can't bring Nano back after they move off it.
    static let legacyCohereNanoSwitchKey = "dictation-cohere-nano-enabled"

    enum LegacyCohereNanoMigration: Equatable {
        case notNeeded
        case selectedCohereNano
        case keptModel(TranscriptionModelChoice)
    }

    @discardableResult
    static func migrateLegacyCohereNanoSwitch(
        userDefaults: UserDefaults = .standard,
        cohereNanoIsDownloaded: () -> Bool
    ) -> LegacyCohereNanoMigration {
        guard let wasOn = userDefaults.object(forKey: legacyCohereNanoSwitchKey) as? Bool else {
            return .notNeeded
        }
        let isManagedOrArgumentOverride = userDefaults.objectIsForced(forKey: preferredModelKey)
            || userDefaults.volatileDomain(forName: UserDefaults.argumentDomain)[preferredModelKey] != nil
        let current = preferredModel(userDefaults: userDefaults)
        let savedLanguage = TranscriptionLanguagePreferences.preferredLanguageCode(userDefaults: userDefaults)
        let wouldDropMeetingLanguage = current.supportsLanguage(savedLanguage)
            && !TranscriptionModelChoice.cohereNano.supportsLanguage(savedLanguage)
        let result: LegacyCohereNanoMigration
        if wasOn, !isManagedOrArgumentOverride, !wouldDropMeetingLanguage, cohereNanoIsDownloaded() {
            userDefaults.set(TranscriptionModelChoice.cohereNano.rawValue, forKey: preferredModelKey)
            result = .selectedCohereNano
        } else {
            result = .keptModel(current)
        }
        if !userDefaults.objectIsForced(forKey: legacyCohereNanoSwitchKey) {
            userDefaults.removeObject(forKey: legacyCohereNanoSwitchKey)
        }
        return result
    }

    static func setPreferredModel(_ model: TranscriptionModelChoice, userDefaults: UserDefaults = .standard) {
        userDefaults.set(model.rawValue, forKey: preferredModelKey)
        NotificationCenter.default.post(name: .transcriptionModelPreferenceDidChange, object: nil)
    }
}

extension Notification.Name {
    static let transcriptionModelPreferenceDidChange = Notification.Name("transcriptionModelPreferenceDidChange")
}
