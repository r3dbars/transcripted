// MeetingOverlayController.swift
// Owns the meeting's overlay state machine and pushes snapshots to the
// Notch island, which draws it.

import AppKit
import Combine
import TranscriptedCore

// MARK: - Controller

/// Subscribes to `MeetingSessionController` @Published state and pushes
/// `NotchIslandMeetingContent` snapshots to the Notch island.
///
/// Also forwards the ⌥M hotkey intent (toggle meeting recording) through its
/// `toggleFromHotkey()` method — wired by the `TranscriptedAppDelegate` onto
/// `ContextCaptureEngine.onMeetingToggle`.
@available(macOS 14.0, *)
@MainActor
final class MeetingOverlayController: NSObject {

    enum OverlayState: Equatable {
        case idle
        case prompt
        case preparing
        case recording
        case transcribing
        case saved
        /// "Skip meetings with no real talk" dropped the meeting: nothing was
        /// saved. Carries the minimum (seconds) it fell under.
        case skipped(seconds: Int)
        case error(String)
    }

    struct PromptDisplay: Equatable {
        let title: String
        let detail: String
        let countdownText: String
        let secondaryTitle: String
        let secondaryAccessibilityLabel: String
        let primaryTitle: String
        let primaryAccessibilityLabel: String
        /// Optional third, left-aligned button (Check Access on the system
        /// audio warning). Nil keeps the usual two-button prompt.
        var tertiaryTitle: String? = nil
        var tertiaryAccessibilityLabel: String? = nil
    }

    // MARK: - State

    // State the MeetingOverlayController+*.swift extensions share is
    // internal only so they can reach it. It is not for use outside the
    // controller.
    private(set) var state: OverlayState = .idle {
        didSet {
            guard state != oldValue else { return }
            if case .error = state { return }
            snapshotFailedMeetingIDs()
        }
    }
    var currentDuration: TimeInterval = 0
    /// Full-content refresh observer, including attempts while the island is hidden.
    var onContentPush: ((TimeInterval) -> Void)?
    private var currentMicLevel: Float = 0
    private var currentSystemLevel: Float = 0
    var currentWarmupStatus: MeetingSessionController.ModelWarmupStatus = .ready
    var currentPrompt: PromptDisplay?
    /// Mirrors `MeetingSessionController.asksAboutCallAudioWhileRecording`.
    /// The session owns the ask and ties it to the start that raised it, so a
    /// start that fails before recording never leaves one for the next meeting.
    var islandCallAudioAskPending = false
    var renderedPromptIdentity: MeetingIslandPromptIdentity?
    var promptKind: PromptKind?
    var audioRouteWarningOutcome: MeetingRouteWarning?
    var systemAudioDegradationWarning: MeetingSystemAudioDegradationWarning?
    var meetingSplitOffer: MeetingSplitOffer?
    var micOnlyNotice: MeetingMicOnlyNotice?
    var promptCountdownTask: Task<Void, Never>?
    var promptSecondsRemaining = 0
    // Transcription progress for the "Transcribing meeting…" pill. Nil when
    // the pipeline has no number to show.
    var currentTranscriptionProgress: Double?
    private var currentQueuedTranscriptionCount = 0
    // The transcript the "Saved to Markdown" pill opens. Cleared when a new
    // transcription starts, so Open never lands on the previous meeting; it
    // arrives once the saved file is restyled, which can be after the pill
    // appears (Open then just shows the Meetings page).
    var savedTranscriptURL: URL?
    var savedTranscriptTitle: String?
    // Which job's transcript the saved pill may take. The session's URL
    // lands after an async restyle and can be republished later (speaker
    // naming), so an earlier meeting's URL can arrive while a later one is
    // transcribing or already saved. Only accept a URL between this job's
    // `.transcriptSaved` and the next job's start, and never one already
    // seen for an earlier job (including one that arrived too late).
    private var isTranscriptionJobRunning = false
    private var acceptsSavedTranscript = false
    private var earlierJobTranscriptURLs: Set<URL> = []

    // Failed-meeting rows that existed before the current error, so the
    // error pill only offers Open for a failure that left a row behind (not
    // for an old, unrelated one). Refreshed on every non-error state.
    private var failedMeetingIDsBeforeError: Set<UUID> = []

    // MARK: - Subscriptions & tasks

    private var isSetUp = false
    private var subscriptions: Set<AnyCancellable> = []
    private var autoHideTask: Task<Void, Never>?
    /// Hides a "call audio is back" notice after a few seconds. Kept apart
    /// from `autoHideTask`, which hides the whole panel after a save.
    var systemAudioAutoHideTask: Task<Void, Never>?
    var systemAudioAutoHideIdentity: MeetingIslandPromptIdentity?
    let discardConfirmation = MeetingDiscardConfirmation()

    // The precedence lattice for these kinds lives in the pure
    // `MeetingPromptPriority.resolve` — kept in its own Foundation-pure file
    // (with the shared `MeetingWarningPromptKind` enum) so the root fast-test
    // runner can exercise it without pulling in this controller's AppKit/
    // MeetingSessionController dependencies.
    typealias PromptKind = MeetingWarningPromptKind

    // Kept for the countdown-refresh pass, which rebuilds the display each tick.
    var missedCallPrompt: MeetingPromptUnrecordedCall?
    static let missedCallNudgeTimeoutSeconds = 30

    isolated deinit {
        autoHideTask?.cancel()
        promptCountdownTask?.cancel()
        systemAudioAutoHideTask?.cancel()
        discardConfirmation.onChange = nil
        discardConfirmation.keep()
    }

    // MARK: - Dependencies

    /// The session controller the overlay reflects and forwards hotkey events to.
    /// Set once by `TranscriptedAppDelegate` during app launch.
    weak var meetingSession: MeetingSessionController?
    /// How the missed-call nudge resolved (acknowledged / disabled / expired).
    /// "Disabled" means the user tapped "Don't show again" — the wiring in
    /// `TranscriptedApp` persists the opt-out.
    var onMissedCallNudgeResolved: ((MissedCallNudgeOutcome) -> Void)?
    /// Opens the Meetings page, from the saved pill's or error pill's Open
    /// button. A transcript URL asks the page to expand that meeting.
    var onOpenMeetings: ((URL?) -> Void)?

    /// Draws the meeting. States, prompts and timers stay here.
    weak var island: NotchIslandController? {
        didSet {
            island?.meetingActionHandler = { [weak self] action in self?.handleIslandAction(action) }
            island?.meetingMenuProvider = { [weak self] in self?.makeStripMenu() }
        }
    }
    /// Whether the island is carrying the meeting.
    private var islandShown = false

    // MARK: - Setup

    /// Wire subscriptions; the island stays hidden until state becomes
    /// non-idle. Safe to call once at app launch; re-calls are ignored.
    func setup(meetingSession: MeetingSessionController, durationPublisher: AnyPublisher<TimeInterval, Never>? = nil) {
        guard !isSetUp else { return }
        isSetUp = true
        self.meetingSession = meetingSession
        wireSubscriptions(to: meetingSession, durationPublisher: durationPublisher)
    }

    // MARK: - Hotkey entry point

    /// Called from `ContextCaptureEngine.onMeetingToggle` when ⌥M fires.
    /// Toggles recording start/stop based on current session state.
    func toggleFromHotkey() {
        guard let session = meetingSession else { return }
        Task { [weak session] in
            guard let session else { return }
            switch MeetingHotkeyTogglePolicy.action(for: session.state, startCallInFlight: session.startRecordingCallInFlight) {
            case .start: await session.startRecording(trigger: .hotkey)
            case .stop: await session.stopRecording(reason: .hotkeyToggle)
            case .ignore: break
            }
        }
    }

    /// The call prompt dismisses before its Record callback returns. Keep a
    /// visible, non-interactive status up while the app checks
    /// permissions, models, and the audio route so Record never looks ignored.
    func showDetectedMeetingStartInProgress() {
        autoHideTask?.cancel()
        promptCountdownTask?.cancel()
        currentPrompt = nil
        promptKind = nil
        currentWarmupStatus = .init(
            title: "Starting…",
            subtitle: "Checking your mic and call audio",
            detail: "",
            progress: 0.12,
            dictationStatus: "Ready",
            meetingsStatus: "Starting"
        )
        state = .preparing
        showPanel()
        pushToView()
    }

    /// A Record from the call prompt that never started capture can leave
    /// "Starting…" up when the session itself never moved, such as a start
    /// blocked while an earlier meeting is still transcribing. Go back to what
    /// the session is doing, so that meeting's pill (and its "Saved" finish)
    /// comes back. Another start still in flight owns the island instead.
    func endDetectedMeetingStartInProgress() {
        guard state == .preparing,
              let session = meetingSession,
              !session.startRecordingCallInFlight else { return }
        applySessionState(session.state)
    }

    /// Post-call awareness nudge: a detected call just ended without a
    /// recording. Same non-activating prompt panel; no candidate, no detector
    /// backoff — resolution is reported through `onMissedCallNudgeResolved`.
    @discardableResult
    func presentMissedCallNudge(_ call: MeetingPromptUnrecordedCall) -> Bool {
        guard let session = meetingSession else { return false }

        let presentationSnapshot = MeetingPromptPresentationSnapshot(
            sessionState: MeetingPromptSessionPromptState(session.state),
            overlayState: MeetingPromptOverlayPromptState(state)
        )
        guard MeetingPromptPresentationGate.allowsDetectedMeetingPrompt(presentationSnapshot) else {
            return false
        }

        autoHideTask?.cancel()
        promptCountdownTask?.cancel()

        renderedPromptIdentity = .missedCall(UUID())
        missedCallPrompt = call
        promptKind = .missedCall
        promptSecondsRemaining = Self.missedCallNudgeTimeoutSeconds
        currentPrompt = missedCallPromptDisplay(call: call)
        state = .prompt
        showPanel()
        pushToView()
        schedulePromptCountdown()
        return true
    }

    // MARK: - Subscriptions

    private func wireSubscriptions(to session: MeetingSessionController, durationPublisher: AnyPublisher<TimeInterval, Never>?) {
        snapshotFailedMeetingIDs(from: session)
        session.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sessionState in
                self?.applySessionState(sessionState)
            }
            .store(in: &subscriptions)

        (durationPublisher ?? session.$recordingDuration.eraseToAnyPublisher())
            .wholeSecondTicks()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] wholeSecond in
                guard let self else { return }
                // Collapse 5 Hz duration updates before rebuilding the strip.
                self.currentDuration = TimeInterval(wholeSecond)
                self.pushToView()
            }
            .store(in: &subscriptions)

        session.audioLevels.$micLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] level in
                self?.currentMicLevel = level
                self?.pushAudioLevelsToView()
            }
            .store(in: &subscriptions)

        session.audioLevels.$systemLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] level in
                self?.currentSystemLevel = level
                self?.pushAudioLevelsToView()
            }
            .store(in: &subscriptions)

        session.$warmupStatus
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                self?.currentWarmupStatus = status
                self?.pushToView()
            }
            .store(in: &subscriptions)

        session.transcriptionStatusPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                self?.applyDisplayStatus(status)
            }
            .store(in: &subscriptions)

        // Delivered on the next main-queue turn, so `lastSavedTitle` (set
        // right after the URL) is already current when this reads it.
        session.$lastSavedTranscriptURL
            .receive(on: DispatchQueue.main)
            .sink { [weak self] url in
                self?.applySavedTranscript(url: url)
            }
            .store(in: &subscriptions)

        // The error pill's Open depends on a failed-meeting row existing,
        // which can land just after the error state itself.
        session.$failedMeetings
            .map { Self.settledFailedMeetingIDs(in: $0) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, case .error = self.state else { return }
                self.pushToView()
            }
            .store(in: &subscriptions)

        session.$micOnlyNotice
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notice in
                self?.applyMicOnlyNotice(notice)
            }
            .store(in: &subscriptions)

        session.$asksAboutCallAudioWhileRecording
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] asks in
                self?.applyCallAudioAsk(asks)
            }
            .store(in: &subscriptions)

        // The four warning-driven prompts are read together and resolved as
        // one unit: their precedence lattice (audioInactivity > systemAudio >
        // {audioRoute, micBoost}, the latter pair mutually sticky) needs to
        // see all four latest values at once to pick a winner — the old
        // per-signal .sink handlers re-derived that ordering by hand across
        // four apply*/clear* pairs, which is exactly what
        // MeetingPromptPriority.resolve now encodes in one place.
        Publishers.CombineLatest4(
            session.$audioInactivityWarning,
            session.$systemAudioDegradationWarning,
            session.$isMicBoostPromptVisible,
            session.routeWarningPublisher
        )
        .combineLatest(session.$meetingSplitOffer)
        .map { [weak session] warnings, offer in (warnings, offer, session?.activeRecordingIdentity) }
        .receive(on: DispatchQueue.main)
        .sink { [weak self] warnings, splitOffer, recordingID in
            let (inactivity, systemAudio, micBoostVisible, route) = warnings
            self?.applyWarningPrompt(
                inactivity: inactivity,
                systemAudio: systemAudio,
                micBoostVisible: micBoostVisible,
                route: route,
                recordingID: recordingID, splitOffer: splitOffer
            )
        }
        .store(in: &subscriptions)

    }

    private func applyDisplayStatus(_ status: MeetingTranscriptionStatus) {
        // `percent(progress:)` already shows nothing for the idle, saved and
        // failed values (0 or 1), so no switch over every case is needed.
        let previousDetail = finishDetail
        currentTranscriptionProgress = status.progress
        currentQueuedTranscriptionCount = meetingSession?.queuedTranscriptionCount ?? 0

        switch status {
        case .gettingReady, .transcribing:
            if !isTranscriptionJobRunning {
                isTranscriptionJobRunning = true
                acceptsSavedTranscript = false
                if let savedTranscriptURL {
                    earlierJobTranscriptURLs.insert(savedTranscriptURL)
                }
                savedTranscriptURL = nil
                savedTranscriptTitle = nil
            }
        case .transcriptSaved:
            isTranscriptionJobRunning = false
            acceptsSavedTranscript = true
        case .failed:
            isTranscriptionJobRunning = false
        default:
            break
        }

        // Progress ticks often; only redraw when the text on the pill moves.
        if state == .transcribing, finishDetail != previousDetail {
            pushToView()
        }
    }

    private func applySavedTranscript(url: URL?) {
        guard let url, !earlierJobTranscriptURLs.contains(url) else { return }
        guard acceptsSavedTranscript else {
            // A late URL from a job that has already been replaced.
            earlierJobTranscriptURLs.insert(url)
            return
        }
        savedTranscriptURL = url
        savedTranscriptTitle = meetingSession?.lastSavedTitle
        if state == .saved {
            pushToView()
        }
    }

    /// Single entry point for all four warning-driven prompts. Fires whenever
    /// any of them changes (see the CombineLatest4 subscription in
    /// `wireSubscriptions`), recomputes the winning kind via
    /// `MeetingPromptPriority.resolve`, and renders it — replacing the old
    /// four apply*/clear* method pairs that re-derived the same precedence
    /// by hand.
    private func applyWarningPrompt(
        inactivity: MeetingAudioInactivityWarning?,
        systemAudio: MeetingSystemAudioDegradationWarning?,
        micBoostVisible: Bool,
        route: MeetingRouteWarning?,
        recordingID: UUID?, splitOffer: MeetingSplitOffer?
    ) {
        systemAudioDegradationWarning = systemAudio
        audioRouteWarningOutcome = route
        meetingSplitOffer = splitOffer

        let resolvedKind = MeetingPromptPriority.resolve(
            inactivity: inactivity,
            systemAudio: systemAudio,
            routeActive: route != nil,
            micBoostVisible: micBoostVisible,
            current: promptKind,
            isRecording: meetingSession?.state == .recording,
            splitOffered: splitOffer != nil
        )

        guard let resolvedKind else {
            cancelSystemAudioAutoHide()
            if isWarningDrivenPromptKind(promptKind) {
                clearWarningPrompt()
            } else if state == .recording {
                pushToView()
            }
            return
        }

        if resolvedKind == .audioInactivity, promptKind == .audioInactivity,
           let recordingID, let inactivity, renderedPromptIdentity == .inactivity(recordingID, inactivity) {
            // Already showing this exact inactivity warning and some
            // unrelated signal is what changed. Its per-second countdown
            // Task is still ticking down — don't restart it under a fresh
            // value.
            return
        }

        guard let display = promptDisplay(
            for: resolvedKind,
            inactivity: inactivity,
            systemAudio: systemAudio,
            route: route
        ) else {
            // Resolver and display builder disagreed about which raw signal
            // backs `resolvedKind` — shouldn't happen; leave the previous
            // prompt state untouched rather than show a blank prompt.
            return
        }

        autoHideTask?.cancel()
        promptCountdownTask?.cancel()
        guard let recordingID else { clearWarningPrompt(); return }
        switch resolvedKind {
        case .systemAudio: renderedPromptIdentity = systemAudio.map { .systemAudio(recordingID, $0) }
        case .audioRoute: renderedPromptIdentity = route.map { .route(recordingID, $0) }
        case .audioInactivity: renderedPromptIdentity = inactivity.map { .inactivity(recordingID, $0) }
        case .meetingSplit: renderedPromptIdentity = splitOffer.map { .split($0) }
        case .micBoost: renderedPromptIdentity = .boost(recordingID)
        case .missedCall: return
        }
        promptKind = resolvedKind
        promptSecondsRemaining = display.countdownSeconds
        currentPrompt = display.prompt
        state = presentationState(session: meetingSession?.state ?? .idle, prompt: promptKind)
        showPanel()
        pushToView()
        if display.schedulesCountdown {
            schedulePromptCountdown()
        }
        updateSystemAudioAutoHide(kind: resolvedKind, warning: systemAudio)
    }

    /// Common "nothing left to show" path once the resolver returns nil for
    /// a previously-active warning prompt.
    private func clearWarningPrompt() {
        promptCountdownTask?.cancel()
        promptKind = nil
        currentPrompt = nil

        if meetingSession?.state == .recording {
            state = presentationState(session: .recording, prompt: nil)
            showPanel()
            pushToView()
        } else {
            state = .idle
            hidePanel()
        }
    }

    /// Pure derivation of the overlay's presentation state from the session
    /// state plus the currently-resolved prompt kind (whichever of the four
    /// warning prompts `MeetingPromptPriority` resolved to, or the
    /// missed-call nudge — both funnel through `promptKind`).
    ///
    /// Not total, though: `.saved` is a transient display (session `.ready`
    /// right after `.transcribing`, shown for `MeetingPillFinishPresentation.savedPillDwellSeconds`
    /// before falling back to idle) that depends on the *previous* overlay
    /// state, not just the current session state — genuinely not derivable
    /// from `(session, prompt)` alone. `applySessionState` below keeps that
    /// one case as an explicit imperative branch instead of forcing it
    /// through this function.
    private func presentationState(
        session: MeetingSessionController.State,
        prompt: PromptKind?
    ) -> OverlayState {
        if prompt != nil {
            return .prompt
        }
        switch session {
        case .idle, .ready:
            return .idle
        // .startingRecording groups with .loadingModels, not .recording:
        // before the 2026-08 state collapse, `state` during the mic-engage
        // window was whatever it was before the start began (.ready in the
        // common case, mapped to `.idle` here) — it never showed the
        // recording pill until capture actually confirmed. Showing the pill
        // here would be new, premature behavior, and could visibly claim
        // "recording" a moment before the mic has actually engaged.
        case .loadingModels, .startingRecording:
            return .preparing
        // .stoppingRecording keeps showing the recording pill: before the
        // 2026-08 state collapse, `state` stayed .recording for the entire
        // stop/cancel/termination teardown window, so the overlay never saw
        // anything else here either.
        case .recording, .stoppingRecording:
            return .recording
        case .transcribing:
            return .transcribing
        case .error(let message):
            return .error(message)
        }
    }

    private func applySessionState(_ sessionState: MeetingSessionController.State) {
        switch sessionState {
        case .recording, .stoppingRecording:
            break
        default:
            micOnlyNotice = meetingSession?.micOnlyNotice
        }
        switch sessionState {
        case .idle:
            if state == .prompt {
                pushToView()
                break
            }
            promptKind = nil
            state = presentationState(session: sessionState, prompt: promptKind)
            hidePanel()
        case .loadingModels, .startingRecording:
            currentPrompt = nil
            promptKind = nil
            promptCountdownTask?.cancel()
            // A saved pill's dwell must not hide the next meeting's start.
            autoHideTask?.cancel()
            state = presentationState(session: sessionState, prompt: promptKind)
            showPanel()
        case .ready:
            if state == .prompt {
                pushToView()
                break
            }
            // Ready but not recording — hide unless we're already showing a
            // terminal state (saved/error); the auto-hide task handles those.
            // `.saved` can't be derived from (session, prompt) alone — it
            // only exists because the *previous* overlay state was
            // `.transcribing` — so it stays an explicit branch here instead
            // of going through `presentationState`.
            // A discarded accidental start saved nothing, so it must not
            // flash "Saved". It just goes away, like a cancel.
            if case .transcribing = state,
               meetingSession?.lastTerminalTranscriptionOutcome != .discarded {
                state = .saved
                showPanel()
                scheduleAutoHide(after: MeetingPillFinishPresentation.savedPillDwellSeconds)
                break
            }
            // A meeting dropped for too little speech gets a calm, button-less
            // notice instead of "Saved", then goes away like any finished pill.
            if case .transcribing = state,
               let seconds = meetingSession?.lastLowSpeechSkipSeconds {
                state = .skipped(seconds: seconds)
                showPanel()
                scheduleAutoHide(after: MeetingPillFinishPresentation.skippedPillDwellSeconds)
                break
            }
            if case .saved = state { break }
            if case .skipped = state { break }
            if case .error = state { break }
            state = presentationState(session: sessionState, prompt: promptKind)
            hidePanel()
        case .recording, .stoppingRecording:
            currentPrompt = nil
            promptKind = nil
            promptCountdownTask?.cancel()
            autoHideTask?.cancel()
            state = presentationState(session: sessionState, prompt: promptKind)
            showPanel()
        case .transcribing:
            currentPrompt = nil
            promptKind = nil
            promptCountdownTask?.cancel()
            if state != .transcribing {
                autoHideTask?.cancel()
            }
            currentQueuedTranscriptionCount = meetingSession?.queuedTranscriptionCount ?? 0
            state = presentationState(session: sessionState, prompt: promptKind)
            showPanel()
        case .error:
            currentPrompt = nil
            promptKind = nil
            promptCountdownTask?.cancel()
            autoHideTask?.cancel()
            state = presentationState(session: sessionState, prompt: promptKind)
            showPanel()
        }
        pushToView()
    }

    // MARK: - Island show/hide

    private func showPanel() {
        guard island != nil else { return }
        islandShown = true
    }

    func hidePanel() {
        guard islandShown else { return }
        islandShown = false
        island?.updateMeeting(nil)
    }

    private func scheduleAutoHide(after seconds: Double) {
        autoHideTask?.cancel()
        autoHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            // Someone reading the saved pill or reaching for Open keeps it
            // up. Checked here instead of trusting hover events, which can
            // be missed when the pill appears under the pointer.
            if case .saved = self.state, self.pointerIsOverPanel() {
                self.scheduleAutoHide(after: MeetingPillFinishPresentation.savedPillHoverOutDwellSeconds)
                return
            }
            self.hidePanel()
        }
    }

    func dismissError() {
        guard case .error = state else { return }
        meetingSession?.cancelFailureRestore.errorAcknowledged()
        state = .idle
        hidePanel()
        pushToView()
    }

    func openMeetingsFromPill(transcriptURL: URL?) {
        autoHideTask?.cancel()
        if case .error = state { meetingSession?.cancelFailureRestore.errorAcknowledged() }
        state = .idle
        hidePanel()
        pushToView()
        onOpenMeetings?(transcriptURL)
    }

    /// The note is a quiet label, not a prompt.
    private func applyMicOnlyNotice(_ notice: MeetingMicOnlyNotice?) {
        // Stop clears the session's note while the pill still shows through
        // teardown. Keep it until the pill leaves recording, so the pill
        // doesn't shrink and slide Stop under the cursor mid-stop.
        // `applySessionState` resyncs once the session moves on.
        if notice == nil, meetingSession?.state == .stoppingRecording { return }
        micOnlyNotice = notice
        pushToView()
    }

    /// The "Can't confirm call audio" title owns the strip's middle when both apply.
    var showsMicOnlyNote: Bool {
        micOnlyNotice != nil && systemAudioDegradationWarning?.cause != .unverified
    }

    private func pointerIsOverPanel() -> Bool {
        islandShown && island?.isPointerOverIsland == true
    }

    func dismissPrompt() {
        promptCountdownTask?.cancel()
        missedCallPrompt = nil
        promptKind = nil
        currentPrompt = nil
        state = .idle
        hidePanel()
    }

    /// The session raised or dropped the "can't hear the other side" ask.
    /// It asks while the recording that started mic only runs; every meeting
    /// asks again.
    private func applyCallAudioAsk(_ asks: Bool) {
        guard asks != islandCallAudioAskPending else { return }
        islandCallAudioAskPending = asks
        pushToView()
    }

    // MARK: - View push

    func pushToView() {
        onContentPush?(currentDuration)
        guard islandShown else { return }
        island?.updateMeeting(islandContent())
    }

    private func snapshotFailedMeetingIDs(from session: MeetingSessionController? = nil) {
        let failedMeetings = (session ?? meetingSession)?.failedMeetings ?? []
        failedMeetingIDsBeforeError = Self.settledFailedMeetingIDs(in: failedMeetings)
    }

    /// Failed rows that aren't mid-retry. A retry keeps its row's id, so
    /// leaving retrying rows out lets a retry that fails again count as a
    /// new row for the error pill's Open.
    nonisolated private static func settledFailedMeetingIDs(in failedMeetings: [MeetingSessionController.FailedMeetingItem]) -> Set<UUID> {
        Set(failedMeetings.filter { !$0.isRetrying }.map(\.id))
    }

    var hasFailedMeetingRowForCurrentError: Bool {
        guard let failedMeetings = meetingSession?.failedMeetings else { return false }
        return !Self.settledFailedMeetingIDs(in: failedMeetings).isSubset(of: failedMeetingIDsBeforeError)
    }

    /// Secondary text for the finish states: progress while transcribing,
    /// the meeting's name once saved.
    var finishDetail: String {
        switch state {
        case .transcribing:
            return MeetingPillFinishPresentation.pillDetail(
                progress: currentTranscriptionProgress,
                queuedCount: currentQueuedTranscriptionCount
            )
        case .saved:
            return MeetingPillFinishPresentation.savedDetail(meetingTitle: savedTranscriptTitle)
        default:
            return ""
        }
    }

    private func pushAudioLevelsToView() {
        guard islandShown else { return }
        island?.updateMeetingLevels(mic: meetingSession?.isMeetingMicMuted == true ? 0 : currentMicLevel, system: currentSystemLevel)
    }
}
