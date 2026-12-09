import AppKit

@MainActor
func testPasteLastDictationFeedback() {
    runSuite("PasteLastDictationFeedback maps pasted outcome to short success copy") {
        let feedback = PasteLastDictationFeedback.presentation(for: .pasted)

        assertEqual(feedback.title, "Pasted", "pasted title, the same word as the island")
        assertEqual(feedback.detail, "Text went to the focused app.", "pasted detail")
        assertEqual(feedback.tone, .success, "pasted tone")
        assertTrue(
            feedback.dismissDelayNanoseconds <= 2_000_000_000,
            "success feedback should clear quickly instead of lingering like a stuck state"
        )
    }

    runSuite("PasteLastDictationFeedback maps copied and failed outcomes to visible caution copy") {
        let copied = PasteLastDictationFeedback.presentation(
            for: .copied("Couldn't paste automatically. Your text is on the clipboard — press ⌘V.", reason: .pasteEventCreationFailed)
        )
        let failed = PasteLastDictationFeedback.presentation(
            for: .failed("Couldn't prepare the clipboard for automatic paste.", reason: .unknown)
        )

        assertEqual(copied.title, "Copied instead", "copied title")
        assertEqual(copied.detail, "Couldn't paste automatically. Your text is on the clipboard — press ⌘V.", "copied detail")
        assertEqual(copied.tone, .caution, "copied tone")
        assertEqual(failed.title, "Couldn't paste again", "failed title names the island's Paste again button")
        assertEqual(failed.detail, "Couldn't prepare the clipboard for automatic paste.", "failed detail")
        assertEqual(failed.tone, .caution, "failed tone")
        assertTrue(
            copied.dismissDelayNanoseconds >= 3_500_000_000 && failed.dismissDelayNanoseconds >= 3_500_000_000,
            "problem feedback should stay visible long enough to scan"
        )
    }

    runSuite("PasteLastDictationFeedback maps a likely paste to the same success copy as a confirmed one") {
        let feedback = PasteLastDictationFeedback.presentation(for: .likelyPasted)

        assertEqual(feedback, PasteLastDictationFeedback.presentation(for: .pasted), "a likely paste should not read as a problem")
    }

    runSuite("PasteLastDictationFeedback does not title a paste with no evidence as a failure") {
        let message = ClipboardRestoringTextPaster.pasteNotConfirmedMessage
        let feedback = PasteLastDictationFeedback.presentation(
            for: .copied(message, reason: .pasteNotConfirmed)
        )

        assertEqual(feedback.title, "Paste not confirmed", "a paste that may have landed should not say it was copied instead")
        assertEqual(feedback.detail, message, "no-evidence paste detail")
        assertEqual(feedback.tone, .caution, "no-evidence paste tone")
        assertTrue(
            feedback.dismissDelayNanoseconds >= 3_500_000_000,
            "recovery feedback should stay visible long enough to scan"
        )
    }

    runSuite("Paste feedback fits two detail lines below the title") {
        _ = NSApplication.shared
        let feedback = PasteLastDictationFeedback.presentation(
            for: .copied("Couldn't paste automatically. Your text is on the clipboard. Press ⌘V.", reason: .pasteEventCreationFailed)
        )
        let view = PasteLastDictationFeedbackView(feedback: feedback)
        view.layoutSubtreeIfNeeded()

        let labels = view.subviews.compactMap { $0 as? NSTextField }
        guard let title = labels.first(where: { $0.stringValue == feedback.title }),
              let detail = labels.first(where: { $0.stringValue == feedback.detail }) else {
            assertTrue(false, "the toast should contain both title and detail")
            return
        }
        assertEqual(detail.cell?.usesSingleLineMode, false, "the detail should allow wrapping in the AppKit cell")
        assertEqual(
            detail.maximumNumberOfLines,
            PasteLastDictationFeedbackView.maxDetailLines,
            "the detail should allow up to four lines"
        )
        assertEqual(view.preferredSize, PasteLastDictationFeedbackView.size, "a short detail keeps the two-line card")
        assertTrue(detail.frame.maxY < title.frame.minY, "the detail should have space below the title")
        assertTrue(view.bounds.contains(detail.frame), "the detail should fit inside the toast")
        let measured = detail.cell?.cellSize(forBounds: detail.frame).height ?? 0
        assertTrue(measured > 17 && measured <= detail.frame.height, "the wrapped detail should fit completely")
        assertEqual(view.accessibilityValue() as? String, feedback.accessibilityValue, "VoiceOver should read the full feedback")
    }

    runSuite("Paste feedback grows to show a long fallback message to the end") {
        _ = NSApplication.shared
        let message = "Couldn't paste automatically without risking your current clipboard. "
            + "It holds something too big to set aside. The dictation was saved."
        let feedback = PasteLastDictationFeedback.presentation(for: .copied(message, reason: .pasteEventCreationFailed))
        let view = PasteLastDictationFeedbackView(feedback: feedback)
        view.layoutSubtreeIfNeeded()

        let labels = view.subviews.compactMap { $0 as? NSTextField }
        guard let title = labels.first(where: { $0.stringValue == feedback.title }),
              let detail = labels.first(where: { $0.stringValue == feedback.detail }) else {
            assertTrue(false, "the toast should contain both title and detail")
            return
        }
        assertTrue(
            view.preferredSize.height > PasteLastDictationFeedbackView.size.height,
            "a message longer than two lines should make the card taller"
        )
        assertEqual(view.bounds.size, view.preferredSize, "the view should be the size the panel is given")
        assertEqual(view.preferredSize.width, PasteLastDictationFeedbackView.size.width, "the card keeps its width")
        assertTrue(detail.frame.maxY < title.frame.minY, "the detail should stay below the title")
        assertTrue(view.bounds.contains(detail.frame), "the detail should fit inside the toast")
        let measured = detail.cell?.cellSize(
            forBounds: NSRect(x: 0, y: 0, width: detail.frame.width, height: .greatestFiniteMagnitude)
        ).height ?? .greatestFiniteMagnitude
        assertTrue(measured <= detail.frame.height, "the whole message should fit, not end in an ellipsis")
    }
}
