import Foundation

func testHomeRootAlertPolicy() {
    func states(
        confirmation: Bool = false,
        failure: Bool = false
    ) -> HomeRootAlertStates {
        HomeRootAlertStates(
            hasDeleteConfirmation: confirmation,
            hasDeleteFailure: failure
        )
    }

    runSuite("HomeRootAlertPolicy presents nothing when no state is set") {
        assertNil(
            HomeRootAlertPolicy.activeSlot(states()),
            "no alert should present when neither state is set"
        )
    }

    runSuite("HomeRootAlertPolicy presents whichever single state is set") {
        assertEqual(
            HomeRootAlertPolicy.activeSlot(states(confirmation: true)),
            .deleteConfirmation,
            "a set delete confirmation should present"
        )
        assertEqual(
            HomeRootAlertPolicy.activeSlot(states(failure: true)),
            .deleteFailure,
            "a set delete failure should present"
        )
    }

    runSuite("HomeRootAlertPolicy dismisses the confirmation first so a follow-up failure survives") {
        // Regression guard: a confirm action (e.g. dictation delete throws, or a
        // failed-meeting delete returns false) sets homeDeleteFailure *before*
        // SwiftUI writes nil to dismiss the confirmation. The confirmation
        // outranks the failure, so dismissal clears the confirmation and the
        // failure remains set to present next. If the binding cleared both
        // states instead, the failure alert would never appear.
        assertEqual(
            HomeRootAlertPolicy.activeSlot(states(confirmation: true, failure: true)),
            .deleteConfirmation,
            "with both a confirmation and a freshly-raised failure set, the confirmation is dismissed first and the failure is left to present"
        )
    }

    runSuite("HomeActionFailureCopy normalizes raw delete and rename errors") {
        assertEqual(
            HomeActionFailureCopy.retryTitle,
            "Try again",
            "Home failure alerts should expose a retry action"
        )
        assertEqual(
            HomeActionFailureCopy.detailsTitle,
            "Copy Details",
            "technical details should be behind an explicit affordance"
        )
        assertEqual(
            HomeActionFailureCopy.message(forFailureTitle: "Couldn't delete meeting"),
            "Transcripted couldn't remove this item. Check that your capture folder is available, then try again.",
            "delete failures should not show raw filesystem errors"
        )
        assertEqual(
            HomeActionFailureCopy.message(forFailureTitle: "Couldn't rename meeting"),
            "Transcripted couldn't rename this meeting. Check that the file is still in your capture folder, then try again.",
            "rename failures should explain the action without exposing raw NSError text"
        )
    }

    runSuite("Every failed meeting delete or rename shows a Couldn't title") {
        // Each delete catch (Transcribe again still running, a missing file,
        // anything else) and the rename catch read their title from here, so
        // the wording can't drift back to "Could not" in one branch.
        assertEqual(
            HomeActionFailureCopy.deleteMeetingTitle,
            "Couldn't delete meeting",
            "every failed meeting delete uses the same Couldn't title"
        )
        assertEqual(
            HomeActionFailureCopy.renameMeetingTitle,
            "Couldn't rename meeting",
            "a failed meeting rename uses the Couldn't title"
        )
        assertEqual(
            HomeActionFailureCopy.message(forFailureTitle: HomeActionFailureCopy.deleteMeetingTitle),
            "Transcripted couldn't remove this item. Check that your capture folder is available, then try again.",
            "the shared delete title still routes to the delete message"
        )
        assertEqual(
            HomeActionFailureCopy.message(forFailureTitle: HomeActionFailureCopy.renameMeetingTitle),
            "Transcripted couldn't rename this meeting. Check that the file is still in your capture folder, then try again.",
            "the shared rename title still routes to the rename message"
        )
    }

    runSuite("A rename that can't work yet says why instead of pointing at the capture folder") {
        assertEqual(
            HomeActionFailureCopy.renameFailureMessage(for: HomeMeetingRenameError.retranscriptionInProgress),
            "That meeting is being transcribed again. Try again when it finishes.",
            "renaming during Transcribe again should say to wait, not to check the folder"
        )
        assertEqual(
            HomeActionFailureCopy.renameFailureMessage(for: HomeMeetingRenameError.notOwnedMeeting),
            "This meeting is not managed by Transcripted.",
            "a transcript Transcripted doesn't own should say so"
        )
        assertEqual(
            HomeActionFailureCopy.renameFailureMessage(for: HomeMeetingRenameError.writeFailed),
            "Transcripted couldn't rename this meeting. Check that the file is still in your capture folder, then try again.",
            "other rename failures keep the general folder line"
        )
        assertEqual(
            HomeActionFailureCopy.renameFailureMessage(for: CocoaError(.fileWriteNoPermission)),
            "Transcripted couldn't rename this meeting. Check that the file is still in your capture folder, then try again.",
            "raw filesystem errors never reach the alert message"
        )
    }

    runSuite("A failure with nothing to retry or copy closes with one OK") {
        assertEqual(
            HomeActionFailureCopy.buttons(canRetry: false, hasDetails: false),
            .acknowledgeOnly,
            "a non-retryable failure without details must not show OK and Dismiss side by side"
        )
        assertEqual(
            HomeActionFailureCopy.buttons(canRetry: true, hasDetails: false),
            .actionAndSecondary,
            "a retryable failure keeps its action and Dismiss"
        )
        assertEqual(
            HomeActionFailureCopy.buttons(canRetry: false, hasDetails: true),
            .actionAndSecondary,
            "details stay reachable through Copy Details"
        )
        assertEqual(HomeActionFailureCopy.acknowledgeTitle, "OK", "the single button reads OK")
    }
}
