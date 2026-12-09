import ApplicationServices
import Foundation

func testAccessibilityBridge() {
    runSuite("AccessibilityBridge focused text policy rejects secure fields") {
        assertFalse(
            AccessibilityBridge.acceptsFocusedTextRole("AXSecureTextField", subrole: nil),
            "secure text fields should never be exposed as paste/overlay targets"
        )
        assertFalse(
            AccessibilityBridge.acceptsFocusedTextRole("AXTextField", subrole: "AXSecureTextField"),
            "text fields with secure subroles should never be exposed as paste/overlay targets"
        )
    }

    runSuite("AccessibilityBridge focused text policy accepts normal text fields") {
        for role in ["AXTextArea", "AXTextField", "AXWebArea", "AXTextView", "AXComboBox", "CustomTextEditor"] {
            assertTrue(
                AccessibilityBridge.acceptsFocusedTextRole(role, subrole: nil),
                "\(role) should stay eligible for focused-editor metadata"
            )
        }
    }

    runSuite("AccessibilityBridge focused text policy rejects non-text controls") {
        for role in ["AXButton", "AXSlider", "AXImage", "AXGroup"] {
            assertFalse(
                AccessibilityBridge.acceptsFocusedTextRole(role, subrole: nil),
                "\(role) should not be treated as a focused editor"
            )
        }
    }

    runSuite("AccessibilityBridge batched rect decoding accepts missing subrole values") {
        var point = CGPoint(x: 120, y: 240)
        var size = CGSize(width: 480, height: 32)
        let posValue = AXValueCreate(.cgPoint, &point)!
        let sizeValue = AXValueCreate(.cgSize, &size)!

        var noValueError = AXError.noValue
        let noValueSubrole = AXValueCreate(.axError, &noValueError)!
        var unsupportedError = AXError.attributeUnsupported
        let unsupportedSubrole = AXValueCreate(.axError, &unsupportedError)!

        let expected = CGRect(x: 120, y: 240, width: 480, height: 32)
        assertEqual(
            AccessibilityBridge.decodeFocusedTextFieldRect(
                roleValue: "AXTextArea" as NSString,
                subroleValue: NSNull(),
                positionValue: posValue,
                sizeValue: sizeValue
            ),
            expected,
            "CFNull subrole means no subrole and must still decode the text field rect"
        )
        assertEqual(
            AccessibilityBridge.decodeFocusedTextFieldRect(
                roleValue: "AXTextField" as NSString,
                subroleValue: noValueSubrole,
                positionValue: posValue,
                sizeValue: sizeValue
            ),
            expected,
            "kAXErrorNoValue subrole must decode as nil subrole"
        )
        assertEqual(
            AccessibilityBridge.decodeFocusedTextFieldRect(
                roleValue: "AXTextField" as NSString,
                subroleValue: unsupportedSubrole,
                positionValue: posValue,
                sizeValue: sizeValue
            ),
            expected,
            "kAXErrorAttributeUnsupported subrole must decode as nil subrole"
        )
    }

    runSuite("AccessibilityBridge batched rect decoding rejects secure fields and fatal AX errors") {
        var point = CGPoint(x: 50, y: 80)
        var size = CGSize(width: 300, height: 24)
        let posValue = AXValueCreate(.cgPoint, &point)!
        let sizeValue = AXValueCreate(.cgSize, &size)!

        var cannotComplete = AXError.cannotComplete
        let cannotCompleteValue = AXValueCreate(.axError, &cannotComplete)!

        assertNil(
            AccessibilityBridge.decodeFocusedTextFieldRect(
                roleValue: "AXSecureTextField" as NSString,
                subroleValue: NSNull(),
                positionValue: posValue,
                sizeValue: sizeValue
            ),
            "AXSecureTextField role must never expose a rect"
        )
        assertNil(
            AccessibilityBridge.decodeFocusedTextFieldRect(
                roleValue: "AXTextField" as NSString,
                subroleValue: "AXSecureTextField" as NSString,
                positionValue: posValue,
                sizeValue: sizeValue
            ),
            "AXSecureTextField subrole must never expose a rect"
        )
        assertNil(
            AccessibilityBridge.decodeFocusedTextFieldRect(
                roleValue: "AXTextField" as NSString,
                subroleValue: cannotCompleteValue,
                positionValue: posValue,
                sizeValue: sizeValue
            ),
            "fatal subrole AXError must fail closed instead of treating subrole as missing"
        )
        assertNil(
            AccessibilityBridge.decodeFocusedTextFieldRect(
                roleValue: "AXButton" as NSString,
                subroleValue: NSNull(),
                positionValue: posValue,
                sizeValue: sizeValue
            ),
            "non-text roles must return nil"
        )
        assertNil(
            AccessibilityBridge.decodeFocusedTextFieldRect(
                roleValue: "AXTextField" as NSString,
                subroleValue: NSNull(),
                positionValue: cannotCompleteValue,
                sizeValue: sizeValue
            ),
            "error AXValue in position slot must return nil"
        )
    }

    runSuite("AccessibilityBridge batch error fallback policy fails fast on timeouts and invalid elements") {
        assertFalse(
            AccessibilityBridge.shouldFallbackFromBatchError(.cannotComplete),
            "cannotComplete (timeout/wedged app) must fail fast without retrying individual IPCs"
        )
        assertFalse(
            AccessibilityBridge.shouldFallbackFromBatchError(.apiDisabled),
            "apiDisabled must fail fast"
        )
        assertFalse(
            AccessibilityBridge.shouldFallbackFromBatchError(.invalidUIElement),
            "invalidUIElement must fail fast"
        )
        assertTrue(
            AccessibilityBridge.shouldFallbackFromBatchError(.notImplemented),
            "notImplemented (no multi-attribute handler) should fall back to individual attribute reads"
        )
        assertTrue(
            AccessibilityBridge.shouldFallbackFromBatchError(.attributeUnsupported),
            "attributeUnsupported should fall back to individual attribute reads"
        )
        assertTrue(
            AccessibilityBridge.shouldFallbackFromBatchError(.illegalArgument),
            "illegalArgument should fall back to individual attribute reads"
        )
    }
}
