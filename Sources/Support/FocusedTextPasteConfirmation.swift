// FocusedTextPasteConfirmation.swift
// Accessibility checks that tell whether a paste landed in the focused text
// element: the confirmation policy, the AX change observer, and the capture
// the paster reads before and after Cmd+V. Split out of
// ClipboardRestoringTextPaster.swift.

import AppKit
import ApplicationServices
import Foundation

enum FocusedTextPasteConfirmationPolicy {
    /// Accessibility clients can otherwise block for several seconds when an editor is
    /// briefly busy applying a paste (Notes is a common example). Confirmation is a
    /// best-effort signal and must never stall delivery or the target application.
    private static let messagingTimeout: Float = 0.05

    /// The focused UI element, with every AX read on it and on the system-wide
    /// element bounded by `messagingTimeout`. Returns nil when the focused-element
    /// attribute isn't an AXUIElement: AXUIElement is a toll-free-bridged CF opaque
    /// type, so Swift can't runtime-check `as?`/`as!` against it (the compiler treats
    /// the downcast as unconditionally successful), and CFGetTypeID is the actual
    /// safety net before the value goes to AX APIs that assume its type.
    static func boundedFocusedElement(
        systemWide: AXUIElement,
        setMessagingTimeout: (AXUIElement, Float) -> Void = { element, timeout in
            AXUIElementSetMessagingTimeout(element, timeout)
        },
        copyFocusedElement: (AXUIElement) -> CFTypeRef? = { systemWide in
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                systemWide,
                kAXFocusedUIElementAttribute as CFString,
                &value
            ) == .success else { return nil }
            return value
        }
    ) -> AXUIElement? {
        setMessagingTimeout(systemWide, messagingTimeout)
        guard let focusedElement = copyFocusedElement(systemWide) else { return nil }
        // This file is compiled directly into the fast-test binary without the
        // TranscriptedCore module's search path (see APP_SOURCES in scripts/entrypoints/run-tests.sh),
        // so the app logger isn't available here; this follows the same
        // fputs(..., stderr) idiom Sources/Observability/AppLogSink.swift falls back to.
        guard CFGetTypeID(focusedElement) == AXUIElementGetTypeID() else {
            fputs("⚠️ ClipboardRestoringTextPaster | focused UI element attribute returned an unexpected CF type (expected AXUIElement)\n", stderr)
            return nil
        }
        let element = focusedElement as! AXUIElement
        setMessagingTimeout(element, messagingTimeout)
        return element
    }

    /// Roles where a paste can't land: a web page body, plain text, links,
    /// images, and controls like buttons and menus. Any of them still counts
    /// as text entry when its value is settable or it sits inside an editable
    /// region. A selection range is no signal: web pages report one on plain,
    /// uneditable text.
    ///
    /// Containers stay out on purpose. A selected spreadsheet cell (Numbers,
    /// Excel, Sheets) reports AXCell, AXRow or AXTable, and GPU terminals
    /// (kitty, Alacritty, Ghostty, Warp) report their window or a group, yet
    /// all of them take a paste. Refuting those told people "Not pasted" after
    /// the text landed.
    private static let nonTextEntryRoles: Set<String> = [
        "AXWebArea", "AXStaticText", "AXLink", "AXImage",
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXDisclosureTriangle", "AXSlider",
        "AXMenu", "AXMenuItem", "AXMenuBar", "AXMenuBarItem", "AXToolbar",
    ]

    /// True only when the focus plainly can't take text. An unknown role
    /// never counts, so an app that exposes little to Accessibility keeps
    /// today's likely-paste behavior.
    static func isClearlyNotTextEntry(
        role: String?,
        valueIsSettable: @autoclosure () -> Bool,
        hasEditableAncestor: @autoclosure () -> Bool
    ) -> Bool {
        guard let role, nonTextEntryRoles.contains(role) else { return false }
        return !valueIsSettable() && !hasEditableAncestor()
    }

    struct SelectionRange: Equatable {
        let location: Int
        let length: Int
    }

    static func observableString(from value: Any?) -> String? {
        if let string = value as? String {
            return string
        }
        if let attributedString = value as? NSAttributedString {
            return attributedString.string
        }
        return nil
    }

    static func didObservePaste(
        initialValue: String?,
        currentValue: String?,
        pastedText: String,
        replacedSelectionLength: Int = 0
    ) -> Bool {
        didObservePaste(
            initialValue: initialValue,
            currentValue: currentValue,
            pastedText: pastedText,
            replacedSelectionLength: replacedSelectionLength,
            normalizedInitialProvider: nil,
            normalizedPasteProvider: nil
        )
    }

    static func didObservePaste(
        initialValue: String?,
        currentValue: String?,
        pastedText: String,
        replacedSelectionLength: Int = 0,
        normalizedInitialProvider: (() -> String)?,
        normalizedPasteProvider: (() -> String)?
    ) -> Bool {
        guard let initialValue,
              let currentValue,
              currentValue != initialValue,
              !pastedText.isEmpty else {
            return false
        }

        let pastedUTF16 = pastedText.utf16.count
        let expectedLengthChange = pastedUTF16 - max(0, replacedSelectionLength)
        let observedLengthChange = currentValue.utf16.count - initialValue.utf16.count
        let tolerance = max(2, pastedUTF16 / 20)
        if abs(observedLengthChange - expectedLengthChange) <= tolerance {
            return true
        }

        let normalizedPaste = normalizedPasteProvider?() ?? normalizedForConfirmation(pastedText)
        guard !normalizedPaste.isEmpty else {
            return false
        }

        if currentValue.utf8.count > 2048,
           initialValue.utf8.count > 2048,
           let windowContainsPaste = currentDiffWindowContainsNormalizedPaste(
               initialValue: initialValue,
               currentValue: currentValue,
               normalizedPaste: normalizedPaste
           ) {
            guard windowContainsPaste else {
                return false
            }
            let normalizedInitial = normalizedInitialProvider?() ?? normalizedForConfirmation(initialValue)
            return !normalizedInitial.contains(normalizedPaste)
        }

        let normalizedCurrent = normalizedForConfirmation(currentValue)
        guard normalizedCurrent.contains(normalizedPaste) else {
            return false
        }
        let normalizedInitial = normalizedInitialProvider?() ?? normalizedForConfirmation(initialValue)
        return !normalizedInitial.contains(normalizedPaste)
    }

    static func didObserveSelectionPaste(
        initialRange: SelectionRange?,
        currentRange: SelectionRange?,
        pastedText: String,
        clipboardWasRead: Bool
    ) -> Bool {
        guard clipboardWasRead,
              let initialRange,
              let currentRange,
              !pastedText.isEmpty,
              currentRange.length == 0 else {
            return false
        }

        let expectedCursorLocation = initialRange.location + pastedText.utf16.count
        let tolerance = max(2, pastedText.utf16.count / 20)
        return abs(currentRange.location - expectedCursorLocation) <= tolerance
    }

    static func didObserveTargetChange(
        pasteDispatchedAt: CFAbsoluteTime,
        clipboardReadAt: CFAbsoluteTime?,
        targetChangedAt: CFAbsoluteTime?
    ) -> Bool {
        guard let clipboardReadAt,
              let targetChangedAt,
              clipboardReadAt >= pasteDispatchedAt,
              targetChangedAt >= clipboardReadAt else {
            return false
        }
        return targetChangedAt - clipboardReadAt <= 1.0
    }

    /// The borrowed clipboard is a lazy provider, so its first read after Cmd+V
    /// is almost always the frontmost target's own paste handler. That is not
    /// proof (the read is not tied to a process), but a frontmost target that
    /// reads within `window` most likely pasted. A read long after it looks
    /// like a clipboard manager and does not count. Reads from other apps are
    /// served (and stamped) on our main run loop, which does not spin between
    /// writing the clipboard and Cmd+V, so the "before Cmd+V" case mostly
    /// catches same-process reads; the TransientType marker is what keeps
    /// well-behaved clipboard managers from reading at all.
    static func didObserveLikelyPaste(
        pasteDispatchedAt: CFAbsoluteTime,
        clipboardReadAt: CFAbsoluteTime?,
        window: TimeInterval = TranscriptedConstants.clipboardLikelyPasteReadWindow
    ) -> Bool {
        guard let clipboardReadAt, clipboardReadAt >= pasteDispatchedAt else {
            return false
        }
        return clipboardReadAt - pasteDispatchedAt <= window
    }

    /// Whether a target that can confirm over Accessibility may still end the
    /// confirmation wait on its quick clipboard read. Only when the caller says
    /// nothing after the paste needs a confirmed one (a dictation with Auto
    /// Enter not expected), and only for a read that makes the paste a likely
    /// one anyway: right after Cmd+V, into a focus that could take text.
    static func endsWaitOnLikelyPaste(
        callerAllows: Bool,
        focusRefutesPaste: Bool,
        pasteDispatchedAt: CFAbsoluteTime,
        clipboardReadAt: CFAbsoluteTime?
    ) -> Bool {
        guard callerAllows, !focusRefutesPaste else { return false }
        return didObserveLikelyPaste(pasteDispatchedAt: pasteDispatchedAt, clipboardReadAt: clipboardReadAt)
    }

    /// The restore delay after a likely paste. When the wait ended early on the
    /// read, the part of the wait it skipped is added back, so the user's
    /// clipboard comes back about when it would after a full wait: a few ms
    /// sooner, or up to ~300 ms sooner when the full wait's last Accessibility
    /// checks would have stalled.
    static func likelyPasteRestoreDelay(fallbackDelay: UInt64, unusedWait: TimeInterval) -> UInt64 {
        guard unusedWait.isFinite, unusedWait > 0 else { return fallbackDelay }
        let extra = UInt64((min(unusedWait, 60) * 1_000_000_000).rounded())
        let (delay, overflowed) = fallbackDelay.addingReportingOverflow(extra)
        return overflowed ? .max : delay
    }

    static func normalizedForConfirmation(_ text: String) -> String {
        normalizedForConfirmation(text[...])
    }

    private static func normalizedForConfirmation(_ slice: Substring) -> String {
        let utf8 = slice.utf8
        guard !utf8.isEmpty else { return "" }

        let fastASCII: String? = utf8.withContiguousStorageIfAvailable { buf -> String? in
            for i in 0..<buf.count {
                if buf[i] >= 0x80 { return nil }
            }
            var output: [UInt8] = []
            output.reserveCapacity(buf.count)
            var inWhitespace = true
            for i in 0..<buf.count {
                let byte = buf[i]
                if byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) {
                    inWhitespace = true
                } else {
                    if inWhitespace && !output.isEmpty {
                        output.append(0x20)
                    }
                    inWhitespace = false
                    output.append(byte)
                }
            }
            return String(decoding: output, as: UTF8.self)
        } ?? nil
        if let fastASCII {
            return fastASCII
        }

        var isASCII = true
        for byte in utf8 where byte >= 0x80 {
            isASCII = false
            break
        }

        if isASCII {
            var output: [UInt8] = []
            output.reserveCapacity(utf8.count)
            var inWhitespace = true
            for byte in utf8 {
                if byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) {
                    inWhitespace = true
                } else {
                    if inWhitespace && !output.isEmpty {
                        output.append(0x20)
                    }
                    inWhitespace = false
                    output.append(byte)
                }
            }
            return String(decoding: output, as: UTF8.self)
        }

        let compatibility = String(slice).precomposedStringWithCompatibilityMapping
        var result = ""
        result.reserveCapacity(compatibility.utf8.count)
        let whitespaceSet = CharacterSet.whitespacesAndNewlines
        var inWhitespace = true
        for scalar in compatibility.unicodeScalars {
            let mapped: UnicodeScalar
            switch scalar.value {
            case 0x2018, 0x2019:
                mapped = "'"
            case 0x201C, 0x201D:
                mapped = "\""
            case 0x00A0:
                mapped = " "
            default:
                mapped = scalar
            }
            let isWhitespace: Bool
            if mapped.value < 0x80 {
                isWhitespace = mapped.value == 0x20 || (mapped.value >= 0x09 && mapped.value <= 0x0D)
            } else {
                isWhitespace = whitespaceSet.contains(mapped)
            }
            if isWhitespace {
                if !inWhitespace {
                    inWhitespace = true
                }
            } else {
                if inWhitespace && !result.isEmpty {
                    result.unicodeScalars.append(" ")
                }
                inWhitespace = false
                result.unicodeScalars.append(mapped)
            }
        }
        return result
    }

    /// Checks whether a whitespace-delimited window around the changed region of
    /// `currentValue` contains `normalizedPaste`. Returns `nil` when the window
    /// spans the entire document so the caller runs the standard full-string check.
    private static func currentDiffWindowContainsNormalizedPaste(
        initialValue: String,
        currentValue: String,
        normalizedPaste: String
    ) -> Bool? {
        let initUTF8 = initialValue.utf8
        let currUTF8 = currentValue.utf8
        let cEnd = currUTF8.endIndex
        let diffBounds: (diffStart: String.Index, diffEnd: String.Index)

        if let offsets: (Int, Int) = initUTF8.withContiguousStorageIfAvailable({ iBuf in
            currUTF8.withContiguousStorageIfAvailable { cBuf -> (Int, Int) in
                let minCount = min(iBuf.count, cBuf.count)
                var prefix = 0
                if let iBase = iBuf.baseAddress, let cBase = cBuf.baseAddress {
                    let iRaw = UnsafeRawPointer(iBase)
                    let cRaw = UnsafeRawPointer(cBase)
                    let wordCount = minCount / 8
                    var w = 0
                    while w < wordCount {
                        let iv = iRaw.loadUnaligned(fromByteOffset: w * 8, as: UInt64.self)
                        let cv = cRaw.loadUnaligned(fromByteOffset: w * 8, as: UInt64.self)
                        if iv != cv { break }
                        w += 1
                    }
                    prefix = w * 8
                }
                while prefix < minCount && iBuf[prefix] == cBuf[prefix] {
                    prefix += 1
                }
                var iEndIdx = iBuf.count
                var cEndIdx = cBuf.count
                while iEndIdx > prefix && cEndIdx > prefix && iBuf[iEndIdx - 1] == cBuf[cEndIdx - 1] {
                    iEndIdx -= 1
                    cEndIdx -= 1
                }
                if prefix < cBuf.count {
                    while prefix > 0 && (cBuf[prefix] & 0xC0) == 0x80 {
                        prefix -= 1
                    }
                }
                while cEndIdx < cBuf.count && (cBuf[cEndIdx] & 0xC0) == 0x80 {
                    cEndIdx += 1
                }
                return (prefix, cEndIdx)
            }
        }) ?? nil {
            diffBounds = (
                currUTF8.index(currUTF8.startIndex, offsetBy: offsets.0),
                currUTF8.index(currUTF8.startIndex, offsetBy: offsets.1)
            )
        } else {
            var iPrefix = initUTF8.startIndex
            var cPrefix = currUTF8.startIndex
            let iEnd = initUTF8.endIndex
            while iPrefix < iEnd && cPrefix < cEnd && initUTF8[iPrefix] == currUTF8[cPrefix] {
                iPrefix = initUTF8.index(after: iPrefix)
                cPrefix = currUTF8.index(after: cPrefix)
            }
            var iSuffix = iEnd
            var cSuffix = cEnd
            while iSuffix > iPrefix && cSuffix > cPrefix {
                let prevI = initUTF8.index(before: iSuffix)
                let prevC = currUTF8.index(before: cSuffix)
                if initUTF8[prevI] != currUTF8[prevC] { break }
                iSuffix = prevI
                cSuffix = prevC
            }
            var ds = cPrefix
            if ds < cEnd {
                while ds > currUTF8.startIndex && (currUTF8[ds] & 0xC0) == 0x80 {
                    ds = currUTF8.index(before: ds)
                }
            }
            var de = cSuffix
            while de < cEnd && (currUTF8[de] & 0xC0) == 0x80 {
                de = currUTF8.index(after: de)
            }
            diffBounds = (ds, de)
        }
        let diffStart = diffBounds.diffStart
        let diffEnd = diffBounds.diffEnd

        let neededMarginBytes = normalizedPaste.utf8.count + 2
        var windowStart = diffStart
        var leftStep = max(neededMarginBytes * 2 + 64, 128)
        while windowStart > currUTF8.startIndex {
            var remaining = leftStep
            while windowStart > currUTF8.startIndex && remaining > 0 {
                windowStart = currUTF8.index(before: windowStart)
                remaining -= 1
            }
            while windowStart > currUTF8.startIndex {
                let prev = currUTF8.index(before: windowStart)
                let b = currUTF8[prev]
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                    break
                }
                windowStart = prev
            }
            if windowStart == currUTF8.startIndex
                || normalizedForConfirmation(currentValue[windowStart..<diffStart]).utf8.count >= neededMarginBytes {
                break
            }
            leftStep *= 2
        }

        var windowEnd = diffEnd
        var rightStep = max(neededMarginBytes * 2 + 64, 128)
        while windowEnd < cEnd {
            var remaining = rightStep
            while windowEnd < cEnd && remaining > 0 {
                windowEnd = currUTF8.index(after: windowEnd)
                remaining -= 1
            }
            while windowEnd < cEnd {
                let b = currUTF8[windowEnd]
                if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                    break
                }
                windowEnd = currUTF8.index(after: windowEnd)
            }
            if windowEnd == cEnd
                || normalizedForConfirmation(currentValue[diffEnd..<windowEnd]).utf8.count >= neededMarginBytes {
                break
            }
            rightStep *= 2
        }

        guard windowStart > currUTF8.startIndex || windowEnd < cEnd else {
            return nil
        }
        return normalizedForConfirmation(currentValue[windowStart..<windowEnd]).contains(normalizedPaste)
    }
}

private func focusedTextChangeObserverCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let tracker = Unmanaged<FocusedTextChangeObserver>.fromOpaque(refcon).takeUnretainedValue()
    tracker.recordChange()
}

private final class FocusedTextChangeObserver {
    private let focusedElement: AXUIElement
    private let lock = NSLock()
    private var observer: AXObserver?
    private var monitoredNotifications: [CFString] = []
    private var latestChangeTimestamp: CFAbsoluteTime?

    var changedAt: CFAbsoluteTime? {
        lock.lock()
        let value = latestChangeTimestamp
        lock.unlock()
        return value
    }

    private init(focusedElement: AXUIElement) {
        self.focusedElement = focusedElement
    }

    static func start(for focusedElement: AXUIElement) -> FocusedTextChangeObserver? {
        let tracker = FocusedTextChangeObserver(focusedElement: focusedElement)
        return tracker.install() ? tracker : nil
    }

    fileprivate func recordChange() {
        lock.lock()
        latestChangeTimestamp = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    private func install() -> Bool {
        var processIdentifier: pid_t = 0
        guard AXUIElementGetPid(focusedElement, &processIdentifier) == .success else {
            return false
        }

        var createdObserver: AXObserver?
        guard AXObserverCreate(
            processIdentifier,
            focusedTextChangeObserverCallback,
            &createdObserver
        ) == .success,
              let createdObserver else {
            return false
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for notification in [kAXValueChangedNotification, kAXSelectedTextChangedNotification] {
            if AXObserverAddNotification(
                createdObserver,
                focusedElement,
                notification as CFString,
                refcon
            ) == .success {
                monitoredNotifications.append(notification as CFString)
            }
        }
        guard !monitoredNotifications.isEmpty else { return false }

        observer = createdObserver
        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(createdObserver),
            .commonModes
        )
        return true
    }

    deinit {
        guard let observer else { return }
        for notification in monitoredNotifications {
            AXObserverRemoveNotification(observer, focusedElement, notification)
        }
        CFRunLoopRemoveSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(observer),
            .commonModes
        )
    }
}

private final class ConfirmationNormalizationCache: @unchecked Sendable {
    private let lock = NSLock()
    private var normalizedInitial: String?
    private var lastPastedText: String?
    private var normalizedPaste: String?

    func normalizedInitialValue(_ initial: String) -> String {
        lock.lock()
        if let cached = normalizedInitial {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let normalized = FocusedTextPasteConfirmationPolicy.normalizedForConfirmation(initial)
        lock.lock()
        normalizedInitial = normalized
        lock.unlock()
        return normalized
    }

    func normalizedPasteValue(_ text: String) -> String {
        lock.lock()
        if lastPastedText == text, let cached = normalizedPaste {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let normalized = FocusedTextPasteConfirmationPolicy.normalizedForConfirmation(text)
        lock.lock()
        lastPastedText = text
        normalizedPaste = normalized
        lock.unlock()
        return normalized
    }
}

struct FocusedTextPasteConfirmation {
    private let focusedElement: AXUIElement
    private let initialValue: String?
    private let replacedSelectionLength: Int
    private let initialSelectionRange: FocusedTextPasteConfirmationPolicy.SelectionRange?
    private let changeObserver: FocusedTextChangeObserver?
    private let normalizationCache = ConfirmationNormalizationCache()
    let focusIsClearlyNotTextEntry: Bool

    var canObservePaste: Bool {
        initialValue != nil || initialSelectionRange != nil || changeObserver != nil
    }

    static func capture() -> FocusedTextPasteConfirmation? {
        guard let element = FocusedTextPasteConfirmationPolicy.boundedFocusedElement(
            systemWide: AXUIElementCreateSystemWide()
        ) else {
            return nil
        }
        let initialValue = stringAttribute(kAXValueAttribute as CFString, from: element)
        let replacedSelectionLength = stringAttribute(kAXSelectedTextAttribute as CFString, from: element)?.utf16.count ?? 0
        let initialSelectionRange = selectionRangeAttribute(from: element)
        let changeObserver = FocusedTextChangeObserver.start(for: element)
        // These two AX requests can only change the answer for a role that refutes paste.
        let focusIsClearlyNotTextEntry = FocusedTextPasteConfirmationPolicy.isClearlyNotTextEntry(
            role: stringAttribute(kAXRoleAttribute as CFString, from: element),
            valueIsSettable: isValueSettable(on: element),
            hasEditableAncestor: hasEditableAncestor(on: element)
        )
        return FocusedTextPasteConfirmation(
            focusedElement: element,
            initialValue: initialValue,
            replacedSelectionLength: replacedSelectionLength,
            initialSelectionRange: initialSelectionRange,
            changeObserver: changeObserver,
            focusIsClearlyNotTextEntry: focusIsClearlyNotTextEntry
        )
    }

    private static func isValueSettable(on element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success
            && settable.boolValue
    }

    private static func hasEditableAncestor(on element: AXUIElement) -> Bool {
        // Web content lists these on anything inside a text box or editable
        // region, including a button that can route paste to the composer.
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(element, &names) == .success,
              let names = names as? [String] else { return false }
        return names.contains("AXEditableAncestor") || names.contains("AXHighestEditableAncestor")
    }

    func confirmationMode(
        _ text: String,
        clipboardWasRead: Bool,
        clipboardReadAt: CFAbsoluteTime?,
        pasteDispatchedAt: CFAbsoluteTime
    ) -> String? {
        if FocusedTextPasteConfirmationPolicy.didObservePaste(
            initialValue: initialValue,
            currentValue: Self.stringAttribute(kAXValueAttribute as CFString, from: focusedElement),
            pastedText: text,
            replacedSelectionLength: replacedSelectionLength,
            normalizedInitialProvider: initialValue.map { initial in
                { normalizationCache.normalizedInitialValue(initial) }
            },
            normalizedPasteProvider: {
                normalizationCache.normalizedPasteValue(text)
            }
        ) {
            return "text_value"
        }
        if FocusedTextPasteConfirmationPolicy.didObserveSelectionPaste(
            initialRange: initialSelectionRange,
            currentRange: Self.selectionRangeAttribute(from: focusedElement),
            pastedText: text,
            clipboardWasRead: clipboardWasRead
        ) {
            return "selection_range"
        }
        if FocusedTextPasteConfirmationPolicy.didObserveTargetChange(
            pasteDispatchedAt: pasteDispatchedAt,
            clipboardReadAt: clipboardReadAt,
            targetChangedAt: changeObserver?.changedAt
        ) {
            return "target_change_notification"
        }
        return nil
    }

    // Key names here must not contain any sensitive-key fragment from
    // PayloadSanitizationCore (e.g. "text", "name") or the local sanitizer
    // blanks the boolean to "[redacted-sensitive-value]" in events.jsonl.
    // "target_value_observable" reports whether kAXValueAttribute was readable.
    func diagnosticsContext(
        clipboardReadAt: CFAbsoluteTime?,
        pasteDispatchedAt: CFAbsoluteTime
    ) -> [String: String] {
        [
            "clipboard_read_after_dispatch": "\((clipboardReadAt ?? 0) >= pasteDispatchedAt)",
            "target_change_after_dispatch": "\((changeObserver?.changedAt ?? 0) >= pasteDispatchedAt)",
            "target_change_observer_available": "\(changeObserver != nil)",
            "target_selection_observable": "\(initialSelectionRange != nil)",
            "target_value_observable": "\(initialValue != nil)",
        ]
    }

    private static func stringAttribute(_ attribute: CFString, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return FocusedTextPasteConfirmationPolicy.observableString(from: value)
    }

    private static func selectionRangeAttribute(
        from element: AXUIElement
    ) -> FocusedTextPasteConfirmationPolicy.SelectionRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &value
        ) == .success,
              let value,
              CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }

        let axValue = value as! AXValue
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range),
              range.location >= 0,
              range.length >= 0 else {
            return nil
        }
        return FocusedTextPasteConfirmationPolicy.SelectionRange(
            location: range.location,
            length: range.length
        )
    }
}

/// Sources that can't tell make no claim, so they never overrule a paste.
@MainActor
extension ClipboardPasteConfirmationSource {
    var focusIsClearlyNotTextEntry: Bool { false }
}

@MainActor
protocol ClipboardPasteConfirmationSource {
    var canObservePaste: Bool { get }
    /// True only when the focus is plainly somewhere text can't go (a web
    /// page, a button, a list). Unknown focus is not "clearly not".
    var focusIsClearlyNotTextEntry: Bool { get }

    func confirmationMode(
        _ text: String,
        clipboardWasRead: Bool,
        clipboardReadAt: CFAbsoluteTime?,
        pasteDispatchedAt: CFAbsoluteTime
    ) -> String?

    func diagnosticsContext(
        clipboardReadAt: CFAbsoluteTime?,
        pasteDispatchedAt: CFAbsoluteTime
    ) -> [String: String]
}

extension FocusedTextPasteConfirmation: ClipboardPasteConfirmationSource {}
