// SpeakerReviewScorecardTests.swift
// Promise: each finished speaker review sends one anonymous scorecard that
// says how many call-audio voices the meeting had against the invite, how
// many were named on their own (and wrong), what the review asked, and how
// many extra voices turned out to be a person another voice already stood
// for, no matter the order voices are listed in. A scorecard that can't see
// the whole meeting says so. Each answered voice says how it resolved and
// whether the matcher had ranked that person first. Identity is compared in
// memory only; the payload is fixed enums and coarse counts. Fictional names.

import Foundation

func testSpeakerReviewScorecard() {
    typealias Card = SpeakerReviewScorecard
    func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))! }
    let grace = id(1), robin = id(2), sam = id(3), dana = id(4), owner = id(5)
    let saved: Set<UUID> = [grace, robin, sam, dana, owner]

    func voice(_ n: Int, channel: SpeakerReviewUpdate.Channel = .system, profile: UUID? = nil, role: Card.Role = .asked,
               suggestion: UUID? = nil, top: Card.TopMatch = .nobody) -> Card.Voice {
        Card.Voice(key: "\(channel.rawValue)_\(n)", profileID: profile ?? id(100 + n), channel: channel,
                   role: role, suggestion: suggestion, topMatch: top)
    }
    func update(_ n: Int, _ action: SpeakerReviewUpdate.NamingAction, name: String = "Robin Vale",
                channel: SpeakerReviewUpdate.Channel = .system) -> SpeakerReviewUpdate {
        SpeakerReviewUpdate(persistentSpeakerId: id(100 + n), diarizerSpeakerId: "\(n)", channel: channel,
                            newName: name, action: action)
    }
    /// The owner's 1:1: Grace named on her own, three more call-audio voices asked.
    func oneOnOne(expected: Int? = 1) -> Card.Meeting {
        Card.Meeting(
            voices: [voice(0, profile: grace, role: .autoNamed), voice(1), voice(2), voice(3)],
            savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: expected
        )
    }
    func card(_ meeting: Card.Meeting, _ updates: [SpeakerReviewUpdate], end: Card.End = .done,
              surface: Card.Surface = .island) -> [String: String] {
        Card.properties(meeting: meeting, updates: updates, surface: surface, end: end)
    }
    /// Every key, so the main cases assert the whole payload.
    func payload(_ changes: [String: String]) -> [String: String] {
        var base = [
            "surface": "speaker_review_island", "review_end": "done", "review_state": "answered_all",
            "review_scope": "full", "voices_found": "4_9", "mic_voices_found": "0", "expected_people": "1",
            "voices_vs_expected": "more_3_plus", "auto_labeled": "1", "auto_labeled_wrong": "0", "asked": "2_3",
            "suggestion_confirmed": "0", "suggestion_rejected": "0", "joined_saved_person": "0",
            "same_person_extra": "0", "largest_same_person_group": "1", "new_people": "0", "left_unanswered": "0",
            "final_people": "1", "owner_on_call": "0", "one_on_one_split": "true", "discarded": "0",
        ]
        base.merge(changes) { _, new in new }
        return base
    }

    runSuite("Scorecard A: a 1:1 with four voices whose three asked voices are all the auto-named person") {
        let updates = [1, 2, 3].map { update($0, .merged(targetProfileId: grace), name: "Grace Kim") }
        assertEqual(card(oneOnOne(), updates), payload([
            "same_person_extra": "3", "largest_same_person_group": "4_plus", "final_people": "1",
        ]))
        let resolutions = Card.resolutions(meeting: oneOnOne(), updates: updates)
        for n in [1, 2, 3] {
            assertEqual(resolutions["system_\(n)"]?.resolvedAs, .sameMeetingVoice, "Grace was already heard here")
        }
        assertNil(resolutions["system_0"], "a kept auto-name is not an answer")
    }

    runSuite("Scorecard B: the three asked voices are all one other saved person: one miss, two extra voices") {
        let updates = [1, 2, 3].map { update($0, .merged(targetProfileId: robin)) }
        assertEqual(card(oneOnOne(), updates), payload([
            "joined_saved_person": "1", "same_person_extra": "2", "largest_same_person_group": "3", "final_people": "2_3",
        ]))
        let resolutions = Card.resolutions(meeting: oneOnOne(), updates: updates)
        assertEqual(resolutions["system_1"]?.resolvedAs, .savedPerson, "the first voice stands for Robin")
        assertEqual(resolutions["system_2"]?.resolvedAs, .sameMeetingVoice)
        assertEqual(resolutions["system_3"]?.resolvedAs, .sameMeetingVoice)
    }

    runSuite("Scorecard C: three different saved people is three misses and no over-split") {
        let updates = [update(1, .merged(targetProfileId: robin)), update(2, .merged(targetProfileId: sam)),
                       update(3, .merged(targetProfileId: dana))]
        assertEqual(card(oneOnOne(), updates), payload([
            "joined_saved_person": "3", "final_people": "4_9",
        ]))
    }

    runSuite("Scorecard D: two voices typed as the same new name and one left unanswered") {
        let updates = [update(1, .named, name: "Dana Park"), update(2, .named, name: " dana park ")]
        assertEqual(card(oneOnOne(), updates, end: .later), payload([
            "review_end": "later", "review_state": "answered_some", "same_person_extra": "1",
            "largest_same_person_group": "2", "new_people": "1", "left_unanswered": "1", "final_people": "2_3",
        ]))
    }

    runSuite("Scorecard E: a voice merged into a voice typed as someone new joins that new person, in any order") {
        // Voice 2 merged into voice 3's profile, voice 3 named a new person,
        // voice 4 confirmed "Grace Kim?" (its own match, the auto-named person).
        func meeting(_ order: [Int]) -> Card.Meeting {
            let all = [
                1: voice(1, profile: grace, role: .autoNamed),
                2: voice(2),
                3: voice(3),
                4: voice(4, profile: grace, suggestion: grace, top: .profile(grace)),
            ]
            return Card.Meeting(voices: order.compactMap { all[$0] }, savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 2)
        }
        let updates = [
            update(2, .merged(targetProfileId: id(103)), name: "Dana Park"),
            update(3, .named, name: "Dana Park"),
            SpeakerReviewUpdate(persistentSpeakerId: grace, diarizerSpeakerId: "4", newName: "Grace Kim", action: .confirmed),
        ]
        let expected = payload([
            "voices_vs_expected": "more_2", "expected_people": "2_3", "one_on_one_split": "false",
            "asked": "2_3", "suggestion_confirmed": "1", "same_person_extra": "2", "largest_same_person_group": "2",
            "new_people": "1", "final_people": "2_3",
        ])
        assertEqual(card(meeting([1, 2, 3, 4]), updates), expected)
        assertEqual(card(meeting([4, 3, 2, 1]), updates), expected, "listing order never changes the numbers")
        assertEqual(card(meeting([2, 1, 4, 3]), updates), expected)
        // Both surfaces list asked voices before the auto-named ones.
        for order in [[4, 3, 2, 1], [2, 3, 1, 4]] {
            let r = Card.resolutions(meeting: meeting(order), updates: updates)
            assertEqual(r["system_2"]?.resolvedAs, .sameMeetingVoice, "merged into another voice of this meeting, not a saved person")
            assertEqual(r["system_3"]?.resolvedAs, .newPerson, "the typed voice stays the new person even listed after")
            assertEqual(r["system_4"]?.resolvedAs, .sameMeetingVoice, "Grace was already named on her own, listed first or not")
            assertEqual(r["system_4"]?.targetWasTopMatch, "true")
        }
    }

    runSuite("Scorecard: the owner's example from a Speakers page card sees the whole meeting") {
        // The card asks the three waiting voices; the saved meeting's rows add
        // the auto-named Grace and the mic's You.
        let asked = [1, 2, 3].map { voice($0, top: .unknown) }
        let rows = [
            Card.MeetingRow(key: "system_0", channel: .system, profileID: grace, source: "db"),
            Card.MeetingRow(key: "system_1", channel: .system, profileID: id(101), source: "db_pending"),
            Card.MeetingRow(key: "system_2", channel: .system, profileID: id(102), source: "db_pending"),
            Card.MeetingRow(key: "system_3", channel: .system, profileID: id(103), source: "db_pending"),
            Card.MeetingRow(key: "mic_0", channel: .mic, profileID: owner, source: "user_manual"),
        ]
        let meeting = Card.pageMeeting(asked: asked, rows: rows, savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 1,
                                       existingProfiles: saved.union([id(101), id(102), id(103)]))
        let updates = [1, 2, 3].map { update($0, .merged(targetProfileId: grace), name: "Grace Kim") }
        assertEqual(card(meeting, updates, surface: .page), payload([
            "surface": "speaker_review_page", "mic_voices_found": "1", "same_person_extra": "3",
            "largest_same_person_group": "4_plus", "final_people": "1",
        ]))

        let elsewhere = rows + [Card.MeetingRow(key: "system_4", channel: .system, profileID: id(104), source: "db_pending")]
        let partial = card(Card.pageMeeting(asked: asked, rows: elsewhere, savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 1),
                           updates, surface: .page)
        assertEqual(partial["review_scope"], "partial", "a waiting voice shown under another meeting's card")
        assertEqual(partial["voices_vs_expected"], "unknown")
        assertEqual(partial["one_on_one_split"], "unknown")
        let noRows = card(Card.pageMeeting(asked: asked, rows: [], savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 1),
                          updates, surface: .page)
        assertEqual(noRows["review_scope"], "partial", "without the meeting's rows the card can't see it whole")
    }

    runSuite("Scorecard: a mic-only meeting reports what was asked and can't compare with the invite") {
        let meeting = Card.Meeting(voices: [voice(0, channel: .mic), voice(1, channel: .mic)],
                                   savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 1)
        let answered = card(meeting, [update(0, .collapsedToMe, name: "You", channel: .mic),
                                      update(1, .named, name: "Sam Lee", channel: .mic)])
        assertEqual(answered["review_state"], "answered_all")
        assertEqual(answered["mic_voices_found"], "2_3")
        assertEqual(answered["voices_found"], "0")
        assertEqual(answered["voices_vs_expected"], "unknown")
        assertEqual(answered["one_on_one_split"], "unknown")
        assertEqual(card(meeting, [], end: .later)["review_state"], "answered_none")
    }

    runSuite("Scorecard: an echo of the owner on call audio is not a remote person") {
        let meeting = Card.Meeting(
            voices: [voice(0, profile: owner, role: .autoNamed), voice(1), voice(2)],
            savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 1
        )
        let updates = [update(1, .named, name: "You"), update(2, .merged(targetProfileId: grace), name: "Grace Kim")]
        assertEqual(card(meeting, updates), payload([
            "voices_found": "1", "auto_labeled": "0", "owner_on_call": "2_3", "voices_vs_expected": "equal",
            "one_on_one_split": "false", "joined_saved_person": "1", "final_people": "1", "asked": "1",
        ]), "the voice answered You counts only in owner_on_call, never in asked")
        assertEqual(Card.resolutions(meeting: meeting, updates: updates)["system_1"]?.resolvedAs, .owner)
    }

    runSuite("Scorecard: a clean meeting where everyone was named on their own asks nothing") {
        let meeting = Card.Meeting(
            voices: [voice(0, profile: grace, role: .autoNamed), voice(1, profile: robin, role: .autoNamed)],
            savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 2
        )
        assertEqual(card(meeting, []), payload([
            "review_state": "nothing_asked", "voices_found": "2_3", "expected_people": "2_3",
            "voices_vs_expected": "equal", "auto_labeled": "2_3", "asked": "0", "final_people": "2_3",
            "one_on_one_split": "false",
        ]))
    }

    runSuite("Scorecard: a dismissed review saved nothing, so everything asked is unanswered") {
        let props = card(oneOnOne(), [], end: .dismissed)
        assertEqual(props["review_end"], "dismissed")
        assertEqual(props["review_state"], "answered_none")
        assertEqual(props["left_unanswered"], "2_3")
        assertEqual(props["final_people"], "1", "only the auto-named voice has a person")
    }

    runSuite("A deleted recording sends no scorecard; a dismissed one sends one, once") {
        assertTrue(Card.sendsOnDismissal(isFinished: false, recordingDeleted: false, alreadySent: false))
        assertFalse(Card.sendsOnDismissal(isFinished: false, recordingDeleted: true, alreadySent: false),
                    "deleting the recording clears the request; that is not a dismissal")
        assertFalse(Card.sendsOnDismissal(isFinished: true, recordingDeleted: false, alreadySent: false))
        assertFalse(Card.sendsOnDismissal(isFinished: false, recordingDeleted: false, alreadySent: true))
    }

    runSuite("Scorecard: a wrong auto-name moved to someone else counts as wrong, never as a miss") {
        let meeting = Card.Meeting(
            voices: [Card.Voice(key: "system_0", profileID: grace, channel: .system, role: .autoNamed, topMatch: .profile(grace))],
            savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 1
        )
        let movedToRobin = [update(0, .merged(targetProfileId: robin))]
        let props = card(meeting, movedToRobin)
        assertEqual(props["auto_labeled_wrong"], "1")
        assertEqual(props["joined_saved_person"], "0")
        assertEqual(Card.resolutions(meeting: meeting, updates: movedToRobin)["system_0"]?.targetWasTopMatch, "false")
        assertEqual(card(meeting, [update(0, .corrected, name: "Dana Park")])["new_people"], "1")
        assertEqual(card(meeting, [update(0, .merged(targetProfileId: grace))])["auto_labeled_wrong"], "0",
                    "picking the same person again is not a correction")
    }

    runSuite("Discarding one suggested row leaves other voices answered as that saved person alone") {
        // Two rows both suggested as Grace: one is thrown out as not a person,
        // one is confirmed, and a third voice is merged into Grace.
        let meeting = Card.Meeting(
            voices: [
                voice(1, profile: grace, suggestion: grace), voice(2, profile: grace, suggestion: grace),
                voice(3, top: .profile(grace)),
            ],
            savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 1
        )
        let updates = [
            update(1, .discardedFromDatabase, name: "Grace Kim"),
            update(2, .confirmed, name: "Grace Kim"),
            update(3, .merged(targetProfileId: grace), name: "Grace Kim"),
        ]
        let sent = card(meeting, updates)
        assertEqual(sent["suggestion_confirmed"], "1", "the confirmed row stays confirmed")
        assertEqual(sent["suggestion_rejected"], "0")
        assertEqual(sent["new_people"], "0", "Grace is a saved person, not someone new")
        assertEqual(sent["joined_saved_person"], "0", "the app suggested Grace itself, so she was not missed")
        assertEqual(sent["same_person_extra"], "1", "the merged voice is a second voice of Grace")
        assertEqual(sent["discarded"], "1")
        let resolutions = Card.resolutions(meeting: meeting, updates: updates)
        assertEqual(resolutions["system_3"]?.resolvedAs, .sameMeetingVoice)
        assertEqual(resolutions["system_3"]?.targetWasTopMatch, "true")
    }

    runSuite("A wrong auto-name corrected to You still counts among the auto-named voices") {
        let meeting = Card.Meeting(
            voices: [voice(0, profile: grace, role: .autoNamed)],
            savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 1
        )
        let sent = card(meeting, [update(0, .merged(targetProfileId: owner), name: "You")])
        assertEqual(sent["auto_labeled"], "1")
        assertEqual(sent["auto_labeled_wrong"], "1", "never more wrong auto-names than auto-names")
        assertEqual(sent["voices_found"], "0", "the echo is the owner, not a remote person")
        assertEqual(sent["owner_on_call"], "1")
    }

    runSuite("Scorecard: a voice that is not a person leaves every count but discarded") {
        let props = card(oneOnOne(), [update(1, .discardedFromDatabase), update(2, .merged(targetProfileId: robin))])
        assertEqual(props["discarded"], "1")
        assertEqual(props["voices_found"], "2_3")
        assertEqual(props["review_state"], "answered_some")
        assertEqual(props["voices_vs_expected"], "more_2")
    }

    runSuite("Scorecard: mic voices never touch the call-audio numbers") {
        var meeting = oneOnOne()
        meeting.voices += [voice(0, channel: .mic, top: .profile(owner)), voice(1, channel: .mic)]
        let call = [1, 2, 3].map { update($0, .merged(targetProfileId: grace), name: "Grace Kim") }
        let mic = [update(0, .collapsedToMe, name: "You", channel: .mic), update(1, .collapsedToMe, name: "You", channel: .mic)]
        var props = card(meeting, call + mic)
        assertEqual(props["mic_voices_found"], "2_3")
        props["mic_voices_found"] = "0"
        assertEqual(props, card(oneOnOne(), call))
        let r = Card.resolutions(meeting: meeting, updates: call + mic)
        assertEqual(r["mic_0"]?.resolvedAs, .owner)
        assertEqual(r["mic_0"]?.targetWasTopMatch, "true")
    }

    runSuite("Scorecard: an invite counts its email-only people, and no invite is unknown") {
        let participants = [
            MeetingInviteeRawParticipant(name: "Grace Kim", email: "mailto:grace@example.com", isCurrentUser: false, isPerson: true),
            MeetingInviteeRawParticipant(name: nil, email: "mailto:jsmith@example.com", isCurrentUser: false, isPerson: true),
        ]
        assertEqual(MeetingInviteeSuggestionPolicy.inviteeNames(from: participants).count, 1, "the chips have one name")
        let invited = MeetingInviteeSuggestionPolicy.invitedPeopleCount(from: participants)
        assertEqual(invited, 2, "but two people were invited")
        let meeting = Card.Meeting(voices: [voice(1), voice(2)], savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: invited)
        let props = card(meeting, [update(1, .merged(targetProfileId: grace)), update(2, .merged(targetProfileId: robin))])
        assertEqual(props["one_on_one_split"], "false", "a three-person call is not a split 1:1")
        assertEqual(props["voices_vs_expected"], "equal")
        let noInvite = card(oneOnOne(expected: nil), [])
        assertEqual(noInvite["expected_people"], "unknown")
        assertEqual(noInvite["voices_vs_expected"], "unknown")
        assertEqual(noInvite["one_on_one_split"], "unknown")
    }

    runSuite("Saved people who share a name stay apart; only typed names group by name") {
        // Two saved "Sam Lee"s (different profiles) picked for two voices.
        let otherSam = id(6)
        let meeting = Card.Meeting(voices: [voice(1), voice(2)], savedPeople: saved.union([otherSam]),
                                   ownerProfileIDs: [owner], expectedPeople: nil)
        let props = card(meeting, [update(1, .merged(targetProfileId: sam), name: "Sam Lee"),
                                   update(2, .merged(targetProfileId: otherSam), name: "Sam Lee")])
        assertEqual(props["same_person_extra"], "0")
        assertEqual(props["final_people"], "2_3")
    }

    runSuite("Scorecard counts use coarse headcounts and fine error steps") {
        assertEqual([0, 1, 2, 3, 4, 9].map(Card.fine), ["0", "1", "2", "3", "4_plus", "4_plus"])
        assertEqual([0, 1, 3, 4, 10].map(Card.coarse), ["0", "1", "2_3", "4_9", "10_plus"])
    }

    runSuite("resolved_as, target_was_top_match and top_match_strength for each kind of answer") {
        var asked = voice(1, profile: robin, suggestion: robin, top: .profile(robin))
        asked.topMatchSimilarity = 0.83
        let meeting = Card.Meeting(
            voices: [asked, voice(2, top: .nobody), voice(4, top: .unknown), voice(5, top: .profile(dana))],
            savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: nil
        )
        let updates = [
            SpeakerReviewUpdate(persistentSpeakerId: robin, diarizerSpeakerId: "1", newName: "Robin Vale", action: .confirmed),
            update(2, .named, name: "Sam Ortiz"),
            update(4, .merged(targetProfileId: grace), name: "Grace Kim"),
            update(5, .merged(targetProfileId: owner), name: "You"),
        ]
        let r = Card.resolutions(meeting: meeting, updates: updates)
        assertEqual(r["system_1"], Card.Resolution(resolvedAs: .savedPerson, targetWasTopMatch: "true", topMatchStrength: "0_80_91"))
        assertEqual(r["system_2"], Card.Resolution(resolvedAs: .newPerson, targetWasTopMatch: "false", topMatchStrength: "none"))
        assertEqual(r["system_4"], Card.Resolution(resolvedAs: .savedPerson, targetWasTopMatch: "unknown", topMatchStrength: "unknown"))
        assertEqual(r["system_5"]?.resolvedAs, .owner)
        assertEqual(r["system_5"]?.targetWasTopMatch, "false")
    }

    runSuite("A live row's top match is the matcher's ungated best; a page row's is its guess") {
        let live = Card.voice(key: "system_1", profileID: id(101), channel: .system, role: .asked, suggestedProfileId: nil,
                              currentName: nil, topNamedProfileId: grace, topNamedSimilarity: 0.88, hasEmbedding: true,
                              carriesMatcherRanking: true)
        assertEqual(live.topMatch, .profile(grace), "the right person ranked first but below the bar")
        assertNil(live.suggestion)
        let fresh = Card.voice(key: "system_2", profileID: id(102), channel: .system, role: .asked, suggestedProfileId: nil,
                               currentName: nil, topNamedProfileId: nil, topNamedSimilarity: nil, hasEmbedding: true,
                               carriesMatcherRanking: true)
        assertEqual(fresh.topMatch, .nobody)
        let page = Card.voice(key: "system_3", profileID: id(103), channel: .system, role: .asked, suggestedProfileId: robin,
                              currentName: "Robin Vale", topNamedProfileId: nil, topNamedSimilarity: nil, hasEmbedding: false,
                              carriesMatcherRanking: false)
        assertEqual(page.topMatch, .profile(robin))
        assertEqual(page.suggestion, robin)
        let confirmRow = Card.voice(key: "system_4", profileID: sam, channel: .system, role: .asked, suggestedProfileId: nil,
                                    currentName: "Sam Lee", topNamedProfileId: sam, topNamedSimilarity: 0.9, hasEmbedding: true,
                                    carriesMatcherRanking: true)
        assertEqual(confirmRow.suggestion, sam, "a live \"Sam Lee?\" row suggests its own matched profile")
        assertTrue(Card.hasSuggestion(suggestedProfileId: nil, currentName: "Grace Kim"))
        assertFalse(Card.hasSuggestion(suggestedProfileId: nil, currentName: "  "))
    }

    runSuite("Merge chains, cycles and merges into unanswered voices resolve transitively") {
        let meeting = Card.Meeting(voices: [voice(1), voice(2), voice(3)], savedPeople: saved,
                                   ownerProfileIDs: [owner], expectedPeople: nil)
        // (a) v2 into v3, v3 into Robin: both are Robin.
        let chain = [update(2, .merged(targetProfileId: id(103))), update(3, .merged(targetProfileId: robin))]
        var props = card(meeting, chain)
        assertEqual(props["same_person_extra"], "1")
        assertEqual(props["joined_saved_person"], "1")
        assertEqual(Card.resolutions(meeting: meeting, updates: chain)["system_2"]?.resolvedAs, .sameMeetingVoice)
        // ... v3 answered You instead: both are the owner.
        props = card(meeting, [update(2, .merged(targetProfileId: id(103))), update(3, .named, name: "You")])
        assertEqual(props["owner_on_call"], "2_3")
        assertEqual(props["same_person_extra"], "0")
        // (b) v2 into v3 and v3 into v2: one person.
        props = card(meeting, [update(2, .merged(targetProfileId: id(103))), update(3, .merged(targetProfileId: id(102)))])
        assertEqual(props["largest_same_person_group"], "2")
        assertEqual(props["same_person_extra"], "1")
        // (c) v2 into v3 while v3 is unanswered: still one person.
        props = card(meeting, [update(2, .merged(targetProfileId: id(103)))])
        assertEqual(props["largest_same_person_group"], "2")
        assertEqual(props["left_unanswered"], "2_3")
        // (d) v2 into v3 while v3 is not a person: Core names v2 as someone new.
        let intoDiscarded = [update(2, .merged(targetProfileId: id(103)), name: "Dana Park"), update(3, .discardedFromDatabase)]
        props = card(meeting, intoDiscarded)
        assertEqual(props["new_people"], "1")
        assertEqual(props["discarded"], "1")
        assertEqual(Card.resolutions(meeting: meeting, updates: intoDiscarded)["system_2"]?.resolvedAs, .newPerson)
        // A page card's confirmed guess joins a voice merged into it.
        let page = Card.Meeting(voices: [voice(2), voice(3, suggestion: sam, top: .profile(sam))], savedPeople: saved,
                                ownerProfileIDs: [owner], expectedPeople: nil)
        let confirmed = [update(2, .merged(targetProfileId: id(103))), update(3, .merged(targetProfileId: sam), name: "Sam Lee")]
        assertEqual(card(page, confirmed)["same_person_extra"], "1")
    }

    runSuite("Page rows follow merges, and missing profiles or ids make the scorecard partial") {
        let gOld = id(50)
        let asked = [voice(1, top: .unknown)]
        let rows = [
            Card.MeetingRow(key: "system_0", channel: .system, profileID: gOld, source: "db"),
            Card.MeetingRow(key: "system_1", channel: .system, profileID: id(101), source: "db_pending"),
        ]
        let existing = saved.union([id(101)])
        let merged = Card.pageMeeting(asked: asked, rows: rows, savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 1,
                                      survivors: [gOld: grace], existingProfiles: existing)
        let props = card(merged, [update(1, .merged(targetProfileId: grace), name: "Grace Kim")], surface: .page)
        assertEqual(props["review_scope"], "full")
        assertEqual(props["same_person_extra"], "1", "the absorbed id is the kept Grace")
        let gone = Card.pageMeeting(asked: asked, rows: rows, savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 1,
                                    existingProfiles: existing)
        assertEqual(gone.scope, .partial, "a row whose profile no longer exists")
        let noID = Card.pageMeeting(
            asked: asked,
            rows: rows + [Card.MeetingRow(key: "system_2", channel: .system, profileID: nil, source: "user_manual")],
            savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 1, survivors: [gOld: grace], existingProfiles: existing
        )
        assertEqual(noID.scope, .partial, "a named row with no saved profile can't be grouped")
        let micNoID = Card.pageMeeting(
            asked: asked,
            rows: rows + [Card.MeetingRow(key: "mic_0", channel: .mic, profileID: nil, source: "user_manual")],
            savedPeople: saved, ownerProfileIDs: [owner], expectedPeople: 1, survivors: [gOld: grace], existingProfiles: existing
        )
        assertEqual(micNoID.scope, .full, "a mic row only counts toward mic voices")
    }

    runSuite("A page card reports only real saves, and the island's old requests are partial only when they named voices") {
        assertFalse(Card.pageReportSends(end: .done, answers: 0), "Done with nothing answered leaves the card queued")
        assertTrue(Card.pageReportSends(end: .done, answers: 1))
        assertTrue(Card.pageReportSends(end: .skipped, answers: 0), "Skip ends the meeting even with nothing answered")
        assertEqual(Card.islandScope(silentVoices: 0, recognizedNames: 0, recognizedRows: 1), .partial,
                    "a recognized row whose name was stripped from the plain list still counts")
        assertEqual(Card.islandScope(silentVoices: 0, recognizedNames: 0, recognizedRows: 0), .full)
        assertEqual(Card.islandScope(silentVoices: 2, recognizedNames: 2, recognizedRows: 1), .full)
    }

    runSuite("You is matched against every saved You, and an unknown You is still a wrong top match") {
        let otherOwner = id(7)
        let meeting = Card.Meeting(voices: [voice(1, top: .profile(otherOwner)), voice(2, top: .profile(sam))],
                                   savedPeople: saved, ownerProfileIDs: [owner, otherOwner], expectedPeople: nil)
        let updates = [update(1, .merged(targetProfileId: otherOwner), name: "You"), update(2, .named, name: "You")]
        let r = Card.resolutions(meeting: meeting, updates: updates)
        assertEqual(r["system_1"]?.resolvedAs, .owner, "either saved You is the owner")
        assertEqual(r["system_1"]?.targetWasTopMatch, "true")
        assertEqual(card(meeting, updates)["owner_on_call"], "2_3")
        let noSavedYou = Card.Meeting(voices: [voice(2, top: .profile(sam))], savedPeople: saved, ownerProfileIDs: [],
                                      expectedPeople: nil)
        assertEqual(Card.resolutions(meeting: noSavedYou, updates: [update(2, .named, name: "You")])["system_2"]?.targetWasTopMatch,
                    "false", "the matcher ranked a real person first, not You")
    }

    runSuite("The scorecard is one event whose keys and values all survive the analytics sanitizer") {
        var sent: [(String, [String: String])] = []
        Card.track(meeting: oneOnOne(), updates: [update(1, .named, name: "Dana Park")], surface: .page, end: .skipped) {
            sent.append(($0, $1))
        }
        assertEqual(sent.count, 1)
        assertEqual(sent.first?.0, "meeting_speaker_scorecard")
        let props = sent.first?.1 ?? [:]
        assertFalse(props.values.contains { $0.lowercased().contains("dana") }, "no name leaves")
        let policy = AnalyticsEventPolicy.policy(forEvent: "meeting_speaker_scorecard")
        assertEqual(policy?.allowedProperties, Set(props.keys), "the registry allows exactly these keys")
        assertEqual(AnalyticsPayloadSanitizer.sanitizeProperties(props, allowedKeys: policy?.allowedProperties ?? []), props)
    }

    runSuite("match_reviewed's new keys are registered and survive the sanitizer") {
        let props = [
            "auto_recognized": "false", "review_action": "merged", "similarity_bucket": "none", "margin_bucket": "none",
            "call_count_bucket": "0", "channel": "system", "had_suggestion": "false", "surface": "speaker_review_island",
            "resolved_as": "same_meeting_voice", "target_was_top_match": "true", "top_match_strength": "0_80_91",
        ]
        let policy = AnalyticsEventPolicy.policy(forEvent: "meeting_speaker_match_reviewed")
        assertEqual(policy?.allowedProperties, Set(props.keys))
        assertEqual(AnalyticsPayloadSanitizer.sanitizeProperties(props, allowedKeys: policy?.allowedProperties ?? []), props)
    }

    runSuite("Every new speaker-accuracy key drops free text and keeps only its fixed values") {
        let keys = Array(SpeakerAccuracyAnalyticsValues.allowedValues.keys)
        let freeText = Dictionary(uniqueKeysWithValues: keys.map { ($0, "Grace Kim") })
        assertEqual(AnalyticsPayloadSanitizer.sanitizeProperties(freeText, allowedKeys: Set(keys)), [:],
                    "a name under any new key never leaves")
        let lookalike = Dictionary(uniqueKeysWithValues: keys.map { ($0, "maybe_3") })
        assertEqual(AnalyticsPayloadSanitizer.sanitizeProperties(lookalike, allowedKeys: Set(keys)), [:],
                    "a well-formed value outside the set is dropped too")
        for (key, values) in SpeakerAccuracyAnalyticsValues.allowedValues {
            for value in values {
                assertEqual(AnalyticsPayloadSanitizer.sanitizeProperties([key: value], allowedKeys: [key]), [key: value])
            }
        }
        let events = ["meeting_speaker_scorecard", "speaker_library_edited", "speaker_library_snapshot"]
        let newKeys = Set(events.flatMap { AnalyticsEventPolicy.policy(forEvent: $0)?.allowedProperties ?? [] })
            .union(["resolved_as", "target_was_top_match", "top_match_strength"])
            .subtracting(["surface"])
        assertEqual(Set(keys), newKeys, "every new key, and only those, has a fixed value set")
        assertEqual(Set(["owner", "unknown"]).isSubset(of: SpeakerAccuracyAnalyticsValues.resolvedAs), true)
    }
}
