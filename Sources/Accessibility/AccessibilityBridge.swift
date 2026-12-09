// AccessibilityBridge.swift
// AXUIElement queries for focused text field position and element lookup

import AppKit
import ApplicationServices

@MainActor
struct AccessibilityBridge {
    /// Cap on how long an AX round trip to the target app may block.
    ///
    /// These queries run on the main actor and gate the dictation overlay's
    /// first pixel, so a target whose main thread is wedged would otherwise
    /// stall the overlay for the AX default (6s). Set on the *application*
    /// element, which scopes it to messages for that app — never on the
    /// system-wide element, where it would replace the process-wide default.
    /// Generous on purpose: the job is to bound a hung app, not to fail fast on
    /// a merely slow one. Timing out degrades to the caller's placement
    /// fallback (anchor rect, then mouse location), which is cosmetic.
    private static let messagingTimeout: Float = 2
    private static let roleAndSubroleAttributes: CFArray = [
        kAXRoleAttribute as CFString,
        kAXSubroleAttribute as CFString,
    ] as CFArray
    private static let focusedTextRectAttributes: CFArray = [
        kAXRoleAttribute as CFString,
        kAXSubroleAttribute as CFString,
        kAXPositionAttribute as CFString,
        kAXSizeAttribute as CFString,
    ] as CFArray

    enum SubroleResolution: Equatable {
        case value(String?)
        case failed
    }

    private enum BatchReadResult {
        case success(NSArray)
        case fallbackToSingleAttributeReads
        case failed
    }

    /// Return the focused text element in the given app, or nil if not a text field.
    static func focusedTextElement(for app: NSRunningApplication) -> AXUIElement? {
        guard let axElement = focusedElement(for: app) else { return nil }

        switch copyMultipleAttributes(roleAndSubroleAttributes, expectedCount: 2, from: axElement) {
        case .success(let values):
            guard acceptsFocusedTextElement(
                roleValue: values.object(at: 0) as AnyObject,
                subroleValue: values.object(at: 1) as AnyObject
            ) else {
                return nil
            }
            return axElement
        case .fallbackToSingleAttributeReads:
            return isAcceptedFocusedTextElementSingleRead(axElement) ? axElement : nil
        case .failed:
            return nil
        }
    }

    nonisolated static func acceptsFocusedTextRole(_ role: String, subrole: String?) -> Bool {
        AccessibilityFocusedTextPolicy.accepts(role: role, subrole: subrole)
    }

    /// Find the screen rect of the focused text field in the given app.
    /// Batches role, subrole, position, and size into a single Mach IPC round
    /// trip after fetching the focused element (2 IPCs total instead of 5).
    static func focusedTextFieldRect(for app: NSRunningApplication) -> CGRect? {
        guard let axElement = focusedElement(for: app) else { return nil }

        switch copyMultipleAttributes(focusedTextRectAttributes, expectedCount: 4, from: axElement) {
        case .success(let values):
            return decodeFocusedTextFieldRect(
                roleValue: values.object(at: 0) as AnyObject,
                subroleValue: values.object(at: 1) as AnyObject,
                positionValue: values.object(at: 2) as AnyObject,
                sizeValue: values.object(at: 3) as AnyObject
            )
        case .fallbackToSingleAttributeReads:
            guard isAcceptedFocusedTextElementSingleRead(axElement) else { return nil }
            return readRectSingleAttributes(from: axElement)
        case .failed:
            return nil
        }
    }

    /// `.notImplemented` falls back too: the single-attribute focus read
    /// already worked, so the app may just lack the multi-attribute handler.
    nonisolated static func shouldFallbackFromBatchError(_ error: AXError) -> Bool {
        error == .attributeUnsupported || error == .illegalArgument || error == .notImplemented
    }

    nonisolated static func shouldTreatSubroleErrorAsMissing(_ error: AXError) -> Bool {
        error == .noValue || error == .attributeUnsupported
    }

    nonisolated static func resolveSubrole(from value: AnyObject) -> SubroleResolution {
        if let string = value as? String {
            return .value(string)
        }
        if CFGetTypeID(value) == CFNullGetTypeID() {
            return .value(nil)
        }
        if let axVal = axValue(from: value), AXValueGetType(axVal) == .axError {
            var error = AXError.success
            if AXValueGetValue(axVal, .axError, &error),
               shouldTreatSubroleErrorAsMissing(error) {
                return .value(nil)
            }
            return .failed
        }
        return .value(nil)
    }

    nonisolated static func acceptsFocusedTextElement(
        roleValue: AnyObject,
        subroleValue: AnyObject
    ) -> Bool {
        guard let role = roleValue as? String else { return false }
        guard case .value(let subrole) = resolveSubrole(from: subroleValue) else { return false }
        return acceptsFocusedTextRole(role, subrole: subrole)
    }

    nonisolated static func decodeFocusedTextFieldRect(
        roleValue: AnyObject,
        subroleValue: AnyObject,
        positionValue: AnyObject,
        sizeValue: AnyObject
    ) -> CGRect? {
        // Validate role and subrole before touching geometry so secure text
        // fields are never exposed.
        guard acceptsFocusedTextElement(roleValue: roleValue, subroleValue: subroleValue) else {
            return nil
        }
        return decodeRect(positionValue: positionValue, sizeValue: sizeValue)
    }

    private static func focusedElement(for app: NSRunningApplication) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }

        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, messagingTimeout)

        var focusedRef: AnyObject?
        let result = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard result == .success, let focusedElement = focusedRef else { return nil }

        guard let axElement = axElement(from: focusedElement) else { return nil }
        // The timeout is per element; the role, subrole, position and size
        // queries below go to the focused element, not the application, so
        // bound those round trips too.
        AXUIElementSetMessagingTimeout(axElement, messagingTimeout)
        return axElement
    }

    private static func copyMultipleAttributes(
        _ attributes: CFArray,
        expectedCount: Int,
        from axElement: AXUIElement
    ) -> BatchReadResult {
        var valuesRef: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(axElement, attributes, [], &valuesRef)
        if result == .success {
            guard let rawValues = valuesRef else { return .failed }
            let values = rawValues as NSArray
            guard values.count == expectedCount else { return .failed }
            return .success(values)
        }
        if shouldFallbackFromBatchError(result) {
            return .fallbackToSingleAttributeReads
        }
        return .failed
    }

    private static func isAcceptedFocusedTextElementSingleRead(_ axElement: AXUIElement) -> Bool {
        var roleRef: AnyObject?
        let roleResult = AXUIElementCopyAttributeValue(axElement, kAXRoleAttribute as CFString, &roleRef)
        guard roleResult == .success, let role = roleRef as? String else { return false }
        // Bail before issuing a subrole IPC when the role itself cannot pass
        // (e.g., AXSecureTextField or non-text controls like AXButton).
        guard acceptsFocusedTextRole(role, subrole: nil) else { return false }

        var subroleRef: AnyObject?
        let subroleResult = AXUIElementCopyAttributeValue(axElement, kAXSubroleAttribute as CFString, &subroleRef)
        let subrole: String?
        if subroleResult == .success {
            subrole = subroleRef as? String
        } else if shouldTreatSubroleErrorAsMissing(subroleResult) {
            subrole = nil
        } else {
            return false
        }

        return acceptsFocusedTextRole(role, subrole: subrole)
    }

    private static func readRectSingleAttributes(from axElement: AXUIElement) -> CGRect? {
        var posRef: AnyObject?
        let posResult = AXUIElementCopyAttributeValue(axElement, kAXPositionAttribute as CFString, &posRef)
        guard posResult == .success else { return nil }

        var sizeRef: AnyObject?
        let sizeResult = AXUIElementCopyAttributeValue(axElement, kAXSizeAttribute as CFString, &sizeRef)
        guard sizeResult == .success else { return nil }

        return decodeRect(positionValue: posRef, sizeValue: sizeRef)
    }

    nonisolated private static func decodeRect(positionValue: AnyObject?, sizeValue: AnyObject?) -> CGRect? {
        guard let posValue = axValue(from: positionValue),
              let sizeValue = axValue(from: sizeValue) else { return nil }

        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posValue, .cgPoint, &point),
              AXValueGetValue(sizeValue, .cgSize, &size) else {
            return nil
        }

        return CGRect(origin: point, size: size)
    }

    private static func axElement(from value: AnyObject) -> AXUIElement? {
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    nonisolated private static func axValue(from value: AnyObject?) -> AXValue? {
        guard let value,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXValue.self)
    }
}

private enum AccessibilityFocusedTextPolicy {
    private static let secureTextFieldRole = "AXSecureTextField"
    private static let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXWebArea", "AXTextView", "AXComboBox"]

    static func accepts(role: String, subrole: String?) -> Bool {
        // Never expose secure text fields (password, PIN, biometric auth). Some
        // AppKit hosts surface secure fields as AXTextField with subrole
        // AXSecureTextField, so we check both the role and the subrole.
        guard role != secureTextFieldRole, subrole != secureTextFieldRole else {
            return false
        }

        return textRoles.contains(role) || role.contains("Text")
    }
}
