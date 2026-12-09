// PhysicalShortcutMatcher.swift
// Pure chord-resolution matchers extracted from ContextCaptureEngine's
// PhysicalShortcutDetector. These pick which configured shortcut binding a key
// event belongs to, applying the same exact-then-fallback precedence the
// detector relied on. Kept Foundation-pure (delegating only to the already
// fast-tested PhysicalDictationTriggerPreferences matchers) so the chord
// precedence can be pinned by tests without the Carbon/CGEventTap engine.
//
// The CGEventTap lives in PhysicalShortcutDetector; debounce stays in
// ContextCaptureEngine. Only the deterministic binding-selection logic lives
// here.

import Foundation

enum PhysicalShortcutAction: Equatable {
    case dictationPushToTalk
    case dictationHandsFree
    case meeting
}

enum PhysicalShortcutPhase: Equatable {
    case press
    case release
    /// A Push to Talk release after a quick press with no other key in
    /// between (`DictationHoldKeyTapPolicy`).
    case tapRelease
    /// A Push to Talk release after another key or modifier went down while
    /// it was held (Fn+arrow). Stops like `.release`; named apart for
    /// diagnostics only.
    case chordRelease
    /// Another key went down while a hands-free modifier that fired on press
    /// was held, or inside a shared Push to Talk modifier's chord window.
    case comboInterrupted
}

struct PhysicalShortcutBinding {
    let action: PhysicalShortcutAction
    let binding: PhysicalDictationTriggerBinding
}

struct DelayedModifierShortcutPress: Equatable {
    let generation: UInt64
    let keyCode: UInt32
    let action: PhysicalShortcutAction
}

/// Times a held Push to Talk key so its release can say tap or hold
/// (`DictationHoldKeyTapPolicy`). Fed from the detector's tap thread, so a
/// busy main actor can't stretch a tap into a hold or shrink a hold to a tap.
struct PushToTalkTapTracker {
    private var pressUptime: TimeInterval = 0
    private var otherKeyPressed = false

    mutating func pressed(at uptime: TimeInterval) {
        pressUptime = uptime
        otherKeyPressed = false
    }

    /// Another key or modifier went down while it was held (Fn+arrow).
    mutating func otherKeyWentDown() {
        otherKeyPressed = true
    }

    func isTap(releasedAt uptime: TimeInterval) -> Bool {
        release(at: uptime) == .tap
    }

    func release(at uptime: TimeInterval) -> DictationKeyRelease {
        DictationHoldKeyTapPolicy.release(heldSeconds: uptime - pressUptime, otherKeyPressed: otherKeyPressed)
    }
}

/// Follows a hands-free modifier that fired on press while other shortcuts
/// share it (Right Option vs Option+M) until it's let go, so a key that goes
/// down in between turns that press into a combo and its dictation is dropped.
///
/// It trusts the event stream alone. The detector's session tap consumes the
/// modifier's own flagsChanged event, so the session key state
/// (`CGEventSource.keyState(.combinedSessionState, ...)`) never sees it go
/// down. Gating on that check left every Option+M, Option+E, and
/// Option+arrow with a stray dictation running.
struct HandsFreeModifierComboTracker {
    private var heldKeyCode: UInt32?

    /// A hands-free modifier fired on press. Only one other shortcuts also
    /// use can turn out to be a combo. Caps Lock is never followed: it
    /// latches, so it stays on for the whole take and sends no release, and
    /// every key typed during the take would read as a combo.
    mutating func firedOnPress(keyCode: UInt32, sharesModifier: Bool) {
        heldKeyCode = sharesModifier && !PhysicalDictationTriggerPreferences.isLatchedKey(keyCode) ? keyCode : nil
    }

    /// A non-modifier key went down. True when that makes the held press a
    /// combo. It reports once per press.
    mutating func keyDown() -> Bool {
        guard heldKeyCode != nil else { return false }
        heldKeyCode = nil
        return true
    }

    /// A modifier changed. `isHandsFreeRelease` says whether the event
    /// matches the hands-free binding's release. Returns true when it was the
    /// tracked key's own release, which the tap consumes. Tracking also ends
    /// once no modifier of that kind is left down (Right Option let go under
    /// a held Left Option, then Left Option let go).
    mutating func flagsChanged(keyCode: UInt32, modifiers: UInt32, isHandsFreeRelease: Bool) -> Bool {
        guard let heldKeyCode else { return false }
        if heldKeyCode == keyCode, isHandsFreeRelease {
            self.heldKeyCode = nil
            return true
        }
        if let mask = PhysicalDictationTriggerPreferences.primaryModifierMask(for: heldKeyCode),
           modifiers & mask == 0 {
            self.heldKeyCode = nil
        }
        return false
    }

    /// The tap was off, so the release may have been missed.
    mutating func reset() {
        heldKeyCode = nil
    }
}

/// A Push to Talk modifier that other shortcuts share (Right Option vs
/// Option+M) fires on press, so a combo key can only arrive after the start.
/// Only a key inside the chord window counts as a combo; that's the window a
/// delayed press used to wait out. Any later key is typing during a hold and
/// must never drop the take.
struct PushToTalkModifierComboWindow {
    private var tracker = HandsFreeModifierComboTracker()
    private var deadline: TimeInterval = -.infinity

    mutating func firedOnPress(keyCode: UInt32, at uptime: TimeInterval, window: TimeInterval) {
        tracker.firedOnPress(keyCode: keyCode, sharesModifier: true)
        deadline = uptime + window
    }

    /// A non-modifier key went down. True when it makes the press a combo.
    /// Either way the press stops being followed.
    mutating func keyDown(at uptime: TimeInterval) -> Bool {
        tracker.keyDown() && uptime <= deadline
    }

    /// A modifier changed; ends the tracking on the key's own release. The
    /// release itself still belongs to Push to Talk.
    mutating func flagsChanged(keyCode: UInt32, modifiers: UInt32, isPushToTalkRelease: Bool) {
        _ = tracker.flagsChanged(keyCode: keyCode, modifiers: modifiers, isHandsFreeRelease: isPushToTalkRelease)
    }

    mutating func reset() {
        tracker.reset()
    }
}

enum PhysicalShortcutMatcher {
    /// A typed key this recent means the user is mid-typing, where a
    /// hands-free modifier press is likely the start of a combo (typing é
    /// with Option+E) rather than a dictation tap.
    static let typingWindowForModifierCombos: TimeInterval = 1.0

    /// Whether a hands-free or Push to Talk modifier that other shortcuts
    /// also use in combos (Right Option vs Option+M) fires on press instead
    /// of on release (hands-free) or after the chord delay (Push to Talk).
    /// Waiting for release costs the whole time the key is held, so a start
    /// fires on press unless a key was typed just before. If a combo key does
    /// follow while it's held, the detector reports `.comboInterrupted` and
    /// the just-started dictation is dropped quietly.
    ///
    /// A press during a dictation stops and pastes it, which a combo can't
    /// undo, so that one still waits for release.
    static func firesSharedModifierOnPress(
        secondsSinceLastTypedKey: TimeInterval,
        isDictating: Bool
    ) -> Bool {
        !isDictating && secondsSinceLastTypedKey >= typingWindowForModifierCombos
    }

    /// Gates queued physical shortcut callbacks to the registered-hotkey window.
    /// Presses are dropped once `unregisterHotkey()` clears routing (so a late
    /// queued MainActor Task can't start dictation or toggle a meeting during
    /// wake recovery or shutdown); releases and combo drops still pass through
    /// so a take that already started can end cleanly.
    static func shouldRoute(
        _ action: PhysicalShortcutAction,
        phase: PhysicalShortcutPhase,
        isHotkeyRoutingActive: Bool
    ) -> Bool {
        if phase == .press {
            return isHotkeyRoutingActive
        }
        return true
    }

    static func shouldActivateDelayedModifierPress(
        current: DelayedModifierShortcutPress?,
        expected: DelayedModifierShortcutPress
    ) -> Bool {
        current == expected
    }

    static func shouldSynthesizePushToTalkRelease(
        activeKeyCode: UInt32?,
        isPhysicallyDown: (UInt32) -> Bool
    ) -> Bool {
        guard let activeKeyCode else { return false }
        return !isPhysicallyDown(activeKeyCode)
    }

    static func matchingKeyDownShortcut(
        _ shortcuts: [PhysicalShortcutBinding],
        keyCode: UInt32,
        modifiers: UInt32
    ) -> PhysicalShortcutBinding? {
        shortcuts.first {
            PhysicalDictationTriggerPreferences.matchesKeyDown($0.binding, keyCode: keyCode, modifiers: modifiers)
        }
    }

    static func matchingFlagsChangedPressShortcut(
        _ shortcuts: [PhysicalShortcutBinding],
        keyCode: UInt32,
        modifiers: UInt32
    ) -> PhysicalShortcutBinding? {
        if let exact = shortcuts.first(where: {
            $0.binding.keyCode == keyCode
                && PhysicalDictationTriggerPreferences.matchesFlagsChangedPress($0.binding, keyCode: keyCode, modifiers: modifiers)
        }) {
            return exact
        }

        return shortcuts.first {
            PhysicalDictationTriggerPreferences.matchesFlagsChangedPress($0.binding, keyCode: keyCode, modifiers: modifiers)
        }
    }

    static func matchesRelease(
        for action: PhysicalShortcutAction,
        in shortcuts: [PhysicalShortcutBinding],
        keyCode: UInt32,
        modifiers: UInt32
    ) -> Bool {
        guard let shortcut = shortcuts.first(where: { $0.action == action }) else { return false }
        return PhysicalDictationTriggerPreferences.matchesFlagsChangedRelease(
            shortcut.binding,
            keyCode: keyCode,
            modifiers: modifiers
        )
    }

    /// Whether a Push to Talk release ends the hold of `activeKeyCode`. Caps
    /// Lock latches: each press sends one flagsChanged and letting go sends
    /// nothing, so the next Caps Lock event is the release.
    static func isPushToTalkRelease(
        activeKeyCode: UInt32?,
        keyCode: UInt32,
        modifiers: UInt32,
        in shortcuts: [PhysicalShortcutBinding]
    ) -> Bool {
        guard let activeKeyCode, activeKeyCode == keyCode else { return false }
        if PhysicalDictationTriggerPreferences.isLatchedKey(keyCode) { return true }
        return matchesRelease(for: .dictationPushToTalk, in: shortcuts, keyCode: keyCode, modifiers: modifiers)
    }

    /// Whether a dictation modifier press can turn out to be a combo, so it
    /// gets the chord window and the mid-typing wait. True when another
    /// shortcut uses the modifier (Right Option vs Option+M), and always for
    /// Option, which composes characters (é is Option+E) whatever the
    /// Meetings key is.
    static func dictationModifierFormsCombos(
        _ keyCode: UInt32,
        in shortcuts: [PhysicalShortcutBinding],
        excluding action: PhysicalShortcutAction
    ) -> Bool {
        hasChordUsingModifier(keyCode, in: shortcuts, excluding: action)
            || PhysicalDictationTriggerPreferences.primaryModifierMask(for: keyCode) == PhysicalDictationTriggerModifiers.option
    }

    /// A bare-modifier Meetings key waits for a clean release, so Option+arrow
    /// or Fn+arrow typed with it never toggles a meeting. Caps Lock latches
    /// and sends no release, so it still fires on press.
    static func meetingModifierFiresOnPress(keyCode: UInt32) -> Bool {
        PhysicalDictationTriggerPreferences.isLatchedKey(keyCode)
    }

    /// The release phase for a Push to Talk key let go while its delayed
    /// press was still pending. Timed from the press on the tap thread, so a
    /// late main thread can't turn a hold into a tap.
    static func pendingPushToTalkReleasePhase(
        pressedAt pressUptime: TimeInterval,
        releasedAt releaseUptime: TimeInterval
    ) -> PhysicalShortcutPhase {
        var tracker = PushToTalkTapTracker()
        tracker.pressed(at: pressUptime)
        return pushToTalkReleasePhase(tracker.release(at: releaseUptime))
    }

    static func pushToTalkReleasePhase(_ release: DictationKeyRelease) -> PhysicalShortcutPhase {
        switch release {
        case .tap: return .tapRelease
        case .hold: return .release
        case .chord: return .chordRelease
        }
    }

    static func hasChordUsingModifier(
        _ keyCode: UInt32,
        in shortcuts: [PhysicalShortcutBinding],
        excluding action: PhysicalShortcutAction
    ) -> Bool {
        guard let modifier = PhysicalDictationTriggerPreferences.primaryModifierMask(for: keyCode) else {
            return false
        }

        return shortcuts.contains {
            $0.action != action
                && !PhysicalDictationTriggerPreferences.isModifierKey($0.binding.keyCode)
                && ($0.binding.modifiers & modifier) != 0
        }
    }
}

extension PhysicalShortcutAction {
    /// The repeat-guard bucket for this action's press, or nil when its press
    /// is never debounced. Each toggle action has its own bucket, so a meeting
    /// press right after a dictation press still goes through. Push-to-talk
    /// has none: its release is paired to the physical key hold, and a
    /// swallowed press would leave a release with nothing to stop.
    var hotkeyDebounceID: String? {
        switch self {
        case .dictationPushToTalk: return nil
        case .dictationHandsFree: return "dictation_hands_free"
        case .meeting: return "meeting_physical_trigger"
        }
    }
}

/// Drops rapid repeat presses of the same shortcut so Carbon/CGEventTap
/// double-fires can't race session start/stop. `now` is a monotonic uptime
/// (`ProcessInfo.systemUptime`), so a wall-clock jump can't block presses.
struct HotkeyActionDebouncer {
    let interval: TimeInterval
    private var lastAcceptedUptimeByID: [String: TimeInterval] = [:]

    init(interval: TimeInterval = TranscriptedConstants.hotkeyActionDebounceInterval) {
        self.interval = interval
    }

    /// True when the press should go through. Actions without a debounce ID
    /// always go through and leave no trace.
    mutating func shouldAccept(_ action: PhysicalShortcutAction, now: TimeInterval) -> Bool {
        guard let id = action.hotkeyDebounceID else { return true }
        let elapsed = now - (lastAcceptedUptimeByID[id] ?? 0)
        guard elapsed >= interval else { return false }
        lastAcceptedUptimeByID[id] = now
        return true
    }
}

extension PhysicalShortcutMatcher {
    /// The binding snapshot the event tap matches against. Meetings is
    /// always there unless it now collides with the dictation F-key (F8 vs
    /// Fn+F8); the dictation key comes first, only while dictation
    /// shortcuts are on. Built once per
    /// (re)configure, never per keystroke.
    static func configuredBindings(userDefaults: UserDefaults = .standard) -> [PhysicalShortcutBinding] {
        // No paste-last-dictation shortcut: it was dropped from Settings,
        // and a global chord nobody can see or change shouldn't stay live.
        let meeting = PhysicalDictationTriggerPreferences.meetingBinding(userDefaults: userDefaults)
        var dictation: PhysicalShortcutBinding?

        if HotkeyPreferences.dictationShortcutsEnabled(userDefaults: userDefaults) {
            // One dictation key. Tap to toggle runs it through the hands-free
            // path; the other behaviors are Push to Talk, where Hold or tap
            // keeps listening after a quick tap (DictationHotkeyRouter).
            let behavior = HotkeyPreferences.dictationKeyBehavior(userDefaults: userDefaults)
            dictation = PhysicalShortcutBinding(
                action: behavior == .tapToToggle ? .dictationHandsFree : .dictationPushToTalk,
                binding: PhysicalDictationTriggerPreferences.pushToTalkBinding(userDefaults: userDefaults)
            )
        }
        return configuredBindings(dictation: dictation, meeting: meeting)
    }

    /// The Meetings key label the menu bar shows: empty when the tap doesn't
    /// install it (a stored clash with the dictation key), as the dictation
    /// label is empty while dictation shortcuts are off.
    static func registeredMeetingShortcutDisplay(userDefaults: UserDefaults = .standard) -> String {
        guard let meeting = configuredBindings(userDefaults: userDefaults).first(where: { $0.action == .meeting }) else {
            return ""
        }
        return PhysicalDictationTriggerPreferences.displayString(for: meeting.binding)
    }

    /// The same registration assembly, with values supplied directly so callers
    /// can reason about the installed bindings without reading preferences.
    static func configuredBindings(
        dictation: PhysicalShortcutBinding?,
        meeting: PhysicalDictationTriggerBinding
    ) -> [PhysicalShortcutBinding] {
        var bindings: [PhysicalShortcutBinding] = []
        if let dictation {
            bindings.append(dictation)
            // F8 vs Fn+F8 now compare equal. Installing both would make
            // `.first` matching leave meetings silently dead. Settings
            // shows `storedClashReason` so the user can pick a free key.
            if PhysicalDictationTriggerPreferences.storedClashReason(
                dictation: dictation.binding,
                meeting: meeting
            ) != nil {
                return bindings
            }
        }

        bindings.append(PhysicalShortcutBinding(action: .meeting, binding: meeting))
        return bindings
    }

    /// Whether a key is still held, for recovery after the tap was off. A
    /// modifier key reads its modifier family flag (either Option key keeps
    /// Option down); any other key reads its own key state.
    static func isPhysicalKeyDown(
        _ keyCode: UInt32,
        modifierFlags: UInt32,
        keyState: (UInt32) -> Bool
    ) -> Bool {
        if PhysicalDictationTriggerPreferences.isModifierKey(keyCode),
           let modifier = PhysicalDictationTriggerPreferences.primaryModifierMask(for: keyCode) {
            return (modifierFlags & modifier) != 0
        }
        return keyState(keyCode)
    }

    struct TapDisabledReconciliation: Equatable {
        let activePushToTalkKeyCode: UInt32?
        let consumedKeyCodes: Set<UInt32>
        /// The push-to-talk key was let go while the tap was off, so the
        /// detector must send the release it missed.
        let synthesizesPushToTalkRelease: Bool
    }

    /// Detector state after macOS turned the event tap off
    /// (`tapDisabledByTimeout` / `tapDisabledByUserInput`). Any keyUp in that
    /// window was missed: a push-to-talk key that's no longer down gets a
    /// synthesized release, and consumed keys that are no longer down are
    /// forgotten so their next press isn't swallowed.
    static func reconcileAfterTapDisabled(
        activePushToTalkKeyCode: UInt32?,
        consumedKeyCodes: Set<UInt32>,
        isPhysicallyDown: (UInt32) -> Bool
    ) -> TapDisabledReconciliation {
        var activeKeyCode = activePushToTalkKeyCode
        var consumed = consumedKeyCodes
        var synthesizesRelease = false

        if shouldSynthesizePushToTalkRelease(
            activeKeyCode: activeKeyCode,
            isPhysicallyDown: isPhysicallyDown
        ), let releasedKeyCode = activeKeyCode {
            activeKeyCode = nil
            consumed.remove(releasedKeyCode)
            synthesizesRelease = true
        }

        return TapDisabledReconciliation(
            activePushToTalkKeyCode: activeKeyCode,
            consumedKeyCodes: consumed.filter { isPhysicallyDown($0) },
            synthesizesPushToTalkRelease: synthesizesRelease
        )
    }
}

/// Status text for the physical shortcut event tap.
enum PhysicalShortcutTriggerStatus {
    /// Shown when the tap can't start because Accessibility isn't granted.
    /// The menu bar matches on it to offer the Accessibility pane.
    static let accessibilityPermissionErrorMessage = "Shortcut trigger needs Accessibility permission"
    static let failedToStartMessage = "Shortcut trigger failed to start"

    /// Why the tap couldn't be created.
    static func tapCreateFailureMessage(accessibilityGranted: Bool) -> String {
        accessibilityGranted ? failedToStartMessage : accessibilityPermissionErrorMessage
    }

    /// Only a missing Accessibility grant is worth polling for: once it's
    /// granted the engine re-registers without waiting for wake or relaunch.
    static func retriesAfterAccessibilityGrant(registrationError: String?) -> Bool {
        registrationError == accessibilityPermissionErrorMessage
    }

    /// The one banner the menu bar shows. A registration failure wins; the
    /// Fn conflict is advisory and only matters while dictation shortcuts are
    /// on. It never counts as a registration failure, so wake recovery
    /// (which reads the registration error) doesn't retry over it.
    static func bannerMessage(
        registrationError: String?,
        dictationShortcutsEnabled: Bool,
        functionKeyConflictWarning: String?
    ) -> String? {
        registrationError ?? (dictationShortcutsEnabled ? functionKeyConflictWarning : nil)
    }
}
