// ShortcutSettingsRows.swift
// General page shortcut rows: the one dictation key, its behavior, and the
// meeting shortcut. Each key row records a new
// shortcut in place (press the key you want) and has its own reset.

import AppKit
import Carbon
import SwiftUI

/// Which shortcut a key row records.
enum ShortcutRecordingTarget: Hashable {
    case dictation
    case meeting
    /// A shortcut the mic button presses in other apps. Transcripted never
    /// listens for it, so any keys will do.
    case micButton(MicButtonTaps)

    /// The ones Transcripted listens for, which can't share keys.
    static let live: [ShortcutRecordingTarget] = [.dictation, .meeting]

    var name: String {
        switch self {
        case .dictation: return "Dictation key"
        case .meeting: return "Meetings"
        case .micButton: return "Mic button"
        }
    }

    /// The row's title in Settings. `name` stays the word clash hints use.
    var rowTitle: String {
        switch self {
        case .dictation: return "Dictation key"
        case .meeting: return "Meetings key"
        case let .micButton(taps): return MicButtonSettingsCopy.title(taps)
        }
    }

    @MainActor var binding: PhysicalDictationTriggerBinding {
        switch self {
        case .dictation: return PhysicalDictationTriggerPreferences.pushToTalkBinding()
        case .meeting: return PhysicalDictationTriggerPreferences.meetingBinding()
        case let .micButton(taps):
            if case let .shortcut(binding) = MicButtonController.shared.commands[taps] { return binding }
            return defaultBinding
        }
    }

    var defaultBinding: PhysicalDictationTriggerBinding {
        switch self {
        case .dictation: return PhysicalDictationTriggerPreferences.defaultPushToTalkBinding
        case .meeting: return PhysicalDictationTriggerPreferences.defaultMeetingBinding
        case .micButton: return MicButtonCommand.skydiveShortcut
        }
    }

    @MainActor func save(_ binding: PhysicalDictationTriggerBinding) {
        switch self {
        case .dictation:
            // A key the user picked replaces the "moved to Right Option" note.
            if binding != defaultBinding { DictationShortcutUpgrade.dismissMovedToRightOptionNotice() }
            PhysicalDictationTriggerPreferences.savePushToTalk(binding)
        case .meeting: PhysicalDictationTriggerPreferences.saveMeeting(binding)
        case let .micButton(taps): MicButtonController.shared.setCommand(.shortcut(binding), for: taps)
        }
    }
}

/// Records one shortcut at a time from the Settings window's own key
/// events. A modifier-only key (Fn, Right Option) saves on release, so a
/// chord that starts with it can still be recorded.
@MainActor
final class ShortcutRecorderModel: ObservableObject {
    @Published private(set) var recordingTarget: ShortcutRecordingTarget?
    /// Why the last chord was refused (`rejectionReason` or a duplicate).
    /// Shown under the row until an acceptable chord or Esc.
    @Published private(set) var rejectionHint: String?
    /// Bumped after a save so rows re-read the stored bindings.
    @Published private(set) var revision = 0

    private var keyMonitor: Any?
    private var flagsMonitor: Any?
    private var windowCloseObserver: NSObjectProtocol?
    private var windowKeyObservers: [NSObjectProtocol] = []
    private var pendingModifier: PhysicalDictationTriggerBinding?
    private var pendingModifierKeyCode: UInt32?

    func displayText(for target: ShortcutRecordingTarget) -> String {
        recordingTarget == target
            ? "Press keys…"
            : PhysicalDictationTriggerPreferences.displayString(for: target.binding)
    }

    func isDefault(_ target: ShortcutRecordingTarget) -> Bool {
        target.binding == target.defaultBinding
    }

    func hint(for target: ShortcutRecordingTarget) -> String? {
        PhysicalDictationTriggerPreferences.shortcutRowHint(
            isRecording: recordingTarget == target,
            rejectionHint: recordingTarget == target ? rejectionHint : nil,
            storedClashReason: target == .meeting
                ? PhysicalDictationTriggerPreferences.storedClashReason(
                    dictation: ShortcutRecordingTarget.dictation.binding,
                    meeting: ShortcutRecordingTarget.meeting.binding
                )
                : nil
        )
    }

    func toggleRecording(_ target: ShortcutRecordingTarget) {
        if recordingTarget == target {
            stopRecording()
        } else {
            startRecording(target)
        }
    }

    /// Resets one row. If its default is now taken by another shortcut, the
    /// row opens for recording with the reason instead of saving a duplicate.
    func reset(_ target: ShortcutRecordingTarget) {
        stopRecording()
        if let reason = duplicateReason(for: target.defaultBinding, target: target) {
            NSSound.beep()
            startRecording(target)
            rejectionHint = reason
            return
        }
        target.save(target.defaultBinding)
        revision &+= 1
    }

    func stopRecording() {
        if let windowCloseObserver { NotificationCenter.default.removeObserver(windowCloseObserver) }
        windowCloseObserver = nil
        windowKeyObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowKeyObservers = []
        ShortcutRecorderActivity.setCapturingKeys(false)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        keyMonitor = nil
        flagsMonitor = nil
        recordingTarget = nil
        rejectionHint = nil
        pendingModifier = nil
        pendingModifierKeyCode = nil
    }

    private func startRecording(_ target: ShortcutRecordingTarget) {
        stopRecording()
        guard let window = NSApp.keyWindow, window.isVisible else { return }
        recordingTarget = target
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopRecording() }
        }
        // The live dictation and meeting keys would act before this window
        // sees them, so they step aside while this window is key.
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            windowKeyObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: window, queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated { self?.updateLiveShortcutPause(window: window) }
            })
        }
        updateLiveShortcutPause(window: window)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, self.accepts(event, from: window) else { return event }
            if event.keyCode == UInt16(kVK_Escape) {
                self.stopRecording()
                return nil
            }

            self.pendingModifier = nil
            self.pendingModifierKeyCode = nil
            let candidate = PhysicalDictationTriggerPreferences.bindingForKeyDown(
                keyCode: UInt32(event.keyCode),
                modifierFlags: event.modifierFlags
            )
            // A bare typing key or a macOS-reserved ⌘ chord would be swallowed
            // system-wide by the event tap (a ⌘V paste-last binding turns every
            // paste on the Mac into Transcripted's popup). Refuse it, say why,
            // and keep listening for an acceptable chord.
            if ShortcutRecordingTarget.live.contains(target),
               let reason = PhysicalDictationTriggerPreferences.recordingRejectionReason(for: candidate) {
                NSSound.beep()
                self.rejectionHint = reason
                return nil
            }
            self.saveIfFree(candidate, for: target)
            return nil
        }

        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self, weak window] event in
            guard let self, self.accepts(event, from: window) else { return event }
            let keyCode = UInt32(event.keyCode)
            let modifiers = PhysicalDictationTriggerPreferences.modifiers(from: event.modifierFlags)

            if let candidate = PhysicalDictationTriggerPreferences.bindingForFlagsChanged(
                keyCode: keyCode,
                modifierFlags: event.modifierFlags
            ) {
                if keyCode == UInt32(kVK_CapsLock) {
                    self.saveIfFree(candidate, for: target)
                    return nil
                }
                self.pendingModifier = candidate
                self.pendingModifierKeyCode = keyCode
                return nil
            }

            if let pending = self.pendingModifier,
               self.pendingModifierKeyCode == keyCode,
               PhysicalDictationTriggerPreferences.matchesFlagsChangedRelease(pending, keyCode: keyCode, modifiers: modifiers) {
                self.saveIfFree(pending, for: target)
                return nil
            }

            return event
        }
    }

    private func updateLiveShortcutPause(window: NSWindow?) {
        // The live shortcuts step aside only while a row records and its
        // Settings window is the key window, so the pressed keys reach the
        // recorder. Anywhere else they keep working.
        ShortcutRecorderActivity.setCapturingKeys(recordingTarget != nil && window?.isKeyWindow == true)
    }

    /// Local event monitors see every app window. Recording belongs only to the
    /// window that opened the recorder, including its modifier press/release pair.
    private func accepts(_ event: NSEvent, from window: NSWindow?) -> Bool {
        guard let window, window.isVisible else {
            stopRecording()
            return false
        }
        guard event.window === window else {
            pendingModifier = nil
            pendingModifierKeyCode = nil
            return false
        }
        return true
    }

    /// Saves unless another shortcut already uses it. Then it beeps, says
    /// which one, and keeps listening for a different key.
    private func saveIfFree(_ binding: PhysicalDictationTriggerBinding, for target: ShortcutRecordingTarget) {
        if let reason = duplicateReason(for: binding, target: target) {
            NSSound.beep()
            pendingModifier = nil
            pendingModifierKeyCode = nil
            rejectionHint = reason
            return
        }
        target.save(binding)
        stopRecording()
        revision &+= 1
    }

    /// The dictation key counts even while dictation shortcuts are off, so
    /// turning them back on can't bring a clash back.
    private func duplicateReason(for binding: PhysicalDictationTriggerBinding, target: ShortcutRecordingTarget) -> String? {
        // Keys the mic button presses never reach Transcripted's own shortcuts.
        guard ShortcutRecordingTarget.live.contains(target) else { return nil }
        let others = ShortcutRecordingTarget.live
            .filter { $0 != target }
            .map { (name: $0.name, binding: $0.binding) }
        return PhysicalDictationTriggerPreferences.duplicateReason(for: binding, otherShortcuts: others)
    }
}

/// A Settings row with a shortcut key on the right: click it, press the new
/// key, and it saves. The reset arrow shows only when it isn't the default.
struct ShortcutKeyRow<Footer: View>: View {
    let target: ShortcutRecordingTarget
    var info: GeneralInfo? = nil
    let automationIdentifier: String
    @ObservedObject var recorder: ShortcutRecorderModel
    @ViewBuilder var footer: Footer

    var body: some View {
        let isRecording = recorder.recordingTarget == target
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                GeneralTitleLabel(title: target.rowTitle, info: info)

                Spacer(minLength: 10)

                if !recorder.isDefault(target), !isRecording {
                    Button {
                        recorder.reset(target)
                    } label: {
                        // 24 pt target; the keycap beside it is 28 tall, so the row doesn't grow.
                        Image(systemName: "arrow.counterclockwise")
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Reset to \(PhysicalDictationTriggerPreferences.displayString(for: target.defaultBinding))")
                    .accessibilityLabel(Text("Reset \(target.rowTitle)"))
                }

                ShortcutRecordButton(target: target, automationIdentifier: automationIdentifier, recorder: recorder)
            }

            if let hint = recorder.hint(for: target) {
                Text(hint)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.attention)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }

            footer
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
    }
}

/// The keycap that shows a shortcut and records a new one when clicked.
struct ShortcutRecordButton: View {
    let target: ShortcutRecordingTarget
    let automationIdentifier: String
    @ObservedObject var recorder: ShortcutRecorderModel

    var body: some View {
        let isRecording = recorder.recordingTarget == target
        Button {
            recorder.toggleRecording(target)
        } label: {
            Text(recorder.displayText(for: target))
                .font(TextRole.label.font())
                .foregroundStyle(isRecording ? LibraryTokens.attention : LibraryTokens.ink)
                .frame(minWidth: 72)
        }
        .controlSize(.regular)
        .buttonStyle(.transcriptedSecondary)
        .help(isRecording ? "Press the new shortcut, or Esc to cancel." : "Click, then press a new shortcut.")
        .accessibilityLabel(Text(target.rowTitle))
        .accessibilityValue(Text(recorder.displayText(for: target)))
        .accessibilityIdentifier(automationIdentifier)
    }
}

/// Hold or tap / Hold only / Tap to toggle, with what the current choice
/// does spelled out under the title.
struct DictationKeyBehaviorRow: View {
    @Binding var behavior: DictationKeyBehavior

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                // The summary line already says what the choice does, so no ⓘ.
                GeneralTitleLabel(title: "Behavior", info: nil)
                Text(behavior.summary)
                    .font(LibraryTokens.meta)
                    .foregroundStyle(LibraryTokens.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)

            Picker("Behavior", selection: $behavior) {
                ForEach(DictationKeyBehavior.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .accessibilityIdentifier("transcripted.settings.general.dictation-key-behavior")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
    }
}
