// SpeakerWhoSpokeCards.swift
// The top of Settings › Speakers: one meeting's "Who spoke?" card at a time,
// with nothing stacked in front of it and the edges of the next ones peeking
// out underneath. "1 of 8" on the card says where the visit is. The card is
// the island's own review (NotchIslandSpeakerReviewView in its page chrome),
// so a voice reads, plays and gets named exactly as it does after a meeting,
// minus the countdown. Done shows "Weekly sync is done · 3 voices named" with
// Undo while its answers wait to save, and the next card comes up. A meeting
// the Meetings page asked about that the queue has nothing for gets the same
// card built from its transcript (SpeakerTranscriptWhoSpoke), on top.
// Copy and progress: SpeakerMeetingReviewPolicy. What the card asks and what
// it saves: SpeakerPeopleSettingsViewModel+MeetingReview.

import AppKit
import SwiftUI

struct SpeakerWhoSpokeSection: View {
    @ObservedObject var model: SpeakerPeopleSettingsViewModel
    @ObservedObject private var transcriptRequests = SpeakerTranscriptWhoSpokeRequests.shared
    @StateObject private var store = SpeakerWhoSpokeViewStore()

    private typealias Policy = SpeakerMeetingReviewPolicy

    var body: some View {
        let calls = model.reviewStack.calls
        let review = model.meetingReview
        let position = Policy.position(meetingsDone: review.meetingsDone, meetingsLeft: calls.count)

        VStack(alignment: .leading, spacing: 14) {
            if let error = model.meetingSaveError {
                errorLine(error, identifier: "transcripted.speakers.who-spoke.save-error")
            }

            if let card = transcriptRequests.card {
                // A meeting asked for from Meetings, named from its transcript.
                if let error = transcriptRequests.saveError {
                    errorLine(error, identifier: "transcripted.speakers.who-spoke.transcript-save-error")
                }
                SpeakerWhoSpokeCardFrame(
                    review: store.transcriptReview(for: card, model: model, requests: transcriptRequests),
                    invitees: []
                )
                .speakerWhoSpokeCardChrome()
                .id(card.id)
                .transition(.move(edge: .top).combined(with: .opacity))
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Policy.cardTitle(meetingTitle: card.meetingTitle))
            } else {
                if let finished = review.finished {
                    SpeakerWhoSpokeDoneBanner(finished: finished) {
                        withAnimation(.snappy(duration: 0.28)) { model.undoFinishedMeeting() }
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let call = calls.first {
                    VStack(spacing: 0) {
                        SpeakerWhoSpokeCardFrame(
                            review: store.review(for: call, position: position, model: model),
                            invitees: model.inviteesByCallKey[call.id] ?? []
                        )
                        .speakerWhoSpokeCardChrome()
                        .onAppear { model.loadInvitees(for: call) }
                        .zIndex(2)

                        if calls.count > 1 {
                            stackEdge(inset: 12).zIndex(1)
                        }
                        if calls.count > 2 {
                            stackEdge(inset: 24).opacity(0.7)
                        }
                    }
                    .id(call.id)
                    .transition(.asymmetric(
                        insertion: .move(edge: .bottom).combined(with: .opacity),
                        removal: .move(edge: .top).combined(with: .opacity)
                    ))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(Policy.cardTitle(meetingTitle: call.meetingTitle))
                }
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: calls.first?.id)
        .animation(.snappy(duration: 0.28), value: review.finished?.token)
        .animation(.snappy(duration: 0.28), value: transcriptRequests.card?.id)
        .onChange(of: calls.map(\.id)) { _, keys in
            store.keep(
                callKeys: Set(keys.prefix(1)).union(model.meetingReview.finished.map { [$0.callKey] } ?? []),
                queuedWithDrafts: Set(keys)
            )
            model.meetingReview.resetProgressIfIdle(meetingsLeft: keys.count)
        }
        // The transcript card is for this visit; leaving the page closes it.
        .onDisappear { transcriptRequests.close() }
    }

    private func errorLine(_ text: String, identifier: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(LibraryTokens.meta)
            .foregroundStyle(LibraryTokens.attention)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(identifier)
    }

    /// The lower edge of a card waiting under the top one.
    private func stackEdge(inset: CGFloat) -> some View {
        let shape = UnevenRoundedRectangle(
            bottomLeadingRadius: SpeakerWhoSpokeLayout.cornerRadius,
            bottomTrailingRadius: SpeakerWhoSpokeLayout.cornerRadius,
            style: .continuous
        )
        return shape
            .fill(SpeakerWhoSpokeLayout.edgeFill)
            .overlay(shape.stroke(SpeakerWhoSpokeLayout.cardStroke, lineWidth: 1))
            .frame(height: 8)
            .padding(.horizontal, inset)
            .accessibilityHidden(true)
    }
}

/// The black card around a "Who spoke?" review, like the island.
private struct SpeakerWhoSpokeCardChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.horizontal, SpeakerWhoSpokeLayout.cardPadding)
            .padding(.vertical, 18)
            .background(
                RoundedRectangle(cornerRadius: SpeakerWhoSpokeLayout.cornerRadius, style: .continuous)
                    .fill(SpeakerWhoSpokeLayout.cardFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: SpeakerWhoSpokeLayout.cornerRadius, style: .continuous)
                    .stroke(SpeakerWhoSpokeLayout.cardStroke, lineWidth: 1)
            )
            .environment(\.colorScheme, .dark)
    }
}

private extension View {
    func speakerWhoSpokeCardChrome() -> some View {
        modifier(SpeakerWhoSpokeCardChrome())
    }
}

enum SpeakerWhoSpokeLayout {
    /// The island's review rows at the page card's width.
    static let contentWidth: CGFloat = 600
    static let cardPadding: CGFloat = 20
    static let cardWidth = contentWidth + 2 * cardPadding
    static let cornerRadius: CGFloat = 16
    static let cardFill = Color(red: 0.043, green: 0.043, blue: 0.047)
    static let edgeFill = Color(red: 0.07, green: 0.07, blue: 0.075)
    static let cardStroke = Color.white.opacity(0.16)
}

/// "Weekly sync is done · 3 voices named", who they were, and Undo.
private struct SpeakerWhoSpokeDoneBanner: View {
    let finished: SpeakerMeetingReviewState.Finished
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: -8) {
                ForEach(Array(finished.personIDs.prefix(3).enumerated()), id: \.offset) { _, id in
                    let style = VoicePrintStyle(id: id)
                    VoicePrintRepresentable(
                        model: VoicePrintView.Model(style: style, colorIndex: style.preferredColorIndex, litRings: 1, surface: .island),
                        diameter: 26
                    )
                    .frame(width: 26, height: 26)
                    .allowsHitTesting(false)
                }
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(SpeakerReviewCardProgress.doneLine(callTitle: finished.title, namedCount: finished.names.count))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(SpeakerMeetingReviewPolicy.doneDetail(names: finished.names))
                    .font(LibraryTokens.meta)
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("Undo", action: onUndo)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(SpeakerMeetingReviewPolicy.undoHelp)
                .accessibilityIdentifier("transcripted.speakers.who-spoke.undo")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: SpeakerWhoSpokeLayout.cornerRadius, style: .continuous)
                .fill(SpeakerWhoSpokeLayout.cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: SpeakerWhoSpokeLayout.cornerRadius, style: .continuous)
                .stroke(SpeakerWhoSpokeLayout.cardStroke, lineWidth: 1)
        )
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Hosting the island's review

/// Keeps each card's review view while the page is open, so Undo brings a
/// finished card back with its answers in place.
@MainActor
final class SpeakerWhoSpokeViewStore: ObservableObject {
    private var reviews: [String: (view: NotchIslandSpeakerReviewView, people: Int)] = [:]

    func review(
        for call: SpeakerPendingMeetingGroup,
        position: SpeakerMeetingReviewPolicy.Position?,
        model: SpeakerPeopleSettingsViewModel
    ) -> NotchIslandSpeakerReviewView {
        let card = NotchIslandSpeakerReviewView.PageCard(
            title: SpeakerMeetingReviewPolicy.cardTitle(meetingTitle: call.meetingTitle),
            detail: position.flatMap(SpeakerMeetingReviewPolicy.positionLine) ?? Self.dateLine(for: call),
            doneTitle: SpeakerMeetingReviewPolicy.doneTitle,
            skipTitle: SpeakerMeetingReviewPolicy.skipTitle,
            skipHelp: SpeakerMeetingReviewPolicy.skipHelp
        )
        let key = Self.key(for: call)
        let people = model.whoSpokeInputSignature
        // A card keeps its answers. One nobody has touched yet is rebuilt when
        // saved people, their progress or the voice matches change, so its
        // suggestions and guesses stay current.
        if let cached = reviews[key], cached.people == people || cached.view.hasDraft {
            cached.view.updatePageCard(card)
            return cached.view
        }
        let review = NotchIslandSpeakerReviewView(
            input: model.meetingReviewInput(for: call),
            chrome: .page(card),
            width: SpeakerWhoSpokeLayout.contentWidth
        )
        review.setMeetingTitle(call.meetingTitle)
        // The card's scorecard goes out once its answers have saved.
        let invitedPeople: @MainActor () -> Int? = { [weak model] in model?.invitedPeopleByCallKey[call.id] }
        review.onDone = { [weak model, weak review] updates, _ in
            let report = review?.scorecardReport(updates: updates, end: .done, expectedPeople: invitedPeople)
            withAnimation(.snappy(duration: 0.3)) { model?.finishMeeting(call, updates: updates, onSaved: report) }
        }
        review.onSkip = { [weak model, weak review] updates in
            let report = review?.scorecardReport(updates: updates, end: .skipped, expectedPeople: invitedPeople)
            withAnimation(.snappy(duration: 0.3)) { model?.skipMeeting(call, updates: updates, onSaved: report) }
        }
        reviews = reviews.filter { $0.key.hasPrefix(call.id + "|") == false }
        reviews[key] = (review, people)
        return review
    }

    /// The transcript card's review, kept while that card is open so a
    /// failed save keeps its answers.
    private var transcript: (id: UUID, view: NotchIslandSpeakerReviewView)?

    func transcriptReview(
        for card: SpeakerTranscriptCard,
        model: SpeakerPeopleSettingsViewModel,
        requests: SpeakerTranscriptWhoSpokeRequests
    ) -> NotchIslandSpeakerReviewView {
        if let transcript, transcript.id == card.id { return transcript.view }
        let built = model.transcriptReviewInput(for: card)
        let review = NotchIslandSpeakerReviewView(
            input: built.input,
            chrome: .page(NotchIslandSpeakerReviewView.PageCard(
                title: SpeakerMeetingReviewPolicy.cardTitle(meetingTitle: card.meetingTitle),
                detail: Self.dateFormatter.string(from: card.date),
                doneTitle: SpeakerMeetingReviewPolicy.doneTitle,
                skipTitle: SpeakerMeetingReviewPolicy.laterTitle,
                skipHelp: SpeakerMeetingReviewPolicy.laterHelp
            )),
            width: SpeakerWhoSpokeLayout.contentWidth
        )
        review.setMeetingTitle(card.meetingTitle)
        let identities = built.identities
        review.onDone = { [weak model, weak requests] updates, _ in
            guard let model else { return }
            withAnimation(.snappy(duration: 0.3)) {
                requests?.finish(updates: updates, identities: identities, model: model)
            }
        }
        review.onSkip = { [weak requests] _ in
            withAnimation(.snappy(duration: 0.3)) { requests?.close() }
        }
        transcript = (card.id, review)
        return review
    }

    /// Drops the views of cards no longer on top or waiting on Undo, except
    /// a card still in the stack with answers on it (Undo on the meeting
    /// before it puts it second again; its answers must still be there).
    func keep(callKeys: Set<String>, queuedWithDrafts: Set<String>) {
        reviews = reviews.filter { entry in
            if callKeys.contains(where: { entry.key.hasPrefix($0 + "|") }) { return true }
            return entry.value.view.hasDraft && queuedWithDrafts.contains { entry.key.hasPrefix($0 + "|") }
        }
    }

    /// A card is rebuilt only when its voices change.
    private static func key(for call: SpeakerPendingMeetingGroup) -> String {
        ([call.id] + call.voices.map(\.id.uuidString)).joined(separator: "|")
    }

    private static func dateLine(for call: SpeakerPendingMeetingGroup) -> String? {
        let date = call.recordedAt ?? call.fallbackDate
        guard date != .distantPast else { return nil }
        return dateFormatter.string(from: date)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.doesRelativeDateFormatting = true
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}

/// The review view at its own height: the rows grow and shrink as names
/// are typed (suggestions, chips), and SwiftUI follows each change.
private struct SpeakerWhoSpokeCardFrame: View {
    let review: NotchIslandSpeakerReviewView
    let invitees: [String]
    @State private var height: CGFloat = 0

    var body: some View {
        SpeakerWhoSpokeCardHost(review: review, invitees: invitees) { measured in
            if abs(measured - height) > 0.5 { height = measured }
        }
        .frame(height: max(height, 10), alignment: .topLeading)
    }
}

/// Hosts one review view in the island's dark look.
private struct SpeakerWhoSpokeCardHost: NSViewRepresentable {
    let review: NotchIslandSpeakerReviewView
    let invitees: [String]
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
    }
}

final class SpeakerWhoSpokeContainer: NSView {
    private var review: NotchIslandSpeakerReviewView?
    private var invitees: [String]?
    private var measurement = SpeakerWhoSpokeCardMeasurement()
    /// The review's height changed; reported after the current layout pass.
    var onHeight: ((CGFloat) -> Void)?
    /// The tallest the review may be; a review that scrolls its voices fits
    /// them under it so the header and buttons stay on screen. Nil: no cap.
    var maximumHeight: CGFloat? {
        didSet {
            guard maximumHeight != oldValue else { return }
            reportHeight()
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // The island's rows draw white on black; their name field too.
        appearance = NSAppearance(named: .darkAqua)
        setContentHuggingPriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    /// The container landed in a window, its window moved screens, or the
    /// displays changed. A host that caps by screen height recomputes here.
    var onScreenChange: (() -> Void)?
    nonisolated(unsafe) private var screenObservers: [NSObjectProtocol] = []

    deinit {
        let center = NotificationCenter.default
        for observer in screenObservers {
            center.removeObserver(observer)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        screenObservers.forEach { center.removeObserver($0) }
        screenObservers = []
        guard let window else { return }
        let changed: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in self?.onScreenChange?() }
        }
        screenObservers = [
            center.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main, using: changed),
            center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: changed
            ),
        ]
        onScreenChange?()
    }

    func show(_ next: NotchIslandSpeakerReviewView) {
        guard next !== review else { return }
        review?.removeFromSuperview()
        review = next
        invitees = nil
        next.removeFromSuperview()
        addSubview(next)
        NSLayoutConstraint.activate([
            next.topAnchor.constraint(equalTo: topAnchor),
            next.leadingAnchor.constraint(equalTo: leadingAnchor),
        ])
        next.onLayoutChange = { [weak self] in self?.reportHeight() }
        measurement = SpeakerWhoSpokeCardMeasurement()
        reportHeight()
    }

    private func reportHeight() {
        guard measurement.layoutChanged() else { return }
        // Out of the current layout pass, so SwiftUI isn't changed mid-update.
        DispatchQueue.main.async { [weak self] in
            guard let self, let review = self.review else { return }
            // A review that scrolls its voices needs a fit even with no cap,
            // or its list stays zero high. The others ignore this.
            review.fitVoiceViewport(within: self.maximumHeight ?? .greatestFiniteMagnitude)
            review.layoutSubtreeIfNeeded()
            // The row being typed in may have grown past the old viewport.
            review.revealPendingNameField()
            if let height = self.measurement.measured(review.fittingHeight) {
                self.invalidateIntrinsicContentSize()
                self.onHeight?(height)
            }
        }
    }

    func setInvitees(_ names: [String]) {
        guard let review, names != invitees else { return }
        invitees = names
        // No 1:1 prefill here: a saved meeting's other voices may be named.
        review.setInvitees(names, remoteVoicesInMeeting: nil)
        // Invitee names can add a line under a voice, and the review only
        // reports a change when it prefills one.
        reportHeight()
    }

    override var intrinsicContentSize: NSSize {
        guard let review else { return NSSize(width: SpeakerWhoSpokeLayout.contentWidth, height: 10) }
        // SwiftUI asks on every layout pass, scrolling included: answer from
        // the last measurement instead of laying every voice row out again.
        return NSSize(width: review.width, height: measurement.intrinsicHeight ?? 10)
    }
}
