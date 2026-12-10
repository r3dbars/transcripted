import Foundation

public enum SpeakerNamingPolicy {
    /// A person must be explicitly confirmed in this many distinct meetings
    /// before Transcripted may silently apply their name.
    public static let requiredConfirmedMeetings = 5

    /// Whether an opt-in likely name may be written. Silent naming still uses
    /// `shouldAutoAccept`. Likely naming never relaxes health, unknown
    /// runner-up, or "never confirmed" gates. It covers confirmation count
    /// and a similarity between this floor and the silent bar, and it
    /// allows a close runner-up only when the actual margin still clears
    /// `inviteeMarginMin`.
    public static func shouldNameAsLikely(
        blockers: [SpeakerNamingBlocker],
        thresholds: SpeakerEmbeddingThresholds = .weSpeaker
    ) -> Bool {
        guard !blockers.isEmpty else { return false }
        // Lower similarity floor for opt-in likely names: the lineup bar (`inviteeSimilarity`).
        let floor = thresholds.inviteeSimilarity
        for blocker in blockers {
            switch blocker {
            case .needsConfirmations(let have, _) where have >= 1:
                continue
            case .similarityBelowBar(let similarity, _):
                guard similarity > floor else { return false }
            case .runnerUpTooClose(let margin, _):
                guard margin >= thresholds.inviteeMarginMin else { return false }
            default:
                return false
            }
        }
        return true
    }

    /// Lower bars for calendar naming: used only when a voice's best match is a
    /// person on this meeting's calendar invite. The invite shrinks the lineup from
    /// everyone you've ever named to a handful of people, so a confident match is
    /// safe much earlier. Tuned in the YODAS3 speaker lab (Tools/SpeakerEvalHarness/
    /// YODAS_LAB_RESULTS.md): about half the naming work and silent naming from a
    /// person's second meeting, with no wrong names across ~200 silent namings.
    public struct InviteeBars: Sendable, Equatable {
        public var requiredConfirmedMeetings: Int
        public var similarity: Double
        public var marginMin: Double
        /// When no other saved person came close (no runner-up), the lower
        /// similarity bar alone isn't enough: the match must also clear
        /// `thresholds.autoAcceptSimilarity`. Without an invite the lineup is
        /// just whoever you heard lately, so a stranger who sounds a bit like
        /// one of them has nobody to lose a margin to.
        public var needsRunnerUpBelowStandardBar: Bool

        public init(
            requiredConfirmedMeetings: Int,
            similarity: Double,
            marginMin: Double,
            needsRunnerUpBelowStandardBar: Bool = false
        ) {
            self.requiredConfirmedMeetings = requiredConfirmedMeetings
            self.similarity = similarity
            self.marginMin = marginMin
            self.needsRunnerUpBelowStandardBar = needsRunnerUpBelowStandardBar
        }

        /// The lab-tuned lineup bars for a voiceprint model: its `inviteeSimilarity` and
        /// `inviteeMarginMin`, and two confirmed meetings.
        public static func labTuned(for thresholds: SpeakerEmbeddingThresholds) -> InviteeBars {
            InviteeBars(
                requiredConfirmedMeetings: 2,
                similarity: thresholds.inviteeSimilarity,
                marginMin: thresholds.inviteeMarginMin
            )
        }

        /// Bars for the no-invite lineup (people heard most recently): the invite
        /// bars, but a lone match below the model's standard auto-accept bar goes to
        /// review.
        public static func recentLineup(for thresholds: SpeakerEmbeddingThresholds) -> InviteeBars {
            InviteeBars(
                requiredConfirmedMeetings: 2,
                similarity: thresholds.inviteeSimilarity,
                marginMin: thresholds.inviteeMarginMin,
                needsRunnerUpBelowStandardBar: true
            )
        }
    }

    /// Who counts as "expected" in a meeting for lineup naming: the calendar invite,
    /// or, when there is none (a random Zoom), the people you've heard most recently.
    public struct LineupRequest: Sendable, Equatable {
        public var invitedNames: [String]
        /// Names the call app showed on the call. Used only when there is no
        /// invite, and only to add people to the recent-people lineup: see
        /// `lineupNameKeys`.
        public var observedNames: [String]
        /// With no invite, the this-many named people heard most recently form the
        /// lineup instead. 0 turns the fallback off.
        public var recentPeopleLimit: Int

        public init(invitedNames: [String], observedNames: [String] = [], recentPeopleLimit: Int = 12) {
            self.invitedNames = invitedNames
            self.observedNames = observedNames
            self.recentPeopleLimit = recentPeopleLimit
        }
    }

    /// Name keys for a meeting's lineup. Pass the profiles as they were BEFORE this
    /// meeting was matched, so a voice can't put itself on its own lineup.
    ///
    /// An invite is the lineup on its own. With no invite the lineup is the people
    /// heard most recently, plus anyone the call app showed who is already saved
    /// under that full name and confirmed at least once. Those additions get the
    /// same recent-people bars (`lineupIsFromInvite` stays false), which still need
    /// a clear win over the runner-up: a call-app tile is weaker proof than an
    /// invite, and two people can share a display name.
    public static func lineupNameKeys(_ request: LineupRequest, profilesBeforeMeeting: [SpeakerProfile]) -> Set<String> {
        let invited = Set(request.invitedNames.map(nameKey).filter { !$0.isEmpty })
        if !invited.isEmpty || request.recentPeopleLimit <= 0 { return invited }
        let eligible = profilesBeforeMeeting
            .filter { ($0.displayName?.isEmpty == false) && $0.confirmedMeetingCount >= 1 }
        let recent = eligible
            .sorted { $0.lastSeen > $1.lastSeen }
            .prefix(request.recentPeopleLimit)
        var keys = Set(recent.compactMap { $0.displayName.map(nameKey) })
        // A bare first name on a tile ("Sam") is too easy to share.
        let observed = Set(request.observedNames.map(nameKey).filter { $0.contains(" ") })
        if !observed.isEmpty {
            keys.formUnion(eligible.compactMap { $0.displayName.map(nameKey) }.filter(observed.contains))
        }
        return keys
    }

    /// Case- and spacing-insensitive key for matching a saved name to an invitee name.
    public static func nameKey(_ name: String) -> String {
        name.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Lineup bars for `profile` when its name is on the lineup, else nil (today's bars).
    /// `lineupIsFromInvite` false means the lineup is the recent-people fallback.
    /// `thresholds` is the active voiceprint model's set, which supplies the cosine bars.
    public static func inviteeBars(
        for profile: SpeakerProfile,
        invitedNameKeys: Set<String>,
        lineupIsFromInvite: Bool = true,
        thresholds: SpeakerEmbeddingThresholds = .weSpeaker
    ) -> InviteeBars? {
        guard !invitedNameKeys.isEmpty, let name = profile.displayName, !name.isEmpty,
              invitedNameKeys.contains(nameKey(name)) else { return nil }
        return lineupIsFromInvite ? .labTuned(for: thresholds) : .recentLineup(for: thresholds)
    }

    /// True when `request` builds its lineup from a real invite rather than
    /// from the people heard most recently.
    public static func lineupIsFromInvite(_ request: LineupRequest) -> Bool {
        request.invitedNames.contains { !nameKey($0).isEmpty }
    }

    /// Profile-level eligibility for silent recognition: named, explicitly
    /// confirmed in enough distinct meetings, and healthy per the lifeline (no
    /// disputes, no recent corrections). Passive appearances never graduate a
    /// profile. Match-level gates (similarity, margin) live in `shouldAutoAccept`.
    public static func isAutoRecognizable(
        profile: SpeakerProfile,
        recentOutcomes: [SpeakerMatchOutcomeKind],
        requiredConfirmations: Int = requiredConfirmedMeetings
    ) -> Bool {
        profile.displayName?.isEmpty == false
            && profile.confirmedMeetingCount >= requiredConfirmations
            && SpeakerProfileHealth.assess(
                disputeCount: profile.disputeCount,
                recentOutcomes: recentOutcomes
            ) == .trusted
    }

    /// - Parameters:
    ///   - similarity: best-of-representatives similarity (blended average OR any stored
    ///     multi-exemplar voiceprint, `SpeakerVectorMath.bestSimilarity`). Checked against the
    ///     0.92 bar so the multi-exemplar recall win is preserved on degraded audio.
    ///   - secondBestSimilarity: legacy runner-up similarity used for the margin when
    ///     `marginSimilarities` is not supplied (and the sentinel: `< 0` ⇒ no runner-up, `nil` ⇒
    ///     unknown ⇒ conservative).
    ///   - recentOutcomes: most-recent-first lifeline outcomes (`SpeakerDatabase.recentMatchOutcomes`).
    ///     A profile with recent corrections is on probation and routed to confirm.
    ///   - marginSimilarities: when supplied, the best-vs-second **margin** is computed against
    ///     each profile's *average* representative (`best` = winner's cosine to its blended
    ///     average, `secondBest` = highest average cosine among the other candidates, `< 0` ⇒
    ///     none). Decoupling the margin from the best-exemplar score restores the "0 false-auto"
    ///     guarantee: a genuine owner is close on BOTH its average and its best exemplar so the
    ///     margin still holds, while an impostor that only cleared the 0.92 bar via one lucky
    ///     exemplar is far from the average, so its average-based margin collapses and auto-accept
    ///     is withheld (routed to suggest/ask). Legacy callers and single-average profiles (where
    ///     average == best exemplar) pass `nil` and behave exactly as before. See
    ///     `docs/speaker-eval-exemplar-delta-2026-07.md`.
    ///   - thresholds: the active voiceprint model's bars. Without invitee bars, silent naming
    ///     needs `autoAcceptSimilarity` and `autoAcceptMarginMin`.
    public static func shouldAutoAccept(
        profile: SpeakerProfile,
        similarity: Double,
        secondBestSimilarity: Double?,
        recentOutcomes: [SpeakerMatchOutcomeKind] = [],
        marginSimilarities: (best: Double, secondBest: Double)? = nil,
        inviteeBars: InviteeBars? = nil,
        thresholds: SpeakerEmbeddingThresholds = .weSpeaker
    ) -> Bool {
        let requiredConfirmations = inviteeBars?.requiredConfirmedMeetings ?? requiredConfirmedMeetings
        guard isAutoRecognizable(
            profile: profile,
            recentOutcomes: recentOutcomes,
            requiredConfirmations: requiredConfirmations
        ) else {
            return false
        }
        let marginTop = marginSimilarities?.best ?? similarity
        let marginRunnerUp: Double? = marginSimilarities.map { $0.secondBest } ?? secondBestSimilarity
        let marginOK: Bool
        switch marginRunnerUp {
        case .none:
            // Runner-up unknown (e.g. a fallback path that didn't carry it) — be conservative
            // and route to confirm rather than silently auto-name.
            marginOK = false
        case .some(let second) where second < 0:
            // No confusable runner-up cleared the match floor. On the no-invite
            // lineup that only counts at the standard bar.
            marginOK = !(inviteeBars?.needsRunnerUpBelowStandardBar ?? false)
                || similarity > thresholds.autoAcceptSimilarity
        case .some(let second):
            marginOK = (marginTop - second) >= (inviteeBars?.marginMin ?? thresholds.autoAcceptMarginMin)
        }
        return isAutoRecognizable(
            profile: profile,
            recentOutcomes: [],
            requiredConfirmations: requiredConfirmations
        )
            && similarity > (inviteeBars?.similarity ?? thresholds.autoAcceptSimilarity)
            && marginOK
    }

    /// High above the model's `highConfidenceSimilarity` for a person heard in more than 3 calls.
    public static func confidence(
        similarity: Double,
        callCount: Int,
        thresholds: SpeakerEmbeddingThresholds = .weSpeaker
    ) -> SpeakerConfidence {
        similarity > thresholds.highConfidenceSimilarity && callCount > 3 ? .high : .medium
    }

    public static func initialMapping(
        speakerId: String,
        profile: SpeakerProfile,
        similarity: Double,
        secondBestSimilarity: Double?,
        recentOutcomes: [SpeakerMatchOutcomeKind] = [],
        marginSimilarities: (best: Double, secondBest: Double)? = nil,
        inviteeBars: InviteeBars? = nil,
        thresholds: SpeakerEmbeddingThresholds = .weSpeaker
    ) -> SpeakerMapping {
        guard shouldAutoAccept(
            profile: profile,
            similarity: similarity,
            secondBestSimilarity: secondBestSimilarity,
            recentOutcomes: recentOutcomes,
            marginSimilarities: marginSimilarities,
            inviteeBars: inviteeBars,
            thresholds: thresholds
        ),
              let name = profile.displayName,
              !name.isEmpty else {
            return SpeakerMapping(speakerId: speakerId)
        }

        return SpeakerMapping(
            speakerId: speakerId,
            identifiedName: name,
            confidence: confidence(similarity: similarity, callCount: profile.callCount, thresholds: thresholds),
            isConfirmedIdentity: true
        )
    }

    /// Which review rows go to the naming coordinator when a review closes.
    /// Asked voices always go (an unanswered one is marked for Speakers).
    /// A recognized voice goes only when the review corrected it; otherwise
    /// its silent auto-name stands, and its clip is only thrown away.
    public static func reviewEntriesToFinalize(
        asked: [SpeakerNamingEntry],
        recognized: [SpeakerNamingEntry],
        updates: [SpeakerNameUpdate]
    ) -> (finalize: [SpeakerNamingEntry], discardClips: [SpeakerNamingEntry]) {
        let askedKeys = Set(asked.map { $0.channel.speakerKey(diarizerSpeakerId: $0.diarizerSpeakerId) })
        let updatedKeys = Set(updates.map { $0.channel.speakerKey(diarizerSpeakerId: $0.diarizerSpeakerId) })
        var finalize = asked
        var discard: [SpeakerNamingEntry] = []
        for entry in recognized {
            let key = entry.channel.speakerKey(diarizerSpeakerId: entry.diarizerSpeakerId)
            if updatedKeys.contains(key), !askedKeys.contains(key) {
                finalize.append(entry)
            } else {
                discard.append(entry)
            }
        }
        return (finalize, discard)
    }

    /// Row-level manual names should stay row-level edits, even when a mic row
    /// is manually set to "You". Only the sheet-wide "Keep as You" toggle
    /// should emit `.collapsedToMe`.
    public static func typedNameUpdate(
        entry: SpeakerNamingEntry,
        typedName: String,
        optionsByLabel: [String: SpeakerIdentityOption]
    ) -> SpeakerNameUpdate? {
        let typed = typedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return nil }

        if let option = option(
            matching: typed,
            optionsByLabel: optionsByLabel
        ) {
            return SpeakerNameUpdate(
                persistentSpeakerId: entry.id,
                diarizerSpeakerId: entry.diarizerSpeakerId,
                channel: entry.channel,
                newName: option.displayName,
                action: .merged(targetProfileId: option.id)
            )
        }

        let action: SpeakerNameUpdate.NamingAction
        if entry.suggestedProfileId != nil {
            action = .named
        } else if let current = entry.currentName, !current.isEmpty {
            action = typed.caseInsensitiveCompare(current) == .orderedSame
                ? .confirmed
                : .corrected
        } else {
            action = .named
        }

        return SpeakerNameUpdate(
            persistentSpeakerId: entry.id,
            diarizerSpeakerId: entry.diarizerSpeakerId,
            channel: entry.channel,
            newName: typed,
            previousName: entry.currentName,
            action: action
        )
    }

    private static func option(
        matching input: String,
        optionsByLabel: [String: SpeakerIdentityOption]
    ) -> SpeakerIdentityOption? {
        if let exact = optionsByLabel[input] {
            return exact
        }

        let normalizedInput = normalizedSearchText(input)
        let displayMatches = optionsByLabel.values.filter {
            normalizedSearchText($0.displayName) == normalizedInput
        }
        guard displayMatches.count == 1 else { return nil }
        return displayMatches[0]
    }

    private static func normalizedSearchText(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }
}
