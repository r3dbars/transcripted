// CallRosterCueTests.swift
// Promises:
// - The people the call app showed become a cue only when it showed someone.
// - The roster can raise the number of people a calendar invite expects, and
//   never lowers it.
// - With no invite the roster sets no number at all, however few names it
//   showed: one name on screen is not proof of a one-on-one.
// - An app that cannot mark the user's own tile never changes the count, and
//   a window of another app that showed no tiles does not spoil the count.
// Every name is fictional.

import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

private func summary(tilePolls: [CallSpeakerApp: Int], emptyWindows: [CallSpeakerApp: Int] = [:]) -> CallSpeakerRecorderSummary {
    var summary = CallSpeakerRecorderSummary()
    let tiles = tilePolls.values.reduce(0, +)
    summary.polls = tiles + 10
    summary.statusCounts = [.speakingIndicator: tiles, .noWindow: 10]
    summary.sawSpeakingIndicator = tiles > 0
    summary.tilePolls = tilePolls
    summary.meetingWindowPolls = tilePolls.merging(emptyWindows, uniquingKeysWith: +)
    return summary
}

private func activity(_ names: [String]) -> CallSpeakerActivity {
    CallSpeakerActivity(rosterNames: names, sawSpeakingIndicator: true)
}

func testCallRosterCue() {
    runSuite("CallRosterCue: nobody on screen is no cue") {
        assertEqual(CallRosterCuePolicy.cue(activity: activity([]), summary: summary(tilePolls: [.zoom: 90])), nil)
    }

    runSuite("CallRosterCue: the roster raises an invite's count and never lowers it") {
        let three = CallRosterCuePolicy.cue(
            activity: activity(["Sam Lee", "Grace Kim", "Robin Vale"]),
            summary: summary(tilePolls: [.zoom: 90])
        )
        assertEqual(three?.names.count, 3)
        assertEqual(CallRosterCuePolicy.expectedPeople(invitedPeople: 1, cue: three), 3, "a one-on-one invite the call outgrew")

        let one = CallRosterCuePolicy.cue(activity: activity(["Sam Lee"]), summary: summary(tilePolls: [.zoom: 90]))
        assertEqual(CallRosterCuePolicy.expectedPeople(invitedPeople: 4, cue: one), 4, "people can be off screen")
        assertEqual(CallRosterCuePolicy.expectedPeople(invitedPeople: 4, cue: nil), 4)
    }

    runSuite("CallRosterCue: with no invite the roster sets no number") {
        let one = CallRosterCuePolicy.cue(activity: activity(["Sam Lee"]), summary: summary(tilePolls: [.zoom: 900]))
        assertEqual(CallRosterCuePolicy.expectedPeople(invitedPeople: nil, cue: one), nil,
                    "speaker view or a pinned video shows one tile on a call of any size")
        let three = CallRosterCuePolicy.cue(
            activity: activity(["Sam Lee", "Grace Kim", "Robin Vale"]),
            summary: summary(tilePolls: [.browserMeet: 90])
        )
        assertEqual(CallRosterCuePolicy.expectedPeople(invitedPeople: nil, cue: three), nil)
        assertEqual(CallRosterCuePolicy.expectedPeople(invitedPeople: nil, cue: nil), nil)
    }

    runSuite("CallRosterCue: an app with no self marker never changes the count") {
        let slack = CallRosterCuePolicy.cue(
            activity: activity(["Sam Lee", "Grace Kim", "Robin Vale"]),
            summary: summary(tilePolls: [.slack: 90])
        )
        assertEqual(slack?.countsOthersOnly, false)
        assertEqual(CallRosterCuePolicy.expectedPeople(invitedPeople: 1, cue: slack), 1)
        assertEqual(slack?.names.count, 3, "the names still reach the lineup")
    }

    runSuite("CallRosterCue: another app's empty window does not spoil the count") {
        let zoomWithStraySlack = CallRosterCuePolicy.cue(
            activity: activity(["Sam Lee", "Grace Kim", "Robin Vale"]),
            summary: summary(tilePolls: [.zoom: 90], emptyWindows: [.slack: 1])
        )
        assertEqual(zoomWithStraySlack?.countsOthersOnly, true)
        assertEqual(CallRosterCuePolicy.expectedPeople(invitedPeople: 1, cue: zoomWithStraySlack), 3)

        let noTilesRead = CallRosterCuePolicy.cue(
            activity: activity(["Sam Lee", "Grace Kim"]),
            summary: summary(tilePolls: [:], emptyWindows: [.zoom: 5])
        )
        assertEqual(noTilesRead?.countsOthersOnly, false, "no app's tiles were read, so the count has no known source")
    }
}
