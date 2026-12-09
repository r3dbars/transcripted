// NotchIslandSpeakerReviewView.swift
// The island's post-meeting speaker review and the shared Speakers page card.
// The presentation and save rules live in NotchIslandSpeakerReviewPolicy.

import AppKit
import TranscriptedCore

@available(macOS 14.0, *)
@MainActor
final class NotchIslandSpeakerReviewView: NSView {
    static let contentWidth = NotchIslandGeometry.dropWidth - 40
    private static let footerButtonHeight: CGFloat = 34

    /// Where the review is drawn.
    enum Chrome: Equatable {
        /// The island: the Later ring, recording deletion, "Everyone's named".
        case island
        /// A card on the Speakers page, with the page's own words.
        case page(PageCard)
    }

    /// The page card's words, worked out by the page.
    struct PageCard: Equatable {
        /// "Who spoke? · Weekly sync"
        var title: String
        /// The meeting's day and time, small on the right.
        var detail: String?
        /// "Done, next meeting" or "Done".
        var doneTitle: String
        var skipTitle: String
        var skipHelp: String
    }

    /// What one review asks about. The island builds it from Core's request;
    /// the Speakers page builds it from a saved meeting.
    struct Input {
        let id: UUID
        let speakers: [SpeakerNamingEntry]
        let knownPeople: [SpeakerNameChoice]
        var recognizedSpeakers: [SpeakerNamingEntry] = []
        var recognizedSpeakerNames: [String] = []
        /// How each voice plays, by entry id; unlisted voices play their clip file.
        var clips: [UUID: NotchIslandVoiceClip] = [:]
        /// `meeting_speaker_scorecard`'s surface; nil sends none (a past
        /// meeting's transcript card is an edit, not a meeting's review).
        var scorecardSurface: SpeakerReviewScorecard.Surface? = nil
        /// The rows carry the matcher's own ranking (built from Core's request).
        var carriesMatcherRanking = false
        /// Island: every voice named silently, with its profile (Core's
        /// `recognizedVoices`), so the scorecard can group them.
        var silentVoices: [SpeakerReviewScorecard.Voice] = []
        /// Page: every speaker row of the saved meeting, for a full scorecard.
        var meetingRows: [SpeakerReviewScorecard.MeetingRow] = []
        /// Page: where profiles merged away since the meeting went (absorbed -> kept).
        var profileSurvivors: [UUID: UUID] = [:]
        /// Page: the saved profiles that exist now; nil when unknown.
        var existingProfiles: Set<UUID>? = nil
    }

    var chrome: Chrome
    /// The page's Done, so its words can change without a rebuild.
    weak var pageDoneButton: NotchIslandButton?
    /// Content width: the island's, or the page card's.
    let width: CGFloat
    /// The voices scroll inside a capped viewport (`fitVoiceViewport`) with
    /// the header and buttons pinned: always on the island; on a page card
    /// only when its host can't grow (the Meetings popover).
    let scrollsVoices: Bool
    /// The focused row whose own change is waiting for a host's refit.
    private weak var pendingRevealRow: NotchIslandVoiceRowView?

    /// The rows changed height; the island should resize around them.
    var onLayoutChange: (() -> Void)?
    /// A name box wants the keyboard.
    var onWantsKeyboard: (() -> Void)?
    var onEndedKeyboardEditing: (() -> Void)?
    var hasOpenNameField: Bool {
        !isFinished && !confirmingDeletion && displayedRows.contains {
            $0.isEditing && $0.lock == nil && $0.isDescendant(of: self)
        }
    }
    var hasFocusedNameField: Bool {
        displayedRows.contains { $0.hasKeyboardNow }
    }

    /// Done: `updates` to save and how many voices are still unnamed.
    var onDone: ((_ updates: [SpeakerReviewUpdate], _ leftForLater: Int) -> Void)?
    /// Later, or the ring ran out: save what was answered, leave the rest.
    var onLater: ((_ updates: [SpeakerReviewUpdate]) -> Void)?
    /// The page's Skip: save what was answered, stop asking about the rest.
    var onSkip: ((_ updates: [SpeakerReviewUpdate]) -> Void)?
    var onOpenTranscript: (() -> Void)?
    /// Nil means success; an error keeps the review available for retry.
    var onDeleteRecording: (() async -> String?)?
    private var confirmingDeletion = false
    private var deletingRecording = false
    private var deletionError: String?

    /// "Everyone's named" has been up long enough.
    var onDoneLingerEnded: (() -> Void)?

    let requestID: UUID
    let input: Input
    let knownPeople: [SpeakerNameChoice]
    private let stack = NSStackView()
    private lazy var voiceScroll = NotchIslandVoiceScroll(width: width, rowSpacing: stack.spacing)
    /// The footer's dots and "N people named automatically", refreshed in place.
    let footerSummary = NSStackView()
    /// The dots on screen, by who they stand for, in footer order.
    var footerDots: [(key: String, view: NotchIslandGlowDot)] = []
    /// Dots waiting for their print to re-form before they join.
    var footerLandings: [String: Task<Void, Never>] = [:]
    /// "N people named automatically", the number on its own so it can tick.
    let footerCount = NotchIslandFooterCount()
    let footerSpacer = NSView()
    /// The light tip under a hovered print (one, moved to the print).
    let printTip = NotchIslandPrintTip()
    var tipTop: NSLayoutConstraint?
    var tipLeading: NSLayoutConstraint?
    var tipTask: Task<Void, Never>?
    /// Palette index per claimed person, in row order, so nobody on the call
    /// shares a color.
    var colorIndices: [UUID: Int] = [:]
    /// Everyone who has had a color on this review, in the order they got it
    /// (NotchIslandSpeakerReviewPolicy.colorOrder), so colors stay put.
    var colorOrder: [UUID] = []
    /// Voices the review asks about.
    private(set) var rows: [NotchIslandVoiceRowView] = []
    /// Voices named on their own, listed with a hover correction.
    private(set) var recognizedRows: [NotchIslandVoiceRowView] = []
    /// Recognized names with no clip to correct from (shown, not editable).
    private(set) var plainRecognizedNames: [String] = []
    /// Everyone was recognized: nothing to ask, just who was on the call.
    let isRecognizedOnly: Bool
    private var meetingTitle: String?
    private(set) var invitees: [String] = []
    /// The calendar 1:1 name has been offered (it is offered once).
    private var didOfferOneOnOnePrefill = false
    /// Every asked local mic voice saves as You. On by default: the mic is
    /// the owner. "Not just me?" turns it off (+Mic).
    var keepMicAsYou = false
    /// Mic voices started as You (there are some to ask about).
    private(set) var micDefaultsToYou = false
    /// The mic line was changed from its default (for the page's draft check).
    var micAsYouChanged: Bool { keepMicAsYou != micDefaultsToYou }
    /// Set once the person presses the mic line ("Not just me?" / "Just
    /// me"). After that, You is their choice, not the default.
    var micLineWasToggled = false
    /// The button carrying the countdown ring: Later, or Done when nothing is asked.
    private var countdownButton: NotchIslandButton?
    private var laterTask: Task<Void, Never>?
    private var laterDeadline: Date?
    /// Time left on the ring while it isn't running.
    private var laterRemaining: TimeInterval = NotchIslandSpeakerReviewPolicy.laterSeconds
    private var laterStopped = false
    private var lingerTask: Task<Void, Never>?
    /// Closes a list with nobody to ask after `recognizedOnlyHardCapSeconds`,
    /// on screen or not, so it can't hold the review forever.
    private var hardCapTask: Task<Void, Never>?
    private var hardCapReached = false
    private var isHovered = false
    /// The island is showing this review (not waiting behind a dictation or
    /// a busy meeting). The controller reports it; until then it waits.
    private var isOnScreen = false
    private(set) var isFinished = false
    /// `meeting_speaker_scorecard` went out for this review (+Analytics).
    var scorecardSent = false
    /// The recording was deleted from the review: no scorecard.
    var recordingDeleted = false
    /// People besides you on the calendar invite (email-only ones count).
    private(set) var invitedPeople: Int?

    convenience init(request: SpeakerNamingRequest) {
        self.init(input: Input(
            id: request.id,
            speakers: request.speakers,
            knownPeople: request.knownPeople.map {
                SpeakerNameChoice(id: $0.id, displayName: $0.displayName, callCount: $0.callCount, confirmedMeetings: $0.confirmedMeetings, isTrusted: $0.isTrusted, earnsConfirmation: $0.earnsConfirmation, requiredMeetings: $0.requiredMeetings)
            },
            recognizedSpeakers: request.recognizedSpeakers,
            recognizedSpeakerNames: request.recognizedSpeakerNames,
            scorecardSurface: .island,
            carriesMatcherRanking: true,
            silentVoices: request.recognizedVoices.map {
                SpeakerReviewScorecard.Voice(
                    key: $0.channel.speakerKey(diarizerSpeakerId: $0.diarizerSpeakerId),
                    profileID: $0.profileId, channel: SpeakerReviewBridge.channel($0.channel), role: .autoNamed
                )
            }
        ))
    }

    init(
        input: Input, chrome: Chrome = .island, width: CGFloat = NotchIslandSpeakerReviewView.contentWidth,
        scrollsVoices: Bool? = nil
    ) {
        self.input = input
        self.chrome = chrome
        self.width = width
        self.scrollsVoices = scrollsVoices ?? (chrome == .island)
        self.knownPeople = input.knownPeople
        self.requestID = input.id
        self.isRecognizedOnly = input.speakers.isEmpty
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        if !isPage {
            footerSummary.widthAnchor.constraint(lessThanOrEqualToConstant: width).isActive = true
        }
        // Doubtful suggestions first: the first answer teaches the matcher most.
        let ranked = SpeakerReviewBridge.ranked(input.speakers.filter { $0.channel == .system })
            + SpeakerReviewBridge.ranked(input.speakers.filter { $0.channel == .mic })
        // A name the call app showed is only a hint on its row (tap to fill);
        // it never fills a box here.
        rows = ranked.map { makeRow(for: $0, recognized: false) }
        // The mic is the owner: its voices start as You, asked about only
        // when someone says it wasn't just them.
        micDefaultsToYou = NotchIslandSpeakerReviewPolicy.micStartsAsYou(micVoiceCount: rows.filter(\.isMic).count)
        keepMicAsYou = micDefaultsToYou
        micLineWasToggled = false
        for row in rows where row.isMic { row.setKeptAsYou(true) }
        recognizedRows = input.recognizedSpeakers.map { makeRow(for: $0, recognized: true) }
        let correctable = Set(input.recognizedSpeakers.compactMap {
            $0.currentName.map(SpeakerNameSelectionPolicy.normalizedSearchText)
        })
        plainRecognizedNames = input.recognizedSpeakerNames.filter {
            !correctable.contains(SpeakerNameSelectionPolicy.normalizedSearchText($0))
        }
        printTip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(printTip)
        tipTop = printTip.topAnchor.constraint(equalTo: topAnchor)
        tipLeading = printTip.leadingAnchor.constraint(equalTo: leadingAnchor)
        NSLayoutConstraint.activate([tipTop, tipLeading].compactMap { $0 })
        assignColors()
        rebuild()
        if isPage {
            // The page waits for its reader: no ring, no hard cap.
            laterStopped = true
        } else {
            // The ring waits until the island reports the review on screen.
            if !isRecognizedOnly { trackShown() }
            scheduleHardCap()
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(accessibilityTitle)
    }

    private func makeRow(for entry: SpeakerNamingEntry, recognized: Bool) -> NotchIslandVoiceRowView {
        let row = NotchIslandVoiceRowView(
            entry: entry, knownPeople: knownPeople, recognized: recognized, width: width,
            clip: input.clips[entry.id] ?? .file(entry.clipURL), showsQuote: isPage
        )
        row.onChange = { [weak self, weak row] in
            // Set before `rowChanged` reports the layout change, so a host
            // that refits later (`revealPendingNameField`) reveals this row.
            self?.pendingRevealRow = (row?.hasKeyboardNow ?? false) ? row : nil
            self?.rowChanged()
            // Read the keyboard now: after Esc, `isFocused` lags a turn and
            // would scroll a scrolled-away popover back to this row.
            guard let row, row.hasKeyboardNow else { return }
            self?.revealNameField(in: row)
        }
        row.onEndedKeyboardEditing = { [weak self] in self?.onEndedKeyboardEditing?() }
        row.onInteract = { [weak self] in self?.stopLaterCountdown() }
        row.onWantsKeyboard = { [weak self] in self?.onWantsKeyboard?() }
        row.onSubmit = { [weak self, weak row] in self?.focusNextOpenRow(after: row) }
        row.onPrintTip = { [weak self] text, anchor in self?.showPrintTip(text, under: anchor) }
        return row
    }

    private var accessibilityTitle: String {
        NotchIslandSpeakerReviewPolicy.accessibilityTitle(meetingTitle: meetingTitle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        laterTask?.cancel()
        lingerTask?.cancel()
        hardCapTask?.cancel()
        tipTask?.cancel()
        footerLandings.values.forEach { $0.cancel() }
    }

    override var isFlipped: Bool { true }

    var fittingHeight: CGFloat { ceil(fittingSize.height) }

    // MARK: Inputs

    func setMeetingTitle(_ title: String?) {
        meetingTitle = title
        guard !isFinished else { return }
        setAccessibilityLabel(accessibilityTitle)
    }

    /// The page's words changed: draw again with every answer in place.
    func redrawKeepingAnswers() {
        guard !isFinished else { return }
        rebuild()
        onLayoutChange?()
    }

    /// The calendar invitees, and how many remote voices the whole meeting
    /// heard (nil when unknown). In a 1:1 with one unnamed remote voice, that
    /// voice's name box is filled in with the other invitee, the same rule
    /// the review window used; it is still only saved on Done.
    func setInvitees(_ names: [String], remoteVoicesInMeeting: Int?, invitedPeople: Int? = nil) {
        let namesChanged = invitees != names
        invitees = names
        if let invitedPeople { self.invitedPeople = invitedPeople }
        defer { if namesChanged { onLayoutChange?() } }
        refreshInvitees()
        guard !didOfferOneOnOnePrefill, !isFinished else { return }
        didOfferOneOnOnePrefill = true
        let askedRemote = rows.filter { !$0.isMic }
        let oneOnOneName = NotchIslandSpeakerReviewPolicy.oneOnOnePrefill(
            invitees: names,
            remoteVoicesInMeeting: remoteVoicesInMeeting,
            askedRemoteVoicesHaveSuggestion: askedRemote.map { $0.hasSuggestedName }
        )
        guard let row = askedRemote.first,
              let name = NotchIslandSpeakerReviewPolicy.prefillName(
                  for: row.entry, oneOnOneName: oneOnOneName, typed: row.nameField.stringValue
              ),
              row.prefill(name) else { return }
        refreshInvitees()
        if !namesChanged { onLayoutChange?() }
    }

    /// The island is (or stopped) showing this review. The Later ring only
    /// runs while it is on screen, so a review hidden behind a dictation or
    /// the next meeting never closes unseen.
    func setOnScreen(_ onScreen: Bool) {
        guard onScreen != isOnScreen else { return }
        isOnScreen = onScreen
        if !onScreen {
            displayedRows.forEach { $0.stopClipIfPlaying() }
        }
        updateLaterClock()
    }

    /// The pointer is over the island: hold the Later ring and the
    /// "Everyone's named" linger.
    func setHovered(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        updateLaterClock()
        if isFinished {
            if hovered {
                lingerTask?.cancel()
                lingerTask = nil
            } else {
                scheduleLingerEnd()
            }
        }
        closeAtHardCapIfDue()
    }

    func fitVoiceViewport(within maximumHeight: CGFloat) {
        guard scrollsVoices, voiceScroll.superview === stack else { return }
        let fixedHeight = ceil(stack.fittingSize.height - voiceScroll.viewportHeight)
        voiceScroll.fit(within: maximumHeight - fixedHeight)
    }

    /// After a refit, keep the row being typed in on screen, but only when
    /// that row itself just changed: a click on another row leaves the earlier
    /// name field focused, and that click must not scroll back to it.
    func revealPendingNameField() {
        guard let row = pendingRevealRow else { return }
        pendingRevealRow = nil
        guard row.hasKeyboardNow, displayedRows.contains(where: { $0 === row }) else { return }
        revealNameField(in: row)
    }

    private func revealNameField(in row: NotchIslandVoiceRowView) {
        guard scrollsVoices, voiceScroll.superview === stack else { return }
        voiceScroll.reveal(row)
    }

    // MARK: Building

    private func rebuild() {
        hidePrintTip()
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if scrollsVoices { voiceScroll.rows.arrangedSubviews.forEach { $0.removeFromSuperview() } }
        if isFinished { return }
        if confirmingDeletion {
            buildDeleteConfirmation()
            return
        }

        let header = isPage ? pageHeaderLine() : headerLine()
        stack.addArrangedSubview(header)
        stack.setCustomSpacing(14, after: header)

        let voiceList = scrollsVoices ? voiceScroll.rows : stack
        var lastRow: NSView = header
        for row in recognizedRows {
            voiceList.addArrangedSubview(row)
            lastRow = row
        }
        // The page names who was recognized only in the footer's dots.
        for name in plainRecognizedNames where !isPage {
            let row = recognizedRow(name)
            voiceList.addArrangedSubview(row)
            lastRow = row
        }
        let firstMicRow = rows.first(where: { $0.isMic })
        for row in rows {
            if row === firstMicRow {
                // The mic's voices are you: one quiet line, or (after "Not
                // just me?") a small header over each voice (+Mic).
                let micLine = micSectionHeader()
                voiceList.addArrangedSubview(micLine)
                voiceList.setCustomSpacing(0, after: micLine)
                lastRow = micLine
            }
            if row.isMic, keepMicAsYou { continue }
            voiceList.addArrangedSubview(row)
            lastRow = row
        }
        if scrollsVoices, !voiceList.arrangedSubviews.isEmpty {
            stack.addArrangedSubview(voiceScroll)
            lastRow = voiceScroll
        }
        refreshInvitees()

        let buttons: NSStackView
        let done = NotchIslandButton(title: pageCard?.doneTitle ?? "Done", style: .white, height: Self.footerButtonHeight)
        done.onPress = { [weak self] in self?.finishDone() }
        if let pageCard {
            pageDoneButton = done
            buttons = pageButtons(pageCard, done: done)
        } else if isRecognizedOnly {
            // Nothing to put off: Done carries the ring and closes the list.
            done.setAccessibilityHelp("Close. Names are already saved.")
            buttons = NSStackView(views: [done])
            startCountdownRing(on: done)
        } else {
            let later = NotchIslandButton(title: "Later", style: .subtle, height: Self.footerButtonHeight)
            later.onPress = { [weak self] in self?.finishLater() }
            later.setAccessibilityHelp("Save what you answered and name the rest later in Speakers.")
            startCountdownRing(on: later)
            buttons = NSStackView(views: [later, done])
        }
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 16
        buttons.setHuggingPriority(.required, for: .horizontal)
        footerSummary.orientation = .horizontal
        footerSummary.alignment = .centerY
        footerSummary.spacing = 8
        footerSummary.setHuggingPriority(.defaultLow, for: .horizontal)
        footerSummary.setClippingResistancePriority(.defaultLow, for: .horizontal)
        // Leave the automatic-name summary the full width of the island.
        let footer = NSStackView(views: isPage
            ? [footerSummary, buttons]
            : [deleteRecordingButton(), NSView(), buttons])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.distribution = .fill
        footer.spacing = 16
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.setCustomSpacing(18, after: lastRow)
        if !isPage {
            stack.addArrangedSubview(footerSummary)
            stack.setCustomSpacing(10, after: footerSummary)
        }
        stack.addArrangedSubview(footer)
        refreshFooterSummary(animated: false)
    }

    private func deleteRecordingButton() -> NotchIslandButton {
        let delete = NotchIslandButton(
            title: NotchIslandSpeakerReviewPolicy.deleteTitle, style: .subtle, height: Self.footerButtonHeight, fontSize: 12
        )
        delete.setAccessibilityLabel(NotchIslandSpeakerReviewPolicy.deleteAccessibilityLabel)
        delete.setAccessibilityIdentifier("speaker-review-delete-recording")
        delete.setAccessibilityHelp("Delete this recording and its saved audio, with confirmation. Saved people are kept.")
        delete.onPress = { [weak self] in
            guard let self, !self.isFinished else { return }
            self.stopLaterCountdown()
            self.confirmingDeletion = true
            self.deletionError = nil
            SpeakerClipPlayback.stop()
            self.rebuild()
            self.onLayoutChange?()
        }
        return delete
    }

    private func buildDeleteConfirmation() {
        let title = NotchIslandPalette.label(NotchIslandSpeakerReviewPolicy.deleteConfirmation,
            font: TextRole.heading.nsFont(weight: .semibold), color: NotchIslandPalette.primaryText)
        let detail = NSTextField(wrappingLabelWithString: deletionError ?? NotchIslandSpeakerReviewPolicy.deleteDetail)
        detail.font = TextRole.body.nsFont()
        detail.textColor = NotchIslandPalette.secondaryText
        detail.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.addArrangedSubview(title)
        stack.addArrangedSubview(detail)
        if deletingRecording {
            stack.addArrangedSubview(NotchIslandPalette.label("Moving to Trash…", font: TextRole.body.nsFont(), color: NotchIslandPalette.secondaryText))
            return
        }
        let keep = NotchIslandButton(title: "Keep recording", style: .white, height: 34)
        keep.onPress = { [weak self] in
            guard let self else { return }
            self.confirmingDeletion = false
            self.rebuild()
            self.onLayoutChange?()
        }
        let delete = NotchIslandButton(title: "Move to Trash", style: .destructive, height: 34)
        delete.setAccessibilityIdentifier("speaker-review-confirm-delete")
        delete.onPress = { [weak self] in self?.deleteConfirmed() }
        let buttons = NSStackView(views: [keep, delete])
        stack.setCustomSpacing(12, after: detail)
        buttons.orientation = .horizontal
        buttons.spacing = 16
        stack.addArrangedSubview(buttons)
    }

    private func deleteConfirmed() {
        guard confirmingDeletion, !deletingRecording, !isFinished, let onDeleteRecording else { return }
        deletingRecording = true
        rebuild()
        onLayoutChange?()
        Task { @MainActor [weak self] in
            let error = await onDeleteRecording()
            guard let self else { return }
            self.deletingRecording = false
            if let error {
                self.deletionError = error
                self.rebuild()
                self.onLayoutChange?()
            }
        }
    }

    private func headerLine() -> NSView {
        let title = NotchIslandPalette.label(
            NotchIslandSpeakerReviewPolicy.headerTitle,
            // 19 pt on purpose: the review's one big title, between
            // `TextRole.heading` (15) and `.display` (28); either role would
            // change the approved look a lot.
            font: .systemFont(ofSize: 19, weight: .semibold),
            color: NotchIslandPalette.primaryText
        )
        // VoiceOver reads the review's own label instead.
        title.setAccessibilityElement(false)
        return title
    }

    private func startCountdownRing(on button: NotchIslandButton) {
        countdownButton = button
        guard !laterStopped else { return }
        button.startCountdown(
            seconds: max(1, laterDeadline.map { $0.timeIntervalSinceNow } ?? laterRemaining),
            words: NotchIslandDropButtons.closesCountdownAccessibilityValue(secondsLeft:)
        )
        button.setCountdownPaused(!laterRuns)
    }

    private func refreshInvitees() {
        let used = Set((recognizedRows + rows).compactMap(\.chosenName) + plainRecognizedNames)
        for row in recognizedRows + rows {
            row.setInvitees(invitees, alreadyUsed: used)
        }
    }

    private func rowChanged() {
        hidePrintTip()
        refreshInvitees()
        assignColors()
        refreshFooterSummary(animated: true)
        onLayoutChange?()
        closeAtHardCapIfDue()
    }

    private func focusNextOpenRow(after row: NotchIslandVoiceRowView?) {
        guard let row, let index = rows.firstIndex(where: { $0 === row }) else { return }
        if let next = rows[(index + 1)...].first(where: { !$0.isAnswered }) {
            next.beginNamingIfNeeded()
        }
    }

    // MARK: Later ring

    private var laterRuns: Bool {
        NotchIslandSpeakerReviewPolicy.laterCountdownRuns(visible: isOnScreen, hovered: isHovered)
    }

    /// Runs or holds the ring to match `laterRuns`, keeping the time left.
    private func updateLaterClock() {
        guard !laterStopped, !isFinished else { return }
        let runs = laterRuns
        countdownButton?.setCountdownPaused(!runs)
        if runs {
            if laterTask == nil { scheduleLater(after: laterRemaining) }
        } else if laterTask != nil {
            if let laterDeadline {
                laterRemaining = max(1, laterDeadline.timeIntervalSinceNow)
            }
            laterTask?.cancel()
            laterTask = nil
            laterDeadline = nil
        }
    }

    private func scheduleLater(after seconds: TimeInterval) {
        laterTask?.cancel()
        laterDeadline = Date().addingTimeInterval(seconds)
        laterTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1, seconds) * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.laterStopped, !self.isFinished else { return }
            self.finishLater()
        }
    }

    // MARK: Hard cap

    private func scheduleHardCap() {
        guard let seconds = NotchIslandSpeakerReviewPolicy.hardCapSeconds(recognizedOnly: isRecognizedOnly) else {
            return
        }
        hardCapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.isFinished else { return }
            self.hardCapReached = true
            self.closeAtHardCapIfDue()
        }
    }

    private func closeAtHardCapIfDue() { // also re-checked when an answer finishes (rowChanged)
        guard hardCapReached, !isFinished, !confirmingDeletion, NotchIslandSpeakerReviewPolicy.hardCapClosesNow(hovered: isHovered, answering: recognizedRows.contains(where: \.isAnswering)) else { return }
        finishLater()
    }

    /// Someone started answering: the review waits for them now.
    func stopLaterCountdown() {
        guard !laterStopped else { return }
        laterStopped = true
        laterTask?.cancel()
        laterTask = nil
        laterDeadline = nil
        countdownButton?.stopCountdown()
    }

    // MARK: Finishing

    /// Every answer, including a name left typed in an open box. Recognized
    /// voices only add an update when they were corrected; `unanswered`
    /// counts the asked voices still unnamed.
    func collectUpdates(
        finish: NotchIslandSpeakerReviewPolicy.Finish
    ) -> (updates: [SpeakerReviewUpdate], unanswered: Int) {
        var updates = recognizedRows.compactMap { $0.buildUpdate(finish: finish) }
        var unanswered = 0
        for row in rows {
            // Later (the island's button or ring, and Skip on Speakers) saves
            // only what was answered; the mic's untouched default You waits
            // for a Done, so nothing is written that the user never chose.
            if row.isMic, NotchIslandSpeakerReviewPolicy.micVoiceOnFinish(
                finish, keepMicAsYou: keepMicAsYou, startedAsYou: micDefaultsToYou, toggled: micLineWasToggled
            ) == .waits {
                unanswered += 1
                continue
            }
            if var update = row.buildUpdate(finish: finish) {
                // The mic line's You that nobody touched saves, but is not
                // a "this isn't them" about any voice it covers.
                if row.isMic, case .collapsedToMe = update.action {
                    update.isUntouchedDefault = NotchIslandSpeakerReviewPolicy.micYouIsUntouchedDefault(
                        keepMicAsYou: keepMicAsYou, startedAsYou: micDefaultsToYou, toggled: micLineWasToggled
                    )
                }
                updates.append(update)
            } else {
                unanswered += 1
            }
        }
        return (updates, unanswered)
    }

    private func finishLater(end: SpeakerReviewScorecard.End = .later) {
        guard !isFinished, !confirmingDeletion else { return }
        isFinished = true
        laterTask?.cancel()
        SpeakerClipPlayback.stop()
        let updates = collectUpdates(finish: .later).updates
        if isRecognizedOnly {
            trackMatchOutcomes(updates)
        } else {
            trackSubmitted(completionKind: "review_later", updates: updates)
        }
        sendScorecard(updates: updates, end: end)
        onLater?(updates)
    }

    private func finishDone() {
        guard !isFinished, !confirmingDeletion else { return }
        if isPage {
            finishPageDone()
            return
        }
        let result = collectUpdates(finish: .done)
        guard NotchIslandSpeakerReviewPolicy.doneShowsSummary(
            recognizedOnly: isRecognizedOnly,
            updates: result.updates.count
        ) else {
            // Everyone was recognized and nothing changed: just close.
            finishLater(end: .done)
            return
        }
        isFinished = true
        laterTask?.cancel()
        SpeakerClipPlayback.stop()
        if isRecognizedOnly {
            trackMatchOutcomes(result.updates)
        } else {
            trackSubmitted(completionKind: "save", updates: result.updates)
        }
        sendScorecard(updates: result.updates, end: .done)
        showDone(leftForLater: result.unanswered)
        onDone?(result.updates, result.unanswered)
    }

    private func showDone(leftForLater: Int) {
        hidePrintTip()
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let copy = NotchIslandSpeakerReviewPolicy.doneCopy(leftForLater: leftForLater)
        let check = NSImageView(image: NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .bold)) ?? NSImage())
        check.contentTintColor = NotchIslandPalette.primaryText
        let title = NotchIslandPalette.label(copy.title, font: .systemFont(ofSize: 15, weight: .semibold), color: NotchIslandPalette.primaryText)
        let titleRow = NSStackView(views: [check, title])
        titleRow.orientation = .horizontal
        titleRow.spacing = 7
        let detail = NotchIslandPalette.label(copy.detail, font: .systemFont(ofSize: 12), color: NotchIslandPalette.secondaryText)
        let open = NotchIslandButton(title: "Open", style: .white, height: 34)
        open.onPress = { [weak self] in self?.onOpenTranscript?() }
        let footer = NSStackView(views: [NSView(), open])
        footer.orientation = .horizontal
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.addArrangedSubview(titleRow)
        stack.addArrangedSubview(detail)
        stack.setCustomSpacing(12, after: detail)
        stack.addArrangedSubview(footer)
        setAccessibilityLabel("\(copy.title). \(copy.detail)")
        onLayoutChange?()
        if !isHovered { scheduleLingerEnd() }
    }

    private func scheduleLingerEnd() {
        lingerTask?.cancel()
        lingerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(NotchIslandSpeakerReviewPolicy.doneLingerSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.onDoneLingerEnded?()
        }
    }
}
