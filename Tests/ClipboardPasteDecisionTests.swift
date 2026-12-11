// ClipboardPasteDecisionTests.swift
// Paste-back must never overwrite a concealed or changed clipboard, and must
// never drop the dictation. Inputs are plain snapshot facts; outputs are the
// plan the paster must follow.

import Foundation

func testClipboardPasteDecision() {
    runSuite("A concealed password that could not be read refuses paste") {
        assertEqual(
            ClipboardPasteDecision.snapshotPastePlan(
                isComplete: false,
                cause: .unreadable,
                privacyPayloadMissing: true,
                hasCapturedRestorableData: false,
                changeCountMatches: true
            ),
            .refuse(.unreadable),
            "a password-manager copy whose payload was not captured must stay put"
        )
    }

    runSuite("A clipboard that changed during the snapshot refuses paste") {
        assertEqual(
            ClipboardPasteDecision.snapshotPastePlan(
                isComplete: true,
                cause: nil,
                privacyPayloadMissing: false,
                hasCapturedRestorableData: true,
                changeCountMatches: false
            ),
            .refuse(.changed),
            "a newer copy must not be overwritten even if the old snapshot looked complete"
        )
        assertEqual(
            ClipboardPasteDecision.snapshotPastePlan(
                isComplete: false,
                cause: .changed,
                privacyPayloadMissing: false,
                hasCapturedRestorableData: false,
                changeCountMatches: true
            ),
            .refuse(.changed),
            "a re-entrant or superseded snapshot must not borrow the clipboard"
        )
    }

    runSuite("A snapshot that captured nothing leaves the dictation on the clipboard") {
        assertFalse(
            ClipboardPasteDecision.shouldRestoreCapturedItems(
                isComplete: false,
                hasCapturedRestorableData: false
            ),
            "restoring an empty capture would wipe the dictation"
        )
    }

    runSuite("Unconfirmed paste keeps the dictation unless a different string replaced it") {
        assertEqual(
            ClipboardPasteDecision.fallbackRecovery(
                currentString: "the dictation",
                dictation: "the dictation",
                generationChanged: false
            ),
            .keepExistingDictation,
            "the recovery copy is already there"
        )
        assertEqual(
            ClipboardPasteDecision.fallbackRecovery(
                currentString: nil,
                dictation: "the dictation",
                generationChanged: false
            ),
            .recopyDictation,
            "an empty or rich-only rewrite must not drop the transcript"
        )
        assertEqual(
            ClipboardPasteDecision.fallbackRecovery(
                currentString: "something the user copied",
                dictation: "the dictation",
                generationChanged: false
            ),
            .leaveChangedClipboard,
            "a different string is the user's copy and stays"
        )
        assertEqual(
            ClipboardPasteDecision.fallbackRecovery(
                currentString: "the dictation",
                dictation: "the dictation",
                generationChanged: true
            ),
            .leaveChangedClipboard,
            "text from a superseded generation does not count as verified recovery"
        )
    }
}
