// CallRosterCue.swift
// What the call app's own participant tiles say about who was on a finished
// recording, as a cue for the pipeline: how many other people there were and
// what the app called them.
//
// A cue never names a voice. The names can add saved people to the naming
// lineup, where the voice still has to match, and the count can only lift a
// speaker cap the calendar invite set too low.
//
// The roster is a lower bound, never a full list. Speaker view, a pinned
// video, hidden non-video participants, paged galleries, a minimized window
// and missed reads all hide people. So the count never sets or tightens a
// cap: one name on screen is not proof of a one-on-one.
//
// Privacy: names are user content. Never log, report or send them.

import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

struct CallRosterCue: Sendable, Equatable {
    /// Other people's names as the call app showed them. For an app that
    /// cannot mark the user's own tile (Slack) this may include the user.
    let names: [String]
    /// Whether `names.count` counts other people only.
    let countsOthersOnly: Bool
}

enum CallRosterCuePolicy {
    /// The cue for one finished recording, or nil when the app showed nobody.
    static func cue(activity: CallSpeakerActivity, summary: CallSpeakerRecorderSummary) -> CallRosterCue? {
        let names = activity.rosterNames
        guard !names.isEmpty else { return nil }
        // Only apps whose tiles were actually read count: a leftover empty
        // window of another app says nothing about where the names came from.
        let apps = summary.tilePolls.filter { $0.value > 0 }.map(\.key)
        return CallRosterCue(
            names: names,
            countsOthersOnly: !apps.isEmpty && apps.allSatisfy(\.detectsSelf)
        )
    }

    /// How many other people to expect, from the calendar invite and the
    /// call app together. Same meaning as the invite count: people besides
    /// the user, nil when unknown.
    ///
    /// The roster can only raise an invite's number: more names on screen
    /// than on the invite means the invite's cap is too tight. With no
    /// invite it says nothing, so no cap is set.
    static func expectedPeople(invitedPeople: Int?, cue: CallRosterCue?) -> Int? {
        guard let invitedPeople, let cue, cue.countsOthersOnly else { return invitedPeople }
        return max(invitedPeople, cue.names.count)
    }
}
