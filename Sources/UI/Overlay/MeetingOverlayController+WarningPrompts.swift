// MeetingOverlayController+WarningPrompts.swift
// The warning prompts' display copy, the system-audio auto-hide timer and
// the per-second prompt countdown with what happens when it runs out. Split
// out of MeetingOverlayController.swift to keep it under the file-size limit.

import Foundation

extension MeetingOverlayController {
    /// A recovered system-audio notice hides itself through the normal
    /// acknowledgement, so the meeting stays marked degraded. Re-applying
    /// the same notice (another signal changed) keeps the running timer.
    func updateSystemAudioAutoHide(
        kind: PromptKind,
        warning: MeetingSystemAudioDegradationWarning?,
        wait: @escaping @MainActor (Double) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
    ) {
        guard kind == .systemAudio,
              let warning, case .systemAudio(let id, _) = renderedPromptIdentity,
              let seconds = MeetingSystemAudioPromptPolicy.autoHideSeconds(for: warning) else {
            cancelSystemAudioAutoHide()
            return
        }
        let identity = MeetingIslandPromptIdentity.systemAudio(id, warning)
        if systemAudioAutoHideTask != nil, systemAudioAutoHideIdentity == identity { return }
        systemAudioAutoHideTask?.cancel()
        systemAudioAutoHideIdentity = identity
        systemAudioAutoHideTask = Task { @MainActor [weak self] in
            do { try await wait(seconds) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.systemAudioAutoHideTask = nil
            self.systemAudioAutoHideIdentity = nil
            guard self.promptIsCurrent(identity) else { return }
            self.meetingSession?.hideRecoveredSystemAudioWarning(warning, recordingID: id)
        }
    }

    func cancelSystemAudioAutoHide() {
        systemAudioAutoHideTask?.cancel()
        systemAudioAutoHideTask = nil
        systemAudioAutoHideIdentity = nil
    }

    /// Builds the display copy for the resolved warning-prompt kind, plus
    /// whether it starts a countdown (only audio inactivity does — its
    /// countdown can auto-stop the recording; the others never expire on
    /// their own).
    func promptDisplay(
        for kind: PromptKind,
        inactivity: MeetingAudioInactivityWarning?,
        systemAudio: MeetingSystemAudioDegradationWarning?,
        route: MeetingRouteWarning?
    ) -> (prompt: PromptDisplay, countdownSeconds: Int, schedulesCountdown: Bool)? {
        switch kind {
        case .systemAudio:
            guard let systemAudio else { return nil }
            return (systemAudioWarningPromptDisplay(warning: systemAudio), 0, false)
        case .audioInactivity:
            guard let inactivity else { return nil }
            let seconds = inactivity.automaticStopAllowed ? max(1, inactivity.countdownSeconds) : 0
            return (
                audioInactivityPromptDisplay(warning: inactivity, countdownSeconds: seconds),
                seconds,
                inactivity.automaticStopAllowed
            )
        case .audioRoute:
            guard let route else { return nil }
            return (audioRouteWarningPromptDisplay(outcome: route), 0, false)
        case .micBoost:
            // No schedulePromptCountdown(): expiry must never auto-enable VPIO.
            return (micBoostPromptDisplay(), 0, false)
        case .meetingSplit:
            // No countdown: a split only ever happens on a tap.
            guard let meetingSplitOffer else { return nil }
            return (meetingSplitPromptDisplay(offer: meetingSplitOffer), 0, false)
        case .missedCall:
            return nil
        }
    }

    func isWarningDrivenPromptKind(_ kind: PromptKind?) -> Bool {
        switch kind {
        case .systemAudio, .audioInactivity, .audioRoute, .micBoost, .meetingSplit:
            return true
        case .missedCall, .none:
            return false
        }
    }

    func schedulePromptCountdown() {
        promptCountdownTask?.cancel()
        guard let identity = renderedPromptIdentity else { return }
        promptCountdownTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var run = MeetingInactivityCountdownRun(
                remaining: self.promptSecondsRemaining,
                wasVisible: self.meetingPromptIsCurrentlyVisible(),
                pauseWhileHidden: self.promptCountdownPausesWhileHidden()
            )

            while run.remaining > 0 {
                self.refreshPromptCountdownDisplay()
                self.pushToView()

                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, self.promptIsCurrent(identity) else { return }
                let warning = self.meetingSession?.audioInactivityWarning
                _ = run.tick(
                    isVisible: self.meetingPromptIsCurrentlyVisible(),
                    pauseWhileHidden: self.promptCountdownPausesWhileHidden(),
                    fullSeconds: warning?.countdownSeconds ?? run.remaining
                )
                self.promptSecondsRemaining = run.remaining
            }

            self.handlePromptCountdownExpired(identity: identity, coveredSeconds: run.coveredSeconds)
        }
    }

    /// Meeting ended? and the missed-call nudge must be seen before they
    /// act or go, so they wait while something else (a dictation, a call
    /// prompt) has the drop-down. No sound never waits.
    private func promptCountdownPausesWhileHidden() -> Bool {
        promptKind == .missedCall || meetingSession?.audioInactivityWarning?.kind == .callEnded
    }

    /// The island reports whether the meeting warning drop is the one on
    /// screen. With no island (tests), treat it as visible so the existing
    /// countdown still runs.
    func meetingPromptIsCurrentlyVisible() -> Bool {
        island?.isMeetingPromptOnScreen ?? true
    }

    private func refreshPromptCountdownDisplay() {
        switch promptKind {
        case .systemAudio:
            if let warning = systemAudioDegradationWarning {
                currentPrompt = systemAudioWarningPromptDisplay(warning: warning)
            }
        case .audioInactivity:
            guard case .inactivity(_, let warning) = renderedPromptIdentity else { return }
            currentPrompt = audioInactivityPromptDisplay(
                warning: warning,
                countdownSeconds: promptSecondsRemaining
            )
        case .micBoost:
            currentPrompt = micBoostPromptDisplay()
        case .meetingSplit:
            if let meetingSplitOffer {
                currentPrompt = meetingSplitPromptDisplay(offer: meetingSplitOffer)
            }
        case .audioRoute:
            if let outcome = audioRouteWarningOutcome {
                currentPrompt = audioRouteWarningPromptDisplay(outcome: outcome)
            }
        case .missedCall:
            if let call = missedCallPrompt {
                currentPrompt = missedCallPromptDisplay(call: call)
            }
        case .none:
            break
        }
    }

    private func handlePromptCountdownExpired(identity: MeetingIslandPromptIdentity, coveredSeconds: Int = 0) {
        switch promptKind {
        case .systemAudio:
            return
        case .micBoost:
            // Defensive no-op: a countdown is never scheduled for this kind,
            // and expiry must never auto-enable VPIO.
            return
        case .audioRoute, .meetingSplit:
            return
        case .audioInactivity:
            guard case .inactivity(_, let warning) = identity else { return }
            switch MeetingInactivityCountdownExpiry.resolve(
                isCallEnded: warning.kind == .callEnded,
                automaticStopAllowed: warning.automaticStopAllowed,
                promptVisible: meetingPromptIsCurrentlyVisible(),
                coveredSeconds: coveredSeconds
            ) {
            case .noAutomaticStop:
                // Covered Meeting ended? at zero, still inside the hold
                // cap: keep that 30 s window alive until the drop is
                // visible again. Past the cap, resolve stops instead.
                if warning.kind == .callEnded,
                   warning.automaticStopAllowed,
                   !meetingPromptIsCurrentlyVisible(),
                   coveredSeconds < MeetingInactivityCountdownVisibility.coveredHoldCapSeconds {
                    promptSecondsRemaining = max(1, warning.countdownSeconds)
                    schedulePromptCountdown()
                }
                return
            case .confirmCallEndedThenStop:
                // The session reads the call app's audio now and either stops
                // at 0 or leaves Dismiss / Stop up without a countdown.
                Task { @MainActor [weak self] in
                    guard self?.promptIsCurrent(identity) == true, let session = self?.meetingSession else { return }
                    await session.resolveCallEndCountdownExpiry(warning)
                }
            case .stop:
                Task { @MainActor [weak self] in
                    guard self?.promptIsCurrent(identity) == true, let session = self?.meetingSession else { return }
                    await session.endRecordingFromAudioInactivityPrompt(automatic: true, expectedWarning: warning)
                }
            }
        case .missedCall:
            onMissedCallNudgeResolved?(.expired)
            dismissPrompt()
        case .none:
            dismissPrompt()
        }
    }
}
