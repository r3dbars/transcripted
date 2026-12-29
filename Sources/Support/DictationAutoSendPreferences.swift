import ApplicationServices
import Carbon
import Foundation

enum DictationAutoSendKey: String, CaseIterable, Identifiable {
    case enter
    case commandEnter

    var id: String { rawValue }

    var title: String {
        switch self {
        case .enter:
            return "Enter"
        case .commandEnter:
            return "Cmd + Enter"
        }
    }

    var diagnosticName: String {
        switch self {
        case .enter:
            return "enter"
        case .commandEnter:
            return "command_enter"
        }
    }

    var eventFlags: CGEventFlags {
        switch self {
        case .enter:
            return []
        case .commandEnter:
            return .maskCommand
        }
    }
}

enum DictationAutoSendBlockReason: String, Equatable {
    case none
    case notEvaluated = "not_evaluated"
    case featureOff = "feature_off"
    case emptyText = "empty_text"
    case durationTooShort = "duration_too_short"
    case sourceAppUnknown = "source_app_unknown"
    case appNotAllowed = "app_not_allowed"
    case accessibilityMissing = "accessibility_missing"
    case eventCreationFailed = "event_creation_failed"
    case targetChanged = "target_changed"
    case pasteNotConfirmed = "paste_not_confirmed"
    /// The paste most likely landed (`.likelyPasted`), but only an unattributed
    /// clipboard read backs that up, which is not enough to press Return.
    case pasteUnverified = "paste_unverified"
    case pasteFailed = "paste_failed"
    case cancelled
}

struct DictationAutoSendRequestDecision: Equatable {
    let expected: Bool
    let key: DictationAutoSendKey
    let blockReason: DictationAutoSendBlockReason
    var fromMicButton = false

    static let notEvaluated = DictationAutoSendRequestDecision(
        expected: false,
        key: .enter,
        blockReason: .notEvaluated
    )

    /// The mic button asked for this one take to be sent, whatever Auto Enter's
    /// settings say.
    static let askedByMicButton = DictationAutoSendRequestDecision(
        expected: true,
        key: .enter,
        blockReason: .none,
        fromMicButton: true
    )

    /// Auto Enter presses Return only after a confirmed paste, so a take that
    /// expects it keeps the full confirmation wait. Any other take may end the
    /// wait on a likely paste (`ClipboardRestoringTextPaster.paste`).
    var pasteMayEndWaitOnLikelyPaste: Bool {
        !expected
    }
}

enum DictationAutoSendPreferences {
    private static let enabledKey = "dictationAutoEnterEnabled"
    private static let keyKey = "dictationAutoEnterKey"
    private static let allowedBundleIDsKey = "dictationAutoEnterAllowedBundleIDs"

    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, userDefaults: UserDefaults = .standard) {
        userDefaults.set(enabled, forKey: enabledKey)
    }

    static func sendKey(userDefaults: UserDefaults = .standard) -> DictationAutoSendKey {
        guard let rawValue = userDefaults.string(forKey: keyKey),
              let key = DictationAutoSendKey(rawValue: rawValue) else {
            return .enter
        }

        return key
    }

    static func setSendKey(_ key: DictationAutoSendKey, userDefaults: UserDefaults = .standard) {
        userDefaults.set(key.rawValue, forKey: keyKey)
    }

    static func allowedBundleIDs(userDefaults: UserDefaults = .standard) -> Set<String> {
        let rawValues = userDefaults.stringArray(forKey: allowedBundleIDsKey) ?? []
        return Set(rawValues.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    static func setAllowedBundleIDs(_ bundleIDs: Set<String>, userDefaults: UserDefaults = .standard) {
        let normalized = bundleIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted()
        userDefaults.set(normalized, forKey: allowedBundleIDsKey)
    }
}

enum DictationAutoSendPolicy {
    /// The field observed before Cmd+V must still own focus after the
    /// confirmation and clipboard waits, even inside a single app.
    static func sameDestination(
        targetPID: pid_t?, focusedPID: pid_t, confirmedField: CFTypeRef?, focusedField: CFTypeRef?
    ) -> Bool {
        guard targetPID == focusedPID, let confirmedField, let focusedField else { return false }
        return CFEqual(confirmedField, focusedField)
    }

    static func requestDecision(
        isEnabled: Bool,
        key: DictationAutoSendKey,
        text: String,
        duration: TimeInterval,
        sourceBundleID: String?,
        allowedBundleIDs: Set<String>
    ) -> DictationAutoSendRequestDecision {
        let blockReason: DictationAutoSendBlockReason
        if !isEnabled {
            blockReason = .featureOff
        } else if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blockReason = .emptyText
        } else if duration < TranscriptedConstants.dictationAutoEnterMinimumDuration {
            blockReason = .durationTooShort
        } else if sourceBundleID == nil {
            blockReason = .sourceAppUnknown
        } else if let sourceBundleID, !allowedBundleIDs.contains(sourceBundleID) {
            blockReason = .appNotAllowed
        } else {
            blockReason = .none
        }

        return DictationAutoSendRequestDecision(
            expected: blockReason == .none,
            key: key,
            blockReason: blockReason
        )
    }
}

extension TextPasteOutcome {
    var allowsAutoSend: Bool {
        switch self {
        case .pasted:
            return true
        case .likelyPasted, .copied, .failed:
            return false
        }
    }

    var autoSendBlockReason: DictationAutoSendBlockReason? {
        switch self {
        case .pasted:
            return nil
        case .likelyPasted:
            return .pasteUnverified
        case .copied(_, reason: .accessibilityMissing):
            return .accessibilityMissing
        case .copied(_, reason: .pasteEventCreationFailed):
            return .eventCreationFailed
        case .copied(_, reason: .focusChanged):
            return .targetChanged
        case .copied(_, reason: .pasteNotConfirmed):
            return .pasteNotConfirmed
        case .failed:
            return .pasteFailed
        }
    }
}

enum DictationAutoSendFailure: Equatable {
    case accessibilityMissing
    case targetChanged
    case eventCreationFailed

    /// Shown after the text did paste. Settings calls this feature "Press
    /// send after pasting", and the key may be Return or ⌘Return, so the copy
    /// says "send" rather than "Auto Enter" or "Return".
    var message: String {
        switch self {
        case .accessibilityMissing:
            return "Pasted, but didn't press send because Accessibility is off."
        case .targetChanged:
            return "Pasted, but didn't press send because the original field couldn't be verified."
        case .eventCreationFailed:
            return "Pasted, but couldn't press send. Press it yourself."
        }
    }

    var blockReason: DictationAutoSendBlockReason {
        switch self {
        case .accessibilityMissing:
            return .accessibilityMissing
        case .targetChanged:
            return .targetChanged
        case .eventCreationFailed:
            return .eventCreationFailed
        }
    }
}

enum DictationAutoSendOutcome: Equatable {
    case disabled
    case sent(DictationAutoSendKey)
    case failed(DictationAutoSendFailure)

    var diagnosticName: String {
        switch self {
        case .disabled:
            return "disabled"
        case .sent(let key):
            return "sent_\(key.diagnosticName)"
        case .failed:
            return "failed"
        }
    }

    var confirmationTitle: String? {
        switch self {
        case .sent(let key):
            return "Pasted + \(key.title)"
        case .disabled, .failed:
            return nil
        }
    }
}

struct DictationAutoSendTelemetry: Equatable {
    let expected: Bool
    let key: DictationAutoSendKey
    let blockReason: DictationAutoSendBlockReason

    static func snapshot(
        request: DictationAutoSendRequestDecision,
        pasteOutcome: TextPasteOutcome,
        sendOutcome: DictationAutoSendOutcome
    ) -> DictationAutoSendTelemetry {
        let blockReason: DictationAutoSendBlockReason
        if !request.expected {
            blockReason = request.blockReason
        } else if let pasteBlockReason = pasteOutcome.autoSendBlockReason {
            blockReason = pasteBlockReason
        } else {
            switch sendOutcome {
            case .disabled:
                blockReason = .cancelled
            case .sent:
                blockReason = .none
            case .failed(let failure):
                blockReason = failure.blockReason
            }
        }

        return DictationAutoSendTelemetry(
            expected: request.expected,
            key: request.key,
            blockReason: blockReason
        )
    }

    var analyticsProperties: [String: String] {
        [
            "auto_send_expected": "\(expected)",
            "auto_send_key": key.diagnosticName,
            "auto_send_block_reason": blockReason.rawValue,
        ]
    }
}

extension DictationAutoSendTelemetry {
    /// What the local delivery and stop logs record beside `delivery`, which
    /// counts a likely paste as pasted. Without these a take Auto Enter held
    /// back for an unproven paste read as `delivery: pasted, auto_send: disabled`.
    func localDiagnosticContext(
        targetConfirmationMode: DictationTargetConfirmationMode
    ) -> [String: String] {
        analyticsProperties.merging(
            ["target_confirmation_mode": targetConfirmationMode.rawValue]
        ) { _, new in new }
    }
}

@MainActor
final class DictationAutoSender {
    func send(
        _ key: DictationAutoSendKey, target: DictationPasteTarget?, confirmedField: AXUIElement?,
        fromMicButton: Bool = false
    ) -> DictationAutoSendOutcome {
        guard AXIsProcessTrusted() else {
            return .failed(.accessibilityMissing)
        }

        let focused = FocusedTextPasteConfirmationPolicy.boundedFocusedElement(
            systemWide: AXUIElementCreateSystemWide()
        )
        var focusedPID: pid_t = 0
        guard let target, let focused,
              AXUIElementGetPid(focused, &focusedPID) == .success,
              DictationAutoSendPolicy.sameDestination(
                targetPID: target.processIdentifier, focusedPID: focusedPID,
                confirmedField: confirmedField, focusedField: focused
              ), target.matchesCurrentFrontmostApp() else {
            return .failed(.targetChanged)
        }

        if fromMicButton {
            return MicButtonKeystroke.postReturn() ? .sent(.enter) : .failed(.eventCreationFailed)
        }

        guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: false) else {
            return .failed(.eventCreationFailed)
        }

        keyDown.flags = key.eventFlags
        keyDown.post(tap: .cghidEventTap)

        keyUp.flags = key.eventFlags
        keyUp.post(tap: .cghidEventTap)

        return .sent(key)
    }
}
