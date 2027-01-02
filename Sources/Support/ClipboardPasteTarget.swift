// ClipboardPasteTarget.swift
// The pasteboard seam the paster writes through, the layout-aware Cmd+V it
// posts, and the app a dictation should paste into. Split out of
// ClipboardRestoringTextPaster.swift.

import AppKit
import ApplicationServices
import Carbon
import Foundation

@MainActor
protocol ClipboardPasteboard: AnyObject {
    var changeCount: Int { get }
    var pasteboardItems: [NSPasteboardItem]? { get }

    @discardableResult
    func clearContents() -> Int

    @discardableResult
    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool

    func string(forType dataType: NSPasteboard.PasteboardType) -> String?

    @discardableResult
    func writePasteboardItems(_ items: [NSPasteboardItem]) -> Bool
}

extension NSPasteboard: ClipboardPasteboard {
    @discardableResult
    func writePasteboardItems(_ items: [NSPasteboardItem]) -> Bool {
        writeObjects(items)
    }
}

func postClipboardPasteShortcut() -> Bool {
    let pasteKeyCode = currentShortcutKeyCode(for: .paste)
    guard let vDown = CGEvent(keyboardEventSource: nil, virtualKey: pasteKeyCode, keyDown: true),
          let vUp = CGEvent(keyboardEventSource: nil, virtualKey: pasteKeyCode, keyDown: false) else {
        return false
    }

    vDown.flags = .maskCommand
    vDown.post(tap: .cghidEventTap)

    vUp.flags = .maskCommand
    vUp.post(tap: .cghidEventTap)

    return true
}

/// Keys the mic button presses for other apps. They carry a mark, so a chord
/// that is also one of Transcripted's own shortcuts can't trigger it.
enum MicButtonKeystroke {
    private static let mark: Int64 = 0x5452_4D42

    static func isOurs(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == mark
    }

    /// Down, then up. A lone modifier (Right Option) goes down with its own
    /// flag set and comes up with it clear, which is how apps tell it was
    /// pressed.
    static func events(for shortcut: PhysicalDictationTriggerBinding) -> [CGEvent] {
        let flags = PhysicalDictationTriggerPreferences.eventFlags(for: shortcut.modifiers)
        let isModifier = PhysicalDictationTriggerPreferences.isModifierKey(shortcut.keyCode)
        return [true, false].compactMap { isDown in
            guard let event = CGEvent(
                keyboardEventSource: nil, virtualKey: CGKeyCode(shortcut.keyCode), keyDown: isDown
            ) else { return nil }
            if !isModifier {
                event.flags = flags
            } else if isDown {
                event.flags.formUnion(flags)
            }
            event.setIntegerValueField(.eventSourceUserData, value: mark)
            return event
        }
    }

    static func post(_ shortcut: PhysicalDictationTriggerBinding) -> Bool {
        let events = events(for: shortcut)
        guard events.count == 2 else { return false }
        events.forEach { $0.post(tap: .cghidEventTap) }
        return true
    }

    static func postReturn() -> Bool {
        post(PhysicalDictationTriggerBinding(keyCode: UInt32(kVK_Return)))
    }

    /// ⌘Z, for taking back a pasted dictation.
    static func postUndo() -> Bool {
        post(PhysicalDictationTriggerBinding(
            keyCode: UInt32(currentShortcutKeyCode(for: .undo)), modifiers: PhysicalDictationTriggerModifiers.command
        ))
    }
}

/// A ⌘ shortcut Transcripted posts, by the letter it needs. Z sits elsewhere
/// on German keyboards, and V elsewhere on Dvorak.
enum PostedCommandShortcut: Hashable {
    case paste
    case undo

    var ansiKeyCode: Int { self == .paste ? kVK_ANSI_V : kVK_ANSI_Z }
    var letters: (lower: UniChar, upper: UniChar) { self == .paste ? (0x76, 0x56) : (0x7A, 0x5A) }
}

private func currentShortcutKeyCode(for shortcut: PostedCommandShortcut) -> CGKeyCode {
    guard let inputSource = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
        return CGKeyCode(shortcut.ansiKeyCode)
    }
    return shortcutKeyCode(for: shortcut, in: inputSource) ?? CGKeyCode(shortcut.ansiKeyCode)
}

private final class ShortcutKeyCodeCache: @unchecked Sendable {
    struct Key: Hashable {
        let shortcut: PostedCommandShortcut
        let inputSourceID: String
        let keyboardType: UInt32
    }

    static let shared = ShortcutKeyCodeCache()

    private let lock = NSLock()
    private var entries: [Key: CGKeyCode?] = [:]

    func cachedKeyCode(for key: Key) -> (hit: Bool, value: CGKeyCode?) {
        lock.lock()
        defer { lock.unlock() }
        guard let value = entries[key] else { return (false, nil) }
        return (true, value)
    }

    func store(_ value: CGKeyCode?, for key: Key) {
        lock.lock()
        entries[key] = value
        lock.unlock()
    }
}

/// The keycode that types the shortcut's letter in this layout. It's posted with Command held, so look
/// in the layout's Command table first: "Dvorak - QWERTY Cmd" swaps to QWERTY under Command,
/// and its unmodified "v" key would arrive as Cmd+. instead. Layouts without that Latin letter
/// under Command fall back to the unmodified table.
func shortcutKeyCode(for shortcut: PostedCommandShortcut, in inputSource: TISInputSource) -> CGKeyCode? {
    let keyboardType = UInt32(LMGetKbdType())
    let cacheKey: ShortcutKeyCodeCache.Key? = TISGetInputSourceProperty(
        inputSource,
        kTISPropertyInputSourceID
    ).map { rawID in
        ShortcutKeyCodeCache.Key(
            shortcut: shortcut,
            inputSourceID: unsafeBitCast(rawID, to: CFString.self) as String,
            keyboardType: keyboardType
        )
    }
    if let cacheKey {
        let cached = ShortcutKeyCodeCache.shared.cachedKeyCode(for: cacheKey)
        if cached.hit {
            return cached.value
        }
    }

    guard let layoutProperty = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData) else {
        return nil
    }

    let layoutData = unsafeBitCast(layoutProperty, to: CFData.self)
    guard let layoutBytes = CFDataGetBytePtr(layoutData) else { return nil }
    let keyboardLayout = UnsafeRawPointer(layoutBytes).assumingMemoryBound(to: UCKeyboardLayout.self)
    let commandKeyState = UInt32((cmdKey >> 8) & 0xFF)
    let resolved = keyCodeProducing(shortcut, in: keyboardLayout, modifierKeyState: commandKeyState, keyboardType: keyboardType)
        ?? keyCodeProducing(shortcut, in: keyboardLayout, modifierKeyState: 0, keyboardType: keyboardType)
    if let cacheKey {
        ShortcutKeyCodeCache.shared.store(resolved, for: cacheKey)
    }
    return resolved
}

private func keyCodeProducing(
    _ shortcut: PostedCommandShortcut,
    in keyboardLayout: UnsafePointer<UCKeyboardLayout>,
    modifierKeyState: UInt32,
    keyboardType: UInt32
) -> CGKeyCode? {
    let letters = shortcut.letters
    func matches(_ keyCode: UInt16) -> Bool {
        var deadKeyState: UInt32 = 0
        var actualLength = 0
        var chars: (UniChar, UniChar, UniChar, UniChar) = (0, 0, 0, 0)
        let status = withUnsafeMutablePointer(to: &chars) { ptr in
            ptr.withMemoryRebound(to: UniChar.self, capacity: 4) { buf in
                UCKeyTranslate(
                    keyboardLayout,
                    keyCode,
                    UInt16(kUCKeyActionDown),
                    modifierKeyState,
                    keyboardType,
                    OptionBits(kUCKeyTranslateNoDeadKeysBit),
                    &deadKeyState,
                    4,
                    &actualLength,
                    buf
                )
            }
        }
        return status == noErr && actualLength == 1 && (chars.0 == letters.lower || chars.0 == letters.upper)
    }

    let ansiKeyCode = UInt16(shortcut.ansiKeyCode)
    if matches(ansiKeyCode) {
        return CGKeyCode(ansiKeyCode)
    }
    for keyCode in UInt16(0)..<UInt16(128) where keyCode != ansiKeyCode {
        if matches(keyCode) {
            return CGKeyCode(keyCode)
        }
    }

    return nil
}

enum ClipboardTargetActivationPolicy {
    /// Pure wait decision used by `waitForTargetActivation`: keep waiting only while the
    /// target is not yet frontmost AND the elapsed time has not reached the timeout.
    static func shouldWait(targetIsFrontmost: Bool, elapsed: TimeInterval, timeout: TimeInterval) -> Bool {
        guard !targetIsFrontmost else { return false }
        return elapsed < timeout
    }
}

/// Dictating into one of Transcripted's own text fields: setup's practice
/// field, search, rename, the feedback composer. A posted ⌘V reaches this
/// process only after paste-back's confirmation wait returns (the wait holds
/// the main thread, and AppKit dispatches the key event after it), so nothing
/// could confirm it: every own-window take ended "Not pasted" and saved as
/// copied, and the words landed a moment later anyway. Inside this process
/// the words go straight into the focused field instead, which is a delivery
/// we can see. Other apps keep the ⌘V path and its checks unchanged.
@MainActor
enum OwnWindowTextDelivery {
    static func targetsThisProcess(
        _ target: DictationPasteTarget?,
        processIdentifier: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> Bool {
        guard let targetProcessIdentifier = target?.processIdentifier else { return false }
        return targetProcessIdentifier == processIdentifier
    }

    /// The focused field in Transcripted's key window, while Transcripted is
    /// the active app. False (nothing inserted) for anything else.
    static func insertIntoFocusedField(_ text: String) -> Bool {
        guard let app = NSApp, app.isActive else { return false }
        return insert(text, into: app.keyWindow?.firstResponder)
    }

    /// Text fields edit through their field editor, an `NSTextView`, and
    /// SwiftUI's `TextField` / `TextEditor` are built on the same. Inserting
    /// at the selection is what a paste does, undo included. True only when
    /// the field's text actually changed.
    static func insert(_ text: String, into responder: NSResponder?) -> Bool {
        guard !text.isEmpty, let textView = responder as? NSTextView, textView.isEditable else { return false }
        let before = textView.string
        textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        return textView.string != before
    }
}

struct DictationPasteTarget: Equatable {
    let processIdentifier: pid_t?
    let bundleIdentifier: String?

    static func capture(sourceApp: NSRunningApplication?) -> DictationPasteTarget? {
        guard let sourceApp else { return nil }
        return DictationPasteTarget(processIdentifier: sourceApp.processIdentifier, bundleIdentifier: nil)
    }

    /// The person can change apps while recording. Once Stop is accepted, only
    /// this PID can receive the automatic paste, however long recognition takes.
    static func atStop(
        frontmostPID: pid_t?, ownPID: pid_t, previous: DictationPasteTarget?
    ) -> DictationPasteTarget? {
        guard let frontmostPID, frontmostPID > 0 else { return nil }
        if frontmostPID == ownPID || frontmostPID == previous?.processIdentifier { return previous }
        return DictationPasteTarget(processIdentifier: frontmostPID, bundleIdentifier: nil)
    }

    func matchesCurrentFrontmostApp() -> Bool {
        guard let frontmostApp = NSWorkspace.shared.frontmostApplication else {
            return false
        }
        // Compare PID first so hot paste-activation polls never trigger a
        // synchronous LaunchServices bundleIdentifier lookup when PID already
        // decides the match.
        return matches(
            processIdentifier: frontmostApp.processIdentifier,
            readBundleIdentifier: { frontmostApp.bundleIdentifier }
        )
    }

    /// A launcher panel can take focus without becoming frontmost. When
    /// Stop identified a field, a PID alone cannot confirm the destination.
    func ownsFocusedElement(
        focusedProcessIdentifier: pid_t?, expectedField: CFTypeRef? = nil, focusedField: CFTypeRef? = nil
    ) -> Bool {
        if let expectedField {
            guard let focusedField, CFEqual(expectedField, focusedField) else { return false }
        }
        guard let processIdentifier, let focusedProcessIdentifier else { return true }
        return processIdentifier == focusedProcessIdentifier
    }

    func ownsCurrentFocusedElement(expectedField: AXUIElement?) -> Bool {
        let focused = FocusedTextPasteConfirmationPolicy.boundedFocusedElement(
            systemWide: AXUIElementCreateSystemWide()
        )
        let focusedPID = focused.flatMap { element -> pid_t? in
            var pid: pid_t = 0
            return AXUIElementGetPid(element, &pid) == .success ? pid : nil
        }
        return ownsFocusedElement(
            focusedProcessIdentifier: focusedPID, expectedField: expectedField, focusedField: focused
        )
    }

    func matches(processIdentifier currentProcessIdentifier: pid_t?, bundleIdentifier currentBundleIdentifier: String?) -> Bool {
        matches(
            processIdentifier: currentProcessIdentifier,
            readBundleIdentifier: { currentBundleIdentifier }
        )
    }

    func matches(
        processIdentifier currentProcessIdentifier: pid_t?,
        readBundleIdentifier: () -> String?
    ) -> Bool {
        if let processIdentifier, let currentProcessIdentifier {
            return processIdentifier == currentProcessIdentifier
        }
        if let bundleIdentifier, let currentBundleIdentifier = readBundleIdentifier() {
            return bundleIdentifier == currentBundleIdentifier
        }
        return false
    }
}
