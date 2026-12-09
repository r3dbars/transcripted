import SwiftUI
import TranscriptedCore

/// A saved meeting's own page inside Meetings (a prototype for the owner to
/// judge): Back, then one scroll down the page — title and date, summary,
/// speakers (with the "N voices to name" review), and the full transcript
/// with the player pinned above it (`MeetingPageTranscript`). It replaces the
/// list while a saved meeting is open; failed rows still open in place.
/// Pure view assembly like `HomeSettingsPage`: every side effect arrives as a
/// closure from the shell, and the page reads the same open slot, preview and
/// row menu the opened card used. Rules and words: `MeetingPagePresentation`.
struct MeetingPage: View {
    let item: RecentMeetingItem
    var clock: MeetingsPageClock = .current()
    /// The read transcript, once it has loaded.
    let preview: HomeMeetingPreview?
    let isCopied: Bool
    let menuItems: [HomeRowMenuItem]
    var showsMicBoostHint = false
    var voicesToName = 0
    /// False while another field has keyboard focus, so Esc stays with it.
    var escapeGoesBack = true
    let knownPeople: [SpeakerNameChoice]
    let savedSpeakerIDs: Set<UUID>
    var knownPeopleByLowercasedName: [String: SpeakerNameChoice]? = nil
    var knownPeopleVersion: UInt64? = nil
    /// Back to the list; audio keeps playing, like folding a card.
    let onBack: () -> Void
    /// Esc: back to the list and stop playback, like Esc on a card.
    let onEscape: () -> Void
    let onCopy: () -> Void
    let onWhoSpoke: () -> Void
    var makeWhoSpokeSession: ((_ onClose: @escaping @MainActor () -> Void) -> HomeMeetingWhoSpokeSession?)? = nil
    let onAssignSpeakers: ([HomeMeetingSpeakerAssignment], @escaping (Bool) -> Void) -> Void

    @State private var whoSpokeSession: HomeMeetingWhoSpokeSession?

    private typealias P = HomeMeetingCardPresentation
    private typealias R = HomeMeetingRailPresentation
    private typealias Page = MeetingPagePresentation

    private var people: [HomeMeetingPerson] {
        let names = P.people(speakerNames: item.speakerNames, micVoices: item.micVoices, isImported: item.importedAt != nil)
        if let lookup = knownPeopleByLowercasedName {
            return HomeMeetingPerson.resolve(names, savedByLowercasedName: lookup)
        }
        return HomeMeetingPerson.resolve(names, knownPeople: knownPeople)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            backBar
            titleBlock
                .padding(.top, 14)
            if let summary = R.summaryParagraph(summary: item.summary, summaryLine: item.summaryLine) {
                Text(summary)
                    .font(LibraryTokens.body)
                    .foregroundStyle(LibraryTokens.ink)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 640, alignment: .leading)
                    .padding(.top, 18)
                    .accessibilityIdentifier("transcripted.home.meeting-page.summary")
            }
            if hasIssues {
                issueLine
                    .padding(.top, 12)
            }
            speakersSection
                .padding(.top, 26)
            MeetingPageTranscript(
                item: item,
                preview: preview,
                knownPeople: knownPeople,
                savedSpeakerIDs: savedSpeakerIDs,
                knownPeopleVersion: knownPeopleVersion,
                onAssignSpeakers: onAssignSpeakers
            )
            .padding(.top, 26)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            Button(action: onEscape) { EmptyView() }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .disabled(!escapeGoesBack || whoSpokeSession != nil)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Copy"), onCopy)
        .modifier(HomeMeetingMenuAccessibilityActions(items: menuItems))
        .accessibilityIdentifier("transcripted.home.meeting-page")
    }

    // MARK: Back, title, date

    private var backBar: some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                    Text(Page.backTitle)
                }
                .font(LibraryTokens.body.weight(.medium))
                .foregroundStyle(LibraryTokens.ink2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("[", modifiers: .command)
            .help(Page.backHelp)
            .accessibilityLabel(Text(Page.backHelp))
            .accessibilityIdentifier("transcripted.home.meeting-page.back")
            Spacer(minLength: 8)
            HomeCardIconButton(
                systemName: isCopied ? "checkmark" : "doc.on.doc",
                help: isCopied ? "Copied" : "Copy transcript",
                automationIdentifier: "transcripted.home.row.copy",
                action: onCopy
            )
            HomeRowMoreMenuButton(items: menuItems)
                .frame(width: 27, height: 27)
                .help("More options")
        }
        .frame(minHeight: 27)
        .padding(.top, 6)
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.displayTitle)
                .font(TextRole.display.font())
                .foregroundStyle(LibraryTokens.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("transcripted.home.meeting-page.title")
            Text(Page.dateLine(start: item.startDate ?? item.date, end: item.endDate, clock: clock))
                .font(LibraryTokens.meta)
                .foregroundStyle(LibraryTokens.ink2)
                .monospacedDigit()
                .accessibilityIdentifier("transcripted.home.meeting-page.date")
        }
        // Dragging the title drops the meeting's Markdown, like a card does.
        .onDrag {
            NSItemProvider(contentsOf: item.transcriptURL) ?? NSItemProvider(object: item.transcriptURL as NSURL)
        }
    }

    // MARK: Speakers

    private var speakersSection: some View {
        let people = people
        return VStack(alignment: .leading, spacing: 10) {
            Text(Page.speakersLabel)
                .font(LibraryTokens.label)
                .tracking(TextRole.label.tracking)
                .textCase(.uppercase)
                .foregroundStyle(LibraryTokens.ink3)
                .accessibilityAddTraits(.isHeader)
            HStack(alignment: .center, spacing: 10) {
                if people.isEmpty && voicesToName == 0 {
                    Text(Page.noSpeakersText)
                        .foregroundStyle(LibraryTokens.ink3)
                } else {
                    HomeMeetingPeopleView(people: people, cardIsLifted: false)
                }
                if voicesToName > 0 {
                    HomeMeetingVoicesToNameButton(count: voicesToName, action: openWhoSpoke)
                        .popover(item: $whoSpokeSession, arrowEdge: .bottom) { session in
                            HomeMeetingWhoSpokePopoverContent(session: session)
                        }
                }
                Spacer(minLength: 0)
            }
            .font(LibraryTokens.meta)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.home.meeting-page.speakers")
    }

    private func openWhoSpoke() {
        let binding = $whoSpokeSession
        if let session = makeWhoSpokeSession?({ binding.wrappedValue = nil }) {
            whoSpokeSession = session
        } else {
            onWhoSpoke()
        }
    }

    // MARK: Amber line

    private var boostMicItem: HomeRowMenuItem? {
        menuItems.first { $0.placement == .issueLine }
    }

    private var hasIssues: Bool {
        item.systemAudioVerificationWarning != nil || (showsMicBoostHint && boostMicItem != nil)
    }

    private var issueLine: some View {
        HStack(spacing: 6) {
            if let warning = item.systemAudioVerificationWarning {
                Text(warning)
                    .help("Didn't hear anyone else on the call. They may have been quiet, or call audio wasn't recorded.")
            }
            if showsMicBoostHint, let boostMicItem {
                if item.systemAudioVerificationWarning != nil {
                    Text("\u{00B7}")
                        .foregroundStyle(LibraryTokens.ink3)
                        .accessibilityHidden(true)
                }
                Button(action: boostMicItem.action) {
                    Text("Mic was muffled")
                        .underline(pattern: .dot)
                }
                .buttonStyle(.plain)
                .help("Another call app muffled your mic. Click to boost it next meeting.")
                .accessibilityLabel("Mic was muffled. Boost mic next meeting")
            }
        }
        .font(LibraryTokens.meta)
        .foregroundStyle(LibraryTokens.attention)
        .lineLimit(1)
    }
}
