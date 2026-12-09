import SwiftUI
import AppKit
import Combine
import TranscriptedCore

// SpeakerPeopleSettingsPolishContract and SpeakerPeopleEmptyState live in
// SpeakerPeopleSettingsConstants.swift so fast tests can check them by value.

struct SpeakerCompactIconLabel: View {
    let systemName: String
    let foregroundColor: Color
    let fontSize: CGFloat
    let fontWeight: Font.Weight
    var tone: SettingsInteractionTone = .neutral
    var normalFill: Color = LibraryTokens.raisedFill
    var normalStroke: Color = LibraryTokens.raisedStroke
    var cornerRadius: CGFloat = LibraryTokens.radiusControl

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: fontSize, weight: fontWeight))
            .foregroundStyle(foregroundColor)
            .frame(
                width: SpeakerPeopleSettingsPolishContract.compactIconVisibleDiameter,
                height: SpeakerPeopleSettingsPolishContract.compactIconVisibleDiameter
            )
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(fillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(strokeColor, lineWidth: 1)
            )
            .frame(
                width: SpeakerPeopleSettingsPolishContract.minimumHitTarget,
                height: SpeakerPeopleSettingsPolishContract.minimumHitTarget
            )
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.55)
            .onHover { isHovering = $0 }
            .animation(SettingsInteractionPalette.animation, value: isHovering)
    }

    private var fillColor: Color {
        guard isEnabled else { return normalFill.opacity(0.65) }
        if isHovering { return SettingsInteractionPalette.hoverFill(for: tone) }
        return normalFill
    }

    private var strokeColor: Color {
        guard isEnabled else { return normalStroke.opacity(0.5) }
        if isHovering { return SettingsInteractionPalette.hoverStroke(for: tone) }
        return normalStroke
    }
}

struct SpeakerPeopleSettingsSection: View {
    enum ScrollTarget: Hashable {
        case reviewQueue
    }

    @ObservedObject var model: SpeakerPeopleSettingsViewModel
    /// Optional hook so the first-run empty state can offer a real next step.
    /// Defaults to nil to keep the initializer additive for existing call sites.
    var onStartMeeting: (() -> Void)? = nil
    /// Which person row is expanded in place, if any. Lives here (not on the
    /// row) so opening one person always closes any other — one person open
    /// at a time, per spec.
    @State private var expandedPersonID: UUID?
    @ObservedObject private var transcriptRequests = SpeakerTranscriptWhoSpokeRequests.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            // Evaluated once per render: the directory properties sort and
            // filter every profile on each access.
            let directoryCount = model.directoryCount
            let directoryProfiles = model.directoryProfiles

            // Read-only: saved people moving to a new voice model, or how many
            // of them still need one confirmation there.
            if let migrationLine = model.voiceprintMigrationStatusLine {
                Text(migrationLine)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // The page leads with people. One quiet line says how many
            // meetings have voices to name; Start opens "Who spoke?", one
            // meeting at a time, like the island after a meeting: the top
            // card, and nothing stacked in front of it. The cards stay open
            // while something on them is live (Undo, a failed save, a
            // meeting asked for from Meetings) and close after the last one.
            let meetingsToName = model.reviewStack.calls.count
            let hasFinishedCard = model.meetingReview.finished != nil
            let hasTranscriptCard = transcriptRequests.card != nil
            let cardsShown = SpeakerPeopleQuietList.showsReviewCards(
                isReviewing: model.reviewCards.isOpen,
                hasFinishedCard: hasFinishedCard,
                hasSaveError: model.meetingSaveError != nil,
                hasTranscriptCard: hasTranscriptCard
            )
            VStack(alignment: .leading, spacing: 14) {
                if SpeakerPeopleQuietList.showsNeedsNamingLine(meetings: meetingsToName, cardsShown: cardsShown),
                   let line = SpeakerPeopleQuietList.needsNamingLine(meetings: meetingsToName) {
                    SpeakerNeedsNamingLine(text: line) { model.reviewCards.open(meetingsWaiting: meetingsToName) }
                }
                if cardsShown {
                    // The transcript card has its own Later; the queue's
                    // cards close here.
                    if !hasTranscriptCard {
                        SpeakerReviewCardsCloseBar { model.closeReviewCards() }
                    }
                    SpeakerWhoSpokeSection(model: model)
                }
            }
            .id(ScrollTarget.reviewQueue)
            .accessibilityIdentifier("transcripted.speakers.inbox")
            .onAppear {
                if model.showsTranscriptCard != hasTranscriptCard { model.showsTranscriptCard = hasTranscriptCard }
                model.reviewCards.pageAppeared(openRequested: model.takeReviewOpenRequest(), meetingsWaiting: meetingsToName)
            }
            .onChange(of: model.reviewOpenRequested) { _, requested in
                if requested, model.takeReviewOpenRequest() {
                    model.reviewCards.open(meetingsWaiting: model.reviewStack.calls.count)
                }
            }
            .onChange(of: meetingsToName) { _, left in
                model.reviewCards.stackChanged(meetingsLeft: left, hasFinishedCard: model.meetingReview.finished != nil)
            }
            .onChange(of: hasFinishedCard) { _, finished in
                model.reviewCards.stackChanged(meetingsLeft: model.reviewStack.calls.count, hasFinishedCard: finished)
            }
            .onChange(of: hasTranscriptCard) { _, open in
                model.showsTranscriptCard = open
                // A meeting asked for from Meetings closed: back to the line,
                // never on into the rest of the queue.
                if !open, !model.reviewOpenRequested { model.reviewCards.transcriptCardClosed() }
            }

            // While the cards are drawn, voices on the open card above are
            // left out of the list; voices on cards further down stay listed
            // so they can be renamed, merged, or deleted without cycling the
            // stack. With the cards closed every voice is listed.
            if model.profiles.isEmpty {
                // Before the first read, or while people are still moving
                // in, "No speakers yet" would be wrong.
                if model.hasLoadedProfiles, !model.isMovingPeopleToNewVoiceModel {
                    EmptyState(
                        symbolName: SpeakerPeopleEmptyState.symbolName,
                        title: SpeakerPeopleEmptyState.title,
                        message: SpeakerPeopleEmptyState.message,
                        primary: onStartMeeting.map { start in
                            EmptyState.Action(
                                title: SpeakerPeopleEmptyState.actionTitle,
                                automationIdentifier: SpeakerPeopleEmptyState.actionAutomationIdentifier,
                                perform: start
                            )
                        }
                    )
                }
            } else if directoryCount > 0 || !model.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // One plain list: everyone Transcripted knows, with a quiet
                // line under each name. Unnamed voices outside the open card
                // sit in it too, so they can be named, merged or deleted.
                VStack(alignment: .leading, spacing: 0) {
                    if directoryProfiles.isEmpty {
                        Text(SpeakerPeopleEmptyState.noSearchMatches)
                            .font(LibraryTokens.meta)
                            .foregroundStyle(LibraryTokens.ink2)
                    } else {
                        SpeakerPrintSectionsView(
                            profiles: directoryProfiles,
                            model: model,
                            expandedPersonID: $expandedPersonID
                        )
                    }
                }
            }
        }
        .frame(maxWidth: SpeakerWhoSpokeLayout.cardWidth, alignment: .leading)
        .onDisappear {
            expandedPersonID = nil
            SpeakerClipPlayback.stop()
            // A card finished just before leaving saves now, not in a moment.
            model.saveFinishedMeetingNow()
            // Fold the cards back so returning here never paints stale open
            // cards (or hides top-card voices) before onAppear runs.
            model.reviewCards.close()
        }
    }
}

/// The one quiet line above the list: "8 meetings have voices to name" and
/// Start, which opens the existing "Who spoke?" cards. Plain text and a quiet
/// button: no card, no fill.
struct SpeakerNeedsNamingLine: View {
    let text: String
    let onStart: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(text)
                .font(TextRole.body.font())
                .foregroundStyle(LibraryTokens.ink2)
                .lineLimit(1)
            Button(SpeakerPeopleQuietList.startTitle, action: onStart)
                .buttonStyle(.transcriptedQuiet)
                .controlSize(.small)
                .help(SpeakerPeopleQuietList.startHelp)
                .accessibilityIdentifier("transcripted.speakers.needs-naming.start")
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.speakers.needs-naming")
    }
}

/// One quiet Close at the top right of the open "Who spoke?" cards, so they
/// can be put away without answering or skipping every meeting.
struct SpeakerReviewCardsCloseBar: View {
    let onClose: () -> Void

    var body: some View {
        HStack {
            Spacer(minLength: 0)
            Button(SpeakerPeopleQuietList.closeTitle, action: onClose)
                .buttonStyle(.transcriptedQuiet)
                .controlSize(.small)
                .help(SpeakerPeopleQuietList.closeHelp)
                .accessibilityIdentifier("transcripted.speakers.who-spoke.close")
        }
    }
}

/// Quiet text-link action ("This is me", "Skip", "Merge into…") — ink3 at
/// rest, ink2 on hover, no fill or border. Matches the mockup's `<a>`
/// affordances and the surface's "color only for action/attention" rule.
struct SpeakerQuietLinkButton: View {
    let title: String
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(LibraryTokens.meta)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isEnabled && isHovering ? LibraryTokens.ink2 : LibraryTokens.ink3)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Everyone directory

/// Inline folding search for the Speakers page header, matching Meetings and
/// Dictations. Keeps `transcripted.speakers.search.field` in `SpeakerPeople*`
/// for the UI automation contract and honors ⌘F / ⇧⌘F focus requests via
/// `model.takeSearchFocusRequest()`. The old manual refresh button is gone:
/// navigation and every mutation already refresh the model, so the library
/// never needs hand-cranking.
struct SpeakerPeopleHeaderSearchControl: View {
    @ObservedObject var model: SpeakerPeopleSettingsViewModel

    var body: some View {
        HeaderSearchControl(
            query: $model.searchText,
            placeholder: "Search speakers",
            helpText: "Search speakers (\u{2318}F)",
            clearAccessibilityLabel: "Clear speaker filter",
            toggleAutomationIdentifier: "transcripted.speakers.find.toggle",
            fieldAutomationIdentifier: "transcripted.speakers.search.field",
            focusRequestToken: model.searchFocusRequestToken,
            consumeFocusRequest: { model.takeSearchFocusRequest() }
        )
    }
}
