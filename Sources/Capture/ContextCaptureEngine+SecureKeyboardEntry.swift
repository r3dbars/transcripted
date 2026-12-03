// ContextCaptureEngine+SecureKeyboardEntry.swift
// Watches Secure Keyboard Entry while dictation or the registered meeting
// shortcut uses a non-modifier key. The tap cannot see those keyDown events,
// so this polls and also checks on app activation and flagsChanged.
// Modifier bindings stay usable: Right Option still arrives as flagsChanged.

import AppKit
import Foundation

extension ContextCaptureEngine {
    func startSecureKeyboardEntryWatch() {
        stopSecureKeyboardEntryWatch()
        guard !AutomatedLaunchEnvironment.isActive() else { return }

        let monitor = SecureKeyboardEntryMonitor(
            source: LiveSecureEventInputSource(),
            namer: LiveSecureEventInputProcessNamer(),
            asyncNameResolver: { pid in
                await LiveSecureEventInputProcessNamer.resolveDisplayNameOffMain(forProcessID: pid)
            }
        )
        monitor.onNoticeChange = { [weak self, weak monitor] text in
            guard let self, let monitor, self.secureKeyboardEntryMonitor === monitor else { return }
            self.secureKeyboardEntryNotice = text
        }
        monitor.onLog = { [weak self, weak monitor] event in
            guard let self, let monitor, self.secureKeyboardEntryMonitor === monitor else { return }
            EventReporter.shared.capture(
                level: event.isEnabled ? .warning : .info,
                engine: "capture",
                event: "secure_input_state_changed",
                message: event.isEnabled ? "Secure Keyboard Entry on" : "Secure Keyboard Entry off",
                context: [
                    "enabled": event.isEnabled ? "on" : "off",
                    "pid": event.ownerProcessID.map(String.init) ?? "none",
                    "owner": event.ownerDisplayName ?? "unknown",
                ]
            )
        }
        secureKeyboardEntryMonitor = monitor

        secureKeyboardEntryActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateSecureKeyboardEntry()
            }
        }

        secureKeyboardEntryFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] _ in
            // Global event monitors already fire on the main thread; coalesce
            // directly without a double Task hop on every OS-wide modifier key.
            MainActor.assumeIsolated {
                self?.noteSecureKeyboardEntryFlagsChanged()
            }
        }

        evaluateSecureKeyboardEntry()
    }

    func stopSecureKeyboardEntryWatch() {
        secureKeyboardEntryPollTask?.cancel()
        secureKeyboardEntryPollTask = nil
        if let observer = secureKeyboardEntryActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            secureKeyboardEntryActivationObserver = nil
        }
        if let flagsMonitor = secureKeyboardEntryFlagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
            secureKeyboardEntryFlagsMonitor = nil
        }
        secureKeyboardEntryFlagsCheckPending = false
        secureKeyboardEntryMonitor?.reset()
        secureKeyboardEntryMonitor = nil
        if secureKeyboardEntryNotice != nil {
            secureKeyboardEntryNotice = nil
        }
    }

    func evaluateSecureKeyboardEntry(refreshOwner: Bool = false) {
        // A flagsChanged or app-activation hop can already be queued when
        // stopSecureKeyboardEntryWatch runs. Those must not revive the poll.
        guard SecureKeyboardEntryWarningPolicy.shouldAcceptWatchCallback(
            isWatching: secureKeyboardEntryMonitor != nil
        ) else { return }

        let binding = PhysicalDictationTriggerPreferences.pushToTalkBinding()
        let usesModifier = PhysicalDictationTriggerPreferences.isModifierKey(binding.keyCode)
        let shortcutsEnabled = HotkeyPreferences.dictationShortcutsEnabled()
        let meetingDisplay = SecureKeyboardEntryWarningPolicy.meetingKeyDisplay(
            in: PhysicalShortcutMatcher.configuredBindings()
        )
        secureKeyboardEntryMonitor?.check(
            dictationUsesModifierKey: usesModifier,
            dictationShortcutsEnabled: shortcutsEnabled,
            dictationKeyDisplay: PhysicalDictationTriggerPreferences.displayString(for: binding),
            meetingKeyDisplay: meetingDisplay,
            refreshOwner: refreshOwner
        )
        updateSecureKeyboardEntryPoll(
            dictationUsesModifierKey: usesModifier,
            dictationShortcutsEnabled: shortcutsEnabled,
            meetingShortcutBlocked: meetingDisplay != nil,
            resetBackoff: !refreshOwner
        )
    }

    private func noteSecureKeyboardEntryFlagsChanged() {
        guard SecureKeyboardEntryWarningPolicy.shouldAcceptWatchCallback(
            isWatching: secureKeyboardEntryMonitor != nil
        ) else { return }
        guard !secureKeyboardEntryFlagsCheckPending else { return }
        secureKeyboardEntryFlagsCheckPending = true
        Task { @MainActor [weak self] in
            self?.secureKeyboardEntryFlagsCheckPending = false
            self?.evaluateSecureKeyboardEntry()
        }
    }

    private func updateSecureKeyboardEntryPoll(
        dictationUsesModifierKey: Bool,
        dictationShortcutsEnabled: Bool,
        meetingShortcutBlocked: Bool,
        resetBackoff: Bool = false
    ) {
        let shouldPoll = SecureKeyboardEntryWarningPolicy.shouldStartPoll(
            isWatching: secureKeyboardEntryMonitor != nil,
            dictationUsesModifierKey: dictationUsesModifierKey,
            dictationShortcutsEnabled: dictationShortcutsEnabled,
            meetingShortcutBlocked: meetingShortcutBlocked
        )
        if !shouldPoll {
            secureKeyboardEntryPollTask?.cancel()
            secureKeyboardEntryPollTask = nil
            return
        }
        if resetBackoff, let existing = secureKeyboardEntryPollTask {
            // Wake out of any 30s idle sleep immediately when the user switches
            // apps, presses a modifier, or SKE state changes.
            existing.cancel()
            secureKeyboardEntryPollTask = nil
        }
        guard secureKeyboardEntryPollTask == nil else { return }
        secureKeyboardEntryPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // Keep 2.5s responsiveness while actively typing or while SKE is
                // engaged; back off to 30s when idle and SKE is off so an idle
                // menubar app doesn't wake @MainActor 1,440 times/hour.
                let intervalNs: UInt64
                if let self,
                   self.secureKeyboardEntryNotice == nil,
                   let anyInput = CGEventType(rawValue: ~0),
                   CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) >= 30 {
                    intervalNs = 30_000_000_000
                } else {
                    intervalNs = SecureKeyboardEntryWarningPolicy.pollIntervalNanoseconds
                }
                try? await Task.sleep(nanoseconds: intervalNs)
                guard !Task.isCancelled else { return }
                self?.evaluateSecureKeyboardEntry(refreshOwner: true)
            }
        }
    }
}
