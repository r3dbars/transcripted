import Foundation

/// Promises of Settings › Speakers' one quiet list:
///   - the top line says how many meetings have voices to name, and is
///     hidden when none do (or while the cards are already open);
///   - each person's line is "12 meetings", with one quiet extra at most:
///     "same as Mark?" for a likely duplicate, else "still learning";
///   - the cards open on Start, close on Close or once the last meeting is
///     answered, and a meeting asked for with nothing queued shows alone;
///   - hover-only row actions also show on keyboard focus and are all named
///     VoiceOver actions, and the row's status is spoken.
func testSpeakerPeopleQuietList() {
    typealias List = SpeakerPeopleQuietList

    runSuite("The needs-naming line counts meetings and hides at zero") {
        assertEqual(List.needsNamingLine(meetings: 8), "8 meetings have voices to name")
        assertEqual(List.needsNamingLine(meetings: 2), "2 meetings have voices to name")
        assertEqual(List.needsNamingLine(meetings: 1), "1 meeting has voices to name", "one meeting is singular")
        assertNil(List.needsNamingLine(meetings: 0), "nothing to name, no line")
        assertNil(List.needsNamingLine(meetings: -3), "a bad count never shows a line")
    }

    runSuite("The line shows only while something waits and the cards are closed") {
        assertTrue(List.showsNeedsNamingLine(meetings: 8, cardsShown: false))
        assertFalse(List.showsNeedsNamingLine(meetings: 8, cardsShown: true), "the open card says \"1 of 8\" itself")
        assertFalse(List.showsNeedsNamingLine(meetings: 0, cardsShown: false))
    }

    runSuite("Start opens the cards, and they stay while something on them is live") {
        assertFalse(List.showsReviewCards(isReviewing: false, hasFinishedCard: false, hasSaveError: false, hasTranscriptCard: false))
        assertTrue(List.showsReviewCards(isReviewing: true, hasFinishedCard: false, hasSaveError: false, hasTranscriptCard: false))
        assertTrue(List.showsReviewCards(isReviewing: false, hasFinishedCard: true, hasSaveError: false, hasTranscriptCard: false), "Undo stays reachable")
        assertTrue(List.showsReviewCards(isReviewing: false, hasFinishedCard: false, hasSaveError: true, hasTranscriptCard: false), "a failed save is never hidden")
        assertTrue(List.showsReviewCards(isReviewing: false, hasFinishedCard: false, hasSaveError: false, hasTranscriptCard: true), "a meeting asked for from Meetings opens its card")
    }

    runSuite("The cards close once the last meeting is answered") {
        assertTrue(List.keepsReviewing(isReviewing: true, meetingsLeft: 3, hasFinishedCard: false))
        assertTrue(List.keepsReviewing(isReviewing: true, meetingsLeft: 0, hasFinishedCard: true), "Undo is still up")
        assertFalse(List.keepsReviewing(isReviewing: true, meetingsLeft: 0, hasFinishedCard: false))
        assertFalse(List.keepsReviewing(isReviewing: false, meetingsLeft: 3, hasFinishedCard: false))
    }

    runSuite("A person's line is just the meeting count by default") {
        assertEqual(List.subtitle(meetings: 12, hasLikelyDuplicate: false, sameAsName: nil, isStillLearning: false), "12 meetings")
        assertEqual(List.subtitle(meetings: 1, hasLikelyDuplicate: false, sameAsName: nil, isStillLearning: false), "1 meeting")
        assertEqual(List.subtitle(meetings: 0, hasLikelyDuplicate: false, sameAsName: nil, isStillLearning: false), "0 meetings")
    }

    runSuite("A likely duplicate says who, by first name") {
        assertEqual(
            List.subtitle(meetings: 12, hasLikelyDuplicate: true, sameAsName: "Mark Ellis", isStillLearning: false),
            "12 meetings \u{00B7} same as Mark?"
        )
        assertEqual(
            List.subtitle(meetings: 2, hasLikelyDuplicate: true, sameAsName: nil, isStillLearning: false),
            "2 meetings \u{00B7} same as another voice?",
            "an unnamed match still says something"
        )
        assertEqual(List.sameAsPhrase(for: "  Priya  "), "same as Priya?")
    }

    runSuite("A voice still learning says so") {
        assertEqual(
            List.subtitle(meetings: 3, hasLikelyDuplicate: false, sameAsName: nil, isStillLearning: true),
            "3 meetings \u{00B7} still learning"
        )
    }

    runSuite("The Start line hides whenever the stack shows anything") {
        for (finished, error, transcript) in [(true, false, false), (false, true, false), (false, false, true)] {
            let shown = List.showsReviewCards(
                isReviewing: false, hasFinishedCard: finished, hasSaveError: error, hasTranscriptCard: transcript
            )
            assertTrue(shown)
            assertFalse(
                List.showsNeedsNamingLine(meetings: 2, cardsShown: shown),
                "a save error, a finished card or a transcript card never sits under a Start line"
            )
        }
    }

    runSuite("Start opens the cards, Close shuts them, and the last answer closes them") {
        var cards = List.ReviewCards()
        assertFalse(cards.isOpen, "cards start closed")
        cards.open(meetingsWaiting: 3)
        assertTrue(cards.isOpen)
        cards.close()
        assertFalse(cards.isOpen, "Close puts them away with meetings still waiting")
        cards.open(meetingsWaiting: 0)
        assertFalse(cards.isOpen, "Start with nothing waiting opens nothing")

        cards.open(meetingsWaiting: 1)
        cards.stackChanged(meetingsLeft: 0, hasFinishedCard: true)
        assertTrue(cards.isOpen, "Done on the last card keeps them open while Undo is up")
        cards.stackChanged(meetingsLeft: 0, hasFinishedCard: false)
        assertFalse(cards.isOpen, "once it saves they close")
        cards.stackChanged(meetingsLeft: 2, hasFinishedCard: false)
        assertFalse(cards.isOpen, "a meeting coming back doesn't reopen closed cards")
    }

    runSuite("A visit starts closed unless Meetings or Home asked for a queue with something in it") {
        var cards = List.ReviewCards(isOpen: true)
        cards.pageAppeared(openRequested: false, meetingsWaiting: 4)
        assertFalse(cards.isOpen, "coming back to the page starts closed")
        cards.pageAppeared(openRequested: true, meetingsWaiting: 4)
        assertTrue(cards.isOpen)
        cards.pageAppeared(openRequested: true, meetingsWaiting: 0)
        assertFalse(cards.isOpen, "a request with nothing waiting doesn't leave the cards stuck open")
    }

    runSuite("A meeting asked for with nothing queued shows only its own card") {
        assertTrue(List.requestOpensQueue(forMeeting: false, meetingHasQueuedCard: false, meetingsWaiting: 3), "Home's attention row opens the queue")
        assertFalse(List.requestOpensQueue(forMeeting: false, meetingHasQueuedCard: false, meetingsWaiting: 0), "nothing waiting, nothing opens")
        assertTrue(List.requestOpensQueue(forMeeting: true, meetingHasQueuedCard: true, meetingsWaiting: 3), "a queued meeting opens with its card on top")
        assertFalse(
            List.requestOpensQueue(forMeeting: true, meetingHasQueuedCard: false, meetingsWaiting: 3),
            "an unqueued meeting never opens the whole queue"
        )

        var cards = List.ReviewCards(isOpen: true)
        cards.transcriptCardClosed()
        assertFalse(cards.isOpen, "closing that meeting's card goes back to the line, not into the queue")
        assertFalse(List.hidesTopCardVoices(cardsShown: true, hasTranscriptCard: true), "the queue's top card isn't drawn under a transcript card")
        assertFalse(List.hidesTopCardVoices(cardsShown: false, hasTranscriptCard: false), "closed cards hide no voices")
        assertTrue(List.hidesTopCardVoices(cardsShown: true, hasTranscriptCard: false))
    }

    runSuite("A row's actions show on hover or keyboard focus, and VoiceOver reaches every one") {
        assertFalse(List.showsRowActions(isHovering: false, hasKeyboardFocus: false, isExpanded: false, isPlaying: false))
        assertTrue(List.showsRowActions(isHovering: false, hasKeyboardFocus: true, isExpanded: false, isPlaying: false), "Tab into the row shows them")
        assertTrue(List.showsRowActions(isHovering: true, hasKeyboardFocus: false, isExpanded: false, isPlaying: false))

        assertEqual(
            List.rowActions(hasClip: true, isPlaying: false, isNamed: true, hasMergeTargets: true, canUndoMerge: true).map(\.title),
            ["Play sample", "Rename", "Merge into…", "Undo merge", "Delete"]
        )
        assertEqual(
            List.rowActions(hasClip: true, isPlaying: true, isNamed: false, hasMergeTargets: false, canUndoMerge: false).map(\.title),
            ["Stop sample", "Name", "Delete"],
            "rename (Name) and delete are always there"
        )
    }

    runSuite("VoiceOver hears a row's status, not just the tooltip") {
        assertEqual(List.rowAccessibilityHint(statusNote: "Check name", standingExplanation: "2 more meetings"), "Check name. 2 more meetings")
        assertEqual(List.rowAccessibilityHint(statusNote: "Waiting in review", standingExplanation: nil), "Waiting in review")
        assertNil(List.rowAccessibilityHint(statusNote: nil, standingExplanation: "  "))
    }

    runSuite("A duplicate suggestion wins over still learning, so there is one quiet extra at most") {
        assertEqual(
            List.subtitle(meetings: 3, hasLikelyDuplicate: true, sameAsName: "Dana Cole", isStillLearning: true),
            "3 meetings \u{00B7} same as Dana?"
        )
    }
}
