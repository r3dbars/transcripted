// MeetingSessionStateMachine.swift
// Pure (Foundation-only) rules over `MeetingSessionState`.
//
// Any state may move to `.error`, but a failure unrelated to this session's
// own capture (an import rejected mid-recording, a queued job's model prep
// failing) must not overwrite .startingRecording/.recording/.stoppingRecording:
// that would clear every gate reading `isCaptureSessionActive` (quit-confirm,
// dictation-block, mic-share, menubar, force-quit) for a capture still running.
// Such call sites consult `mayReportUnrelatedFailureAsError` first.
import Foundation

/// A suspended saved-audio request belongs to the same action and selection.
struct SavedAudioReprocessAdmission {
    let actionID: UUID
    let modelIdentifier: String

    func mayResume(currentActionID: UUID, currentModelIdentifier: String,
                   captureActive: Bool, dictationBusy: Bool, backgroundWork: Bool,
                   cancelled: Bool) -> Bool {
        actionID == currentActionID && modelIdentifier == currentModelIdentifier
            && !captureActive && !dictationBusy && !backgroundWork && !cancelled
    }
}

enum MeetingSessionStateMachine {
    /// Recording, starting or stopping one, loading models or transcribing:
    /// on-device meeting titles wait (`MeetingTitlesController`).
    static func keepsTitlesWaiting(_ state: MeetingSessionState) -> Bool {
        switch state {
        case .loadingModels, .startingRecording, .recording, .stoppingRecording, .transcribing:
            return true
        case .idle, .ready, .error:
            return false
        }
    }

    /// Broad "is the audio capture pipeline live for this recording" question
    /// — covers the mic-engage and teardown windows in addition to steady
    /// -state recording. This is the answer every "don't quit / don't let
    /// dictation touch the mic / there's runtime work happening" gate should
    /// use; see `MeetingSessionController.isCaptureSessionActive`.
    static func isCaptureSessionActive(_ state: MeetingSessionState) -> Bool {
        switch state {
        case .startingRecording, .recording, .stoppingRecording:
            return true
        case .idle, .loadingModels, .ready, .transcribing, .error:
            return false
        }
    }

    /// Whether a new Record request may go ahead. A start that is already in
    /// flight, or a capture that is starting, recording, or stopping, turns
    /// the request away so a prompt or menu action never counts it as an
    /// accepted Record.
    static func startAdmission(
        startCallInFlight: Bool,
        state: MeetingSessionState
    ) -> MeetingStartAdmission {
        if startCallInFlight { return .ignoredStartInFlight }
        if isCaptureSessionActive(state) { return .ignoredActiveCapture }
        return .accepted
    }

    /// Narrow "is a recording actually in progress right now" question —
    /// steady state only, excluding the starting/stopping windows. This is
    /// what `MeetingSessionController.isRecording` (Stop/Start button labels,
    /// level meters) and mic-sharing gates should use.
    static func isSteadyStateRecording(_ state: MeetingSessionState) -> Bool {
        if case .recording = state { return true }
        return false
    }

    /// May the user discard the live recording right now? Only while the
    /// session itself is steady-state `.recording`. The overlay's own state also
    /// reads `.recording` through `.stoppingRecording`, and a Discard that
    /// outlives Stop must not cancel a preserve already in flight, so callers
    /// ask this both when offering Discard and again after the confirm alert.
    static func mayDiscardRecording(sessionState: MeetingSessionState?) -> Bool {
        guard let sessionState else { return false }
        return isSteadyStateRecording(sessionState)
    }

    /// May a failure that is NOT about this session's own capture pipeline
    /// (an import rejected because a meeting is recording, a queued
    /// transcription job's model prep failing in the background) still force
    /// `state` to `.error`? No, while capture is live.
    static func mayReportUnrelatedFailureAsError(while state: MeetingSessionState) -> Bool {
        !isCaptureSessionActive(state)
    }

    /// Where a successful model load moves the session; nil means stay put.
    /// Only an idle or loading session becomes ready. A background warmup
    /// must not clear a visible error (and the permission-recovery button
    /// that belongs to it), and live capture or transcription stays put.
    static func stateAfterModelPreparationSucceeded(
        _ state: MeetingSessionState
    ) -> MeetingSessionState? {
        switch state {
        case .idle, .loadingModels, .ready:
            return .ready
        case .startingRecording, .recording, .stoppingRecording, .transcribing, .error:
            return nil
        }
    }
}

/// Answer to a Record request, from `MeetingSessionStateMachine.startAdmission`.
enum MeetingStartAdmission: Equatable {
    case accepted
    case ignoredStartInFlight
    case ignoredActiveCapture
}

/// How the last finished transcription job ended. The queue settles the
/// session onto this once nothing is left running.
enum MeetingTerminalTranscriptionOutcome: Equatable {
    case transcriptSaved
    case failed(String)
    /// A very short recording with no speech was thrown away as an
    /// accidental start. Nothing was saved and nothing failed.
    case discarded
}

extension MeetingSessionStateMachine {
    /// A transcript skipped for having no speech (too short, empty audio, no
    /// speech detected) still ends as a failure the user can see. It shows as
    /// an error right away unless a different meeting is capturing live; then
    /// it waits, and the queue settles onto it once that capture ends.
    ///
    /// The diagnostic message only classifies the failure. The user sees the
    /// display message whenever it describes the same kind of failure, since
    /// it carries the specific copy (capture stopped early, an imported file).
    /// A generic display message ("Transcription failed") falls back to the
    /// diagnostic so a no-speech meeting still reads as no speech.
    static func skippedTranscript(
        displayMessage: String,
        diagnosticMessage: String,
        failureKind: MeetingFailureKind,
        while state: MeetingSessionState
    ) -> (terminalOutcome: MeetingTerminalTranscriptionOutcome, visibleState: MeetingSessionState?) {
        let visibleMessage = MeetingFailureKind.classify(message: displayMessage) == failureKind
            ? displayMessage
            : diagnosticMessage
        return (
            .failed(visibleMessage),
            mayReportUnrelatedFailureAsError(while: state) ? .error(visibleMessage) : nil
        )
    }

    /// The import preparation error a file about to be imported should keep
    /// for the queue's settle: the one on screen, when an earlier file of
    /// the same batch (`continuingImportBatch`) left it there.
    static func importFailureToCarry(
        current state: MeetingSessionState,
        lastImportFailure: String?,
        continuingImportBatch: Bool
    ) -> String? {
        guard continuingImportBatch, let lastImportFailure,
              case .error(let shown) = state, shown == lastImportFailure else { return nil }
        return shown
    }

    /// Where the session lands once the transcription queue has nothing left.
    /// nil means stay put: capture is live, or nothing finished while idle.
    /// `pendingImportFailure` is an imported file that couldn't be prepared
    /// while other files were still transcribing; it shows once they finish,
    /// so a later "Saved" doesn't hide that one file was dropped.
    static func settledTransition(
        after outcome: MeetingTerminalTranscriptionOutcome?,
        current state: MeetingSessionState,
        pendingImportFailure: String? = nil
    ) -> (state: MeetingSessionState, reason: StaticString)? {
        guard !isCaptureSessionActive(state) else { return nil }
        if let pendingImportFailure {
            return (.error(pendingImportFailure), "transcription_queue_settled_import_failed")
        }
        switch outcome {
        case .failed(let message):
            return (.error(message), "transcription_queue_settled_failed")
        case .transcriptSaved:
            return (.ready, "transcription_queue_settled_saved")
        case .discarded:
            return (.ready, "transcription_queue_settled_discarded")
        case .none:
            if case .transcribing = state {
                return (.ready, "transcription_queue_settled_idle")
            }
            return nil
        }
    }
}

/// Decides whether a recording that ended without new work (Cancel, Discard)
/// brings back the last transcription failure. Only a failure the user still
/// hasn't seen comes back: one that arrived while this recording ran (the
/// error waits during capture), or one still showing, undismissed, when the
/// recording started. A failure the user already dismissed stays dismissed.
struct MeetingCancelFailureRestore {
    private var outcomeRevision = 0
    private var outcomeRevisionAtRecordingStart: Int?
    private var failureUnacknowledgedAtRecordingStart = false
    private var visibleFailureAcknowledged = false

    /// The last terminal transcription outcome was written.
    mutating func terminalOutcomeChanged() { outcomeRevision &+= 1 }

    /// The session moved to a visible error, which the user has not dismissed yet.
    mutating func errorShown() { visibleFailureAcknowledged = false }

    /// The user dismissed the error pill, or opened Meetings from it.
    mutating func errorAcknowledged() { visibleFailureAcknowledged = true }

    mutating func recordingStarting(from state: MeetingSessionState) {
        outcomeRevisionAtRecordingStart = outcomeRevision
        if case .error = state {
            failureUnacknowledgedAtRecordingStart = !visibleFailureAcknowledged
        } else {
            failureUnacknowledgedAtRecordingStart = false
        }
    }

    func stateAfterRecordingEndedWithoutNewWork(
        lastOutcome: MeetingTerminalTranscriptionOutcome?
    ) -> (state: MeetingSessionState, reason: StaticString) {
        guard case .failed(let message) = lastOutcome else {
            return (.ready, "cancel_completed")
        }
        let failureArrivedDuringRecording = outcomeRevisionAtRecordingStart != outcomeRevision
        guard failureArrivedDuringRecording || failureUnacknowledgedAtRecordingStart else {
            return (.ready, "cancel_completed")
        }
        return (.error(message), "cancel_completed_prior_failure")
    }
}
