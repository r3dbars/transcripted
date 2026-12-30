import SwiftUI

/// A durable meeting/import preference, kept separate from dictation settings.
struct MeetingLanguageSettingRow: View {
    let model: TranscriptionModelChoice
    var showsDivider = true

    @AppStorage(TranscriptionLanguagePreferences.preferenceKey)
    private var storedLanguageCode = TranscriptionLanguagePreferences.automaticValue

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsControlRow(
                title: "Meeting language",
                info: GeneralInfo(
                    title: "Meeting language",
                    message: "The language new meetings and imported files are transcribed in, not dictation. With Whisper, Auto-detect checks speech from across the recording and keeps a language when the checks confidently agree; mixed or uncertain speech stays automatic. Parakeet always detects on its own. Cohere Nano and Cohere Transcribe 2B can be set to one of their 14 languages and otherwise detect on their own. Pick a language when you know which will be spoken. With Whisper or Cohere, a meeting whose audio is kept can be fixed with Transcribe again in… in its ⋯ menu."
                ),
                automationIdentifier: "transcripted.settings.general.meeting-language",
                showsDivider: false
            ) {
                Picker("Meeting language", selection: languageSelection) {
                    Text("Auto-detect").tag(TranscriptionLanguagePreferences.automaticValue)
                    ForEach(TranscriptionLanguagePreferences.languages(for: model)) { language in
                        Text(language.title).tag(language.code)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityIdentifier("transcripted.settings.general.meeting-language.picker")
                .help("Language for new meetings and imported files. Does not change dictation.")
            }

            if let caption = captionLines, !caption.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(caption, id: \.self) { line in
                        Text(line)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }

            if showsDivider {
                SettingsRowHairline()
            }
        }
    }

    private var preferredLanguageCode: String {
        TranscriptionLanguagePreferences.normalizedLanguageCode(storedLanguageCode)
    }

    private var captionLines: [String]? {
        let saved = preferredLanguageCode
        let savedIsWaiting = saved != TranscriptionLanguagePreferences.automaticValue && !model.supportsLanguage(saved)
        switch model {
        case .whisperLargeV3Turbo:
            return nil
        case .tinyASR:
            return ["TinyASR uses one language per recording. Auto-detect checks for English, Spanish, Italian or Portuguese."]
        case .cohereNano, .cohereTranscribe2B:
            guard savedIsWaiting else { return nil }
            return [
                "\(model.title) can't transcribe \(TranscriptionLanguagePreferences.displayName(for: saved)), so it detects languages automatically. It's saved for Whisper."
            ]
        case .parakeetTDTv3, .parakeetUltraExperimental:
            var lines = [
                "Choose Whisper or Cohere to set a language. Parakeet detects languages automatically."
            ]
            if savedIsWaiting {
                let models = TranscriptionModelChoice.cohereNano.supportsLanguage(saved) ? "Whisper or Cohere" : "Whisper"
                lines.append("\(TranscriptionLanguagePreferences.displayName(for: saved)) is saved for \(models).")
            }
            return lines
        }
    }

    private var languageSelection: Binding<String> {
        Binding(
            get: {
                TranscriptionLanguagePreferences.effectiveLanguageCode(
                    for: model,
                    preferredLanguageCode: storedLanguageCode
                )
            },
            set: { value in
                guard TranscriptionLanguagePreferences.isSupportedPreference(value),
                      model.supportsLanguage(value) || value == TranscriptionLanguagePreferences.automaticValue else { return }
                storedLanguageCode = value
            }
        )
    }
}
