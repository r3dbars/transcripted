// ClipboardRestoringTextPasterTests.swift
// Dictation paste-back puts the words in the target app, then restores the
// user's clipboard, and never brings back a concealed (password) clipboard.
//
// The suites run the real ClipboardRestoringTextPaster against a fake or a
// private named NSPasteboard, never the general one.

import AppKit
import Foundation

func testClipboardRestoringTextPaster() async {
    await MainActor.run {
        runSuite("ClipboardRestoringTextPaster.paste — dispatches after dictation text is on the pasteboard") {
            let pasteboard = FakeClipboardPasteboard(initialString: "synthetic existing clipboard")
            let paster = ClipboardRestoringTextPaster()
            let dictationText = "synthetic just-finished dictation"
            var observedTextAtPost: String?
            var postCount = 0

            let outcome = paster.paste(
                dictationText,
                pasteboard: pasteboard,
                accessibilityTrusted: { true },
                requestAccessibilityTrust: {},
                pasteDispatcher: {
                    postCount += 1
                    observedTextAtPost = pasteboard.string(forType: .string)
                    return true
                },
                confirmationSource: { NeutralFocusConfirmationSource() }
            )

            assertEqual(
                outcome,
                .copied(
                    ClipboardRestoringTextPaster.pasteNotConfirmedMessage,
                    reason: .pasteNotConfirmed
                ),
                "unverified paste dispatch should be reported as copied instead of pasted"
            )
            assertEqual(postCount, 1, "automatic paste should dispatch exactly once")
            assertEqual(
                observedTextAtPost,
                dictationText,
                "paste shortcut should only fire after the borrowed clipboard contains dictation text"
            )
        }
    }

    await runSuite("ClipboardRestoringTextPaster.paste — confirmed target read restores clipboard") {
        let existingClipboard = "synthetic existing clipboard"
        let dictationText = "synthetic delayed dictation"
        let pasteboardName = NSPasteboard.Name("TranscriptedDelayedPasteTest-\(UUID().uuidString)")
        let paster = await MainActor.run {
            ClipboardRestoringTextPaster()
        }

        let outcome = await MainActor.run {
            let pasteboard = NSPasteboard(name: pasteboardName)
            pasteboard.clearContents()
            pasteboard.setString(existingClipboard, forType: .string)
            return paster.paste(
                dictationText,
                pasteboard: pasteboard,
                accessibilityTrusted: { true },
                requestAccessibilityTrust: {},
                pasteDispatcher: {
                    _ = pasteboard.string(forType: .string)
                    return true
                },
                pasteConfirmed: { true },
                restoreDelay: 20_000_000,
                fallbackRestoreDelay: 120_000_000,
                pasteConfirmationWait: 0.2
            )
        }

        assertEqual(outcome, .pasted, "valid pasteback should report automatic paste")
        let waitTask = Task { @MainActor in
            await paster.waitForPendingClipboardRestore()
            let pasteboard = NSPasteboard(name: pasteboardName)
            return pasteboard.string(forType: .string)
        }

        let restoredClipboard = await waitTask.value
        assertEqual(
            restoredClipboard,
            existingClipboard,
            "waiting for pending restore should include the fallback restore before auto-enter"
        )
    }

    await runSuite("ClipboardRestoringTextPaster.paste — a concealed clipboard is never brought back after a fallback") {
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let secret = "synthetic concealed clipboard"
        let firstDictation = "synthetic unconfirmed dictation over a secret"
        let pasteboardName = NSPasteboard.Name("TranscriptedConcealedFallbackTest-\(UUID().uuidString)")
        let paster = await MainActor.run { ClipboardRestoringTextPaster() }

        let firstOutcome = await MainActor.run { () -> TextPasteOutcome in
            let pasteboard = NSPasteboard(name: pasteboardName)
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString(secret, forType: .string)
            item.setData(Data(), forType: concealed)
            pasteboard.writeObjects([item])
            return paster.paste(
                firstDictation,
                pasteboard: pasteboard,
                accessibilityTrusted: { true },
                requestAccessibilityTrust: {},
                pasteDispatcher: { true },
                confirmationSource: { NeutralFocusConfirmationSource() },
                pasteConfirmationWait: 0
            )
        }
        assertEqual(firstOutcome.copyReason, .pasteNotConfirmed, "the first paste should fall back to a manual copy")

        let secondOutcome = await MainActor.run { () -> TextPasteOutcome in
            let pasteboard = NSPasteboard(name: pasteboardName)
            return paster.paste(
                "synthetic next dictation",
                pasteboard: pasteboard,
                accessibilityTrusted: { true },
                requestAccessibilityTrust: {},
                pasteDispatcher: {
                    _ = pasteboard.string(forType: .string)
                    return true
                },
                pasteConfirmed: { true },
                restoreDelay: 5_000_000,
                fallbackRestoreDelay: 20_000_000
            )
        }
        assertEqual(secondOutcome, .pasted, "the second paste should succeed")
        await paster.waitForPendingClipboardRestore()
        let finalClipboard = await MainActor.run { NSPasteboard(name: pasteboardName).string(forType: .string) }
        assertTrue(finalClipboard != secret, "a concealed clipboard must not come back on a later paste")
        assertEqual(finalClipboard, firstDictation, "the next paste should restore what was on the clipboard when it started")
    }
}

@MainActor
/// A focus that can't observe a paste and makes no claim about taking text:
/// what a Mac with nothing focused (a CI runner) looks like. Suites that reach
/// the confirmation wait pass this; without it `paste` reads the real focused
/// element, so whatever window is in front on a busy dev Mac decides the outcome.
private final class NeutralFocusConfirmationSource: ClipboardPasteConfirmationSource {
    var canObservePaste: Bool { false }

    func confirmationMode(
        _ text: String,
        clipboardWasRead: Bool,
        clipboardReadAt: CFAbsoluteTime?,
        pasteDispatchedAt: CFAbsoluteTime
    ) -> String? { nil }

    func diagnosticsContext(clipboardReadAt: CFAbsoluteTime?, pasteDispatchedAt: CFAbsoluteTime) -> [String: String] { [:] }
}

/// A string-only pasteboard that stores whatever the paster writes.
@MainActor
private final class FakeClipboardPasteboard: ClipboardPasteboard {
    var changeCount = 0
    private var storedString: String?
    private var storedItems: [NSPasteboardItem]?

    init(initialString: String?) {
        self.storedString = initialString
    }

    var pasteboardItems: [NSPasteboardItem]? {
        if let storedString, let data = storedString.data(using: .utf8) {
            let item = NSPasteboardItem()
            item.setData(data, forType: .string)
            return [item]
        }
        return storedItems
    }

    @discardableResult
    func clearContents() -> Int {
        changeCount += 1
        storedString = nil
        storedItems = nil
        return changeCount
    }

    @discardableResult
    func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool {
        guard dataType == .string else { return false }
        storedString = string
        storedItems = nil
        changeCount += 1
        return true
    }

    func string(forType dataType: NSPasteboard.PasteboardType) -> String? {
        guard dataType == .string else { return nil }
        if let storedString { return storedString }
        return storedItems?.compactMap { item in
            item.data(forType: .string).flatMap { String(data: $0, encoding: .utf8) }
        }.first
    }

    @discardableResult
    func writePasteboardItems(_ items: [NSPasteboardItem]) -> Bool {
        changeCount += 1
        storedString = nil
        storedItems = items
        return true
    }
}
