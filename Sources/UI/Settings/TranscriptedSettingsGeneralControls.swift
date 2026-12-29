import SwiftUI

struct GeneralInfo {
    let title: String
    let message: String
}

/// Settings card: a rounded fill that groups rows, with the rows'
/// own hairline dividers separating them. Rows keep their flat styling; the
/// card provides the only chrome on the page.
struct SettingsCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.surface, style: .continuous)
                .fill(DesignTokens.fill)
        )
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.surface, style: .continuous))
        .frame(maxWidth: 620, alignment: .leading)
    }
}

/// A labelled card: the section label, then its rows. The identifier goes on
/// the card for automation, and the group is the scroll anchor.
struct SettingsGroup<Content: View>: View {
    let title: String
    let identifier: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsCardLabel(text: title)
            SettingsCard {
                content
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier)
        }
        .id(identifier)
    }
}

struct SettingsRowHairline: View {
    var body: some View {
        Rectangle().fill(LibraryTokens.hairline).frame(height: 1)
    }
}

/// The settings page's one disclosure. Closed, it says in a line what's
/// inside; open, it shows every row it holds. Whether it's open is remembered
/// across launches. Nothing else on the page hides behind a disclosure.
struct SettingsAdvancedDisclosure<Content: View>: View {
    let summary: String
    @ViewBuilder var content: () -> Content

    @AppStorage("SettingsAdvancedExpanded") private var isExpanded = false
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text("Advanced")
                                .textRole(.heading)
                                .foregroundStyle(LibraryTokens.ink)
                            Image(systemName: "chevron.right")
                                .font(TextRole.small.font(weight: .semibold))
                                .foregroundStyle(LibraryTokens.ink3)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                        if !isExpanded {
                            Text(summary)
                                .font(LibraryTokens.meta)
                                .foregroundStyle(LibraryTokens.ink3)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
                .frame(maxWidth: 620, minHeight: LibraryTokens.minimumHitTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .opacity(isHovering ? 0.8 : 1)
            .accessibilityLabel(Text("Advanced"))
            .accessibilityValue(Text(isExpanded ? "Expanded" : "Collapsed"))
            .accessibilityHint(Text(isExpanded ? "Hide advanced settings" : "Show advanced settings"))
            .accessibilityIdentifier("transcripted.settings.advanced.toggle")

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    content()
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("transcripted.settings.section.advanced")
                .transition(.opacity)
            }
        }
    }
}

/// Small gray section label above a card, mirroring the mock's plain
/// wayfinding (no icon chips).
struct SettingsCardLabel: View {
    let text: String

    var body: some View {
        // The shared section label: SF 11 semibold, uppercase, tracked (`TextRole.label`).
        Text(text)
            .textRole(.label)
            .foregroundStyle(LibraryTokens.ink3)
            .padding(.leading, 4)
    }
}

/// One card row hosting an arbitrary trailing control: label + optional info
/// bubble on the left, the control on the right. The verbose explanation
/// lives in the info popover, not on the row.
struct SettingsControlRow<Control: View>: View {
    let title: String
    var info: GeneralInfo? = nil
    var automationIdentifier: String? = nil
    var showsDivider = true
    @ViewBuilder var control: Control

    var body: some View {
        HStack(spacing: 10) {
            GeneralTitleLabel(title: title, info: info)

            Spacer(minLength: 10)

            control
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) {
            if showsDivider {
                SettingsRowHairline()
            }
        }
        .accessibilityElement(children: .contain)
        .homeAutomationIdentifier(automationIdentifier)
    }
}

struct GeneralInfoButton: View {
    let info: GeneralInfo

    @State private var isPresented = false
    @State private var isHovering = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(DesignTokens.IconSize.control.font(weight: .medium))
                .foregroundStyle(isHovering ? Color.primary : Color.secondary)
                .frame(width: 18, height: 18)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(isHovering ? 0.10 : 0.04))
                )
                .frame(width: 28, height: LibraryTokens.minimumHitTarget, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Learn about \(info.title)")
        .accessibilityLabel(Text("About \(info.title)"))
        .accessibilityIdentifier("transcripted.settings.general.info.\(automationSlug(info.title))")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 8) {
                Text(info.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary)

                Text(info.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(width: 260, alignment: .leading)
        }
        .onHover { isHovering = $0 }
    }
}

struct GeneralTitleLabel: View {
    let title: String
    let info: GeneralInfo?

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(LibraryTokens.rowTitle)
                .foregroundStyle(LibraryTokens.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.82)

            if let info {
                GeneralInfoButton(info: info)
            }
        }
        .layoutPriority(1)
    }
}

/// Whether the Notch island shows up in screen sharing (off by default).
struct NotchIslandScreenSharingRow: View {
    var showsDivider = true

    @AppStorage(NotchIslandPreferences.visibleInScreenSharingKey)
    private var visibleInScreenSharing = false

    var body: some View {
        GeneralToggleRow(
            title: "Show island in screen sharing",
            isOn: $visibleInScreenSharing,
            help: visibleInScreenSharing
                ? "The island shows in screen sharing, recordings, and screenshots."
                : "The island is hidden from screen sharing, recordings, and screenshots.",
            info: GeneralInfo(
                title: "Show island in screen sharing",
                message: "Off hides the island from screen sharing, recordings and screenshots. Turn it on to demo it."
            ),
            automationIdentifier: "transcripted.settings.general.island-screen-sharing",
            showsDivider: showsDivider
        )
    }
}

struct MeetingMicMuteControlRow: View {
    @AppStorage(NotchIslandPreferences.meetingMicMuteControlKey) private var meetingMicMuteControlEnabled = false

    var body: some View {
        GeneralToggleRow(
            title: "Show meeting mic mute control",
            isOn: $meetingMicMuteControlEnabled,
            help: "Mute your mic in Transcripted’s recording. Your call mic and system audio are unaffected.",
            info: GeneralInfo(
                title: "Show meeting mic mute control",
                message: "Mute your side of Transcripted's recording from the island. Your call app isn't affected."
            ),
            automationIdentifier: "transcripted.settings.general.meeting-mic-mute-control"
        )
    }
}

struct LiveMeetingTranscriptionRows: View {
    @AppStorage(NotchIslandPreferences.showsLiveTranscriptKey)
    private var showsLiveTranscript = false
    @AppStorage(NotchIslandPreferences.sharesLiveTranscriptKey)
    private var sharingID: String?
    @State private var meetingsEnabled = false

    private var sharingHelp: String {
        if !showsLiveTranscript { return "Turn on real-time meeting transcription first." }
        if !meetingsEnabled { return "Turn on Meetings in Agents first." }
        return "Any connected agent can read what’s been said so far and may send it to its provider."
    }

    var body: some View {
        GeneralToggleRow(
            title: "Real-time meeting transcription",
            isOn: Binding(
                get: { showsLiveTranscript },
                set: { NotchIslandPreferences.setShowsLiveTranscript($0) }
            ),
            help: "Hover over the island to read and copy the call so far. Sharing with agents is optional.",
            info: GeneralInfo(
                title: "Real-time meeting transcription",
                message: "Read and copy the conversation while you record. This runs on your Mac and uses more battery. After you stop, Transcripted makes a fresh transcript with speaker names. Turning this off also turns off live sharing."
            ),
            automationIdentifier: "transcripted.settings.advanced.live-meeting-words"
        )

        GeneralToggleRow(
            title: "Allow connected agents to read live meetings",
            isOn: Binding(
                get: { showsLiveTranscript && meetingsEnabled && sharingID.flatMap(UUID.init(uuidString:)) != nil },
                set: { NotchIslandPreferences.setSharesLiveTranscript($0 && meetingsEnabled) }
            ),
            help: sharingHelp,
            info: GeneralInfo(
                title: "Allow connected agents to read live meetings",
                message: "With Meetings on in Agents, any connected agent can read the provisional transcript and may send it to its provider. This includes calls you later discard. Turning sharing off stops new reads. It can’t take back words already sent."
            ),
            automationIdentifier: "transcripted.settings.advanced.share-live-meetings",
            isEnabled: showsLiveTranscript && meetingsEnabled
        )
        .help(sharingHelp)
        .task(id: showsLiveTranscript) {
            guard showsLiveTranscript else { return }
            let allowed = await SearchSettingsViewModel.liveMeetingsAllowed()
            guard !Task.isCancelled else { return }
            meetingsEnabled = allowed
        }
    }
}

struct GeneralToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    var help: String
    var info: GeneralInfo? = nil
    var automationIdentifier: String? = nil
    var showsDivider = true
    var isEnabled = true

    var body: some View {
        HStack(spacing: 10) {
            GeneralTitleLabel(title: title, info: info)

            Spacer(minLength: 10)

            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.regular)
                .help(help)
                .disabled(!isEnabled)
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(isOn ? "On" : "Off"))
                .accessibilityHint(Text(help))
                .homeAutomationIdentifier(automationIdentifier)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) {
            if showsDivider {
                SettingsRowHairline()
            }
        }
    }
}

struct GeneralActionRow: View {
    let title: String
    let value: String
    let systemImage: String?
    let help: String
    var automationIdentifier: String? = nil
    var showsDivider = true
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .font(LibraryTokens.rowTitle)
                    .foregroundStyle(LibraryTokens.ink)

                Spacer(minLength: 10)

                HStack(spacing: 6) {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .font(DesignTokens.IconSize.glyph.font(weight: .semibold))
                    }
                    Text(value)
                        .font(.caption.weight(.semibold))
                    Image(systemName: "chevron.right")
                        .font(DesignTokens.IconSize.chevron.font(weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(Color.secondary)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .background(isHovering ? Color.primary.opacity(0.035) : Color.clear)
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovering = $0 }
        .overlay(alignment: .bottom) {
            if showsDivider {
                SettingsRowHairline()
            }
        }
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(value))
        .accessibilityHint(Text(help))
        .homeAutomationIdentifier(automationIdentifier)
    }
}

private func automationSlug(_ value: String) -> String {
    value
        .lowercased()
        .map { character -> Character in
            character.isLetter || character.isNumber ? character : "-"
        }
        .reduce(into: "") { result, character in
            if character == "-", result.last == "-" {
                return
            }
            result.append(character)
        }
        .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
}
