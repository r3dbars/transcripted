import ArgumentParser
import Foundation
import TranscriptedCaptureKit

/// Snapshot once per command. Use the app's read-only migration function,
/// never preferredModel(), which can persist a migration on the app's behalf.
struct CLISpeechSelection {
    let model: TranscriptionModelChoice
    let language: String?
    let modelsDir: String?

    static let names = TranscriptionModelChoice.allCases.map(\.rawValue).joined(separator: ", ")
    static let help = ArgumentHelp(
        "Override the app's selected Voice model (default: Parakeet if unset). "
        + "Use \(names). Short names include parakeet, whisper and parakeet-ultra. "
        + "Download models in Transcripted first."
    )

    static func parse(_ name: String) throws -> TranscriptionModelChoice {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value == "whisper" { return .whisperLargeV3Turbo }
        if value == "parakeet-ultra" { return .parakeetUltraExperimental }
        guard let choice = TranscriptionModelChoice.allCases.first(where: {
            [$0.rawValue, $0.title, $0.transcriptionEngineDisplayName].contains { $0.lowercased() == value }
        }) else {
            throw ValidationError("Unknown speech model '\(name)'. Valid models: \(names).")
        }
        return choice
    }

    static func appDomain(environment: [String: String]) -> String? {
        if let domain = environment[CustomDictionaryLocation.domainEnvironmentKey], !domain.isEmpty {
            return domain.hasPrefix(CustomDictionaryLocation.testDomainPrefix) ? domain : nil
        }
        // Redirecting the capture library does not change Voice preferences.
        // Isolated app containers and automated launches must opt into a test suite.
        let isolated = ["TRANSCRIPTED_CONTAINER_DIR", "TRANSCRIPTED_AUTOMATED_HARNESS",
                        "TRANSCRIPTED_LAUNCH_UI_SMOKE_REPORT", "TRANSCRIPTED_FIRST_RUN_RELIABILITY_REPORT"]
        guard !isolated.contains(where: { !(environment[$0] ?? "").isEmpty }) else { return nil }
        return CustomDictionaryLocation.appDomain
    }

    static func resolve(
        override: String?, modelsDir: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Self {
        let settings = appDomain(environment: environment).flatMap { UserDefaults.standard.persistentDomain(forName: $0) } ?? [:]
        let language = settings[TranscriptionLanguagePreferences.preferenceKey] as? String
        let stored = settings[TranscriptionModelPreferences.preferredModelKey] as? String
        let explicit = try override.map(parse)
        let model: TranscriptionModelChoice
        if let modelsDir {
            // A staged folder predates --model and already selects a specific Parakeet.
            model = hasUltraMarker(modelsDir) ? .parakeetUltraExperimental : .parakeetTDTv3
            if let explicit, explicit != model {
                throw ValidationError("--models-dir contains \(model.title) models and conflicts with --model \(explicit.rawValue).")
            }
        } else {
            model = explicit ?? stored.flatMap {
                TranscriptionModelPreferences.migratedModel(forStoredRawValue: $0, languageRawValue: language)
            } ?? TranscriptionModelPreferences.defaultModel
        }
        return Self(model: model, language: language.flatMap { model.supportsLanguage($0) ? $0 : nil }, modelsDir: modelsDir)
    }

    static func hasUltraMarker(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: URL(fileURLWithPath: path)
            .appendingPathComponent(ParakeetModelVariant.localInstallMarkerFileName).path)
    }

    static func missing(_ model: TranscriptionModelChoice) -> ValidationError {
        let action = model == .parakeetUltraExperimental
            ? "Install Parakeet Ultra with the local conversion script first."
            : "Download it by selecting it in Transcripted Settings → Voice model."
        return ValidationError("\(model.title) is not downloaded or is incomplete. \(action) Valid models: \(names).")
    }
}

#if TRANSCRIPTEDCLI_WITH_TRANSCRIPTION
extension FileManager {
    var transcriptedAppSupportRootURL: URL {
        if let path = ProcessInfo.processInfo.environment["TRANSCRIPTED_CONTAINER_DIR"],
           path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        return homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Transcripted")
    }
}
#endif
