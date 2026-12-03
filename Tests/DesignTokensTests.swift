import AppKit
import Foundation

func testDesignTokens() {
    runSuite("DesignTokens — six text roles at the agreed sizes") {
        let sizes = TextRole.allCases.map(\.size)
        assertEqual(sizes, [28, 15, 13, 12, 11, 11], "display, heading, body, meta, small, label")
        assertTrue(TextRole.label.isUppercased && TextRole.label.tracking > 0, "the label role is uppercase and tracked")
        assertTrue(
            TextRole.allCases.filter { $0 != .label }.allSatisfy { !$0.isUppercased && $0.tracking == 0 },
            "only the label role changes case or tracking"
        )
    }

    runSuite("DesignTokens — page titles are the system font, semibold") {
        let display = TextRole.display.nsFont()
        let system = NSFont.systemFont(ofSize: 28, weight: .semibold)
        assertEqual(display.pointSize, 28)
        assertEqual(display.fontName, system.fontName, "display is the system sans, not a serif")
    }

    runSuite("DesignTokens — section labels are the system sans font, 11 pt semibold") {
        let label = TextRole.label.nsFont()
        let system = NSFont.systemFont(ofSize: 11, weight: .semibold)
        assertEqual(label.pointSize, 11, "label uses 11 pt")
        assertEqual(label.fontName, system.fontName, "label uses the native system sans face")
        assertFalse(label.isFixedPitch, "label is proportional sans, not monospaced")
        assertEqual(TextRole.label.defaultWeight, .semibold, "label defaults to semibold")
        assertEqual(
            TextRole.label.nsFont(weight: .medium).fontName,
            NSFont.systemFont(ofSize: 11, weight: .medium).fontName,
            "weight override applies to label like the other system roles"
        )
    }

    runSuite("DesignTokens — the popover and main window read the shared colors") {
        assertTrue(MenuTokens.textPrimaryNS === DesignTokens.NS.ink, "popover ink is the shared ink")
        assertTrue(MenuTokens.buttonBackgroundNS === DesignTokens.NS.ink, "popover filled buttons are ink")
        assertTrue(MenuTokens.statusReadyNS !== DesignTokens.NS.live, "ready is not green")
        assertEqual(MenuTokens.cardCornerRadius, DesignTokens.Radius.control, "popover cards use the control radius")
        assertEqual(LibraryTokens.radiusRaised, DesignTokens.Radius.surface, "raised cards use the surface radius")
    }

    runSuite("DesignTokens — island prompt buttons take their style from what they do") {
        let warning = NotchIslandMeetingContent.Prompt(
            title: "No sound",
            detail: "Nothing heard for 2 minutes.",
            countdown: "",
            primaryTitle: "Stop",
            secondaryTitle: "Dismiss",
            tertiaryTitle: nil
        )
        assertEqual(warning.primaryRole, .primary, "a warning's Stop and transcribe defaults to the primary, not red")
        assertEqual(warning.secondaryRole, .standard, "Dismiss stays the quiet pill")
    }
}
