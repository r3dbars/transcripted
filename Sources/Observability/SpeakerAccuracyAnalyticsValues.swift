import Foundation

/// The fixed values each speaker-accuracy analytics key may carry
/// (`meeting_speaker_scorecard`, the two keys added to
/// `meeting_speaker_match_reviewed`, `speaker_library_edited`,
/// `speaker_library_snapshot`). `AnalyticsPayloadSanitizer` drops any other
/// value under these keys, so a future bug can't put free text in them.
/// Every key here is used by these events only; the shared `surface` key is
/// not constrained here (its values are code enums).
enum SpeakerAccuracyAnalyticsValues {
    /// `AnalyticsReporter.countBucket`'s scale, for headcounts.
    static let coarseCounts: Set<String> = ["0", "1", "2_3", "4_9", "10_plus"]
    /// Error measures keep single steps up to four.
    static let fineCounts: Set<String> = ["0", "1", "2", "3", "4_plus"]
    static let flags: Set<String> = ["true", "false", "unknown"]
    static let peopleBuckets: Set<String> = ["0", "1_4", "5_9", "10_24", "25_49", "50_99", "100_plus"]
    static let pairBuckets: Set<String> = ["0", "1", "2_4", "5_9", "10_plus"]
    static let similarityBuckets: Set<String> = ["none", "unknown", "lt_0_60", "0_60_69", "0_70_79", "0_80_91", "0_92_plus"]
    static let resolvedAs: Set<String> = [
        "new_person", "saved_person", "same_meeting_voice", "owner", "not_a_person", "unknown",
    ]
    static let editKinds: Set<String> = [
        "rename_person", "merge_people", "unmerge_people", "delete_person", "reassign_voice", "mark_as_me", "not_a_person",
    ]
    static let voiceprintModels: Set<String> = ["wespeaker", "eres2net", "redimnet2", "unknown"]

    static let allowedValues: [String: Set<String>] = [
        // meeting_speaker_scorecard
        "review_end": ["done", "later", "skipped", "dismissed"],
        "review_state": ["answered_all", "answered_some", "answered_none", "nothing_asked"],
        "review_scope": ["full", "partial"],
        "voices_found": coarseCounts,
        "mic_voices_found": coarseCounts,
        "expected_people": coarseCounts.union(["unknown"]),
        "voices_vs_expected": ["unknown", "fewer", "equal", "more_1", "more_2", "more_3_plus"],
        "auto_labeled": coarseCounts,
        "auto_labeled_wrong": fineCounts,
        "asked": coarseCounts,
        "suggestion_confirmed": coarseCounts,
        "suggestion_rejected": coarseCounts,
        "joined_saved_person": fineCounts,
        "same_person_extra": fineCounts,
        "largest_same_person_group": fineCounts,
        "new_people": coarseCounts,
        "left_unanswered": coarseCounts,
        "final_people": coarseCounts,
        "owner_on_call": coarseCounts,
        "one_on_one_split": flags,
        "discarded": coarseCounts,
        // meeting_speaker_match_reviewed
        "resolved_as": resolvedAs,
        "target_was_top_match": flags,
        "top_match_strength": similarityBuckets,
        // speaker_library_edited
        "edit_kind": editKinds,
        "was_auto_labeled": flags,
        // speaker_library_snapshot
        "people_total": peopleBuckets,
        "people_labeled": peopleBuckets,
        "people_auto_ready": peopleBuckets.union(["skipped"]),
        "people_disputed": peopleBuckets,
        "people_heard_once": peopleBuckets,
        "duplicate_people": pairBuckets.union(["skipped"]),
        "unlabeled_matching_known": pairBuckets.union(["skipped"]),
        "voiceprint_model": voiceprintModels,
    ]

    /// False when `key` is one of these and `value` isn't in its set.
    static func allows(key: String, value: String) -> Bool {
        allowedValues[key].map { $0.contains(value) } ?? true
    }
}
