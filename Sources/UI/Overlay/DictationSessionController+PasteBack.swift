// DictationSessionController+PasteBack.swift
// Paste-back: the Not pasted / clipboard-busy notices, the paste itself, and Auto Enter.

import AppKit
import ApplicationServices

extension DictationSessionController {
    /// A clipboard paste-back couldn't set aside kept it from running. Copy
    /// replaces it with the words, at the user's request, and then the usual
    /// "Not pasted" notice takes over (Paste, or ⌘V where they go).
    func showClipboardBusy(
        _ text: String,
        message: String,
        hint: String,
        wordsSaved: Bool = true,
        overlayController: FloatingOverlayController
    ) {
        overlayController.showClipboardBusyNotice(text, fallbackMessage: message, hint: hint) { [weak self, weak overlayController] in
            guard let self, let overlayController else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else {
                overlayController.showError(
                    DictationDeliveryPresentation.clipboardBusyCopyFailedMessage(wordsSaved: wordsSaved)
                )
                return
            }
            self.showNotPasted(
                text,
                message: "Your words are on the clipboard. Press ⌘V to paste them.",
                overlayController: overlayController
            )
        }
    }

    /// The "Not pasted" notice, whose Paste button pastes into whatever app
    /// is in front now (the user clicks where the words go first).
    func showNotPasted(
        _ text: String,
        message: String,
        unconfirmed: Bool = false,
        hint: String? = nil,
        overlayController: FloatingOverlayController
    ) {
        // Several unconfirmed pastes in a row that no app read, with
        // Accessibility on, point at a stale grant: say so and offer the
        // Accessibility pane. Paste-back itself is unchanged.
        let suggestsRegrant = unconfirmed && staleAccessibilityGrant.suggestsRegrant
        if suggestsRegrant {
            appState?.logger.log("DICTATION | paste keeps going unconfirmed with Accessibility on; suggesting a re-grant")
        }
        overlayController.showNotPastedNotice(
            text,
            fallbackMessage: suggestsRegrant ? StaleAccessibilityGrantCopy.fallbackMessage : message,
            unconfirmed: unconfirmed,
            hint: hint,
            openAccessibilitySettings: suggestsRegrant
                ? { TranscriptedPermissionAccess.openSettings(for: .accessibility) }
                : nil
        ) { [weak self, weak overlayController] in
            guard let self, let overlayController else { return }
            let frontmost = NSWorkspace.shared.frontmostApplication
            guard let frontmost, frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
                // A Transcripted window is in front: pasting there would go
                // nowhere, so say what to do instead of doing nothing.
                self.showNotPasted(
                    text,
                    message: message,
                    unconfirmed: unconfirmed,
                    hint: "Click where the words go, then Paste.",
                    overlayController: overlayController
                )
                return
            }
            let target = DictationPasteTarget.capture(sourceApp: frontmost)
            let outcome = self.textPaster.paste(text, target: target)
            self.recordStaleAccessibilityGrantObservation(outcome, target: target)
            guard self.overlayController === overlayController else { return }
            _ = self.showPasteAgainOutcome(outcome, text: text)
        }
    }

    /// A delivery result for words the user asked to paste again (the
    /// saved-at-cap Paste, Paste Anyway): the same notices as a finished
    /// take's, so words that didn't land keep their Paste or Copy.
    func presentDelivery(_ presentation: DictationDeliveryPresentation, of text: String) {
        presentDelivery(presentation, of: text, wordsSaved: true)
    }

    func presentDelivery(_ presentation: DictationDeliveryPresentation, of text: String, wordsSaved: Bool) {
        guard let overlayController else { return }
        DictationQueuedStartPolicy.presentDelivery(
            presentation,
            DictationQueuedStartPolicy.DeliveryOverlaySteps(
                showSuccess: { overlayController.showSuccessAndDismiss(title: $0) },
                showClipboardNotice: { overlayController.showClipboardNotice($0, kind: $1) },
                showNotPasted: { message, unconfirmed in
                    self.showNotPasted(text, message: message, unconfirmed: unconfirmed, overlayController: overlayController)
                },
                showClipboardBusy: {
                    self.showClipboardBusy(text, message: $0, hint: $1, wordsSaved: wordsSaved, overlayController: overlayController)
                },
                showError: { overlayController.showError($0) }
            )
        )
    }

    /// Paste again from the island's recent take: its result shows in the
    /// island like any take's, in the same not-pasted notice with the same
    /// Paste. The paste itself already ran; this only shows how it went.
    /// False when a take is under way, so the caller shows it elsewhere.
    func showPasteAgainOutcome(_ outcome: TextPasteOutcome, text: String) -> Bool {
        guard !isDictating, let overlayController, overlayController.island != nil,
              !overlayController.state.isActiveDictationState else { return false }
        switch outcome {
        case .pasted, .likelyPasted:
            overlayController.showSuccessAndDismiss(title: "Pasted")
        case .copied(let message, reason: let reason):
            showNotPasted(text, message: message, unconfirmed: reason == .pasteNotConfirmed, overlayController: overlayController)
        case .failed(let message, reason: _):
            if case .clipboardBusy(let cause) = outcome.notPastedOffer {
                showClipboardBusy(text, message: message, hint: cause.notPastedHint, overlayController: overlayController)
            } else {
                overlayController.showError(message)
            }
        }
        return true
    }

    /// Electron apps hide their text fields from Accessibility until asked,
    /// and Auto Enter needs a paste proven there. Asked at the start of the
    /// take only, so the tree is built before paste-back reads the focus.
    /// Once per process, and only for apps on the Auto Enter allow-list unless
    /// the mic button can send.
    func primeAutoEnterTargetAccessibility() {
        // The mic button's send works in any app, so it needs the proof there too.
        let micButtonSends = MicButtonController.shared.canSend
        var allowedBundleIDs = DictationAutoSendPreferences.allowedBundleIDs()
        if micButtonSends, let bundleID = sessionPasteTarget?.bundleIdentifier { allowedBundleIDs.insert(bundleID) }
        accessibilityPrimer.prime(
            sessionPasteTarget,
            autoEnterEnabled: micButtonSends || DictationAutoSendPreferences.isEnabled(),
            allowedBundleIDs: allowedBundleIDs
        )
    }

    func pasteWithClipboardRestore(
        _ text: String,
        followCurrentFocus: Bool = true
    ) -> TextPasteOutcome {
        // The explicit Paste and Paste Anyway actions follow the user's click.
        if followCurrentFocus { pinPasteDestination(NSWorkspace.shared.frontmostApplication) }
        return pasteIntoSessionTarget(text)
    }

    func pasteIntoSessionTarget(
        _ text: String,
        initialField: AXUIElement? = nil,
        onConfirmedField: (@MainActor (AXUIElement) -> Void)? = nil
    ) -> TextPasteOutcome {
        autoSendRequestDecision = DictationAutoSendPolicy.requestDecision(
            isEnabled: DictationAutoSendPreferences.isEnabled(),
            key: DictationAutoSendPreferences.sendKey(),
            text: text,
            duration: CFAbsoluteTimeGetCurrent() - sessionStartTime,
            sourceBundleID: sessionPasteTarget?.bundleIdentifier,
            allowedBundleIDs: DictationAutoSendPreferences.allowedBundleIDs()
        )
        let sessionID = currentDictationSessionID
        applyMicButtonSendRequest(sessionID: sessionID)
        let trigger = currentDictationTrigger
        inputCountAtPaste = Self.inputCount
        let outcome = textPaster.paste(
            text,
            target: sessionPasteTarget,
            requireTarget: true,
            initialField: initialField,
            activationWait: 0,
            endWaitOnLikelyPaste: autoSendRequestDecision.pasteMayEndWaitOnLikelyPaste,
            onLateConfirmation: { diagnostic in
                Self.recordLateConfirmation(diagnostic, sessionID: sessionID, trigger: trigger)
            },
            onConfirmedField: onConfirmedField,
            onDispatched: { [weak self] in
                self?.pasteAwaitingConfirmationSessionID = sessionID
                // Our own ⌘V counts as a key press.
                self?.inputCountAtPaste &+= 1
            }
        )
        pasteAwaitingConfirmationSessionID = nil
        recordPasteAttemptOutcome(outcome, attempt: "initial")
        recordStaleAccessibilityGrantObservation(outcome, target: sessionPasteTarget)
        return outcome
    }

    /// Feeds one paste result to the stale-grant streak. The target's bundle
    /// id stays in memory for this launch and is never logged or sent.
    private func recordStaleAccessibilityGrantObservation(
        _ outcome: TextPasteOutcome,
        target: DictationPasteTarget?
    ) {
        let diagnostic = textPaster.lastConfirmationDiagnostic?.context
        staleAccessibilityGrant.record(StaleAccessibilityGrantTracker.observation(
            outcome: outcome,
            pasteEvidence: diagnostic?["paste_evidence"],
            clipboardReadAfterDispatch: diagnostic?["clipboard_read_after_dispatch"],
            targetID: target?.bundleIdentifier
        ))
    }

    /// The paste already ended its wait as a likely paste (and reported
    /// `target_confirmation_mode=clipboard_read`), then the target confirmed
    /// over Accessibility before the full wait would have ended. This can come
    /// after the next take started, so it carries the take's own session id.
    private static func recordLateConfirmation(
        _ diagnostic: ClipboardPasteConfirmationDiagnostic,
        sessionID: UUID,
        trigger: DictationTrigger
    ) {
        EventReporter.shared.capture(
            level: .info,
            engine: "overlay",
            event: diagnostic.event,
            message: "Paste confirmed from privacy-safe target signals after the wait ended on a likely paste",
            context: diagnostic.context.merging(["attempt": "initial"]) { current, _ in current }
        )
        AnalyticsReporter.track(
            "dictation_paste_late_confirmed",
            properties: [
                "session_id": sessionID.uuidString,
                "correlation_id": sessionID.uuidString,
                "trigger": trigger.rawValue,
                "target_confirmation_mode": DictationTargetConfirmationMode
                    .accessibilityMode(diagnostic.context["confirmation_mode"]).rawValue,
            ]
        )
    }

    private func recordPasteAttemptOutcome(
        _ outcome: TextPasteOutcome,
        attempt: String
    ) {
        if let diagnostic = textPaster.lastConfirmationDiagnostic {
            var context = diagnostic.context
            context["attempt"] = attempt
            EventReporter.shared.capture(
                level: diagnostic.event == "dictation_paste_confirmed" ? .info : outcome.diagnosticLevel,
                engine: "overlay",
                event: diagnostic.event,
                message: diagnostic.event == "dictation_paste_confirmed"
                    ? "Paste delivery confirmed from privacy-safe target signals"
                    : outcome == .likelyPasted
                        ? "Paste most likely delivered: the target read the clipboard right after Cmd+V"
                        : "Paste delivery could not be confirmed from privacy-safe target signals",
                context: context
            )
        }

        let context = ["attempt": attempt]
        if outcome == .likelyPasted {
            appState?.logger.log("DICTATION | target read the clipboard right after paste; treating as pasted and restoring the clipboard")
        }
        switch outcome.copyReason {
        case .accessibilityMissing:
            appState?.logger.log("DICTATION | Accessibility missing, copying text instead")
        case .pasteEventCreationFailed:
            EventReporter.shared.capture(level: .error, engine: "overlay", event: "cgevent_create_failed",
                message: "CGEvent creation returned nil — paste will not work", context: context)
            appState?.logger.log("DICTATION | CGEvent paste failed, keeping text on clipboard")
        case .focusChanged:
            EventReporter.shared.capture(level: .warning, engine: "overlay", event: "dictation_paste_target_changed",
                message: "Focus changed before dictation paste", context: context)
            appState?.logger.log("DICTATION | focus changed, copying text instead")
        case .pasteNotConfirmed:
            EventReporter.shared.capture(level: .warning, engine: "overlay", event: "dictation_paste_not_confirmed",
                message: "Paste-back was dispatched but the target did not confirm reading the borrowed clipboard", context: context)
            appState?.logger.log("DICTATION | paste not confirmed, keeping text on clipboard")
        case nil:
            break
        }
    }

    /// Capture the PID synchronously. Never wait for LaunchServices before
    /// starting the microphone or delivering the text. Until metadata arrives,
    /// that PID can receive a paste but is ineligible for Auto Enter.
    func setPasteDestination(_ app: NSRunningApplication?, target: DictationPasteTarget?, prime: Bool) {
        sessionSourceApp = app
        sessionSourceAppName = nil
        sessionPasteTarget = target
        guard let app, let pid = target?.processIdentifier else { return }
        let sessionID = currentDictationSessionID
        Task { @MainActor [weak self] in
            let bundleID = await RunningApplicationsReader.bundleIdentifier(of: app)
            guard let self, self.currentDictationSessionID == sessionID,
                  self.sessionPasteTarget?.processIdentifier == pid else { return }
            self.sessionPasteTarget = DictationPasteTarget(processIdentifier: pid, bundleIdentifier: bundleID)
            // Never start building an AX tree once Stop has been admitted.
            if prime, self.isDictating, self.stopFinalizationGate.admittedSessionID != sessionID {
                self.primeAutoEnterTargetAccessibility()
            }
            let name = await RunningApplicationsReader.localizedName(forProcessID: pid)
            guard self.currentDictationSessionID == sessionID,
                  self.sessionPasteTarget?.processIdentifier == pid else { return }
            self.sessionSourceAppName = name
        }
    }

    func pinPasteDestination(_ frontmostApp: NSRunningApplication?) {
        let previousTarget = sessionPasteTarget
        let resolvedTarget = DictationPasteTarget.atStop(
            frontmostPID: frontmostApp?.processIdentifier,
            ownPID: ProcessInfo.processInfo.processIdentifier,
            previous: previousTarget
        )
        if resolvedTarget != previousTarget {
            setPasteDestination(frontmostApp, target: resolvedTarget, prime: false)
            appState?.logger.log("DICTATION | paste target updated to current focus")
            EventReporter.shared.capture(
                level: .info,
                engine: "overlay",
                event: "dictation_paste_target_updated",
                message: "Paste target followed current focus",
                context: ["target_changed": "true"]
            )
        }
    }

    func performAutoEnterIfNeeded(
        pasteOutcome: TextPasteOutcome,
        confirmedField: AXUIElement?,
        sessionID: UUID
    ) async -> DictationAutoSendOutcome {
        // The button can also ask while the paste is being confirmed.
        applyMicButtonSendRequest(sessionID: sessionID)
        guard autoSendRequestDecision.expected, !micButtonWantsUndo(sessionID: sessionID),
              pasteOutcome.allowsAutoSend else {
            return .disabled
        }

        try? await Task.sleep(nanoseconds: TranscriptedConstants.dictationAutoEnterDelay)
        guard DictationSessionCompletionPolicy.canPublish(
            sessionID: sessionID, currentSessionID: currentDictationSessionID,
            isDictating: isDictating, cancelled: Task.isCancelled
        ) else { return .disabled }
        await textPaster.waitForClipboardReadyForAutoEnter()
        guard DictationSessionCompletionPolicy.canPublish(
            sessionID: sessionID, currentSessionID: currentDictationSessionID,
            isDictating: isDictating, cancelled: Task.isCancelled
        ) else { return .disabled }
        // Esc during paste confirmation kept the take but never sends it.
        guard DictationEscapeCancelPolicy.allowsAutoEnter(
            sessionID: sessionID, escKeptSessionID: escKeptSessionID
        ), !micButtonWantsUndo(sessionID: sessionID) else { return .disabled }
        applyMicButtonSendRequest(sessionID: sessionID)
        return autoSender.send(
            autoSendRequestDecision.key, target: sessionPasteTarget, confirmedField: confirmedField,
            fromMicButton: autoSendRequestDecision.fromMicButton
        )
    }
}
