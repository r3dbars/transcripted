// Support/HotkeyPreferences.swift
// Data model, persistence, display, and validation for customizable keyboard shortcuts.
// Stateless enum to keep persistence and display helpers easy to test.

import Carbon
import Foundation

struct HotkeyBinding: Equatable {
    let keyCode: UInt32
    let modifiers: UInt32  // Carbon modifier mask
}

/// How one dictation take is being driven. `.pushToTalk` ends on key release;
/// `.handsFree` (raw value kept for telemetry) is a take that stays listening
/// until the next press: Tap to toggle, or a Hold or tap take kept by a tap.
enum DictationShortcutMode: String, Hashable {
    case pushToTalk = "push_to_talk"
    case handsFree = "hands_free"
}

/// What the one dictation key does.
enum DictationKeyBehavior: String, CaseIterable, Identifiable, Hashable {
    /// Hold to talk; a quick tap keeps listening until the next press.
    case holdOrTap = "hold_or_tap"
    case holdOnly = "hold_only"
    case tapToToggle = "tap_to_toggle"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .holdOrTap: return "Hold or tap"
        case .holdOnly: return "Hold only"
        case .tapToToggle: return "Tap to toggle"
        }
    }

    var summary: String {
        switch self {
        case .holdOrTap: return "Hold to talk, or tap to keep listening and tap again to paste."
        case .holdOnly: return "Records while you hold the key, then pastes when you let go."
        case .tapToToggle: return "Tap to start, tap again to stop and paste."
        }
    }
}

enum HotkeyPreferences {

    // MARK: - Defaults

    static let defaultDictation = HotkeyBinding(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
    static let defaultMeeting = HotkeyBinding(keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(optionKey))

    // MARK: - Right Option Tap-to-Dictate

    private static let rightOptionDictationKey = "hotkey-rightOption-dictation-enabled"

    /// Whether tapping the right Option key toggles dictation (default: true)
    static func rightOptionDictationEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        let ud = userDefaults
        // Default to true if never set
        if ud.object(forKey: rightOptionDictationKey) == nil { return true }
        return ud.bool(forKey: rightOptionDictationKey)
    }

    static func setRightOptionDictation(enabled: Bool, userDefaults: UserDefaults = .standard) {
        userDefaults.set(enabled, forKey: rightOptionDictationKey)
        NotificationCenter.default.post(name: .hotkeysDidChange, object: nil)
    }

    // MARK: - UserDefaults Keys

    private static let dictationKeyCodeKey   = "hotkey-dictation-keyCode"
    private static let dictationModifiersKey = "hotkey-dictation-modifiers"
    private static let meetingKeyCodeKey     = "hotkey-meeting-keyCode"
    private static let meetingModifiersKey   = "hotkey-meeting-modifiers"
    private static let dictationShortcutModeKey = "hotkey-dictation-shortcut-mode"
    private static let dictationShortcutsEnabledKey = "hotkey-dictation-shortcuts-enabled"
    private static let dictationKeyBehaviorKey = "hotkey-dictation-key-behavior"
    static let defaultDictationKeyBehavior: DictationKeyBehavior = .holdOrTap

    // MARK: - Read

    static func dictationBinding(userDefaults: UserDefaults = .standard) -> HotkeyBinding {
        let ud = userDefaults
        guard ud.object(forKey: dictationKeyCodeKey) != nil else { return defaultDictation }
        return HotkeyBinding(
            keyCode: UInt32(ud.integer(forKey: dictationKeyCodeKey)),
            modifiers: UInt32(ud.integer(forKey: dictationModifiersKey))
        )
    }

    static func meetingBinding(userDefaults: UserDefaults = .standard) -> HotkeyBinding {
        let ud = userDefaults
        guard ud.object(forKey: meetingKeyCodeKey) != nil else { return defaultMeeting }
        return HotkeyBinding(
            keyCode: UInt32(ud.integer(forKey: meetingKeyCodeKey)),
            modifiers: UInt32(ud.integer(forKey: meetingModifiersKey))
        )
    }

    static func hasSavedMeetingBinding(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.object(forKey: meetingKeyCodeKey) != nil
    }

    /// Pre-one-key builds stored a Push to Talk or Hands-Free mode. Only the
    /// legacy binding migration reads it. A missing or unknown value was
    /// treated as Hands-Free, so it still is.
    static func legacyDictationShortcutMode(userDefaults: UserDefaults = .standard) -> DictationShortcutMode {
        guard
            let rawValue = userDefaults.string(forKey: dictationShortcutModeKey),
            let mode = DictationShortcutMode(rawValue: rawValue)
        else {
            return .handsFree
        }
        return mode
    }

    static func dictationShortcutsEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        guard userDefaults.object(forKey: dictationShortcutsEnabledKey) != nil else {
            return true
        }

        return userDefaults.bool(forKey: dictationShortcutsEnabledKey)
    }

    static func dictationKeyBehavior(userDefaults: UserDefaults = .standard) -> DictationKeyBehavior {
        guard
            let rawValue = userDefaults.string(forKey: dictationKeyBehaviorKey),
            let behavior = DictationKeyBehavior(rawValue: rawValue)
        else {
            return defaultDictationKeyBehavior
        }

        return behavior
    }

    // MARK: - Write

    static func save(dictation binding: HotkeyBinding, userDefaults: UserDefaults = .standard) {
        let ud = userDefaults
        ud.set(Int(binding.keyCode), forKey: dictationKeyCodeKey)
        ud.set(Int(binding.modifiers), forKey: dictationModifiersKey)
        NotificationCenter.default.post(name: .hotkeysDidChange, object: nil)
    }

    static func save(meeting binding: HotkeyBinding, userDefaults: UserDefaults = .standard) {
        let ud = userDefaults
        ud.set(Int(binding.keyCode), forKey: meetingKeyCodeKey)
        ud.set(Int(binding.modifiers), forKey: meetingModifiersKey)
        NotificationCenter.default.post(name: .hotkeysDidChange, object: nil)
    }

    static func setDictationShortcutsEnabled(_ enabled: Bool, userDefaults: UserDefaults = .standard) {
        let ud = userDefaults
        ud.set(enabled, forKey: dictationShortcutsEnabledKey)
        if !enabled {
            ud.set(false, forKey: rightOptionDictationKey)
        }
        NotificationCenter.default.post(name: .hotkeysDidChange, object: nil)
    }

    static func setDictationKeyBehavior(_ behavior: DictationKeyBehavior, userDefaults: UserDefaults = .standard) {
        userDefaults.set(behavior.rawValue, forKey: dictationKeyBehaviorKey)
        NotificationCenter.default.post(name: .hotkeysDidChange, object: nil)
    }

    static func resetToDefaults(userDefaults: UserDefaults = .standard) {
        let ud = userDefaults
        ud.removeObject(forKey: dictationKeyCodeKey)
        ud.removeObject(forKey: dictationModifiersKey)
        ud.removeObject(forKey: meetingKeyCodeKey)
        ud.removeObject(forKey: meetingModifiersKey)
        ud.removeObject(forKey: dictationShortcutModeKey)
        ud.removeObject(forKey: dictationShortcutsEnabledKey)
        ud.removeObject(forKey: dictationKeyBehaviorKey)
        ud.removeObject(forKey: rightOptionDictationKey)
        NotificationCenter.default.post(name: .hotkeysDidChange, object: nil)
    }

    // MARK: - Display

    static func displayString(for binding: HotkeyBinding) -> String {
        var parts: [String] = []
        let mods = binding.modifiers
        if mods & UInt32(controlKey) != 0 { parts.append("⌃") }
        if mods & UInt32(optionKey) != 0  { parts.append("⌥") }
        if mods & UInt32(shiftKey) != 0   { parts.append("⇧") }
        if mods & UInt32(cmdKey) != 0     { parts.append("⌘") }
        parts.append(keyName(for: binding.keyCode))
        return parts.joined()
    }

    static func keyName(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        // Letters
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        // Numbers
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        // Special keys
        case kVK_Space:         return "Space"
        case kVK_Tab:           return "Tab"
        case kVK_Return:        return "Return"
        case kVK_Escape:        return "Esc"
        case kVK_Help:          return "Help"
        case kVK_Delete:        return "Delete"
        case kVK_ForwardDelete: return "Fwd Delete"
        case kVK_LeftArrow:     return "←"
        case kVK_RightArrow:    return "→"
        case kVK_UpArrow:       return "↑"
        case kVK_DownArrow:     return "↓"
        case kVK_Home:          return "Home"
        case kVK_End:           return "End"
        case kVK_PageUp:        return "Page Up"
        case kVK_PageDown:      return "Page Down"
        // Function keys
        case kVK_F1:  return "F1"
        case kVK_F2:  return "F2"
        case kVK_F3:  return "F3"
        case kVK_F4:  return "F4"
        case kVK_F5:  return "F5"
        case kVK_F6:  return "F6"
        case kVK_F7:  return "F7"
        case kVK_F8:  return "F8"
        case kVK_F9:  return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        case kVK_F20: return "F20"
        // Punctuation
        case kVK_ANSI_Minus:        return "-"
        case kVK_ANSI_Equal:        return "="
        case kVK_ANSI_LeftBracket:  return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Backslash:    return "\\"
        case kVK_ANSI_Semicolon:    return ";"
        case kVK_ANSI_Quote:        return "'"
        case kVK_ANSI_Comma:        return ","
        case kVK_ANSI_Period:       return "."
        case kVK_ANSI_Slash:        return "/"
        case kVK_ANSI_Grave:        return "`"
        case kVK_ANSI_KeypadEnter:  return "Keypad Enter"
        // ISO and JIS keyboards
        case kVK_ISO_Section:       return "§"
        case kVK_JIS_Yen:           return "¥"
        case kVK_JIS_Underscore:    return "_"
        case kVK_JIS_KeypadComma:   return "Keypad ,"
        case kVK_JIS_Eisu:          return "英数"
        case kVK_JIS_Kana:          return "かな"
        case kVK_Command:           return "Left ⌘"
        case kVK_RightCommand:      return "Right ⌘"
        case kVK_Shift:             return "Left ⇧"
        case kVK_RightShift:        return "Right ⇧"
        case kVK_Option:            return "Left ⌥"
        case kVK_RightOption:       return "Right ⌥"
        case kVK_Control:           return "Left ⌃"
        case kVK_RightControl:      return "Right ⌃"
        case kVK_Function:          return "Fn"
        case kVK_CapsLock:          return "Caps Lock"
        default: return "Key\(keyCode)"
        }
    }

}

// MARK: - Keyboard layout labels

/// Labels for character keys from the current keyboard layout. Shortcuts are
/// stored and matched by key position, so on French AZERTY the default ⌥M is
/// Option plus the key that types ",". The label names what that key types.
/// Digits, F-keys, arrows and modifiers keep their fixed names.
enum KeyboardLayoutKeyLabels {
    private static let layoutDependentKeyCodes: Set<Int> = [
        kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G,
        kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N,
        kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U,
        kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z,
        kVK_ANSI_Minus, kVK_ANSI_Equal, kVK_ANSI_LeftBracket, kVK_ANSI_RightBracket,
        kVK_ANSI_Backslash, kVK_ANSI_Semicolon, kVK_ANSI_Quote, kVK_ANSI_Comma,
        kVK_ANSI_Period, kVK_ANSI_Slash, kVK_ANSI_Grave,
        kVK_ISO_Section, kVK_JIS_Yen, kVK_JIS_Underscore,
    ]

    /// Letter and punctuation keys, whose character moves between layouts.
    static func isLayoutDependent(_ keyCode: UInt32) -> Bool {
        layoutDependentKeyCodes.contains(Int(keyCode))
    }

    /// The label for what a key types, or nil to keep the fixed name: not one
    /// visible character, or a script beyond Latin (a Cyrillic layout keeps
    /// the Latin letter printed on the same key).
    static func label(forTyped characters: String) -> String? {
        let scalars = characters.unicodeScalars
        guard scalars.count == 1, let scalar = scalars.first,
              scalar.value > 0x20, scalar.value < 0x250,
              !CharacterSet.whitespacesAndNewlines.contains(scalar),
              !CharacterSet.controlCharacters.contains(scalar) else {
            return nil
        }
        let uppercased = characters.uppercased()
        return uppercased.unicodeScalars.count == 1 ? uppercased : characters
    }

    /// What `keyCode` types with no modifiers in `inputSource`'s layout.
    static func typedCharacters(for keyCode: UInt32, in inputSource: TISInputSource) -> String? {
        guard let layoutProperty = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let layoutData = unsafeBitCast(layoutProperty, to: CFData.self)
        guard let layoutBytes = CFDataGetBytePtr(layoutData) else { return nil }
        let keyboardLayout = UnsafeRawPointer(layoutBytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var deadKeyState: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let status = UCKeyTranslate(
            keyboardLayout,
            UInt16(keyCode),
            UInt16(kUCKeyActionDisplay),
            0,
            UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysBit),
            &deadKeyState,
            characters.count,
            &length,
            &characters
        )
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: characters, count: length)
    }

    /// Whether `currentLabel` reads the Mac's keyboard layout. The fast tests
    /// turn it off so their labels don't depend on the host's layout; they
    /// pass a layout explicitly when that's what they check.
    static var followsCurrentLayout: Bool {
        get { CurrentLayoutLabelCache.shared.followsCurrentLayout }
        set { CurrentLayoutLabelCache.shared.followsCurrentLayout = newValue }
    }

    /// The current layout's label for `keyCode`, or nil to keep the fixed
    /// name. Text Input Sources calls belong on the main thread, so other
    /// threads only read what main already looked up.
    static func currentLabel(for keyCode: UInt32) -> String? {
        guard isLayoutDependent(keyCode), followsCurrentLayout else { return nil }
        if let cached = CurrentLayoutLabelCache.shared.lookup(keyCode) { return cached }
        guard Thread.isMainThread,
              let inputSource = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
            return nil
        }
        let label = typedCharacters(for: keyCode, in: inputSource).flatMap(label(forTyped:))
        CurrentLayoutLabelCache.shared.store(label, for: keyCode)
        return label
    }
}

/// Labels for the current layout, dropped when the user switches layouts.
private final class CurrentLayoutLabelCache: @unchecked Sendable { // lock-protected
    static let shared = CurrentLayoutLabelCache()

    private let lock = NSLock()
    private var labels: [UInt32: String?] = [:]
    private var observer: NSObjectProtocol?
    private var followsLayout = true

    var followsCurrentLayout: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return followsLayout
        }
        set {
            lock.lock()
            followsLayout = newValue
            lock.unlock()
        }
    }

    /// The stored lookup: `.some(nil)` means the layout has no usable label.
    func lookup(_ keyCode: UInt32) -> String?? {
        lock.lock()
        defer { lock.unlock() }
        return labels[keyCode]
    }

    func store(_ label: String?, for keyCode: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        if observer == nil {
            observer = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.removeAll()
            }
        }
        labels[keyCode] = .some(label)
    }

    private func removeAll() {
        lock.lock()
        labels.removeAll()
        lock.unlock()
    }
}

// MARK: - Shortcut recording

/// Whether a Settings shortcut row is recording keys in the key Settings
/// window. While it is, the event tap lets shortcut presses through to the
/// recorder instead of starting a dictation or a meeting.
@MainActor
enum ShortcutRecorderActivity {
    private(set) static var isCapturingKeys = false

    static func setCapturingKeys(_ capturing: Bool) {
        guard capturing != isCapturingKeys else { return }
        isCapturingKeys = capturing
        NotificationCenter.default.post(name: .shortcutRecorderActivityDidChange, object: nil)
    }
}

// MARK: - Notification

extension Notification.Name {
    static let hotkeysDidChange = Notification.Name("hotkeysDidChange")
    static let shortcutRecorderActivityDidChange = Notification.Name("shortcutRecorderActivityDidChange")
}
