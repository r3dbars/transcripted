// ClipboardRestoringTextPasterTests.swift
// Dictation paste-back puts the words in the target app, then restores the
// user's clipboard, and never brings back a concealed (password) clipboard.
//
// The suites run the real ClipboardRestoringTextPaster against a fake or a
// private named NSPasteboard, never the general one.

import AppKit
import ApplicationServices
import Foundation

func testClipboardRestoringTextPaster() async {
    await MainActor.run {
        runSuite("The final focus check after a clipboard snapshot still requires the field seen at Stop") {
            let target = DictationPasteTarget(processIdentifier: 202, bundleIdentifier: nil)
            let field = "first" as NSString
            assertTrue(target.ownsFocusedElement(
                focusedProcessIdentifier: 202, expectedField: field, focusedField: field
            ))
            assertFalse(target.ownsFocusedElement(
                focusedProcessIdentifier: 202, expectedField: field, focusedField: "another composer" as NSString
            ))
            assertFalse(target.ownsFocusedElement(focusedProcessIdentifier: 202, expectedField: field))
        }

        runSuite("Stop accepts a deliberate app switch while recording and refuses a later destination") {
            let initial = DictationPasteTarget(processIdentifier: 101, bundleIdentifier: "com.example.Start")
            let stopped = DictationPasteTarget.atStop(frontmostPID: 202, ownPID: 303, previous: initial)
            assertEqual(stopped?.processIdentifier, 202)
            assertNil(stopped?.bundleIdentifier, "a changed app must not inherit the previous allow-list identity")
            assertEqual(DictationPasteTarget.atStop(frontmostPID: 101, ownPID: 303, previous: initial), initial)
            assertEqual(DictationPasteTarget.atStop(frontmostPID: 303, ownPID: 303, previous: initial), initial)
            let missing = DictationPasteTarget.atStop(frontmostPID: nil, ownPID: 303, previous: initial)
            assertNil(missing)

            for pinned in [stopped, missing] {
                let board = FakeClipboardPasteboard(initialString: "previous")
                var dispatched = false
                let outcome = ClipboardRestoringTextPaster().paste(
                    "only for the intended app", target: pinned, requireTarget: true, activationWait: 0,
                    pasteboard: board, accessibilityTrusted: { true }, requestAccessibilityTrust: {},
                    pasteDispatcher: { dispatched = true; return true },
                    confirmationSource: { NeutralFocusConfirmationSource() },
                    targetMatchesFrontmost: { $0.matches(processIdentifier: 404, bundleIdentifier: "com.example.Chat") }
                )
                assertFalse(dispatched)
                assertEqual(outcome.autoSendBlockReason, .targetChanged)
                assertEqual(board.string(forType: .string), "only for the intended app")
            }
        }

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

    await MainActor.run {
        runSuite("ClipboardRestoringTextPaster.capture — AX focused element CFTypeRef check is crash-proof") {
            let systemWide = AXUIElementCreateSystemWide()
            var boundedCount = 0
            let wrongType = FocusedTextPasteConfirmationPolicy.boundedFocusedElement(
                systemWide: systemWide,
                setMessagingTimeout: { _, _ in boundedCount += 1 },
                copyFocusedElement: { _ in "not an AXUIElement" as CFString }
            )
            assertNil(wrongType, "non-AXUIElement CFTypeRef must degrade to nil without crashing")
            assertEqual(boundedCount, 1, "the mismatched object must never be passed to AXUIElementSetMessagingTimeout")

            let missing = FocusedTextPasteConfirmationPolicy.boundedFocusedElement(
                systemWide: systemWide,
                setMessagingTimeout: { _, _ in },
                copyFocusedElement: { _ in nil }
            )
            assertNil(missing, "missing focused element returns nil")
        }

        runSuite("ClipboardRestoringTextPaster.restorePasteboardItems — preserves user copy and restores only unchanged temporary text") {
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("TranscriptedRestoreGuardTest-\(UUID().uuidString)"))
            let paster = ClipboardRestoringTextPaster()
            let original = "synthetic original"
            let temporary = "synthetic temporary dictation"
            let userCopy = "synthetic user copy"

            pasteboard.clearContents()
            pasteboard.setString(original, forType: .string)
            let snapshot = paster.snapshotPasteboardItems(from: pasteboard)

            pasteboard.clearContents()
            pasteboard.setString(temporary, forType: .string)
            let tempCount = pasteboard.changeCount

            pasteboard.clearContents()
            pasteboard.setString(userCopy, forType: .string)
            paster.restorePasteboardItems(snapshot, temporaryString: temporary, temporaryChangeCount: tempCount, to: pasteboard)
            assertEqual(pasteboard.string(forType: .string), userCopy, "restore must never overwrite a user copy")

            pasteboard.clearContents()
            pasteboard.setString(temporary, forType: .string)
            let unchangedCount = pasteboard.changeCount
            paster.restorePasteboardItems(snapshot, temporaryString: temporary, temporaryChangeCount: unchangedCount, to: pasteboard)
            assertEqual(pasteboard.string(forType: .string), original, "unchanged temporary clipboard should restore cleanly")
        }

        runSuite("ClipboardRestoringTextPaster.snapshotPasteboardItems — prioritizes cheap types, skips file promises, blocks nested snapshots") {
            let ordered = ClipboardRestoringTextPaster.prioritizedSnapshotTypes([
                .tiff,
                NSPasteboard.PasteboardType("dyn.custom"),
                .png,
                .string,
            ])
            assertEqual(ordered, [.string, .png, .tiff, NSPasteboard.PasteboardType("dyn.custom")])

            let pasteboard = NSPasteboard(name: NSPasteboard.Name("TranscriptedSnapshotPolicyTest-\(UUID().uuidString)"))
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString("kept text", forType: .string)
            item.setData(Data([1, 2]), forType: NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"))
            pasteboard.writeObjects([item])
            let snapshot = ClipboardRestoringTextPaster().snapshotPasteboardItems(from: pasteboard)
            assertTrue(snapshot.isComplete, "file-promise types are skipped without blocking restorable text")
            assertNil(snapshot.items.first?[NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url")])

            ClipboardRestoringTextPaster.isSnapshottingPasteboard = true
            let nested = ClipboardRestoringTextPaster().snapshotPasteboardItems(from: pasteboard)
            ClipboardRestoringTextPaster.isSnapshottingPasteboard = false
            assertFalse(nested.isComplete, "nested re-entrant snapshots must be blocked")
            assertEqual(nested.incompleteCause, .changed)
        }
    }

    await runSuite("ClipboardRestoringTextPaster.snapshotPasteboardItems — own-process lazy provider does not self-deadlock on main") {
        final class LazyStringProvider: NSObject, NSPasteboardItemDataProvider {
            let value: String
            var provided = false
            init(_ value: String) { self.value = value }
            func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                provided = true
                item.setString(value, forType: type)
            }
        }

        let pasteboardName = NSPasteboard.Name("TranscriptedOwnProcessLazyTest-\(UUID().uuidString)")
        let (snapshot, provided) = await MainActor.run { () -> (ClipboardRestoringTextPaster.PasteboardSnapshot, Bool) in
            let pasteboard = NSPasteboard(name: pasteboardName)
            pasteboard.clearContents()
            let provider = LazyStringProvider("copied inside Transcripted")
            let item = NSPasteboardItem()
            item.setDataProvider(provider, forTypes: [.string])
            pasteboard.writeObjects([item])
            let result = ClipboardRestoringTextPaster().snapshotPasteboardItems(from: pasteboard)
            return (result, provider.provided)
        }

        assertTrue(provided, "main-thread snapshot must pump runloop to service own-process lazy provider")
        assertTrue(snapshot.isComplete, "own-process lazy pasteboard must not time out as incomplete")
        assertEqual(
            snapshot.items.first?[.string].flatMap { String(data: $0, encoding: .utf8) },
            "copied inside Transcripted"
        )
    }

    await runSuite("ClipboardRestoringTextPaster.paste — never overwrites a user copy made during paste or after fallback") {
        let pasteboardName = NSPasteboard.Name("TranscriptedUserCopyDuringPaste-\(UUID().uuidString)")
        let paster = await MainActor.run { ClipboardRestoringTextPaster() }

        // 1. User copy made after a confirmed paste survives scheduled restore.
        let confirmedCopy = "user copy after confirmed paste"
        let outcome1 = await MainActor.run { () -> TextPasteOutcome in
            let pasteboard = NSPasteboard(name: pasteboardName)
            pasteboard.clearContents()
            pasteboard.setString("before paste", forType: .string)
            let outcome = paster.paste(
                "dictated words",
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
            pasteboard.clearContents()
            pasteboard.setString(confirmedCopy, forType: .string)
            return outcome
        }
        assertEqual(outcome1, .pasted)
        await paster.waitForPendingClipboardRestore()
        let clipboardAfterConfirmed = await MainActor.run { NSPasteboard(name: pasteboardName).string(forType: .string) }
        assertEqual(clipboardAfterConfirmed, confirmedCopy)

        // 2. Same-text rich user copy made during an unconfirmed paste is preserved across the next paste.
        let sharedText = "synthetic shared text"
        let customType = NSPasteboard.PasteboardType("com.transcripted.same-text-rich-copy")
        let customData = Data([0xfe, 0xed])
        await MainActor.run {
            let pasteboard = NSPasteboard(name: pasteboardName)
            pasteboard.clearContents()
            pasteboard.setString("before unconfirmed paste", forType: .string)
            _ = paster.paste(
                sharedText,
                pasteboard: pasteboard,
                accessibilityTrusted: { true },
                requestAccessibilityTrust: {},
                pasteDispatcher: {
                    let userItem = NSPasteboardItem()
                    userItem.setString(sharedText, forType: .string)
                    userItem.setData(customData, forType: customType)
                    pasteboard.clearContents()
                    pasteboard.writeObjects([userItem])
                    return true
                },
                confirmationSource: { NeutralFocusConfirmationSource() },
                pasteConfirmationWait: 0
            )
            _ = paster.paste(
                "next dictation",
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
        await paster.waitForPendingClipboardRestore()
        let preservedRich = await MainActor.run {
            NSPasteboard(name: pasteboardName).pasteboardItems?.first?.data(forType: customType)
        }
        assertEqual(preservedRich, customData, "same-text rich user copy during paste must never be replaced later")

        // 3. Copy made after a fallback copy is never overwritten by the next paste's pre-fallback snapshot.
        let copyAfterFallback = "user copy after fallback"
        await MainActor.run {
            let pasteboard = NSPasteboard(name: pasteboardName)
            pasteboard.clearContents()
            pasteboard.setString("before fallback", forType: .string)
            _ = paster.paste(
                "unconfirmed fallback dictation",
                pasteboard: pasteboard,
                accessibilityTrusted: { true },
                requestAccessibilityTrust: {},
                pasteDispatcher: { true },
                confirmationSource: { NeutralFocusConfirmationSource() },
                pasteConfirmationWait: 0
            )
            pasteboard.clearContents()
            pasteboard.setString(copyAfterFallback, forType: .string)
            _ = paster.paste(
                "confirmed follow-up dictation",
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
        await paster.waitForPendingClipboardRestore()
        let clipboardAfterFallbackCopy = await MainActor.run { NSPasteboard(name: pasteboardName).string(forType: .string) }
        assertEqual(
            clipboardAfterFallbackCopy,
            copyAfterFallback,
            "a copy made after fallback must win over the saved pre-fallback clipboard"
        )
    }

    await runSuite("ClipboardRestoringTextPaster.paste — Auto Enter never fires on likely or unconfirmed selected-target paste") {
        let existingClipboard = "selected app original clipboard"
        let pasteboardName = NSPasteboard.Name("TranscriptedSelectedAutoEnter-\(UUID().uuidString)")
        let paster = await MainActor.run { ClipboardRestoringTextPaster() }
        let selectedTarget = DictationPasteTarget(processIdentifier: 99_999, bundleIdentifier: "com.example.Chat")

        let likelyOutcome = await MainActor.run { () -> TextPasteOutcome in
            let pasteboard = NSPasteboard(name: pasteboardName)
            pasteboard.clearContents()
            pasteboard.setString(existingClipboard, forType: .string)
            return paster.paste(
                "selected target dictation",
                target: selectedTarget,
                pasteboard: pasteboard,
                accessibilityTrusted: { true },
                requestAccessibilityTrust: {},
                pasteDispatcher: {
                    _ = pasteboard.string(forType: .string)
                    return true
                },
                confirmationSource: { NeutralFocusConfirmationSource() },
                targetMatchesFrontmost: { $0 == selectedTarget },
                restoreDelay: 5_000_000,
                fallbackRestoreDelay: 20_000_000,
                pasteConfirmationWait: 0.02
            )
        }
        assertEqual(likelyOutcome, .likelyPasted, "read without AX proof is only a likely paste")
        assertFalse(likelyOutcome.allowsAutoSend, "likely paste on a selected target must never authorize Auto Enter")
        assertEqual(likelyOutcome.autoSendBlockReason, .pasteUnverified)
        await paster.waitForPendingClipboardRestore()
        let clipboardAfterLikely = await MainActor.run { NSPasteboard(name: pasteboardName).string(forType: .string) }
        assertEqual(clipboardAfterLikely, existingClipboard)

        assertTrue(selectedTarget.ownsFocusedElement(focusedProcessIdentifier: 99_999))
        assertTrue(selectedTarget.ownsFocusedElement(focusedProcessIdentifier: nil), "unknown focused PID does not block")
        assertFalse(selectedTarget.ownsFocusedElement(focusedProcessIdentifier: 12_345), "different focused PID blocks Auto Enter")
    }

    await runSuite("ClipboardRestoringTextPaster.restorePendingClipboardsBeforeQuit — runs delayed restore immediately") {
        let originalClipboard = "clipboard before app quit"
        let pasteboardName = NSPasteboard.Name("TranscriptedQuitRestore-\(UUID().uuidString)")
        let paster = await MainActor.run { ClipboardRestoringTextPaster() }

        let (outcome, afterQuit) = await MainActor.run { () -> (TextPasteOutcome, String?) in
            let pasteboard = NSPasteboard(name: pasteboardName)
            pasteboard.clearContents()
            pasteboard.setString(originalClipboard, forType: .string)
            let result = paster.paste(
                "dictation right before quit",
                pasteboard: pasteboard,
                accessibilityTrusted: { true },
                requestAccessibilityTrust: {},
                pasteDispatcher: {
                    _ = pasteboard.string(forType: .string)
                    return true
                },
                pasteConfirmed: { false },
                restoreDelay: 5_000_000,
                fallbackRestoreDelay: 5_000_000_000,
                pasteConfirmationWait: 0.02
            )
            ClipboardRestoringTextPaster.restorePendingClipboardsBeforeQuit()
            return (result, pasteboard.string(forType: .string))
        }
        assertEqual(outcome, .likelyPasted)
        assertEqual(afterQuit, originalClipboard, "quit must restore delayed clipboard immediately")
        await paster.waitForPendingClipboardRestore()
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
