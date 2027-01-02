// MicButtonController.swift
// Runs the mic-button listener while the setting is on, and tells Settings
// what it's doing.

import AppKit
import IOKit.hid

@MainActor
final class MicButtonController: ObservableObject {
    static let shared = MicButtonController()

    @Published private(set) var isEnabled = MicButtonPreferences.isEnabled()
    @Published private(set) var choice = MicButtonPreferences.choice()
    @Published private(set) var commands = MicButtonPreferences.commands()
    @Published private(set) var state = MicButtonMonitor.State.off
    /// Connected devices with a usable button. Names stay in Settings: never
    /// logged or sent.
    @Published private(set) var devices: [MicButtonDevice] = []

    /// Set by the capture engine. `onTaps` also gets what `momentOfPress` said
    /// about the first tap, given when it went down.
    var momentOfPress: ((TimeInterval) -> MicButtonRoute.Moment?)?
    var onTaps: ((MicButtonTaps, MicButtonRoute.Moment) -> Void)?

    /// The mic button can press Return after a paste.
    var canSend: Bool {
        isEnabled && MicButtonTaps.allCases.contains { commands[$0] == .send }
    }

    /// On between the hotkeys being registered and unregistered (sleep, quit).
    private var isRoutingActive = false
    private var isListening = false
    /// Cleared by any change of settings, so taps begun before it do nothing.
    private var groupStart: MicButtonRoute.Moment?
    private var refreshCount = 0
    private lazy var monitor = MicButtonMonitor(
        // The main queue, not tasks: a group's start must arrive before its end.
        onGroupStart: { time in
            DispatchQueue.main.async { MainActor.assumeIsolated { MicButtonController.shared.groupStarted(at: time) } }
        },
        onTaps: { taps, time in
            DispatchQueue.main.async { MainActor.assumeIsolated { MicButtonController.shared.tapped(taps, at: time) } }
        },
        onState: { state in
            Task { @MainActor in MicButtonController.shared.stateChanged(state) }
        }
    )

    private init() {}

    func setRoutingActive(_ active: Bool) {
        guard active != isRoutingActive else { return }
        isRoutingActive = active
        restart()
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        MicButtonPreferences.setEnabled(enabled)
        isEnabled = enabled
        if enabled {
            // Asked here, where the person just turned it on. The call can
            // wait on the privacy service, so it stays off the click.
            Task.detached(priority: .userInitiated) {
                if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
                    _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
                }
            }
            refreshDevices()
        }
        restart()
    }

    func setChoice(_ choice: MicButtonChoice) {
        guard choice != self.choice else { return }
        MicButtonPreferences.setChoice(choice)
        self.choice = choice
        restart()
    }

    func setCommand(_ command: MicButtonCommand, for taps: MicButtonTaps) {
        MicButtonPreferences.setCommand(command, for: taps)
        commands[taps] = command
        groupStart = nil
        if isListening { monitor.setMostTaps(commands.mostTaps) }
    }

    func refreshDevices() {
        refreshCount += 1
        let expected = refreshCount
        Task {
            let found = await Task.detached(priority: .userInitiated) { MicButtonHID.connectedDevices() }.value
            if expected == refreshCount, found != devices { devices = found }
        }
    }

    func openInputMonitoringSettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    private func groupStarted(at time: TimeInterval) {
        groupStart = isListening && !ShortcutRecorderActivity.isCapturingKeys ? momentOfPress?(time) : nil
    }

    private func tapped(_ taps: MicButtonTaps, at time: TimeInterval) {
        guard let began = groupStart else { return }
        groupStart = nil
        // A busy Mac can get here late, or replay presses from a while ago.
        guard isListening, !ShortcutRecorderActivity.isCapturingKeys,
              ProcessInfo.processInfo.systemUptime - time <= MicButtonTapCounter.staleAfter else { return }
        onTaps?(taps, began)
    }

    private func restart() {
        groupStart = nil
        // A harness launch must never take over the user's real device.
        guard isEnabled, isRoutingActive, !AutomatedLaunchEnvironment.isActive() else {
            if isListening { monitor.stop() }
            isListening = false
            return
        }
        isListening = true
        monitor.start(choice, mostTaps: commands.mostTaps)
    }

    private func stateChanged(_ state: MicButtonMonitor.State) {
        self.state = state
        // A device coming or going also changes what the picker can offer.
        if isEnabled { refreshDevices() }
    }
}
