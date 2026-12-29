import SwiftUI

/// The combined settings page. Runtime state and side effects stay in
/// `TranscriptedSettingsView`; this view only lays out bindings and injected
/// editor content.
struct GeneralSettingsPage<
    DictationKeyEditor: View,
    MicrophoneEditor: View,
    AutoSendEditor: View,
    MeetingsKeyEditor: View,
    LibraryEditor: View,
    PrivacyEditor: View,
    PermissionsEditor: View,
    ModelEditor: View,
    AdditionalSettings: View
>: View {
    @Binding var dictationCleanupEnabled: Bool
    @Binding var dictationSmartCleanupEnabled: Bool
    @Binding var autoDetectCallsEnabled: Bool

    /// A required permission is missing: Permissions shows first, not in Advanced.
    let showsPermissionsUpTop: Bool
    /// Model files are missing or downloading: the voice model shows first.
    let showsModelUpTop: Bool
    /// The selected voice model, which decides whether Meeting language
    /// offers languages (Whisper) or only Auto-detect (Parakeet).
    let meetingLanguageModel: TranscriptionModelChoice

    let dictationKeyEditor: () -> DictationKeyEditor
    let microphoneEditor: () -> MicrophoneEditor
    let autoSendEditor: () -> AutoSendEditor
    let meetingsKeyEditor: () -> MeetingsKeyEditor
    let libraryEditor: () -> LibraryEditor
    let privacyEditor: () -> PrivacyEditor
    let permissionsEditor: () -> PermissionsEditor
    let modelEditor: () -> ModelEditor
    let onJump: (String) -> Void
    let additionalSettings: () -> AdditionalSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Title only: the window's titlebar is hidden, so this heading is
            // the only thing naming the page.
            SettingsPageIntro(title: "Settings")

            HStack(spacing: 6) {
                ForEach(SettingsSectionJump.allCases, id: \.self) { section in
                    Button(section.rawValue) {
                        onJump(section.anchor)
                    }
                    .buttonStyle(.transcriptedQuiet)
                    .controlSize(.small)
                    .accessibilityHint(Text("Jump to \(section.rawValue) settings"))
                }
            }

            if showsPermissionsUpTop {
                SettingsGroup(title: "Permissions", identifier: "transcripted.settings.section.permissions") {
                    permissionsEditor()
                }
                .padding(.top, 8)
            }

            if showsModelUpTop {
                SettingsGroup(title: "Voice model", identifier: "transcripted.settings.section.transcription") {
                    modelEditor()
                }
                .padding(.top, 8)
            }

            SettingsGroup(title: "Dictation", identifier: "transcripted.settings.section.dictation") {
                dictationKeyEditor()

                // The section id stays the old one so smokes and anchors keep it.
                VStack(alignment: .leading, spacing: 0) {
                    microphoneEditor()
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("transcripted.settings.section.bluetooth-microphone")

                GeneralToggleRow(
                    title: "Clean up pasted text",
                    isOn: $dictationCleanupEnabled,
                    help: dictationCleanupEnabled ? "Light cleanup before pasting." : "Paste the raw transcript.",
                    info: GeneralInfo(
                        title: "Clean up pasted text",
                        message: "Removes filler words, repeats and stray spaces before pasting."
                    ),
                    automationIdentifier: "transcripted.settings.general.cleanup-pasted-text"
                )

                if dictationCleanupEnabled {
                    GeneralToggleRow(
                        title: "Smarter cleanup",
                        isOn: $dictationSmartCleanupEnabled,
                        help: dictationSmartCleanupEnabled ? "On-device AI tidies longer takes." : "Rules only.",
                        info: GeneralInfo(
                            title: "Smarter cleanup",
                            message: "Uses the on-device meeting titles model to fix restarts and punctuation in longer dictations. Runs on this Mac only, needs 16 GB of memory and the titles model, and skips any take it can't finish quickly."
                        ),
                        automationIdentifier: "transcripted.settings.general.smart-cleanup"
                    )
                }

                VStack(alignment: .leading, spacing: 0) {
                    autoSendEditor()
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("transcripted.settings.section.send-after-dictation")
            }
            .padding(.top, 8)

            SettingsGroup(title: "Meetings", identifier: "transcripted.settings.section.meetings") {
                meetingsKeyEditor()

                GeneralToggleRow(
                    title: "Auto-detect calls",
                    isOn: $autoDetectCallsEnabled,
                    help: autoDetectCallsEnabled ? "Offer to record calls and calendar meetings." : "No reminders to record.",
                    info: GeneralInfo(
                        title: "Auto-detect calls",
                        message: "Offers to record when a call starts, or when a calendar meeting with a call link is about to. Turn it off and those reminders stop. Your meetings still get their calendar titles. Detection runs on this Mac."
                    ),
                    automationIdentifier: "transcripted.settings.general.auto-detect-calls"
                )

                // With the meeting settings, not under the voice model, so
                // people who meet in several languages find it.
                MeetingLanguageSettingRow(model: meetingLanguageModel)

                MeetingTitlesSettingsRows(showsDivider: false)

                // Shown only while titles are on; observes the controller itself.
                MeetingTitlesLocalEndpointRow()
            }
            .padding(.top, 16)

            libraryEditor()
                .padding(.top, 16)

            SettingsGroup(title: "Privacy", identifier: "transcripted.settings.section.privacy") {
                privacyEditor()
            }
            .padding(.top, 16)

            additionalSettings()
                .padding(.top, 16)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.settings.page.general")
    }
}

private enum SettingsSectionJump: String, CaseIterable {
    case dictation = "Dictation"
    case meetings = "Meetings"
    case storage = "Storage"
    case privacy = "Privacy"
    case about = "About"

    var anchor: String {
        switch self {
        case .dictation: "transcripted.settings.section.dictation"
        case .meetings: "transcripted.settings.section.meetings"
        case .storage: "transcripted.settings.section.storage"
        case .privacy: "transcripted.settings.section.privacy"
        case .about: "transcripted.settings.jump.about"
        }
    }
}

/// Transcription, app, permissions, About, and optional advanced controls.
struct AdvancedSettingsSection<
    KeyboardShortcutsEditor: View,
    MicProcessingEditor: View,
    SpeakerEditor: View,
    ModelEditor: View,
    PermissionsEditor: View,
    AboutEditor: View,
    SupportFilesEditor: View
>: View {
    @Binding var uiSoundsEnabled: Bool
    @Binding var dictationMuffleEnabled: Bool
    let autoDetectCallsEnabled: Bool
    @Binding var autoRecordDetectedCallsEnabled: Bool
    var onAutoRecordAppToggled: (String, Bool) -> Void = { _, _ in }
    @Binding var launchAtLoginEnabled: Bool
    let launchAtLoginStatus: String
    /// Inline line under the switch when it failed or macOS is waiting for
    /// approval in Login Items. Nil when launch at login is working.
    let launchAtLoginNotice: String?
    let onOpenLoginItems: () -> Void
    @Binding var showTranscriptedInDock: Bool

    let correctionsStatusLine: String
    /// Permissions and the voice model move to the top when they need attention.
    let showsPermissions: Bool
    let showsModel: Bool

    let onTrackAction: (String) -> Void
    let onImportAudioFile: () -> Void
    let onEditCorrections: () -> Void
    let keyboardShortcutsEditor: () -> KeyboardShortcutsEditor
    let micProcessingEditor: () -> MicProcessingEditor
    let speakerEditor: () -> SpeakerEditor
    let modelEditor: () -> ModelEditor
    let permissionsEditor: () -> PermissionsEditor
    let aboutEditor: () -> AboutEditor
    let supportFilesEditor: () -> SupportFilesEditor

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if showsModel {
                SettingsGroup(title: "Dictionary & models", identifier: "transcripted.settings.section.transcription") {
                    modelEditor()
                    SettingsRowHairline()
                    transcriptionExtras
                }
            } else {
                SettingsGroup(title: "Dictionary", identifier: "transcripted.settings.section.transcription-extras") {
                    transcriptionExtras
                }
            }

            SettingsGroup(title: "System", identifier: "transcripted.settings.section.app") {
                launchAtLoginRows

                GeneralToggleRow(
                    title: "Show in Dock",
                    isOn: $showTranscriptedInDock,
                    help: showTranscriptedInDock ? "Visible in the Dock." : "Menu bar only while idle.",
                    info: GeneralInfo(
                        title: "Show in Dock",
                        message: "Off keeps Transcripted in the menu bar while idle."
                    ),
                    automationIdentifier: "transcripted.settings.general.show-in-dock"
                )

                supportFilesEditor()
            }

            if showsPermissions {
                SettingsGroup(title: "Permissions", identifier: "transcripted.settings.section.permissions") {
                    permissionsEditor()
                }
            }

            aboutEditor()
                .id(SettingsSectionJump.about.anchor)

            SettingsAdvancedDisclosure(summary: "Sound and recording options") {
                advancedOptions
            }
        }
    }

    private var advancedOptions: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroup(title: "Dictation behavior", identifier: "transcripted.settings.section.advanced-dictation") {
                GeneralToggleRow(
                    title: "Sounds",
                    isOn: $uiSoundsEnabled,
                    help: uiSoundsEnabled ? "Dictation sounds are on." : "No dictation sounds.",
                    info: GeneralInfo(
                        title: "Sounds",
                        message: "A click when dictation starts and stops, and a soft drop if it hears nothing."
                    ),
                    automationIdentifier: "transcripted.settings.general.dictation-sounds"
                )

                GeneralToggleRow(
                    title: "Muffle other audio",
                    isOn: $dictationMuffleEnabled,
                    help: dictationMuffleEnabled ? "Music sounds muffled while you talk." : "Other audio plays normally.",
                    info: GeneralInfo(
                        title: "Muffle other audio",
                        message: "Music and videos get quieter while you talk, then come back. Calls are left alone. Needs System Audio Recording."
                    ),
                    automationIdentifier: "transcripted.settings.general.dictation-muffle"
                )

                keyboardShortcutsEditor()

                NotchIslandScreenSharingRow(showsDivider: false)
            }

            SettingsGroup(title: "Meeting recording options", identifier: "transcripted.settings.section.advanced-meetings") {
                GeneralToggleRow(
                    title: "Record detected meetings automatically",
                    isOn: $autoRecordDetectedCallsEnabled,
                    help: autoRecordDetectedCallsEnabled
                        ? "Starts recording the apps below once you're in the call."
                        : "Ask before recording a detected meeting.",
                    info: GeneralInfo(
                        title: "Record detected meetings automatically",
                        message: "Starts recording Zoom, Teams and Meet calls without asking, once you're really in the call. The island says it's recording, with Stop and Discard. Needs Auto-detect calls. Others on the call aren't asked, so it's off by default."
                    ),
                    automationIdentifier: "transcripted.settings.general.auto-record-detected-calls",
                    isEnabled: autoDetectCallsEnabled
                )

                if autoDetectCallsEnabled && autoRecordDetectedCallsEnabled {
                    AutoRecordDetectedCallsAppRows(onToggle: onAutoRecordAppToggled)
                }

                MeetingMicMuteControlRow()

                LiveMeetingTranscriptionRows()

                SkipEmptyMeetingsRow()

                micProcessingEditor()

                VStack(alignment: .leading, spacing: 0) {
                    speakerEditor()
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("transcripted.settings.section.speakers")
            }
        }
    }

    @ViewBuilder
    private var transcriptionExtras: some View {
        SettingsControlRow(
            title: "Corrections",
            info: GeneralInfo(
                title: "Corrections",
                message: "Your fixes for words it mishears, like \"okay ours → OKRs\". Used for new dictations and meetings."
            ),
            automationIdentifier: "transcripted.settings.general.corrections"
        ) {
            HStack(spacing: 8) {
                Text(correctionsStatusLine)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                SettingsInlineActionButton(title: "Edit…") {
                    onTrackAction("toggle_corrections")
                    onEditCorrections()
                }
            }
        }

        GeneralActionRow(
            title: HomeCaptureListCopy.ImportFileRow.title,
            value: HomeCaptureListCopy.ImportFileRow.value,
            systemImage: "waveform",
            help: HomeCaptureListCopy.ImportFileRow.help,
            automationIdentifier: HomeCaptureListCopy.ImportFileRow.automationIdentifier,
            showsDivider: false
        ) {
            onImportAudioFile()
        }
    }

    @ViewBuilder
    private var launchAtLoginRows: some View {
        GeneralToggleRow(
            title: "Launch at login",
            isOn: $launchAtLoginEnabled,
            help: launchAtLoginStatus,
            info: GeneralInfo(
                title: "Launch at login",
                message: "Opens Transcripted when you sign in, so shortcuts and call detection are ready."
            ),
            automationIdentifier: "transcripted.settings.general.launch-at-login",
            showsDivider: launchAtLoginNotice == nil
        )

        if let launchAtLoginNotice {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(LibraryTokens.attention)

                VStack(alignment: .leading, spacing: 4) {
                    Text(launchAtLoginNotice)
                        .foregroundStyle(LibraryTokens.ink2)
                        .fixedSize(horizontal: false, vertical: true)

                    Button("Open Login Items") {
                        onOpenLoginItems()
                    }
                    .buttonStyle(.transcriptedQuiet)
                    .controlSize(.small)
                    .accessibilityIdentifier("transcripted.settings.general.launch-at-login.open-login-items")
                }
            }
            .font(LibraryTokens.meta)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
            .overlay(alignment: .bottom) {
                SettingsRowHairline()
            }
        }
    }
}
