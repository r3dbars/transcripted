import AppKit
import Combine
import SwiftUI

// "1 voice to name" on a Meetings card, and the "Who spoke?" it opens right
// there: the island's own review (`NotchIslandSpeakerReviewView`, the same
// one the Speakers page hosts), black like the island, with the 42 pt prints
// that play each voice, "Who's this?", the quote, invitee chips, saved-people
// autocomplete, Not a person, Undo, the footer's dots, then Later and Done.
// Done saves through the Speakers page's own path, so a name given here lands
// in Speakers and the transcript. The shell builds the review
// (`homeInlineWhoSpokeSession` in `+HomeSpeakerVoiceprints.swift`); with
// nothing to build it from, the trigger falls back to Speakers.

/// One open inline review: the view, its invitees, and a save that failed.
@MainActor
final class HomeMeetingWhoSpokeSession: ObservableObject, Identifiable {
    let id = UUID()
    let review: NotchIslandSpeakerReviewView
    @Published private(set) var invitees: [String]
    @Published var saveError: String?
    @Published var isSaving = false
    private var inviteeSubscription: AnyCancellable?

    init(review: NotchIslandSpeakerReviewView, invitees: [String]) {
        self.review = review
        self.invitees = invitees
    }

    /// Keeps the chips current while the calendar lookup finishes.
    func followInvitees<P: Publisher>(_ names: P) where P.Output == [String], P.Failure == Never {
        inviteeSubscription = names.removeDuplicates().sink { [weak self] in self?.invitees = $0 }
    }

    /// The popover's content width.
    static let contentWidth: CGFloat = 420

    /// The tallest the review may be in a popover on a screen this tall.
    /// A popover opens above or below its pill, so it gets the room on one
    /// side of the pill less its own padding, arrow and edge margin, and less
    /// the save error's line when one shows. Never more than that room on
    /// any laptop screen, scaled ones included; the voices scroll under it,
    /// Later and Done stay. Only on a screen too small for even that does the
    /// floor win, so the list still shows one voice instead of vanishing.
    static func maximumReviewHeight(screenHeight: CGFloat, showsSaveError: Bool = false) -> CGFloat {
        let oneSide = floor((screenHeight - anchorAllowance) / 2)
        let chrome = popoverChrome + (showsSaveError ? saveErrorAllowance : 0)
        return max(minimumReviewHeight, oneSide - chrome)
    }

    /// The pill the popover hangs from, with a little slack.
    private static let anchorAllowance: CGFloat = 24
    /// The popover's 16 + 14 pt padding, its arrow, and a screen-edge margin.
    private static let popoverChrome: CGFloat = 56
    /// The save error: the 10 pt gap and up to two lines of text.
    private static let saveErrorAllowance: CGFloat = 44
    /// The header, one voice and the buttons.
    private static let minimumReviewHeight: CGFloat = 160
}

// MARK: - Trigger

/// "1 voice to name": a quiet tonal pill with an unlit, dotted print and a
/// small ink dot. It lifts on hover; never amber.
struct HomeMeetingVoicesToNameButton: View {
    let count: Int
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        if let title = HomeMeetingRailPresentation.voicesToNameTitle(count) {
            Button(action: action) {
                HStack(spacing: 5) {
                    ZStack(alignment: .topTrailing) {
                        HomeMiniVoicePrint(
                            style: VoicePrintStyle(seedString: "unnamed"),
                            color: isHovering ? LibraryTokens.ink2 : LibraryTokens.ink3,
                            size: 13,
                            isDashed: true
                        )
                        Circle()
                            .fill(LibraryTokens.ink)
                            .frame(width: 4, height: 4)
                            .offset(x: 1, y: -1)
                    }
                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(isHovering ? LibraryTokens.ink : LibraryTokens.ink2)
                        .lineLimit(1)
                }
                .padding(.leading, 5)
                .padding(.trailing, 8)
                .padding(.vertical, 2)
                .background(
                    Capsule(style: .continuous)
                        .fill(isHovering ? DesignTokens.fillStrong : DesignTokens.fill)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(DesignTokens.hairline, lineWidth: 1)
                )
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .animation(.easeOut(duration: 0.14), value: isHovering)
            .help("Name who spoke in this meeting")
            .accessibilityLabel(Text("Who spoke? \(title)"))
            .accessibilityIdentifier("transcripted.home.meeting.who-spoke")
        }
    }
}

// MARK: - Popover

/// The popover's content: the review on the island's black.
struct HomeMeetingWhoSpokePopoverContent: View {
    @ObservedObject var session: HomeMeetingWhoSpokeSession

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = session.saveError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(LibraryTokens.meta)
                    .foregroundStyle(DesignTokens.attention)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("transcripted.home.meeting.who-spoke.save-error")
            }
            HomeMeetingWhoSpokeReviewFrame(
                review: session.review, invitees: session.invitees, showsSaveError: session.saveError != nil
            )
                .disabled(session.isSaving)
                .opacity(session.isSaving ? 0.6 : 1)
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 14)
        .background(SpeakerWhoSpokeLayout.cardFill)
        .environment(\.colorScheme, .dark)
        .onAppear { session.review.setOnScreen(true) }
        // Closing the popover stops a voice that is still playing.
        .onDisappear { session.review.setOnScreen(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transcripted.home.meeting.who-spoke.popover")
    }
}

/// The review at its own height, following it as rows grow and shrink; past
/// one side of its pill its voices scroll (`maximumReviewHeight`).
private struct HomeMeetingWhoSpokeReviewFrame: View {
    let review: NotchIslandSpeakerReviewView
    let invitees: [String]
    let showsSaveError: Bool
    @State private var height: CGFloat = 0

    var body: some View {
        HomeMeetingWhoSpokeReviewHost(review: review, invitees: invitees, showsSaveError: showsSaveError) { measured in
            if abs(measured - height) > 0.5 { height = measured }
        }
        .frame(width: review.width, height: max(height, 10), alignment: .topLeading)
    }
}

/// Hosts the review in the same container the Speakers page uses.
private struct HomeMeetingWhoSpokeReviewHost: NSViewRepresentable {
    let review: NotchIslandSpeakerReviewView
    let invitees: [String]
    let showsSaveError: Bool
    let onHeight: (CGFloat) -> Void

    func makeNSView(context: Context) -> SpeakerWhoSpokeContainer {
        let container = SpeakerWhoSpokeContainer()
        update(container)
        return container
    }

    func updateNSView(_ container: SpeakerWhoSpokeContainer, context: Context) {
        update(container)
    }

    private func update(_ container: SpeakerWhoSpokeContainer) {
        container.onHeight = onHeight
        container.show(review)
        container.setInvitees(invitees)
        // Again when the popover lands in a window, moves screens, or the
        // displays change, which SwiftUI doesn't report as an update.
        let showsSaveError = showsSaveError
        container.onScreenChange = { [weak container] in
            container.map { Self.applyCap(to: $0, showsSaveError: showsSaveError) }
        }
        Self.applyCap(to: container, showsSaveError: showsSaveError)
    }

    private static func applyCap(to container: SpeakerWhoSpokeContainer, showsSaveError: Bool) {
        let screen = container.window?.screen ?? NSScreen.main
        guard let height = screen?.visibleFrame.height else { return }
        container.maximumHeight = HomeMeetingWhoSpokeSession.maximumReviewHeight(
            screenHeight: height, showsSaveError: showsSaveError
        )
    }
}
