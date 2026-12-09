import SwiftUI

/// Which kept track plays: Mix, You (the mic) or Others (call audio). Only
/// shown when the meeting kept more than one; sits at the end of the card
/// bar's player.
struct MeetingAudioSourceMenu: View {
    let attachment: MeetingAudioAttachment
    @Binding var selectedChoiceID: String?
    var onSelect: (MeetingAudioPlaybackChoice) -> Void = { _ in }

    private var choices: [MeetingAudioPlaybackChoice] {
        attachment.playbackChoices
    }

    private var selectedChoice: MeetingAudioPlaybackChoice? {
        attachment.playbackChoice(id: selectedChoiceID)
    }

    var body: some View {
        if choices.count > 1, let selectedChoice {
            Menu {
                ForEach(choices) { choice in
                    Button {
                        selectedChoiceID = choice.id
                        onSelect(choice)
                    } label: {
                        Label(Self.title(for: choice), systemImage: choice.id == selectedChoice.id ? "checkmark" : choice.symbolName)
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(Self.title(for: selectedChoice))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(DesignTokens.IconSize.chevron.font(weight: .medium))
                }
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
                .padding(.horizontal, 6)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            // Quiet text, but a full-size target: no pill, just room. On the
            // menu itself, since a borderless menu can drop its label's frame.
            .frame(minHeight: LibraryTokens.minimumHitTarget)
            .contentShape(Rectangle())
            .help(MeetingAudioSourceTitle.help(sourceStems: choices.map { MeetingAudioPlaybackLoadingPolicy.sourceStem(ofChoiceID: $0.id) }))
            .accessibilityLabel(Text("Audio track: \(Self.title(for: selectedChoice))"))
            .accessibilityIdentifier("transcripted.home.meeting.audio-source")
        }
    }

    /// The mic track is you and call audio is everyone else, so the picker
    /// says that instead of naming devices.
    static func title(for choice: MeetingAudioPlaybackChoice) -> String {
        MeetingAudioSourceTitle.title(
            sourceStem: MeetingAudioPlaybackLoadingPolicy.sourceStem(ofChoiceID: choice.id),
            fallback: choice.title
        )
    }
}

enum MeetingAudioSourceTitle {
    static func title(sourceStem: String, fallback: String) -> String {
        switch sourceStem {
        case "microphone": return "You"
        case "system_audio": return "Others"
        default: return fallback
        }
    }

    /// The picker's tooltip names only what its menu lists: a meeting with no
    /// kept mix offers just the two tracks.
    static func help(sourceStems: [String]) -> String {
        sourceStems.contains("playback")
            ? "Play the mix, just you, or just the others"
            : "Play just you or just the others"
    }
}
