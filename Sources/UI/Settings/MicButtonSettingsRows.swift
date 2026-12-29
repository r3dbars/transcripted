// MicButtonSettingsRows.swift
// Settings › Advanced › Dictation behavior: the wireless mic button switch,
// which device it listens to, and what each number of taps does.

import SwiftUI
import UniformTypeIdentifiers

struct MicButtonSettingsRows: View {
    @ObservedObject var recorder: ShortcutRecorderModel
    let onTrackAction: (String) -> Void
    @ObservedObject private var controller = MicButtonController.shared

    private static let title = "Wireless mic button"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            toggleRow
            if controller.isEnabled {
                devicePickerRow
                ForEach(MicButtonTaps.allCases, id: \.self, content: commandRow)
            }
        }
        .onDisappear(perform: stopRecording)
    }

    private var toggleRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                GeneralTitleLabel(title: Self.title, info: GeneralInfo(
                    title: Self.title,
                    message: "Control dictation with the linking button on a DJI mic. It works through the mic's USB receiver, or with a DJI Mic 2 paired over Bluetooth. Volume and play buttons on other USB headsets and remotes work too. While this is on, that device's buttons stop changing the Mac's volume. With nothing set for more taps, a tap acts right away."
                ))
                Text(MicButtonSettingsCopy.status(isEnabled: controller.isEnabled, state: controller.state))
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                if controller.isEnabled, controller.state == .needsAccess {
                    Button("Open Input Monitoring") {
                        onTrackAction("open_input_monitoring_settings")
                        controller.openInputMonitoringSettings()
                    }
                    .buttonStyle(.transcriptedQuiet)
                    .controlSize(.small)
                }
            }

            Spacer(minLength: 10)

            Toggle(Self.title, isOn: Binding(
                get: { controller.isEnabled },
                set: {
                    onTrackAction($0 ? "enable_mic_button" : "disable_mic_button")
                    if !$0 { stopRecording() }
                    controller.setEnabled($0)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.regular)
            .accessibilityLabel(Text(Self.title))
            .accessibilityValue(Text(controller.isEnabled ? "On" : "Off"))
            .accessibilityIdentifier("transcripted.settings.advanced.mic-button")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) { SettingsRowHairline() }
    }

    private var devicePickerRow: some View {
        SettingsControlRow(
            title: "Button on",
            automationIdentifier: "transcripted.settings.advanced.mic-button-device"
        ) {
            Picker("Button on", selection: Binding(
                get: { controller.choice },
                set: {
                    onTrackAction("change_mic_button_device")
                    controller.setChoice($0)
                }
            )) {
                Text("Any DJI mic").tag(MicButtonChoice.automatic)
                ForEach(controller.devices, id: \.self) { device in
                    Text(device.name).tag(device.choice)
                }
                if controller.choice != .automatic, !controller.devices.contains(where: { $0.choice == controller.choice }) {
                    Text("Saved device (not connected)").tag(controller.choice)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
        }
        .task {
            // The listener only hears about the device it's on, so look for
            // others while this row is on screen.
            while !Task.isCancelled {
                controller.refreshDevices()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    // MARK: - What each number of taps does

    /// Picking this asks for an app; it's never saved.
    private static let chooseApp = MicButtonCommand.openApp(bundleID: "", name: "")

    private func commandRow(_ taps: MicButtonTaps) -> some View {
        let command = controller.commands[taps]
        let target = ShortcutRecordingTarget.micButton(taps)
        return VStack(alignment: .trailing, spacing: 0) {
            SettingsControlRow(
                title: MicButtonSettingsCopy.title(taps),
                automationIdentifier: "transcripted.settings.advanced.mic-button-\(taps.rawValue)",
                showsDivider: false
            ) {
                if command.isShortcut || recorder.recordingTarget == target {
                    ShortcutRecordButton(
                        target: target,
                        automationIdentifier: "transcripted.settings.advanced.mic-button-\(taps.rawValue)-shortcut",
                        recorder: recorder
                    )
                }
                commandPicker(taps, command: command)
            }
            if let hint = recorder.hint(for: target) ?? MicButtonSettingsCopy.hint(command) {
                Text(hint)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }
        }
        .overlay(alignment: .bottom) { SettingsRowHairline() }
    }

    private func commandPicker(_ taps: MicButtonTaps, command: MicButtonCommand) -> some View {
        Picker(MicButtonSettingsCopy.title(taps), selection: Binding(
            get: { command },
            set: { choose($0, for: taps) }
        )) {
            Text("Start or stop dictation").tag(MicButtonCommand.dictation)
            Text("Send (press Return)").tag(MicButtonCommand.send)
            Text("Undo last dictation").tag(MicButtonCommand.undo)
            Divider()
            Text("Start Skydive").tag(MicButtonCommand.skydive)
            if case .shortcut = command {
                Text("Press a shortcut").tag(command)
            } else {
                Text("Press a shortcut…").tag(MicButtonCommand.shortcut(MicButtonCommand.skydiveShortcut))
            }
            if case let .openApp(_, name) = command {
                Text("Open \(name)").tag(command)
            }
            Text("Open an app…").tag(Self.chooseApp)
            Divider()
            Text("Nothing").tag(MicButtonCommand.nothing)
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
    }

    private func choose(_ command: MicButtonCommand, for taps: MicButtonTaps) {
        stopRecording()
        guard command != Self.chooseApp else {
            chooseApp(for: taps)
            return
        }
        onTrackAction("change_mic_button_command")
        if command.isShortcut {
            // Saved once keys are pressed; Esc keeps what was there.
            recorder.toggleRecording(.micButton(taps))
        } else {
            controller.setCommand(command, for: taps)
        }
    }

    private func chooseApp(for taps: MicButtonTaps) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Choose"
        let previous = controller.commands[taps]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        onTrackAction("change_mic_button_command")
        Task {
            // Reads the app from disk, which can be a slow or network one.
            let bundleID = await Task.detached { Bundle(url: url)?.bundleIdentifier }.value
            guard let bundleID, controller.commands[taps] == previous else { return }
            let name = url.deletingPathExtension().lastPathComponent
            controller.setCommand(.openApp(bundleID: bundleID, name: name), for: taps)
        }
    }

    /// Only this section's own recording: the page shares one recorder.
    private func stopRecording() {
        if case .micButton = recorder.recordingTarget { recorder.stopRecording() }
    }
}

enum MicButtonSettingsCopy {
    static func title(_ taps: MicButtonTaps) -> String {
        switch taps {
        case .single: return "Tap"
        case .double: return "Double-tap"
        case .triple: return "Triple-tap"
        case .quadruple: return "Four taps"
        }
    }

    static func status(isEnabled: Bool, state: MicButtonMonitor.State) -> String {
        guard isEnabled else { return "Start dictation from your mic. Off." }
        switch state {
        case .off, .waiting:
            return "Not connected. Plug in the mic's receiver, or connect a DJI Mic 2 over Bluetooth."
        case .live:
            return "Connected."
        case .needsAccess:
            return "Allow Transcripted in Input Monitoring. If it stays like this, quit and reopen Transcripted."
        case .busy:
            return "Another app is using this button. Quit that app and it connects by itself."
        }
    }

    static func hint(_ command: MicButtonCommand) -> String? {
        switch command {
        case .skydive:
            return "Presses ⌃Space, Skydive's usual shortcut in the ChatGPT app. If yours is different, pick Press a shortcut."
        case .shortcut:
            return "Record it here before you set it in the other app, or that app may grab the keys first."
        default:
            return nil
        }
    }
}
