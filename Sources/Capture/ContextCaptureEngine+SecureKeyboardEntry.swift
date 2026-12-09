// ContextCaptureEngine+SecureKeyboardEntry.swift
// Watches Secure Keyboard Entry while dictation or the registered meeting
// shortcut uses a non-modifier key. The tap cannot see those keyDown events,
// so this polls and also checks on app activation and flagsChanged.
// Modifier bindings stay usable: Right Option still arrives as flagsChanged.

import AppKit
import Darwin
import Foundation

extension ContextCaptureEngine {
    /// Short cooldown on rapid OS-wide modifier bursts (Shift/Cmd/Option while
    /// typing) when SKE is off and the 2.5s active poll is already running.
    /// App switches, idle-backoff wakeups, and active SKE notices bypass this.
    private static let secureKeyboardEntryFlagsCooldownNs: UInt64 = 250_000_000

    @discardableResult
    func refreshSecureKeyboardEntryBindingSnapshot(
        bindings: [PhysicalShortcutBinding]? = nil
    ) -> SecureKeyboardEntryBindingSnapshot {
        let resolvedBindings = bindings ?? PhysicalShortcutMatcher.configuredBindings()
        let dictationShortcutsEnabled = HotkeyPreferences.dictationShortcutsEnabled()
        let dictationBinding = resolvedBindings.first(where: { $0.action != .meeting })?.binding
            ?? PhysicalDictationTriggerPreferences.pushToTalkBinding()
        let snapshot = SecureKeyboardEntryBindingSnapshot(
            dictationUsesModifierKey: PhysicalDictationTriggerPreferences.isModifierKey(dictationBinding.keyCode),
            dictationShortcutsEnabled: dictationShortcutsEnabled,
            dictationKeyDisplay: PhysicalDictationTriggerPreferences.displayString(for: dictationBinding),
            meetingKeyDisplay: SecureKeyboardEntryWarningPolicy.meetingKeyDisplay(in: resolvedBindings)
        )
        secureKeyboardEntryBindingSnapshot = snapshot
        return snapshot
    }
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

        evaluateSecureKeyboardEntry()
    }

    func stopSecureKeyboardEntryWatch() {
        secureKeyboardEntryPollTask?.cancel()
        secureKeyboardEntryPollTask = nil
        secureKeyboardEntryPollCadence = nil
        removeSecureKeyboardEntryEventMonitors()
        secureKeyboardEntryFlagsCheckPending = false
        secureKeyboardEntryLastFlagsCheckUptimeNs = 0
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

        let snapshot = secureKeyboardEntryBindingSnapshot ?? refreshSecureKeyboardEntryBindingSnapshot()
        secureKeyboardEntryMonitor?.check(
            dictationUsesModifierKey: snapshot.dictationUsesModifierKey,
            dictationShortcutsEnabled: snapshot.dictationShortcutsEnabled,
            dictationKeyDisplay: snapshot.dictationKeyDisplay,
            meetingKeyDisplay: snapshot.meetingKeyDisplay,
            refreshOwner: refreshOwner
        )
        updateSecureKeyboardEntryPoll(
            dictationUsesModifierKey: snapshot.dictationUsesModifierKey,
            dictationShortcutsEnabled: snapshot.dictationShortcutsEnabled,
            meetingShortcutBlocked: snapshot.meetingShortcutBlocked,
            resetBackoff: !refreshOwner
        )
    }

    private func installSecureKeyboardEntryEventMonitorsIfNeeded() {
        if secureKeyboardEntryActivationObserver == nil {
            secureKeyboardEntryActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.evaluateSecureKeyboardEntry()
                }
            }
        }

        if secureKeyboardEntryFlagsMonitor == nil {
            secureKeyboardEntryFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] _ in
                // Global event monitors already fire on the main thread; coalesce
                // directly without a double Task hop on every OS-wide modifier key.
                MainActor.assumeIsolated {
                    self?.noteSecureKeyboardEntryFlagsChanged()
                }
            }
        }
    }

    private func removeSecureKeyboardEntryEventMonitors() {
        if let observer = secureKeyboardEntryActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            secureKeyboardEntryActivationObserver = nil
        }
        if let flagsMonitor = secureKeyboardEntryFlagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
            secureKeyboardEntryFlagsMonitor = nil
        }
    }

    private func noteSecureKeyboardEntryFlagsChanged() {
        guard SecureKeyboardEntryWarningPolicy.shouldAcceptWatchCallback(
            isWatching: secureKeyboardEntryMonitor != nil
        ) else { return }
        guard !secureKeyboardEntryFlagsCheckPending else { return }
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if secureKeyboardEntryNotice == nil,
           secureKeyboardEntryPollCadence == .active,
           secureKeyboardEntryLastFlagsCheckUptimeNs != 0,
           nowNs &- secureKeyboardEntryLastFlagsCheckUptimeNs < Self.secureKeyboardEntryFlagsCooldownNs {
            return
        }
        secureKeyboardEntryLastFlagsCheckUptimeNs = nowNs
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
            secureKeyboardEntryPollCadence = nil
            removeSecureKeyboardEntryEventMonitors()
            return
        }
        installSecureKeyboardEntryEventMonitorsIfNeeded()
        if resetBackoff,
           secureKeyboardEntryPollCadence == .idleBackoff,
           let existing = secureKeyboardEntryPollTask {
            // Wake out of 30s idle sleep immediately when the user switches
            // apps, presses a modifier, or SKE state changes. Leave an already-
            // active 2.5s poll task alone to avoid per-keystroke Task and
            // CGEventSource churn.
            existing.cancel()
            secureKeyboardEntryPollTask = nil
            secureKeyboardEntryPollCadence = nil
        }
        guard secureKeyboardEntryPollTask == nil else { return }
        secureKeyboardEntryPollCadence = .active
        secureKeyboardEntryPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // Keep 2.5s responsiveness while actively typing or while SKE is
                // engaged; back off to 30s when idle and SKE is off so an idle
                // menubar app doesn't wake @MainActor 1,440 times/hour.
                let intervalNs: UInt64
                if let self {
                    if self.secureKeyboardEntryNotice == nil,
                       let anyInput = CGEventType(rawValue: ~0),
                       CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) >= 30 {
                        self.secureKeyboardEntryPollCadence = .idleBackoff
                        intervalNs = 30_000_000_000
                    } else {
                        self.secureKeyboardEntryPollCadence = .active
                        intervalNs = SecureKeyboardEntryWarningPolicy.pollIntervalNanoseconds
                    }
                } else {
                    return
                }
                try? await Task.sleep(nanoseconds: intervalNs)
                guard !Task.isCancelled else { return }
                self?.evaluateSecureKeyboardEntry(refreshOwner: true)
            }
        }
    }
}
