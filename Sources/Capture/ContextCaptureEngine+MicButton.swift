// ContextCaptureEngine+MicButton.swift
// Runs what the user picked for each number of taps on a wireless mic's button.

import AppKit

extension ContextCaptureEngine {
    func startMicButton() {
        let controller = MicButtonController.shared
        controller.momentOfPress = { [weak self] time in
            // A busy Mac gets here late. If a take ended in between, the press
            // was for that one, and it's gone.
            guard let session = self?.sessionController, session.lastTakeEndedAt < time else { return nil }
            return session.micButtonMoment
        }
        controller.onTaps = { [weak self] taps, began in self?.handleMicButton(taps, began: began) }
        controller.setRoutingActive(true)
    }

    private func handleMicButton(_ taps: MicButtonTaps, began: MicButtonRoute.Moment) {
        // A tap can land after the hotkeys went down for sleep or quit.
        guard isHotkeyRoutingActive, let session = sessionController else { return }
        let now = session.micButtonMoment
        guard let action = MicButtonRoute.action(
            MicButtonController.shared.commands[taps], began: began, now: now
        ) else { return }
        DiagnosticsTrail.record(
            logger: session.appState?.logger,
            engine: "capture",
            event: "mic_button_tapped",
            message: "Mic button tapped",
            context: ["taps": "\(taps.rawValue)", "phase": now.phase.rawValue, "action": action.logName]
        )
        switch action {
        case let .dictation(action): runDictationAction(action, session: session)
        case let .pressShortcut(shortcut): session.pressShortcutFromMicButton(shortcut)
        case let .openApp(bundleID): Self.openApp(bundleID)
        }
    }

    /// Finding an app asks LaunchServices, which can be slow, so off main.
    private static func openApp(_ bundleID: String) {
        Task.detached(priority: .userInitiated) {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func runDictationAction(_ action: MicButtonRoute.DictationAction, session: DictationSessionController) {
        switch action {
        case .toggleDictation:
            // The hands-free key's own path, so a tap during the first model
            // load or behind a finishing take acts just like that key.
            routeHandsFreeToggle(sourceApp: NSWorkspace.shared.frontmostApplication)
        case .stopThenSend:
            session.requestMicButtonFollowUp(.send)
            routeHandsFreeToggle(sourceApp: NSWorkspace.shared.frontmostApplication)
        case .sendWhenPasted:
            session.requestMicButtonFollowUp(.send)
        case .sendThisTake:
            session.sendDeliveredTakeFromMicButton()
        case .undoWhenPasted:
            session.requestMicButtonFollowUp(.undo)
        case .send:
            session.pressSendFromMicButton()
        case .discardTake:
            session.overlayController?.handleEscapeKey()
        case .undoThisTake:
            session.undoThisTakeFromMicButton()
        case .undoLastDictation:
            session.undoLastDictationFromMicButton()
        }
    }
}
