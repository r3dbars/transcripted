import AppKit
import Foundation

@MainActor
func testHomeMeetingSelectableText() async {
    runSuite("A transcript line's text view keeps its words, wraps, and right-clicking a word offers Fix spelling for it") {
        let view = HomeMeetingTranscriptTextView.make()
        var fixed: [String] = []
        view.onFixSpelling = { fixed.append($0) }
        let text = "We deployed it to the cloud, then Maple checked the cloud dashboard again later today."
        view.apply(text: text, dimmed: true)

        assertTrue(view.textStorage != nil, "the view keeps its text storage after it is made")
        assertEqual(view.string, text, "the words are shown")
        let oneLine = view.fittingSize(forWidth: 4000)
        let wrapped = view.fittingSize(forWidth: 120)
        assertTrue(oneLine.height > 0, "a line has height")
        assertTrue(wrapped.height > oneLine.height * 2, "a narrow width wraps onto several lines")
        assertEqual(view.fittingSize(forWidth: 120), wrapped, "asking again gives the same size")

        guard let layout = view.layoutManager, let container = view.textContainer else {
            return assertTrue(false, "the view has a layout stack")
        }
        view.frame = NSRect(x: 0, y: 0, width: 4000, height: oneLine.height)
        layout.ensureLayout(for: container)
        let cloud = (text as NSString).range(of: "cloud")
        let lastLetter = layout.boundingRect(
            forGlyphRange: layout.glyphRange(forCharacterRange: NSRange(location: NSMaxRange(cloud) - 1, length: 1), actualCharacterRange: nil),
            in: container
        )
        let origin = view.textContainerOrigin
        view.selectWordIfOutsideSelection(at: NSPoint(x: lastLetter.maxX - 1 + origin.x, y: lastLetter.midY + origin.y))
        assertEqual(view.selectedRange(), cloud, "a click on the right half of a word's last letter selects that word")

        let menu = view.addingFixSpelling(to: NSMenu())
        assertEqual(menu.items.first?.title, "Fix spelling\u{2026}", "the menu offers Fix spelling first")
        menu.performActionForItem(at: 0)
        assertEqual(fixed, ["cloud"], "choosing it hands over the selected word")

        let usedWidth = layout.usedRect(for: container).width
        view.selectWordIfOutsideSelection(at: NSPoint(x: usedWidth + 40 + origin.x, y: lastLetter.midY + origin.y))
        assertEqual(view.selectedRange(), cloud, "a click past the end of the line leaves the selection alone")

        view.setSelectedRange(NSRange(location: cloud.location + 1, length: 3))
        assertEqual(view.addingFixSpelling(to: NSMenu()).items.count, 0, "part of a word offers nothing")
        assertEqual(
            view.accessibilityRoleDescription(),
            NSAccessibility.Role.staticText.description(with: nil),
            "VoiceOver reads the line as text, not a text entry area"
        )
    }

    runSuite("Undo copy never claims meetings were put back when none were") {
        let none = MisheardWordFixCopy.undone(DictionaryPastMeetingUndoResult(restoredURLs: [], keptCount: 0, busyCount: 1))
        assertFalse(none.contains("back."), "nothing restored, nothing claimed")
        assertTrue(none.contains("busy"), "it says the meeting was busy")
        let one = MisheardWordFixCopy.undone(DictionaryPastMeetingUndoResult(restoredURLs: [URL(fileURLWithPath: "/a.md")], keptCount: 0))
        assertTrue(one.hasPrefix("Put 1 meeting back."), "a restored meeting is counted")
    }
}
