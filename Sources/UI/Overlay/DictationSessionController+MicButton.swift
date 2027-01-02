// DictationSessionController+MicButton.swift
// The keys the mic button presses: Return or ⌘Z for a dictation, and other
// apps' shortcuts. A send for a take that's still finishing goes through Auto
// Enter, so it gets the same proof that the words landed where Return goes.

import AppKit
import Carbon

struct MicButtonFollowUp: Equatable {
    enum Kind: Equatable {
        case send
        case undo
    }

    let kind: Kind
    let sessionID: UUID
}

extension DictationSessionController {
    var micButtonMoment: MicButtonRoute.Moment {
        MicButtonRoute.Moment(
            phase: !isDictating ? .idle : isTakeStillListening ? .listening : .finishing,
            sessionID: currentDictationSessionID,
            frontmostPID: Self.frontmostPID
        )
    }

    /// Runs once the current take's words are in. A take that ends any other
    /// way (nothing heard, cancelled, not pasted) drops it.
    func requestMicButtonFollowUp(_ kind: MicButtonFollowUp.Kind) {
        if kind == .send, lastDeliveredTake?.sessionID == currentDictationSessionID {
            // Pasted, and only the save is left.
            sendDeliveredTakeFromMicButton()
            return
        }
        micButtonFollowUp = MicButtonFollowUp(kind: kind, sessionID: currentDictationSessionID)
    }

    func applyMicButtonSendRequest(sessionID: UUID) {
        guard micButtonFollowUp == MicButtonFollowUp(kind: .send, sessionID: sessionID) else { return }
        autoSendRequestDecision = .askedByMicButton
    }

    func micButtonWantsUndo(sessionID: UUID) -> Bool {
        micButtonFollowUp == MicButtonFollowUp(kind: .undo, sessionID: sessionID)
    }

    func noteDeliveredTake(
        sessionID: UUID,
        target: DictationPasteTarget?,
        confirmedField: AXUIElement?,
        pasteOutcome: TextPasteOutcome,
        autoSendOutcome: DictationAutoSendOutcome
    ) {
        guard sessionID == currentDictationSessionID, isDictating, !Task.isCancelled else { return }
        let sent: Bool
        if case .sent = autoSendOutcome { sent = true } else { sent = false }
        lastDeliveredTake = DictationDeliveredTake(
            sessionID: sessionID,
            target: target,
            confirmedField: pasteOutcome.allowsAutoSend ? confirmedField : nil,
            insertion: .init(pasteOutcome),
            sent: sent,
            inputCount: inputCountAtPaste
        )
    }

    /// Called as the pasted take finishes, just before `isDictating` clears.
    func runMicButtonFollowUp(sessionID: UUID) {
        guard micButtonWantsUndo(sessionID: sessionID) else { return }
        micButtonFollowUp = nil
        Task { @MainActor [weak self] in
            await self?.textPaster.waitForClipboardReadyForAutoEnter()
            guard let self, !self.isDictating, self.currentDictationSessionID == sessionID else { return }
            self.undoThisTakeFromMicButton()
        }
    }

    /// Undo for taps that began during a take: that one or nothing, never an
    /// older one. Says nothing if it didn't paste, so the notice offering to
    /// paste or copy it stays up.
    func undoThisTakeFromMicButton() {
        guard let take = lastDeliveredTake, take.sessionID == currentDictationSessionID, take.insertion == .confirmed else { return }
        undoLastDictationFromMicButton()
    }

    /// A send that came too late for Auto Enter: the words are in already.
    /// Same proof as Auto Enter, since the taps began before that.
    func sendDeliveredTakeFromMicButton() {
        let sessionID = currentDictationSessionID
        guard let take = lastDeliveredTake, take.sessionID == sessionID, take.insertion != .none, !take.sent, !take.undone,
              DictationEscapeCancelPolicy.allowsAutoEnter(sessionID: sessionID, escKeptSessionID: escKeptSessionID)
        else { return }
        Task { @MainActor [weak self] in
            await self?.textPaster.waitForClipboardReadyForAutoEnter()
            guard let self, self.lastDeliveredTake?.sessionID == sessionID, self.lastDeliveredTake?.sent == false,
                  self.currentDictationSessionID == sessionID else { return }
            switch self.autoSender.send(.enter, target: take.target, confirmedField: take.confirmedField, fromMicButton: true) {
            case .sent:
                self.lastDeliveredTake?.sent = true
            case .failed, .disabled:
                self.overlayController?.showClipboardNotice(
                    "Pasted, but not sent: couldn't check the text field. Use the mic button again to send.",
                    kind: .noSpeechNote
                )
            }
        }
    }

    /// Return, right now, wherever the cursor is.
    func pressSendFromMicButton() {
        guard confirmAccessibilityForMicButton(), MicButtonKeystroke.postReturn() else { return }
        if lastDeliveredTake?.target?.processIdentifier == Self.frontmostPID { lastDeliveredTake?.sent = true }
    }

    func pressShortcutFromMicButton(_ shortcut: PhysicalDictationTriggerBinding) {
        guard confirmAccessibilityForMicButton(), MicButtonKeystroke.post(shortcut) else { return }
        // It may have changed something, so ⌘Z might no longer mean the dictation.
        lastDeliveredTake = nil
    }

    func undoLastDictationFromMicButton() {
        guard confirmAccessibilityForMicButton() else { return }
        // An app can advance focus without a click or a new keystroke.
        let focused = FocusedTextPasteConfirmationPolicy.boundedFocusedElement(
            systemWide: AXUIElementCreateSystemWide()
        )
        var pid: pid_t = 0
        guard let focused, AXUIElementGetPid(focused, &pid) == .success,
              let take = lastDeliveredTake,
              take.canUndo(frontmostPID: Self.frontmostPID, inputCount: Self.inputCount,
                           focusedPID: pid, focusedField: focused) else {
            overlayController?.showClipboardNotice(
                "Nothing to undo. This works right after a dictation pastes, before you type, click or send.",
                kind: .noSpeechNote
            )
            return
        }
        guard MicButtonKeystroke.postUndo() else { return }
        lastDeliveredTake?.undone = true
        overlayController?.showSuccessAndDismiss(title: "Undone", recordsDictationInsertion: false)
    }

    /// Key and mouse presses since login, the Mac's own count. A posted key
    /// counts once, like a real one.
    static var inputCount: UInt32 {
        [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].reduce(0) {
            $0 &+ CGEventSource.counterForEventType(.hidSystemState, eventType: $1)
        }
    }

    private static var frontmostPID: pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    private func confirmAccessibilityForMicButton() -> Bool {
        guard !AXIsProcessTrusted() else { return true }
        guard !isDictating else {
            // An error here would replace the running take's own controls.
            NSSound.beep()
            return false
        }
        overlayController?.showError(
            "The mic button needs Accessibility to press keys in other apps.",
            actionTitle: "Open Settings",
            actionShowsNothingNext: true
        ) {
            TranscriptedPermissionAccess.openSettings(for: .accessibility)
        }
        return false
    }
}
