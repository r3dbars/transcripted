// SpeakerLibrarySnapshotTelemetry.swift
// `speaker_library_snapshot`: at most once per local day per install, the
// shape of the saved-voice library, so the field shows whether it gets
// healthier: how many people are saved and named, how many Transcripted can
// name on its own, how many are frozen by a dispute, how much one-meeting
// clutter there is, how many named pairs look like one person saved twice,
// and how many unnamed voices already sound like a named person.
// Rides `AnalyticsDailyTasks` (the `app_active_day` tick and throttle; the
// app registers it in `TranscriptedAppDelegate+SettingsActions.swift`); the
// database read (`SpeakerSettingsStore.librarySnapshotProperties`) runs on that
// task's utility queue, off the main actor.
//
// Buckets and a fixed model enum only. No names, ids, embeddings or scores
// leave; voiceprints are compared in memory to count pairs.

import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

enum SpeakerLibrarySnapshotTelemetry {
    static let eventName = "speaker_library_snapshot"
    static let storageKey = "analyticsLastSpeakerLibrarySnapshotDay"
    /// Past this many saved profiles the per-person reads and voiceprint
    /// comparisons are skipped (`skipped`).
    static let workCap = 400

    /// One saved profile, as plain facts.
    struct Person: Sendable {
        let named: Bool
        let disputed: Bool
        /// Distinct meetings the person was confirmed in.
        let confirmedMeetings: Int
        /// Meetings this voice was heard in (`callCount`).
        let meetingsHeard: Int
        let voiceprint: [Float]
    }

    static func peopleBucket(_ count: Int) -> String {
        switch count {
        case ..<1: return "0"
        case 1...4: return "1_4"
        case 5...9: return "5_9"
        case 10...24: return "10_24"
        case 25...49: return "25_49"
        case 50...99: return "50_99"
        default: return "100_plus"
        }
    }

    static func pairsBucket(_ count: Int) -> String {
        switch count {
        case ..<1: return "0"
        case 1: return "1"
        case 2...4: return "2_4"
        case 5...9: return "5_9"
        default: return "10_plus"
        }
    }

    /// How alike two saved voices are: plain cosine of their average
    /// voiceprints. Not the matcher's best-of-exemplars score, which has a
    /// false-positive tail without its margin guard and would make big
    /// libraries report noise. Nil for mismatched or empty voiceprints.
    static func similarity(_ a: Person, _ b: Person) -> Double? {
        guard !a.voiceprint.isEmpty, a.voiceprint.count == b.voiceprint.count else { return nil }
        return SpeakerVectorMath.cosineSimilarity(a.voiceprint, b.voiceprint)
    }

    /// Pairs of named people whose voices match at or above `bar`: probably
    /// one person saved twice.
    static func duplicatePeople(_ people: [Person], bar: Double) -> Int {
        let named = people.filter(\.named)
        var pairs = 0
        for i in named.indices {
            for j in named.indices where j > i {
                if let value = similarity(named[i], named[j]), value >= bar { pairs += 1 }
            }
        }
        return pairs
    }

    /// Unnamed voices that already match a named person at or above `bar`:
    /// a known person saved again as a stranger.
    static func unlabeledMatchingKnown(_ people: [Person], bar: Double) -> Int {
        let named = people.filter(\.named)
        return people.filter { !$0.named }.filter { voice in
            named.contains { similarity(voice, $0).map { $0 >= bar } ?? false }
        }.count
    }

    /// `voiceprint_model` from the database's stored model identity.
    static func modelValue(_ model: SpeakerVoiceprintSelection.Model?) -> String {
        model?.rawValue ?? "unknown"
    }

    /// What today's snapshot does: send, skip the day (an open library with
    /// no saved profile has nothing to say), or wait (the database didn't open,
    /// or saved people are moving to a new model) and try again next tick.
    enum Outcome: Equatable, Sendable {
        case send([String: String])
        case nothingToday
        case notReady
    }

    static func outcome(readable: Bool, properties: [String: String]?) -> Outcome {
        guard readable else { return .notReady }
        return properties.map(Outcome.send) ?? .nothingToday
    }

    /// The event's properties, or nil for a library with no saved profile. `bar` is the active model's silent-naming bar
    /// (`autoAcceptSimilarity`). `isAutoReady(i)` asks the outcome store about
    /// person `i`; it runs only for named, undisputed people with enough
    /// confirmed meetings, and not at all past `workCap`.
    static func properties(
        people: [Person],
        bar: Double,
        model: String,
        requiredConfirmations: Int = SpeakerNamingPolicy.requiredConfirmedMeetings,
        isAutoReady: (Int) -> Bool
    ) -> [String: String]? {
        guard !people.isEmpty else { return nil }
        var props: [String: String] = [
            "people_total": peopleBucket(people.count),
            "people_labeled": peopleBucket(people.filter(\.named).count),
            "people_disputed": peopleBucket(people.filter(\.disputed).count),
            "people_heard_once": peopleBucket(people.filter { !$0.named && $0.meetingsHeard <= 1 }.count),
            "voiceprint_model": model,
        ]
        guard people.count <= workCap else {
            props["people_auto_ready"] = "skipped"
            props["duplicate_people"] = "skipped"
            props["unlabeled_matching_known"] = "skipped"
            return props
        }
        let ready = people.indices.filter { i in
            let person = people[i]
            return person.named && !person.disputed && person.confirmedMeetings >= requiredConfirmations && isAutoReady(i)
        }
        props["people_auto_ready"] = peopleBucket(ready.count)
        props["duplicate_people"] = pairsBucket(duplicatePeople(people, bar: bar))
        props["unlabeled_matching_known"] = pairsBucket(unlabeledMatchingKnown(people, bar: bar))
        return props
    }
}
