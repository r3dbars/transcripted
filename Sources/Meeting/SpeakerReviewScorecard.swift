// SpeakerReviewScorecard.swift
// One anonymous scorecard per finished speaker review
// (`meeting_speaker_scorecard`), plus how each answered voice resolved, for
// `meeting_speaker_match_reviewed`'s `resolved_as` / `target_was_top_match`.
// Pure: built from plain values; the review view and the Speakers page send it
// through `AnalyticsReporter.track`.
//
// "Which person did each voice end up as": every voice gets identity tokens
// from its answer, and voices of one channel sharing a token are one person.
//
//   - kept auto-name, or a voice named before this review -> its own profile
//   - `.confirmed`                    -> the suggested profile
//   - `.merged(targetProfileId: T)`   -> profile T (a saved person, or another
//                                        voice of this meeting: its profile is
//                                        that voice's token too)
//   - `.named` / `.corrected`         -> the typed name, normalized (Core
//                                        coalesces typed rows of one name)
//   - `.collapsedToMe`, "You", or a saved You's profile -> the owner
//   - `.discardedFromDatabase`        -> not a person; only `discarded` counts it
//   - an asked voice with no answer   -> its own unknown person, grouped only
//                                        when another voice was merged into it
//
// An asked voice also carries its own profile (when that isn't the person
// suggested to it) once it is answered or another voice targets it, so merge
// chains and cycles (v2 into v3, v3 into Robin) resolve transitively. A merge
// into a voice discarded as "not a person" is saved by Core as a new person
// (`SpeakerNamingCoordinator+Planning`), so it counts as one here.
//
// Identity is compared by profile id, never by a saved person's display name,
// so two saved people sharing a name stay apart; only typed names group by
// name, the way Core saves them. Identity never leaves this file: the output
// is enums and coarse counts (`SpeakerAccuracyAnalyticsValues`).

import Foundation

enum SpeakerReviewScorecard {
    static let eventName = "meeting_speaker_scorecard"

    /// Where a scorecard was sent from (`surface`).
    enum Surface: String, Sendable {
        case island = "speaker_review_island"
        case page = "speaker_review_page"
    }

    /// What the matcher ranked first for a voice, before any gate.
    enum TopMatch: Equatable, Sendable {
        case profile(UUID)
        /// No named profile to compare with.
        case nobody
        /// The review doesn't carry the matcher's ranking.
        case unknown
    }

    enum Role: Equatable, Sendable {
        /// The review asked about this voice.
        case asked
        /// Named silently before the review.
        case autoNamed
        /// Named by the user before this review (a page card's other voices).
        case earlierNamed
        /// In the meeting, not asked, with no saved profile.
        case unasked
    }

    struct Voice: Equatable, Sendable {
        /// `channel_diarizerId`, the key an answer is joined on.
        let key: String
        /// The voice's own profile; nil when it has none.
        let profileID: UUID?
        let channel: SpeakerReviewUpdate.Channel
        let role: Role
        /// The person the review suggested ("Marcus Reed?"), if any.
        var suggestion: UUID? = nil
        var topMatch: TopMatch = .unknown
        /// The matcher's score for `topMatch` (bucketed before it leaves).
        var topMatchSimilarity: Double? = nil
    }

    enum Scope: String, Sendable {
        /// Every voice of the meeting is known.
        case full
        /// Some voices are missing (a page card that doesn't hold them all,
        /// or an auto-named voice whose profile is unknown).
        case partial
    }

    enum End: String, Sendable {
        case done, later, skipped, dismissed
    }

    struct Meeting: Sendable {
        var voices: [Voice]
        /// People saved before this meeting (the review's name choices).
        var savedPeople: Set<UUID> = []
        /// Every saved profile labelled You (normally one; all of them count).
        var ownerProfileIDs: Set<UUID> = []
        /// Other people on the calendar invite (email-only invitees count);
        /// nil when there is no invite.
        var expectedPeople: Int?
        var scope: Scope = .full
    }

    enum ResolvedAs: String, Sendable {
        case newPerson = "new_person"
        case savedPerson = "saved_person"
        case sameMeetingVoice = "same_meeting_voice"
        case owner
        case notAPerson = "not_a_person"
    }

    struct Resolution: Equatable, Sendable {
        let resolvedAs: ResolvedAs
        /// "true", "false" or "unknown".
        let targetWasTopMatch: String
        /// `SpeakerRecognitionTelemetry.similarityBucket` of the top match, or "unknown".
        let topMatchStrength: String
    }

    // MARK: Building voices

    /// A row asks "Marcus Reed?": a suggested profile, or a name the matcher
    /// put on it. Live reviews carry the matched name (`currentName`) and
    /// never set `suggestedProfileId`; the Speakers page sets both.
    static func hasSuggestion(suggestedProfileId: UUID?, currentName: String?) -> Bool {
        suggestedProfileId != nil
            || !(currentName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// A review row as a scorecard voice, from plain row fields. On a live
    /// review (`carriesMatcherRanking`) the top match is the matcher's ungated
    /// best named profile (`SpeakerNamingEntry.topNamedProfileId`); a voice
    /// with an embedding and no such profile had nobody to compare with. Page
    /// rows only carry the duplicate check's guess, so their top match is
    /// that guess or unknown.
    static func voice(
        key: String,
        profileID: UUID,
        channel: SpeakerReviewUpdate.Channel,
        role: Role,
        suggestedProfileId: UUID?,
        currentName: String?,
        topNamedProfileId: UUID?,
        topNamedSimilarity: Double?,
        hasEmbedding: Bool,
        carriesMatcherRanking: Bool
    ) -> Voice {
        let topMatch: TopMatch
        if carriesMatcherRanking {
            if let topNamedProfileId {
                topMatch = .profile(topNamedProfileId)
            } else {
                topMatch = hasEmbedding ? .nobody : .unknown
            }
        } else {
            topMatch = suggestedProfileId.map(TopMatch.profile) ?? .unknown
        }
        let suggests = role == .asked && hasSuggestion(suggestedProfileId: suggestedProfileId, currentName: currentName)
        return Voice(
            key: key, profileID: profileID, channel: channel, role: role,
            suggestion: suggests ? (suggestedProfileId ?? profileID) : nil,
            topMatch: topMatch,
            topMatchSimilarity: carriesMatcherRanking ? topNamedSimilarity : nil
        )
    }

    /// One speaker row of a saved meeting's frontmatter, for page cards.
    struct MeetingRow: Equatable, Sendable {
        let key: String
        let channel: SpeakerReviewUpdate.Channel
        let profileID: UUID?
        /// `source`: `db` (named silently), `db_pending` (waiting), anything else named earlier.
        let source: String
    }

    /// A page card's meeting: the card's asked voices plus every other row
    /// of the saved meeting. Row ids follow merge history to the profile that
    /// holds them now (`survivors`). `full` only when every waiting row is on
    /// this card, and every call-audio row has a profile that still exists
    /// (`existingProfiles`; nil skips that check).
    static func pageMeeting(
        asked: [Voice],
        rows: [MeetingRow],
        savedPeople: Set<UUID>,
        ownerProfileIDs: Set<UUID>,
        expectedPeople: Int?,
        survivors: [UUID: UUID] = [:],
        existingProfiles: Set<UUID>? = nil
    ) -> Meeting {
        var voices = asked
        var scope: Scope = rows.isEmpty ? .partial : .full
        var seen = Set(asked.map(\.key))
        for row in rows where seen.insert(row.key).inserted {
            let id = row.profileID.map { survivors[$0] ?? $0 }
            if row.channel == .system {
                if let id, let existingProfiles, !existingProfiles.contains(id) { scope = .partial }
                if id == nil { scope = .partial }
            }
            switch row.source {
            case "db_pending":
                // Waiting, but shown under another meeting's card.
                scope = .partial
            case "db":
                voices.append(Voice(key: row.key, profileID: id, channel: row.channel, role: id == nil ? .unasked : .autoNamed))
            default:
                voices.append(Voice(key: row.key, profileID: id, channel: row.channel, role: id == nil ? .unasked : .earlierNamed))
            }
        }
        return Meeting(voices: voices, savedPeople: savedPeople, ownerProfileIDs: ownerProfileIDs,
                       expectedPeople: expectedPeople, scope: scope)
    }

    // MARK: Resolving answers

    private enum Answer {
        case none
        case kept
        case discarded
        case owner
        case profile(UUID)
        case typed(String)
    }

    private struct Resolved {
        let voice: Voice
        let index: Int
        let update: SpeakerReviewUpdate?
        let answer: Answer
        let tokens: [String]
        /// 0: an auto-named or earlier-named voice kept as it was; 1: an asked
        /// voice that kept the app's suggestion; 2: attached to someone saved
        /// before; 3: a typed name; 4: anything else. Lower stands for the person.
        let rank: Int
        var keepsAppChoice: Bool { rank <= 1 }
        var isUnanswered: Bool { if case .none = answer { return voice.role == .asked } else { return false } }
        var isDiscarded: Bool { if case .discarded = answer { return true } else { return false } }
        var isOwner: Bool { tokens.contains("owner") }
    }

    private static func token(_ id: UUID, owners: Set<UUID>) -> String {
        owners.contains(id) ? "owner" : "p:" + id.uuidString
    }

    private static func answer(for voice: Voice, update: SpeakerReviewUpdate?, owners: Set<UUID>) -> Answer {
        guard let update else {
            switch voice.role {
            case .autoNamed, .earlierNamed: return voice.profileID == nil ? .none : .kept
            case .asked, .unasked: return .none
            }
        }
        switch update.action {
        case .discardedFromDatabase: return .discarded
        case .collapsedToMe: return .owner
        case .merged(let target):
            if owners.contains(target) || SpeakerNameSelectionPolicy.isOwnerLabel(update.newName) { return .owner }
            return .profile(target)
        case .confirmed:
            guard let id = voice.suggestion ?? voice.profileID else { return .none }
            return owners.contains(id) ? .owner : .profile(id)
        case .named, .corrected:
            if SpeakerNameSelectionPolicy.isOwnerLabel(update.newName) { return .owner }
            let key = SpeakerNameSelectionPolicy.normalizedSearchText(update.newName)
            return key.isEmpty ? .none : .typed(key)
        }
    }

    private static func resolve(_ meeting: Meeting, updates: [SpeakerReviewUpdate]) -> [Resolved] {
        var byKey: [String: SpeakerReviewUpdate] = [:]
        for update in updates {
            let key = update.channel.speakerKey(diarizerSpeakerId: update.diarizerSpeakerId)
            if byKey[key] == nil { byKey[key] = update }
        }
        let owners = meeting.ownerProfileIDs
        var seen: Set<String> = []
        let voices = meeting.voices.filter { seen.insert($0.key).inserted }
        let updatesByVoice = voices.map { $0.role == .unasked ? nil : byKey[$0.key] }
        var answers = zip(voices, updatesByVoice).map { answer(for: $0, update: $1, owners: owners) }

        // A merge into a voice discarded as not a person: the merged voice is
        // counted as someone new. Only the discarded voice's OWN fresh profile
        // counts: a suggested row's profile is the saved person it matched, and
        // discarding that row says nothing about other voices answered as them.
        let discardedProfiles = Set(zip(voices, answers).compactMap { voice, answer -> UUID? in
            guard case .discarded = answer, voice.role == .asked, let own = voice.profileID,
                  own != voice.suggestion, !meeting.savedPeople.contains(own) else { return nil }
            return own
        })
        for i in answers.indices {
            guard case .profile(let id) = answers[i], discardedProfiles.contains(id) else { continue }
            let name = SpeakerNameSelectionPolicy.normalizedSearchText(updatesByVoice[i]?.newName ?? "")
            answers[i] = .typed(name.isEmpty ? "voice:" + voices[i].key : name)
        }
        let targeted = Set(answers.compactMap { answer -> UUID? in
            if case .profile(let id) = answer { return id }
            return nil
        })

        return voices.indices.map { i in
            let voice = voices[i]
            let update = updatesByVoice[i]
            let answer = answers[i]
            var tokens = update?.resolvedPersistentSpeakerId.map { [token($0, owners: owners)] } ?? []
            var rank = 4
            switch answer {
            case .none, .discarded:
                break
            case .kept:
                tokens += voice.profileID.map { [token($0, owners: owners)] } ?? []
                rank = 0
            case .owner:
                tokens.append("owner")
            case .profile(let id):
                tokens.append(token(id, owners: owners))
                if id == voice.profileID || id == voice.suggestion {
                    rank = voice.role == .asked ? 1 : 0
                } else if meeting.savedPeople.contains(id) {
                    rank = 2
                }
            case .typed(let key):
                tokens.append("n:" + key)
                rank = 3
            }
            // An asked voice's own profile joins its person once it's answered
            // or targeted, unless that profile is the person suggested to it
            // (then it belongs to someone the answer may have rejected).
            if voice.role == .asked, let own = voice.profileID, own != voice.suggestion {
                let answered: Bool
                switch answer {
                case .none, .discarded: answered = false
                default: answered = true
                }
                if answered || (targeted.contains(own) && !discardedProfiles.contains(own)) {
                    tokens.append(token(own, owners: owners))
                }
            }
            return Resolved(voice: voice, index: i, update: update, answer: answer, tokens: tokens, rank: rank)
        }
    }

    private enum PersonKind { case owner, heard, saved, new, other }

    private struct Group {
        let members: [Resolved]
        let kind: PersonKind
        /// The voice that stands for the person; the rest are extra voices.
        var standing: Resolved { members[0] }
    }

    /// Voices grouped by person (transitively, through any shared token). A
    /// group's kind and standing voice depend only on the answers, never on
    /// listing order: the owner; someone already heard; a person saved before
    /// the meeting; a typed new person; else another profile.
    private static func groups(_ resolved: [Resolved]) -> [Group] {
        let members = resolved.filter { !$0.tokens.isEmpty }
        var parent = Array(members.indices)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        var firstByToken: [String: Int] = [:]
        for (i, member) in members.enumerated() {
            for token in member.tokens {
                if let other = firstByToken[token] { parent[root(i)] = root(other) } else { firstByToken[token] = i }
            }
        }
        var byRoot: [Int: [Resolved]] = [:]
        var order: [Int] = []
        for (i, member) in members.enumerated() {
            let r = root(i)
            if byRoot[r] == nil { order.append(r) }
            byRoot[r, default: []].append(member)
        }
        return order.map { r in
            let sorted = byRoot[r, default: []].sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.index < $1.index }
            let kind: PersonKind
            if sorted.contains(where: \.isOwner) {
                kind = .owner
            } else {
                switch sorted[0].rank {
                case 0, 1: kind = .heard
                case 2: kind = .saved
                case 3: kind = .new
                default: kind = .other
                }
            }
            return Group(members: sorted, kind: kind)
        }
    }

    private static func topMatchValue(picked: UUID?, _ top: TopMatch) -> String {
        switch top {
        case .unknown: return "unknown"
        case .nobody: return "false"
        case .profile(let id): return picked == id ? "true" : "false"
        }
    }

    private static func strength(_ voice: Voice) -> String {
        switch voice.topMatch {
        case .unknown: return "unknown"
        case .nobody: return "none"
        case .profile: return voice.topMatchSimilarity.map(SpeakerRecognitionTelemetry.similarityBucket) ?? "unknown"
        }
    }

    /// How each answered voice resolved, by its key.
    static func resolutions(meeting: Meeting, updates: [SpeakerReviewUpdate]) -> [String: Resolution] {
        let resolved = resolve(meeting, updates: updates)
        var extras: Set<String> = []
        for channel in [SpeakerReviewUpdate.Channel.system, .mic] {
            for group in groups(resolved.filter { $0.voice.channel == channel }) {
                for member in group.members.dropFirst() { extras.insert(member.voice.key) }
            }
        }
        var out: [String: Resolution] = [:]
        for item in resolved where item.update != nil {
            let voice = item.voice
            let strength = strength(voice)
            switch item.answer {
            case .none, .kept:
                continue
            case .discarded:
                out[voice.key] = Resolution(resolvedAs: .notAPerson, targetWasTopMatch: "unknown", topMatchStrength: strength)
            case .owner:
                // Right when the matcher ranked a saved You first.
                let value: String
                switch voice.topMatch {
                case .unknown: value = "unknown"
                case .nobody: value = "false"
                case .profile(let id): value = meeting.ownerProfileIDs.contains(id) ? "true" : "false"
                }
                out[voice.key] = Resolution(resolvedAs: .owner, targetWasTopMatch: value, topMatchStrength: strength)
            case .profile(let id):
                let standsAlone = !extras.contains(voice.key)
                out[voice.key] = Resolution(
                    resolvedAs: standsAlone && meeting.savedPeople.contains(id) ? .savedPerson : .sameMeetingVoice,
                    targetWasTopMatch: topMatchValue(picked: id, voice.topMatch),
                    topMatchStrength: strength
                )
            case .typed:
                let picked = item.update?.resolvedPersistentSpeakerId
                    ?? (voice.role == .asked && voice.suggestion == nil ? voice.profileID : nil)
                out[voice.key] = Resolution(
                    resolvedAs: extras.contains(voice.key) ? .sameMeetingVoice : .newPerson,
                    targetWasTopMatch: topMatchValue(picked: picked, voice.topMatch),
                    topMatchStrength: strength
                )
            }
        }
        return out
    }

    // MARK: The scorecard

    /// Headcounts: `AnalyticsReporter.countBucket`'s 0, 1, 2_3, 4_9, 10_plus.
    static func coarse(_ count: Int) -> String { AnalyticsReporter.countBucket(count) }

    /// Error measures: 0, 1, 2, 3, 4_plus.
    static func fine(_ count: Int) -> String { count >= 4 ? "4_plus" : String(max(0, count)) }

    static func voicesVsExpected(found: Int, expected: Int?) -> String {
        guard let expected else { return "unknown" }
        switch found - expected {
        case ..<0: return "fewer"
        case 0: return "equal"
        case 1: return "more_1"
        case 2: return "more_2"
        default: return "more_3_plus"
        }
    }

    /// The event's properties. Counts are call-audio voices (the remote
    /// people) unless the key says mic; voices that ended up as the owner
    /// count only in `owner_on_call`.
    static func properties(meeting: Meeting, updates: [SpeakerReviewUpdate], surface: Surface, end: End) -> [String: String] {
        let resolved = resolve(meeting, updates: updates)
        let system = resolved.filter { $0.voice.channel == .system }
        let kept = system.filter { !$0.isDiscarded }
        let groups = groups(kept)
        let ownerKeys = Set(groups.filter { $0.kind == .owner }.flatMap { $0.members.map(\.voice.key) })
        let remote = kept.filter { !ownerKeys.contains($0.voice.key) }
        let people = groups.filter { $0.kind != .owner }

        let micFound = resolved.filter { $0.voice.channel == .mic && !$0.isDiscarded }.count
        // Remote voices only: a call voice that ended up as You counts in `owner_on_call`.
        let asked = remote.filter { $0.voice.role == .asked }
        let unanswered = asked.filter(\.isUnanswered)
        let askedAnyChannel = resolved.filter { $0.voice.role == .asked }
        let unansweredAnyChannel = askedAnyChannel.filter(\.isUnanswered)

        // Auto-named call voices, including one corrected to You (an echo the
        // app named as someone else is a wrong name too), so that
        // `auto_labeled_wrong` can never exceed `auto_labeled`.
        let autoNamed = kept.filter {
            $0.voice.role == .autoNamed && (!ownerKeys.contains($0.voice.key) || !$0.keepsAppChoice)
        }
        let autoNamedWrong = autoNamed.filter { !$0.keepsAppChoice }.count
        var confirmed = 0, rejected = 0
        for item in asked where item.voice.suggestion != nil && !item.isUnanswered {
            if item.keepsAppChoice { confirmed += 1 } else { rejected += 1 }
        }
        var joinedSaved = 0
        for group in people where group.kind == .saved {
            let standing = group.standing
            if standing.voice.role == .asked, case .profile(let id) = standing.answer, id != standing.voice.suggestion {
                joinedSaved += 1
            }
        }
        let sameExtra = people.reduce(0) { $0 + $1.members.count - 1 }
        let largest = people.map(\.members.count).max() ?? 0

        let state: String
        if askedAnyChannel.isEmpty {
            state = "nothing_asked"
        } else if unansweredAnyChannel.isEmpty {
            state = "answered_all"
        } else if unansweredAnyChannel.count == askedAnyChannel.count {
            state = "answered_none"
        } else {
            state = "answered_some"
        }

        // Comparing with the invite needs call audio and every voice of it.
        let comparable = !remote.isEmpty && meeting.scope == .full
        let expected = comparable ? meeting.expectedPeople : nil
        let oneOnOne: String
        switch expected {
        case nil: oneOnOne = "unknown"
        case 1: oneOnOne = remote.count >= 2 ? "true" : "false"
        default: oneOnOne = "false"
        }

        return [
            "surface": surface.rawValue,
            "review_end": end.rawValue,
            "review_state": state,
            "review_scope": meeting.scope.rawValue,
            "voices_found": coarse(remote.count),
            "mic_voices_found": coarse(micFound),
            "expected_people": meeting.expectedPeople.map(coarse) ?? "unknown",
            "voices_vs_expected": voicesVsExpected(found: remote.count, expected: expected),
            "auto_labeled": coarse(autoNamed.count),
            "auto_labeled_wrong": fine(autoNamedWrong),
            "asked": coarse(asked.count),
            "suggestion_confirmed": coarse(confirmed),
            "suggestion_rejected": coarse(rejected),
            "joined_saved_person": fine(joinedSaved),
            "same_person_extra": fine(sameExtra),
            "largest_same_person_group": fine(largest),
            "new_people": coarse(people.filter { $0.kind == .new }.count),
            "left_unanswered": coarse(unanswered.count),
            "final_people": coarse(people.count),
            "owner_on_call": coarse(ownerKeys.count),
            "one_on_one_split": oneOnOne,
            "discarded": coarse(system.count - kept.count),
        ]
    }

    /// Sends the scorecard. Tests pass `track`.
    static func track(
        meeting: Meeting,
        updates: [SpeakerReviewUpdate],
        surface: Surface,
        end: End,
        track: ((String, [String: String]) -> Void)? = nil
    ) {
        let props = properties(meeting: meeting, updates: updates, surface: surface, end: end)
        guard let track else {
            AnalyticsReporter.track("meeting_speaker_scorecard", properties: props)
            return
        }
        track(eventName, props)
    }

    /// A Speakers page card reports once its answers save. A Done with no
    /// answers saves nothing and the card stays queued, so it reports nothing;
    /// a Skip with none still ends the meeting for good, so it reports.
    static func pageReportSends(end: End, answers: Int) -> Bool {
        !(end == .done && answers == 0)
    }

    /// The island's scorecard is whole when Core listed every silently named
    /// voice. A request without that list (built before it existed) that
    /// still names voices on its own can't be counted whole.
    static func islandScope(silentVoices: Int, recognizedNames: Int, recognizedRows: Int) -> Scope {
        silentVoices == 0 && (recognizedNames > 0 || recognizedRows > 0) ? .partial : .full
    }

    /// A review taken off screen unfinished sends a `dismissed` scorecard,
    /// unless its recording was deleted (then nothing) or one already went out.
    static func sendsOnDismissal(isFinished: Bool, recordingDeleted: Bool, alreadySent: Bool) -> Bool {
        !isFinished && !recordingDeleted && !alreadySent
    }
}
