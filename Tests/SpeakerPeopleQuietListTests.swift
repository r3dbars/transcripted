import Foundation

/// Promises of Settings › Speakers' one quiet list:
///   - the top line says how many meetings have voices to name, and is
///     hidden when none do (or while the cards are already open);
///   - each person's line is "12 meetings", with one quiet extra at most:
///     "same as Mark?" for a likely duplicate, else "still learning";
///   - the cards open on Start and close once the last meeting is answered.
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
        assertTrue(List.showsNeedsNamingLine(meetings: 8, isReviewing: false))
        assertFalse(List.showsNeedsNamingLine(meetings: 8, isReviewing: true), "the open card says \"1 of 8\" itself")
        assertFalse(List.showsNeedsNamingLine(meetings: 0, isReviewing: false))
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

    runSuite("A duplicate suggestion wins over still learning, so there is one quiet extra at most") {
        assertEqual(
            List.subtitle(meetings: 3, hasLikelyDuplicate: true, sameAsName: "Dana Cole", isStillLearning: true),
            "3 meetings \u{00B7} same as Dana?"
        )
    }
}
