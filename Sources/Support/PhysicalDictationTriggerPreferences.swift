import AppKit
import Carbon
import CoreGraphics
import Foundation

struct PhysicalDictationTriggerBinding: Equatable {
    let keyCode: UInt32
    let modifiers: UInt32

    init(keyCode: UInt32, modifiers: UInt32 = 0) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
}

enum PhysicalDictationTriggerModifiers {
    static let command: UInt32 = 1 << 0
    static let shift: UInt32 = 1 << 1
    static let option: UInt32 = 1 << 2
    static let control: UInt32 = 1 << 3
    static let function: UInt32 = 1 << 4
    static let capsLock: UInt32 = 1 << 5

    static let all: UInt32 = command | shift | option | control | function | capsLock
}

enum FunctionKeySystemAction: Equatable {
    case notConfigured
    case doNothing
    case changeInputSource
    case showEmojiAndSymbols
    case startDictation
    case unknown(Int)

    var title: String {
        switch self {
        case .notConfigured:
            // macOS only writes AppleFnUsageType once someone changes the
            // setting, and its default is never Do Nothing.
            return "emoji or input switching (the default)"
        case .doNothing:
            return "Do Nothing"
        case .changeInputSource:
            return "Change Input Source"
        case .showEmojiAndSymbols:
            return "Emoji & Symbols"
        case .startDictation:
            return "Start Dictation"
        case .unknown:
            return "another system action"
        }
    }

    var conflictsWithBareFunctionKey: Bool {
        switch self {
        case .doNothing:
            return false
        case .notConfigured, .changeInputSource, .showEmojiAndSymbols, .startDictation, .unknown:
            return true
        }
    }
}

enum PhysicalDictationTriggerPreferences {
    /// The one dictation key. Right Option, not Fn: Fn also opens emoji or
    /// switches input unless macOS is set to Do Nothing. 1.1.69 upgraders
    /// land here through `DictationShortcutUpgrade` (custom Hands-Free
    /// becomes this one key instead).
    static let defaultPushToTalkBinding = PhysicalDictationTriggerBinding(keyCode: UInt32(kVK_RightOption))
    static let defaultMeetingBinding = PhysicalDictationTriggerBinding(
        keyCode: UInt32(kVK_ANSI_M),
        modifiers: PhysicalDictationTriggerModifiers.option
    )
    static let defaultBinding = defaultPushToTalkBinding

    private static let keyCodeKey = "dictationTrigger-keyCode"
    private static let modifiersKey = "dictationTrigger-modifiers"
    private static let pushToTalkKeyCodeKey = "dictationPushToTalkTrigger-keyCode"
    private static let pushToTalkModifiersKey = "dictationPushToTalkTrigger-modifiers"
    private static let handsFreeKeyCodeKey = "dictationHandsFreeTrigger-keyCode"
    private static let handsFreeModifiersKey = "dictationHandsFreeTrigger-modifiers"
    private static let meetingKeyCodeKey = "meetingTrigger-keyCode"
    private static let meetingModifiersKey = "meetingTrigger-modifiers"
    private static let oneDictationKeyMigratedKey = "dictationOneKeyMigrated"
    // Immutable CFString constants.
    nonisolated(unsafe) private static let functionKeyUsageDomain = "com.apple.HIToolbox" as CFString
    nonisolated(unsafe) private static let functionKeyUsageKey = "AppleFnUsageType" as CFString

    static func binding(userDefaults: UserDefaults = .standard) -> PhysicalDictationTriggerBinding {
        pushToTalkBinding(userDefaults: userDefaults)
    }

    static func pushToTalkBinding(userDefaults: UserDefaults = .standard) -> PhysicalDictationTriggerBinding {
        safeBinding(
            storedBinding(
                keyCodeKey: pushToTalkKeyCodeKey,
                modifiersKey: pushToTalkModifiersKey,
                userDefaults: userDefaults
            ) ?? migratedPushToTalkBinding(userDefaults: userDefaults),
            fallback: defaultPushToTalkBinding
        )
    }

    static func storedPushToTalkBinding(userDefaults: UserDefaults = .standard) -> PhysicalDictationTriggerBinding? {
        storedBinding(
            keyCodeKey: pushToTalkKeyCodeKey,
            modifiersKey: pushToTalkModifiersKey,
            userDefaults: userDefaults
        )
    }

    static func storedHandsFreeBinding(userDefaults: UserDefaults = .standard) -> PhysicalDictationTriggerBinding? {
        storedBinding(
            keyCodeKey: handsFreeKeyCodeKey,
            modifiersKey: handsFreeModifiersKey,
            userDefaults: userDefaults
        )
    }

    static func meetingBinding(userDefaults: UserDefaults = .standard) -> PhysicalDictationTriggerBinding {
        safeBinding(
            storedBinding(
                keyCodeKey: meetingKeyCodeKey,
                modifiersKey: meetingModifiersKey,
                userDefaults: userDefaults
            ) ?? migratedMeetingBinding(userDefaults: userDefaults),
            fallback: defaultMeetingBinding
        )
    }

    static func save(_ binding: PhysicalDictationTriggerBinding, userDefaults: UserDefaults = .standard) {
        savePushToTalk(binding, userDefaults: userDefaults)
    }

    static func savePushToTalk(_ binding: PhysicalDictationTriggerBinding, userDefaults: UserDefaults = .standard) {
        saveBinding(
            binding,
            keyCodeKey: pushToTalkKeyCodeKey,
            modifiersKey: pushToTalkModifiersKey,
            userDefaults: userDefaults
        )
    }

    static func clearHandsFree(userDefaults: UserDefaults = .standard) {
        userDefaults.removeObject(forKey: handsFreeKeyCodeKey)
        userDefaults.removeObject(forKey: handsFreeModifiersKey)
        NotificationCenter.default.post(name: .hotkeysDidChange, object: nil)
    }

    static func saveMeeting(_ binding: PhysicalDictationTriggerBinding, userDefaults: UserDefaults = .standard) {
        saveBinding(
            binding,
            keyCodeKey: meetingKeyCodeKey,
            modifiersKey: meetingModifiersKey,
            userDefaults: userDefaults
        )
    }

    private static func saveBinding(
        _ binding: PhysicalDictationTriggerBinding,
        keyCodeKey: String,
        modifiersKey: String,
        userDefaults: UserDefaults
    ) {
        userDefaults.set(Int(binding.keyCode), forKey: keyCodeKey)
        userDefaults.set(Int(binding.modifiers), forKey: modifiersKey)
        NotificationCenter.default.post(name: .hotkeysDidChange, object: nil)
    }

    /// Runs once. 1.1.69 upgraders move to one Right Option key, unless they
    /// had a custom Hands-Free shortcut — that becomes the one key.
    /// Harness launches skip it: they use a throwaway HOME and must not
    /// write migrate/notice flags.
    static func migrateToOneDictationKeyIfNeeded(
        userDefaults: UserDefaults = .standard,
        isAutomatedLaunch: Bool = AutomatedLaunchEnvironment.isActive()
    ) {
        guard !isAutomatedLaunch else { return }
        guard !userDefaults.bool(forKey: oneDictationKeyMigratedKey) else { return }
        userDefaults.set(true, forKey: oneDictationKeyMigratedKey)
        DictationShortcutUpgrade.apply(
            userDefaults: userDefaults,
            isAutomatedLaunch: isAutomatedLaunch
        )
    }

    static func resetToDefaults(userDefaults: UserDefaults = .standard) {
        savePushToTalk(defaultPushToTalkBinding, userDefaults: userDefaults)
        clearHandsFree(userDefaults: userDefaults)
        saveMeeting(defaultMeetingBinding, userDefaults: userDefaults)
    }

    static func functionKeySystemAction() -> FunctionKeySystemAction {
        // Pick up a change made in System Settings while we were running.
        CFPreferencesAppSynchronize(functionKeyUsageDomain)
        let value = CFPreferencesCopyAppValue(functionKeyUsageKey, functionKeyUsageDomain)
        if let number = value as? NSNumber {
            return functionKeySystemAction(rawValue: number.intValue)
        }
        if let string = value as? String, let rawValue = Int(string) {
            return functionKeySystemAction(rawValue: rawValue)
        }
        return .notConfigured
    }

    static func functionKeySystemAction(rawValue: Int?) -> FunctionKeySystemAction {
        guard let rawValue else { return .notConfigured }
        switch rawValue {
        case 0:
            return .doNothing
        case 1:
            return .changeInputSource
        case 2:
            return .showEmojiAndSymbols
        case 3:
            return .startDictation
        default:
            return .unknown(rawValue)
        }
    }

    static func functionKeyConflictWarning(
        for binding: PhysicalDictationTriggerBinding = PhysicalDictationTriggerPreferences.binding(),
        systemAction: FunctionKeySystemAction = PhysicalDictationTriggerPreferences.functionKeySystemAction()
    ) -> String? {
        guard binding.keyCode == UInt32(kVK_Function),
              binding.modifiers == 0,
              systemAction.conflictsWithBareFunctionKey else {
            return nil
        }

        return "Fn is also set to \(systemAction.title) in macOS. Set Keyboard > Press Fn/Globe key to Do Nothing."
    }

    /// System Settings > Keyboard, where "Press Fn/Globe key to" lives.
    static let keyboardSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")

    static func openKeyboardSettings() {
        guard let keyboardSettingsURL else { return }
        NSWorkspace.shared.open(keyboardSettingsURL)
    }

    /// Letter and punctuation keys are labeled by what they type in the
    /// current keyboard layout (⌥, for the default Meetings key on French
    /// AZERTY); matching stays on the key's position. F-keys and navigation
    /// keys leave out the Fn flag macOS sets on them by itself, so a recorded
    /// F8 reads "F8", not "Fn F8".
    static func displayString(
        for binding: PhysicalDictationTriggerBinding,
        layoutKeyLabel: (UInt32) -> String? = KeyboardLayoutKeyLabels.currentLabel(for:)
    ) -> String {
        var modifiers = binding.modifiers
        if isFunctionKey(binding.keyCode) || navigationKeyCodes.contains(binding.keyCode) {
            modifiers &= ~PhysicalDictationTriggerModifiers.function
        }
        var parts = modifierDisplayParts(for: modifiers)
        parts.append(layoutKeyLabel(binding.keyCode) ?? keyName(for: binding.keyCode))
        return parts.joined()
    }

    static func bindingForKeyDown(keyCode: UInt32, modifierFlags: NSEvent.ModifierFlags) -> PhysicalDictationTriggerBinding {
        PhysicalDictationTriggerBinding(
            keyCode: keyCode,
            modifiers: modifiers(from: modifierFlags) & ~PhysicalDictationTriggerModifiers.capsLock
        )
    }

    static func bindingForFlagsChanged(keyCode: UInt32, modifierFlags: NSEvent.ModifierFlags) -> PhysicalDictationTriggerBinding? {
        guard isModifierKey(keyCode) else { return nil }

        let currentModifiers = modifiers(from: modifierFlags)
        if keyCode == UInt32(kVK_CapsLock) {
            return PhysicalDictationTriggerBinding(
                keyCode: keyCode,
                modifiers: currentModifiers & ~PhysicalDictationTriggerModifiers.capsLock
            )
        }

        guard let primaryModifier = primaryModifierMask(for: keyCode),
              currentModifiers & primaryModifier != 0 else {
            return nil
        }

        return PhysicalDictationTriggerBinding(
            keyCode: keyCode,
            modifiers: currentModifiers & ~primaryModifier & ~PhysicalDictationTriggerModifiers.capsLock
        )
    }

    static func matchesKeyDown(
        _ binding: PhysicalDictationTriggerBinding,
        keyCode: UInt32,
        modifiers: UInt32
    ) -> Bool {
        guard !isModifierKey(binding.keyCode) else { return false }
        let relevant = relevantHeldModifiers(forKeyCode: binding.keyCode)
        return binding.keyCode == keyCode
            && (binding.modifiers & relevant) == (modifiers & relevant)
    }

    /// Held modifiers that must match a saved chord. Caps Lock is latched, not
    /// held. F1-F20 also ignore Fn: macOS sets `maskSecondaryFn` on those keys
    /// depending on "Use F1, F2, etc. as standard function keys" and the
    /// keyboard's hardware row, so an exact-flag match silently drops F8.
    static func relevantHeldModifiers(forKeyCode keyCode: UInt32) -> UInt32 {
        var ignored = PhysicalDictationTriggerModifiers.capsLock
        if isFunctionKey(keyCode) {
            ignored |= PhysicalDictationTriggerModifiers.function
        }
        return PhysicalDictationTriggerModifiers.all & ~ignored
    }

    static func matchesFlagsChangedPress(
        _ binding: PhysicalDictationTriggerBinding,
        keyCode: UInt32,
        modifiers: UInt32
    ) -> Bool {
        guard isModifierKey(binding.keyCode) else { return false }

        let currentModifiers = modifiers & PhysicalDictationTriggerModifiers.all
        if binding.keyCode == UInt32(kVK_CapsLock) {
            return binding.keyCode == keyCode
                && (currentModifiers & ~PhysicalDictationTriggerModifiers.capsLock) == binding.modifiers
        }

        return modifierChordEventBelongs(to: binding, keyCode: keyCode)
            && isModifierBindingActive(binding, modifiers: currentModifiers)
    }

    static func matchesFlagsChangedRelease(
        _ binding: PhysicalDictationTriggerBinding,
        keyCode: UInt32,
        modifiers: UInt32
    ) -> Bool {
        guard isModifierKey(binding.keyCode),
              binding.keyCode != UInt32(kVK_CapsLock),
              modifierChordEventBelongs(to: binding, keyCode: keyCode) else { return false }

        return !isModifierBindingActive(binding, modifiers: modifiers & PhysicalDictationTriggerModifiers.all)
    }

    static func modifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.command) { result |= PhysicalDictationTriggerModifiers.command }
        if flags.contains(.shift) { result |= PhysicalDictationTriggerModifiers.shift }
        if flags.contains(.option) { result |= PhysicalDictationTriggerModifiers.option }
        if flags.contains(.control) { result |= PhysicalDictationTriggerModifiers.control }
        if flags.contains(.function) { result |= PhysicalDictationTriggerModifiers.function }
        if flags.contains(.capsLock) { result |= PhysicalDictationTriggerModifiers.capsLock }
        return result
    }

    static func modifiers(from flags: CGEventFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.maskCommand) { result |= PhysicalDictationTriggerModifiers.command }
        if flags.contains(.maskShift) { result |= PhysicalDictationTriggerModifiers.shift }
        if flags.contains(.maskAlternate) { result |= PhysicalDictationTriggerModifiers.option }
        if flags.contains(.maskControl) { result |= PhysicalDictationTriggerModifiers.control }
        if flags.contains(.maskSecondaryFn) { result |= PhysicalDictationTriggerModifiers.function }
        if flags.contains(.maskAlphaShift) { result |= PhysicalDictationTriggerModifiers.capsLock }
        return result
    }

    static func modifiers(fromCarbon carbon: UInt32) -> UInt32 {
        var result: UInt32 = 0
        if carbon & UInt32(cmdKey) != 0 { result |= PhysicalDictationTriggerModifiers.command }
        if carbon & UInt32(shiftKey) != 0 { result |= PhysicalDictationTriggerModifiers.shift }
        if carbon & UInt32(optionKey) != 0 { result |= PhysicalDictationTriggerModifiers.option }
        if carbon & UInt32(controlKey) != 0 { result |= PhysicalDictationTriggerModifiers.control }
        if carbon & UInt32(kEventKeyModifierFnMask) != 0 { result |= PhysicalDictationTriggerModifiers.function }
        return result
    }

    static func isModifierKey(_ keyCode: UInt32) -> Bool {
        switch Int(keyCode) {
        case kVK_Command,
             kVK_RightCommand,
             kVK_Shift,
             kVK_RightShift,
             kVK_Option,
             kVK_RightOption,
             kVK_Control,
             kVK_RightControl,
             kVK_Function,
             kVK_CapsLock:
            return true
        default:
            return false
        }
    }

    /// Caps Lock toggles a latch: one flagsChanged per press, none on
    /// release, and its flag stays on until the next press.
    static func isLatchedKey(_ keyCode: UInt32) -> Bool {
        keyCode == UInt32(kVK_CapsLock)
    }

    static func primaryModifierMask(for keyCode: UInt32) -> UInt32? {
        switch Int(keyCode) {
        case kVK_Command, kVK_RightCommand:
            return PhysicalDictationTriggerModifiers.command
        case kVK_Shift, kVK_RightShift:
            return PhysicalDictationTriggerModifiers.shift
        case kVK_Option, kVK_RightOption:
            return PhysicalDictationTriggerModifiers.option
        case kVK_Control, kVK_RightControl:
            return PhysicalDictationTriggerModifiers.control
        case kVK_Function:
            return PhysicalDictationTriggerModifiers.function
        case kVK_CapsLock:
            return PhysicalDictationTriggerModifiers.capsLock
        default:
            return nil
        }
    }

    private static func isModifierBindingActive(
        _ binding: PhysicalDictationTriggerBinding,
        modifiers: UInt32
    ) -> Bool {
        guard let primaryModifier = primaryModifierMask(for: binding.keyCode),
              modifiers & primaryModifier != 0 else {
            return false
        }

        // Caps Lock is latched, not held, so it never blocks a modifier chord.
        let ignored = primaryModifier | PhysicalDictationTriggerModifiers.capsLock
        return (modifiers & ~ignored) == (binding.modifiers & ~ignored)
    }

    private static func modifierChordEventBelongs(
        to binding: PhysicalDictationTriggerBinding,
        keyCode: UInt32
    ) -> Bool {
        if binding.keyCode == keyCode { return true }
        guard let eventModifier = primaryModifierMask(for: keyCode) else { return false }
        return binding.modifiers & eventModifier != 0
    }

    static func keyName(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_Command: return "Left ⌘"
        case kVK_RightCommand: return "Right ⌘"
        case kVK_Shift: return "Left ⇧"
        case kVK_RightShift: return "Right ⇧"
        case kVK_Option: return "Left ⌥"
        case kVK_RightOption: return "Right ⌥"
        case kVK_Control: return "Left ⌃"
        case kVK_RightControl: return "Right ⌃"
        case kVK_Function: return "Fn"
        case kVK_CapsLock: return "Caps Lock"
        case kVK_ANSI_KeypadEnter: return "Keypad Enter"
        case kVK_ANSI_Keypad0: return "Keypad 0"
        case kVK_ANSI_Keypad1: return "Keypad 1"
        case kVK_ANSI_Keypad2: return "Keypad 2"
        case kVK_ANSI_Keypad3: return "Keypad 3"
        case kVK_ANSI_Keypad4: return "Keypad 4"
        case kVK_ANSI_Keypad5: return "Keypad 5"
        case kVK_ANSI_Keypad6: return "Keypad 6"
        case kVK_ANSI_Keypad7: return "Keypad 7"
        case kVK_ANSI_Keypad8: return "Keypad 8"
        case kVK_ANSI_Keypad9: return "Keypad 9"
        case kVK_ANSI_KeypadDecimal: return "Keypad ."
        case kVK_ANSI_KeypadPlus: return "Keypad +"
        case kVK_ANSI_KeypadMinus: return "Keypad -"
        case kVK_ANSI_KeypadMultiply: return "Keypad *"
        case kVK_ANSI_KeypadDivide: return "Keypad /"
        case kVK_ANSI_KeypadEquals: return "Keypad ="
        case kVK_ANSI_KeypadClear: return "Keypad Clear"
        default:
            return HotkeyPreferences.keyName(for: keyCode)
        }
    }

    /// Why a binding must never be installed in the event tap, or nil when it
    /// is safe.
    ///
    /// The tap swallows every key event that matches a binding, so a chord
    /// macOS itself relies on (⌘V, ⌘C, ⌘Q…) or a bare typing key hijacks
    /// ordinary input system-wide: a stored ⌘V paste-last shortcut turns
    /// every paste on the Mac into Transcripted's own popup. Modifier keys
    /// (Fn, Right ⌥…) and function keys are always allowed; anything else
    /// needs at least one of ⌘, ⌥, ⌃, or Fn beyond Shift.
    static func rejectionReason(for binding: PhysicalDictationTriggerBinding) -> String? {
        if isModifierKey(binding.keyCode) || isFunctionKey(binding.keyCode) {
            return nil
        }
        let chordModifiers = binding.modifiers
            & PhysicalDictationTriggerModifiers.all
            & ~(PhysicalDictationTriggerModifiers.shift | PhysicalDictationTriggerModifiers.capsLock)
        if navigationKeyCodes.contains(binding.keyCode) {
            // macOS sets the Fn flag on arrow and navigation keys by itself, so
            // Fn cannot count as the user's modifier here, and ⌘/⌥ alone are
            // line/word movement in every text field.
            if !hasTextEditingSafeModifiers(binding) {
                return "Arrow and navigation keys need ⌃, or ⌘ with ⌥, so text editing isn't captured."
            }
            return nil
        }
        if chordModifiers == 0 {
            return "Add ⌘, ⌥, ⌃, or Fn so normal typing isn't captured."
        }
        if chordModifiers == PhysicalDictationTriggerModifiers.command,
           reservedCommandKeyCodes.contains(binding.keyCode) {
            return "\(displayString(for: binding)) is a macOS shortcut. Choose a different combination."
        }
        return nil
    }

    /// Why the Settings recorder refuses `binding`, or nil. On top of
    /// `rejectionReason`, ⌥⌫ and ⌘⌫ (word and line delete) need ⌃, or ⌘ with
    /// ⌥, like the arrow keys. Only new recordings are refused: a Delete chord
    /// already on disk keeps working rather than silently resetting.
    static func recordingRejectionReason(for binding: PhysicalDictationTriggerBinding) -> String? {
        if let reason = rejectionReason(for: binding) { return reason }
        if binding.keyCode == UInt32(kVK_Delete), !hasTextEditingSafeModifiers(binding) {
            return "Delete needs ⌃, or ⌘ with ⌥, so text editing isn't captured."
        }
        return nil
    }

    /// ⌃, or ⌘ with ⌥: the chords on text-editing keys that no text field
    /// uses for movement or deletion. Fn and Shift don't count.
    private static func hasTextEditingSafeModifiers(_ binding: PhysicalDictationTriggerBinding) -> Bool {
        let explicit = binding.modifiers
            & ~(PhysicalDictationTriggerModifiers.function
                | PhysicalDictationTriggerModifiers.shift
                | PhysicalDictationTriggerModifiers.capsLock)
        let commandOption = PhysicalDictationTriggerModifiers.command | PhysicalDictationTriggerModifiers.option
        return explicit & PhysicalDictationTriggerModifiers.control != 0
            || explicit & commandOption == commandOption
    }

    /// Why `binding` can't be saved for one shortcut when another shortcut
    /// already uses it, or nil when it's free. The event tap routes a key to
    /// the first matching action, so a shared key would silently make one of
    /// the two shortcuts dead. `otherShortcuts` are the other actions' names
    /// (as the Shortcuts rows show them) and current bindings.
    static func duplicateReason(
        for binding: PhysicalDictationTriggerBinding,
        otherShortcuts: [(name: String, binding: PhysicalDictationTriggerBinding)]
    ) -> String? {
        let candidate = normalizedForComparison(binding)
        guard let clash = otherShortcuts.first(where: { normalizedForComparison($0.binding) == candidate }) else {
            return nil
        }
        return "\(displayString(for: binding)) is already used for \(clash.name). Choose a different key."
    }

    /// Why the stored dictation and meeting shortcuts now collide, or nil.
    /// F8 and Fn+F8 used to be distinct; after F-keys ignore Fn they are
    /// one key, and `.first` matching would leave meetings silently dead.
    static func storedClashReason(
        dictation: PhysicalDictationTriggerBinding,
        meeting: PhysicalDictationTriggerBinding
    ) -> String? {
        duplicateReason(
            for: meeting,
            otherShortcuts: [(name: "Dictation key", binding: dictation)]
        )
    }

    /// Caption under a Settings shortcut row. Recording shows why the last
    /// press was refused; idle shows a stored dictation/meeting clash.
    static func shortcutRowHint(
        isRecording: Bool,
        rejectionHint: String?,
        storedClashReason: String?
    ) -> String? {
        isRecording ? rejectionHint : storedClashReason
    }

    private static func normalizedForComparison(_ binding: PhysicalDictationTriggerBinding) -> PhysicalDictationTriggerBinding {
        PhysicalDictationTriggerBinding(
            keyCode: binding.keyCode,
            modifiers: binding.modifiers & relevantHeldModifiers(forKeyCode: binding.keyCode)
        )
    }

    /// ⌘ (optionally with ⇧) plus one of these keys is system-wide editing,
    /// window, or app control that must keep reaching the frontmost app.
    private static let reservedCommandKeyCodes: Set<UInt32> = [
        UInt32(kVK_ANSI_A),
        UInt32(kVK_ANSI_C),
        UInt32(kVK_ANSI_V),
        UInt32(kVK_ANSI_X),
        UInt32(kVK_ANSI_Z),
        UInt32(kVK_ANSI_Q),
        UInt32(kVK_ANSI_W),
        UInt32(kVK_ANSI_H),
        UInt32(kVK_ANSI_M),
        UInt32(kVK_Tab),
        UInt32(kVK_Space),
        UInt32(kVK_ANSI_Comma),
    ]

    /// Keys macOS reports with an implicit Fn flag and that every text field
    /// uses for movement, so a bare or ⌘/⌥ chord on them must not be swallowed.
    private static let navigationKeyCodes: Set<UInt32> = [
        UInt32(kVK_LeftArrow),
        UInt32(kVK_RightArrow),
        UInt32(kVK_UpArrow),
        UInt32(kVK_DownArrow),
        UInt32(kVK_Home),
        UInt32(kVK_End),
        UInt32(kVK_PageUp),
        UInt32(kVK_PageDown),
        UInt32(kVK_ForwardDelete),
    ]

    /// A stored chord the event tap must never swallow falls back to the
    /// action's default at read time, so Settings, the menu bar, and the tap
    /// all agree on what actually fires. The recorder refuses such chords at
    /// save time; this guards whatever is already on disk from older builds.
    private static func safeBinding(
        _ binding: PhysicalDictationTriggerBinding,
        fallback: PhysicalDictationTriggerBinding
    ) -> PhysicalDictationTriggerBinding {
        // Older builds saved the latched Caps Lock bit with a key. It isn't a
        // held modifier, so drop it: otherwise Caps Lock itself "belongs" to
        // the chord and Settings labels it "Caps".
        let binding = PhysicalDictationTriggerBinding(
            keyCode: binding.keyCode,
            modifiers: binding.modifiers & ~PhysicalDictationTriggerModifiers.capsLock
        )
        return rejectionReason(for: binding) == nil ? binding : fallback
    }

    static func isFunctionKey(_ keyCode: UInt32) -> Bool {
        switch Int(keyCode) {
        case kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
             kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20:
            return true
        default:
            return false
        }
    }

    private static func storedBinding(
        keyCodeKey: String,
        modifiersKey: String,
        userDefaults: UserDefaults
    ) -> PhysicalDictationTriggerBinding? {
        guard userDefaults.object(forKey: keyCodeKey) != nil else { return nil }

        return PhysicalDictationTriggerBinding(
            keyCode: UInt32(userDefaults.integer(forKey: keyCodeKey)),
            modifiers: UInt32(userDefaults.integer(forKey: modifiersKey)) & PhysicalDictationTriggerModifiers.all
        )
    }

    private static func migratedPushToTalkBinding(userDefaults: UserDefaults) -> PhysicalDictationTriggerBinding {
        guard HotkeyPreferences.legacyDictationShortcutMode(userDefaults: userDefaults) == .pushToTalk else {
            return defaultPushToTalkBinding
        }

        if userDefaults.object(forKey: keyCodeKey) != nil {
            return legacyDictationBinding(userDefaults: userDefaults)
        }

        return HotkeyPreferences.rightOptionDictationEnabled(userDefaults: userDefaults)
            ? defaultPushToTalkBinding
            : legacyCarbonDictationBinding(userDefaults: userDefaults)
    }

    private static func migratedMeetingBinding(userDefaults: UserDefaults) -> PhysicalDictationTriggerBinding {
        guard HotkeyPreferences.hasSavedMeetingBinding(userDefaults: userDefaults) else {
            return defaultMeetingBinding
        }

        let oldBinding = HotkeyPreferences.meetingBinding(userDefaults: userDefaults)
        return PhysicalDictationTriggerBinding(
            keyCode: oldBinding.keyCode,
            modifiers: modifiers(fromCarbon: oldBinding.modifiers)
        )
    }

    private static func legacyDictationBinding(userDefaults: UserDefaults) -> PhysicalDictationTriggerBinding {
        guard userDefaults.object(forKey: keyCodeKey) != nil else {
            return HotkeyPreferences.rightOptionDictationEnabled(userDefaults: userDefaults)
                ? defaultPushToTalkBinding
                : legacyCarbonDictationBinding(userDefaults: userDefaults)
        }

        return PhysicalDictationTriggerBinding(
            keyCode: UInt32(userDefaults.integer(forKey: keyCodeKey)),
            modifiers: UInt32(userDefaults.integer(forKey: modifiersKey)) & PhysicalDictationTriggerModifiers.all
        )
    }

    private static func legacyCarbonDictationBinding(userDefaults: UserDefaults) -> PhysicalDictationTriggerBinding {
        let oldBinding = HotkeyPreferences.dictationBinding(userDefaults: userDefaults)
        return PhysicalDictationTriggerBinding(
            keyCode: oldBinding.keyCode,
            modifiers: modifiers(fromCarbon: oldBinding.modifiers)
        )
    }

    private static func modifierDisplayParts(for modifiers: UInt32) -> [String] {
        var parts: [String] = []
        if modifiers & PhysicalDictationTriggerModifiers.control != 0 { parts.append("⌃") }
        if modifiers & PhysicalDictationTriggerModifiers.option != 0 { parts.append("⌥") }
        if modifiers & PhysicalDictationTriggerModifiers.shift != 0 { parts.append("⇧") }
        if modifiers & PhysicalDictationTriggerModifiers.command != 0 { parts.append("⌘") }
        if modifiers & PhysicalDictationTriggerModifiers.function != 0 { parts.append("Fn ") }
        if modifiers & PhysicalDictationTriggerModifiers.capsLock != 0 { parts.append("Caps ") }
        return parts
    }
}
