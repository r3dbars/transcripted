// MeetingTitlesSummaryOptionsRows.swift
// Settings > Meetings, under "Titles and summaries": the summary length
// (Short or Detailed) and an optional instruction for the on-device model
// (`MeetingTitlesSummaryOptions`). Both apply to meetings labeled from now on.

import SwiftUI

struct MeetingTitlesSummaryOptionsRows: View {
    var showsDivider = true

    @AppStorage(MeetingTitlesSummaryOptions.lengthKey)
    private var storedLength = MeetingTitlesSummaryLength.short.rawValue
    @AppStorage(MeetingTitlesSummaryOptions.instructionKey)
    private var storedInstruction = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsControlRow(
                title: "Summary length",
                info: GeneralInfo(
                    title: "Summary length",
                    message: "Short writes two or three sentences. Detailed writes a longer paragraph that walks through each main topic, saved in the meeting's Markdown under ## Summary. Applies to meetings labeled from now on; Detailed takes the on-device model a little longer."
                ),
                automationIdentifier: "transcripted.settings.general.meeting-summary-length"
            ) {
                Picker("Summary length", selection: $storedLength) {
                    ForEach(MeetingTitlesSummaryLength.allCases, id: \.self) { length in
                        Text(length.title).tag(length.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .accessibilityIdentifier("transcripted.settings.general.meeting-summary-length.picker")
            }

            SettingsControlRow(
                title: "Summary instruction",
                info: GeneralInfo(
                    title: "Summary instruction",
                    message: "Optional. One or two sentences the on-device model follows when it writes the takeaway and summary, like \"Say what the meeting was about, not what it concluded.\" Leave it empty for the usual summary. If you use your own local server, it receives this instruction too."
                ),
                automationIdentifier: "transcripted.settings.general.meeting-summary-instruction",
                showsDivider: showsDivider
            ) {
                TextField("Optional", text: instructionBinding, prompt: Text("Optional"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
                    .accessibilityLabel(Text("Summary instruction"))
                    .accessibilityIdentifier("transcripted.settings.general.meeting-summary-instruction.field")
                    .help("Empty keeps the usual summary. Up to \(MeetingTitlesSummaryOptions.maxInstructionCharacters) characters.")
            }
        }
    }

    /// Caps what's typed; the job cleans it again when it reads it.
    private var instructionBinding: Binding<String> {
        Binding(
            get: { storedInstruction },
            set: { storedInstruction = String($0.prefix(MeetingTitlesSummaryOptions.maxInstructionCharacters)) }
        )
    }
}

/// The "Titles and summaries" switch, with its summary options under it
/// while it's on.
struct MeetingTitlesSettingsRows: View {
    @ObservedObject var controller: MeetingTitlesController = .shared
    var showsDivider = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MeetingTitlesSettingsRow(controller: controller, showsDivider: controller.isEnabled || showsDivider)
            if controller.isEnabled {
                MeetingTitlesSummaryOptionsRows(showsDivider: showsDivider)
            }
        }
    }
}
