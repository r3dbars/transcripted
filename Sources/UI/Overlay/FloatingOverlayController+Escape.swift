// FloatingOverlayController+Escape.swift
// Esc during a dictation: cancels a short take, asks before discarding a
// long one, and closes a message. Split out of FloatingOverlayController.swift
// to keep that file inside its size limit.

import AppKit

extension FloatingOverlayController {
    // MARK: - Escape Monitors

    /// Watches Esc in every app. The global monitor never sees keys sent to
    /// Transcripted's own windows (its search or Feedback field), so a local
    /// one covers those and passes the key on unchanged.
    func installEscapeMonitor() {
        guard escapeMonitor == nil else { return }
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Key repeat from a held Esc must not count as the confirming press.
            guard event.keyCode == 53, !event.isARepeat else { return }
            Task { @MainActor [weak self] in self?.handleEscapeKey() }
        }
        localEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, !event.isARepeat {
                Task { @MainActor [weak self] in self?.handleEscapeKey() }
            }
            return event
        }
    }

    private func handleEscapeKey() {
        guard state == .starting || state == .loading || state == .listening || state == .drafting else { return }
        if state == .drafting, !errorMessage.isEmpty {
            dismissError()
            return
        }
        handleEscapeDuringSession()
    }

    private static func escapeClockNow() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    func updateEscapeCancelTracking() {
        switch state {
        case .listening:
            if listeningStartedAt == nil {
                listeningStartedAt = Self.escapeClockNow()
            }
        case .idle, .starting, .success:
            listeningStartedAt = nil
            clearEscapeConfirmation()
        case .loading, .drafting:
            // Stopping is an explicit "keep": a prompt from before the stop
            // must not let the next Esc throw the take away while it
            // transcribes. A new Esc here asks again.
            clearEscapeConfirmation()
        }
    }

    /// A retained recording being readmitted for another transcription pass.
    /// It already holds real audio, so Esc must ask before discarding it even
    /// though the overlay only just returned to listening.
    func markRetainedRecordingForEscape() {
        listeningStartedAt = Self.escapeClockNow() - DictationEscapeCancelPolicy.instantCancelLimitSeconds
    }

    private func handleEscapeDuringSession() {
        onEscapeKeyDuringSession?()
        let now = Self.escapeClockNow()
        let decision = DictationEscapeCancelPolicy.decision(
            capturedSeconds: listeningStartedAt.map { now - $0 },
            secondsSinceFirstPress: escapeFirstPressAt.map { now - $0 }
        )
        switch decision {
        case .cancel:
            clearEscapeConfirmation()
            onEscapeDuringSession?()
        case .askToConfirm:
            escapeFirstPressAt = now
            listeningNotice = DictationEscapeCancelPolicy.confirmNotice
            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: DictationEscapeCancelPolicy.confirmNotice,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
            escapeConfirmResetTask?.cancel()
            escapeConfirmResetTask = Task { @MainActor [weak self] in
                try? await Task.sleep(
                    nanoseconds: UInt64(DictationEscapeCancelPolicy.confirmWindowSeconds * 1_000_000_000)
                )
                guard !Task.isCancelled, let self else { return }
                self.clearEscapeConfirmation()
            }
        }
    }

    func clearEscapeConfirmation() {
        escapeFirstPressAt = nil
        escapeConfirmResetTask?.cancel()
        escapeConfirmResetTask = nil
        if listeningNotice == DictationEscapeCancelPolicy.confirmNotice {
            listeningNotice = ""
        }
    }

    func removeEscapeMonitor() {
        if let monitor = escapeMonitor {
            NSEvent.removeMonitor(monitor)
            escapeMonitor = nil
        }
        if let monitor = localEscapeMonitor {
            NSEvent.removeMonitor(monitor)
            localEscapeMonitor = nil
        }
    }
}
