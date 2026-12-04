import XCTest
import Combine
import FluidAudio
import AVFoundation
@testable import TranscriptedCore

/// On laptop speakers the mic hears the other people too. Their words must
/// show up once (from system audio), not again as "You" or as extra local
/// speakers, while everything the local user actually says is kept.
@available(macOS 14.0, *)
final class MicSpeakerEchoTests: XCTestCase {

    private typealias Line = MicSpeakerEchoFilter.Line

    private let remoteTurn = Line(
        start: 10, end: 16,
        text: "If we're going for fashion in our cases, we should look at a curved or double curved case."
    )

    // MARK: - Which mic words are echo

    private func outcome(_ mic: Line, _ system: [Line]) -> MicSpeakerEchoFilter.Outcome {
        MicSpeakerEchoFilter.outcomes(mic: [mic], system: system)[0]
    }

    private func keptText(_ mic: Line, _ system: [Line]) -> String? {
        switch outcome(mic, system) {
        case .unchanged: return mic.text
        case .trimmed(let text, _, _, _): return text
        case .dropped: return nil
        }
    }

    func testMicLineRepeatingTheCallAtTheSameTimeIsDropped() {
        let mic = Line(start: 10.1, end: 15.9, text: "if we're going for fashion in our cases we should look at a curved or double curved case")
        XCTAssertEqual(outcome(mic, [remoteTurn]), .dropped)
    }

    func testGarbledEchoOfTheCallLosesItsMatchedRuns() {
        // A quiet echo comes back from speech-to-text with words swapped and
        // dropped, but long runs still match and go. Unmatched words that
        // don't look like call words ("what") stay: a stray fragment is
        // better than cutting something the local user said.
        let mic = Line(start: 10.4, end: 15.5, text: "So if we're going for fashion in our places, what we look at curved or double curved case.")
        let kept = keptText(mic, [remoteTurn]) ?? ""
        XCTAssertFalse(kept.contains("fashion"))
        XCTAssertFalse(kept.contains("curved"))
    }

    func testAMisheardWordBetweenTwoEchoedRunsGoesWithThem() {
        let mic = Line(start: 10.1, end: 15.9, text: "if we're going for fashion in our case we should look at a curved or double curved case")
        XCTAssertEqual(outcome(mic, [remoteTurn]), .dropped)
    }

    func testLocalWordsInAMicLineThatAlsoHeardTheCallAreKept() {
        // One mic line: the call's echo, then the local user talking over it.
        let mic = Line(
            start: 10, end: 16,
            text: "If we're going for fashion in our cases, we should look at a curved or double curved case. Honestly the battery matters more to me."
        )
        XCTAssertEqual(keptText(mic, [remoteTurn]), "Honestly the battery matters more to me.")
        guard case .trimmed(_, let start, let end, let removed) = outcome(mic, [remoteTurn]) else {
            return XCTFail("expected a trim")
        }
        XCTAssertEqual(removed.count, 1)
        // The kept reply is timed where it was said, not at the echo's start.
        XCTAssertGreaterThan(start, 13)
        XCTAssertEqual(end, 16, accuracy: 0.01)
    }

    func testPhrasesRepeatedInADifferentOrderAreNotEcho() {
        let remote = Line(start: 0, end: 4, text: "Not Monday, let's ship Friday.")
        let mic = Line(start: 0.5, end: 3.5, text: "Ship Friday, not Monday.")
        XCTAssertEqual(outcome(mic, [remote]), .unchanged)
    }

    func testAShortReplyBetweenTwoEchoedTurnsIsKeptWhenTheCallWasQuiet() {
        // One mic line: echo of turn one, the local "no, not that one" while
        // the call is silent, then echo of turn two.
        let first = Line(start: 0, end: 4, text: "We could paint the whole case bright orange this time.")
        let second = Line(start: 5.5, end: 9.5, text: "Or maybe go with the matte black finish from last year.")
        let mic = Line(
            start: 0, end: 9.5,
            text: "We could paint the whole case bright orange this time. No, not that one. Or maybe go with the matte black finish from last year."
        )
        XCTAssertEqual(keptText(mic, [first, second]), "No, not that one.")
    }

    func testAQuickReplyRightAfterTheCallStopsIsKept() {
        let remote = Line(start: 20, end: 23, text: "So the answer is yes we can.")
        let reply = Line(start: 23.1, end: 23.8, text: "Yes we can.")
        XCTAssertEqual(outcome(reply, [remote]), .unchanged)
    }

    func testWordsMustBeSaidWhileTheLineTheyMatchedWasTalking() {
        // The words match a call line from 0-4 s; the mic said them at
        // 10-14 s, while a different call line (with other words) talked.
        let earlier = Line(start: 0, end: 4, text: "We should lock the launch date before the board meeting.")
        let other = Line(start: 9.8, end: 14.5, text: "Sure, and the press kit needs new photos.")
        let mic = Line(start: 10, end: 14, text: "We should lock the launch date before the board meeting.")
        XCTAssertEqual(MicSpeakerEchoFilter.outcomes(mic: [mic], system: [earlier, other]), [.unchanged])
    }

    func testALoneReplyAfterTheEchoStays() {
        // Echo of the call, then "Yes." once the call has stopped.
        let remote = Line(start: 0, end: 5, text: "Can we move the review to Thursday afternoon instead of Friday?")
        let mic = Line(start: 0, end: 7, text: "Can we move the review to Thursday afternoon instead of Friday? Yes.")
        XCTAssertEqual(keptText(mic, [remote]), "Yes.")
    }

    func testAGarbleGapOutsideTheCallsSpeechIsNotTreatedAsEcho() {
        // Two matched pieces of one call line with two different words in
        // between, said after that call line had already ended.
        let remote = Line(start: 0, end: 4, text: "the blue prototype ships to the lab next week for testing")
        let mic = Line(start: 0, end: 7, text: "the blue prototype ships to the lab hold on next week for testing")
        guard case .trimmed(let text, _, _, _) = outcome(mic, [remote]) else {
            return XCTFail("expected the echoed start to go")
        }
        XCTAssertTrue(text.contains("hold on"))
    }

    func testTheReturnedVoiceCheckSeesACopyThatRunsPastTheEnd() {
        let voice = Self.syllableLoudness(frames: 60, seed: 5)
        let late = Array(repeating: Float(0.01), count: 4) + voice.dropLast(4)
        // The mic words fill the last two seconds of the recording; the call
        // copy only finishes 0.4 s after them.
        let span = 4.0...6.0
        XCTAssertTrue(MicCallTurnSplitter.micLeadsCall(
            during: span, micFrames: voice, callFrames: Array(late) + Array(voice.suffix(4)), frameDuration: 0.1
        ))
    }

    func testASplitMicSpeakerThatLostEchoKeepsOnlyItsCleanVoiceprint() {
        let echo = SpeakerSegment(speakerId: 1, startTime: 0, endTime: 4, embedding: [1, 0], qualityScore: 0.9)
        let local = SpeakerSegment(speakerId: 1, startTime: 5, endTime: 9, embedding: [0, 1], qualityScore: 0.9)
        let plan = Transcription.MicChannelPlan(
            speakerSegments: [echo, local],
            transcribedSegments: [(segment: echo, text: "remote words"), (segment: local, text: "local words")],
            embeddingsPerSpeaker: [1: [[1, 0], [0, 1]]],
            nonGhostMeans: [1: [0.7, 0.7]],
            matchResults: [:],
            idRemap: [:],
            newProfileSpecs: [.init(speakerId: 1, meanEmbedding: [0.7, 0.7])],
            speakerThresholds: .weSpeaker
        )
        let kept = plan.keepingTranscribedSegments([(segment: local, text: "local words")])
        XCTAssertEqual(kept.newProfileSpecs.map(\.meanEmbedding), [[0, 1]])
        XCTAssertNil(kept.nonGhostMeans[1], "a mixed speaker must not blend into a saved profile")
        XCTAssertEqual(kept.embeddingsPerSpeaker[1], [[0, 1]])
    }

    func testMatchesFarApartInTheCallDoNotChainIntoOneRun() {
        // "red box" and "box lid" are both in the call, in that order, but a
        // dozen words apart: not one passage the mic heard.
        let remote = Line(
            start: 0, end: 8,
            text: "Put the red box on the shelf by the window. Later we can sand the box lid smooth."
        )
        XCTAssertEqual(outcome(Line(start: 1, end: 2, text: "Red box lid."), [remote]), .unchanged)
        // The same three words next to each other in the call are echo.
        let adjacent = Line(start: 0, end: 8, text: "Put the red box lid on the shelf by the window.")
        XCTAssertEqual(outcome(Line(start: 1, end: 2, text: "Red box lid."), [adjacent]), .dropped)
    }

    func testEchoIsFoundInLanguagesWithoutSpaces() {
        let remote = Line(start: 0, end: 3, text: "今日はいい天気ですね。")
        XCTAssertEqual(outcome(Line(start: 0.1, end: 2.9, text: "今日はいい天気ですね。"), [remote]), .dropped)
        XCTAssertEqual(outcome(Line(start: 0.1, end: 2.9, text: "明日は雨が降るらしい。"), [remote]), .unchanged)
    }

    func testTrimmingKeepsTheReplysOwnPunctuation() {
        let remote = Line(start: 0, end: 5, text: "Can we move the review to Thursday afternoon instead of Friday?")
        let mic = Line(start: 0, end: 8, text: "Can we move the review to Thursday afternoon instead of Friday? Sure, that's fine.")
        XCTAssertEqual(keptText(mic, [remote]), "Sure, that's fine.")
    }

    func testAShortPhraseStillGetsADirectionVerdict() {
        let voice = Self.syllableLoudness(frames: 60, seed: 7)
        let late = Array(repeating: Float(0.01), count: 4) + voice.dropLast(4)
        // Half a second of words; the check looks at the two seconds around it.
        XCTAssertTrue(MicCallTurnSplitter.micLeadsCall(
            during: 3.0...3.5, micFrames: voice, callFrames: Array(late), frameDuration: 0.1
        ))
    }

    func testASplitMicSegmentWithEchoCutOutDoesNotFeedTheVoiceprint() {
        let local = SpeakerSegment(speakerId: 1, startTime: 5, endTime: 9, embedding: [0, 1], qualityScore: 0.9)
        let mixed = SpeakerSegment(speakerId: 1, startTime: 10, endTime: 14, embedding: [1, 0], qualityScore: 0.9)
        let plan = Transcription.MicChannelPlan(
            speakerSegments: [local, mixed],
            transcribedSegments: [(segment: local, text: "local words"), (segment: mixed, text: "echo then local")],
            embeddingsPerSpeaker: [1: [[0, 1], [1, 0]]],
            nonGhostMeans: [1: [0.7, 0.7]],
            matchResults: [:],
            idRemap: [:],
            newProfileSpecs: [.init(speakerId: 1, meanEmbedding: [0.7, 0.7])],
            speakerThresholds: .weSpeaker
        )
        let kept = plan.keepingTranscribedSegments(
            [(segment: local, text: "local words"), (segment: mixed, text: "then local")],
            echoTrimmed: [1]
        )
        XCTAssertEqual(kept.newProfileSpecs.map(\.meanEmbedding), [[0, 1]])
        XCTAssertNil(kept.nonGhostMeans[1])
    }

    func testRepeatingAPhraseFromEarlyInALongTurnIsKept() {
        // The call said "we should go" at the start of a 30-second turn; the
        // local user says it again near the end, while the call talks on.
        let remote = Line(
            start: 0, end: 30,
            text: "We should go over the plan first. Then the budget, the hiring numbers, the launch dates, the vendor list, the open bugs, the support queue and finally the offsite agenda for next month."
        )
        XCTAssertEqual(outcome(Line(start: 27, end: 28, text: "We should go."), [remote]), .unchanged)
    }

    func testAnExactEchoOfAPhraseTheCallSaidTwiceIsStillFound() {
        let remote = Line(start: 0, end: 5, text: "we should look at the calendar before we should go")
        XCTAssertEqual(outcome(Line(start: 4, end: 5, text: "we should go"), [remote]), .dropped)
    }

    func testTheReturnedVoiceCheckWorksWhenTheMicTrackIsShorter() {
        let voice = Self.syllableLoudness(frames: 30, seed: 9)
        let mic = Array(voice.prefix(26))
        let call = Array(repeating: Float(0.01), count: 4) + voice
        XCTAssertTrue(MicCallTurnSplitter.micLeadsCall(
            during: 0.6...2.6, micFrames: mic, callFrames: call, frameDuration: 0.1
        ))
    }

    func testAWordTheCallNeverSaidIsKept() {
        let remote = Line(start: 0, end: 2, text: "we should do it")
        XCTAssertEqual(outcome(Line(start: 0, end: 2, text: "we should not do it"), [remote]), .unchanged)
    }

    func testEchoIsFoundAcrossADiarizerSplitInOneSpeakersSentence() {
        let first = Line(start: 0, end: 1, text: "Thursday at", speaker: 2)
        let second = Line(start: 1.1, end: 1.8, text: "noon.", speaker: 2)
        XCTAssertEqual(outcome(Line(start: 0.1, end: 1.8, text: "Thursday at noon."), [first, second]), .dropped)
        // Different speakers are not one passage.
        let other = Line(start: 1.1, end: 1.8, text: "noon.", speaker: 3)
        XCTAssertEqual(outcome(Line(start: 0.1, end: 1.8, text: "Thursday at noon."), [first, other]), .unchanged)
    }

    func testNoEchoIsCutWhenTheMicNeverHeardTheCall() {
        let mic = Line(start: 10.1, end: 15.9, text: remoteTurn.text)
        XCTAssertEqual(
            MicSpeakerEchoFilter.outcomes(mic: [mic], system: [remoteTurn], callReachedMic: { _ in false }),
            [.unchanged]
        )
    }

    func testTheEchoProofNeedsTheMicToFollowTheCall() {
        let call = Self.syllableLoudness(frames: 60, seed: 11)
        XCTAssertTrue(MicCallTurnSplitter.micFollowedCall(
            around: 2...3, callStretches: [Span(start: 0, end: 6)], micFrames: call.map { 0.3 * $0 }, callFrames: call, frameDuration: 0.1
        ))
        XCTAssertFalse(MicCallTurnSplitter.micFollowedCall(
            around: 2...3, callStretches: [Span(start: 0, end: 6)], micFrames: Self.syllableLoudness(frames: 60, seed: 12), callFrames: call, frameDuration: 0.1
        ))
    }

    func testAnInsertedWordKeepsTheWholePhrase() {
        // Saving only "not", or nothing, would reverse what was said.
        let remote = Line(start: 0, end: 3, text: "we absolutely should do this today")
        XCTAssertEqual(
            outcome(Line(start: 0, end: 3, text: "we absolutely should not do this today"), [remote]),
            .unchanged
        )
    }

    func testAPhraseSplitAcrossTwoDifferentSpeakersIsNotEcho() {
        let first = Line(start: 0, end: 1, text: "we should", speaker: 1)
        let second = Line(start: 1.05, end: 2, text: "should go", speaker: 2)
        XCTAssertEqual(outcome(Line(start: 0, end: 2, text: "we should go"), [first, second]), .unchanged)
    }

    func testTheEchoProofLooksAtTheWordsNotTheWholeStretch() {
        // Speakers for the first 6 s (the mic follows the call), headphones
        // after (it doesn't), all one stretch of call speech.
        let call = Self.syllableLoudness(frames: 120, seed: 21)
        let other = Self.syllableLoudness(frames: 120, seed: 22)
        let mic = (0..<120).map { $0 < 60 ? 0.3 * call[$0] : other[$0] }
        let stretch = [Span(start: 0, end: 12)]
        XCTAssertTrue(MicCallTurnSplitter.micFollowedCall(
            around: 2...3, callStretches: stretch, micFrames: mic, callFrames: call, frameDuration: 0.1
        ))
        XCTAssertFalse(MicCallTurnSplitter.micFollowedCall(
            around: 9...10, callStretches: stretch, micFrames: mic, callFrames: call, frameDuration: 0.1
        ))
    }

    func testALeadingCorrectionStays() {
        // "Never" changes the phrase after it, so the phrase stays with it.
        let remote = Line(start: 0, end: 3, text: "Send the invoice today.")
        XCTAssertEqual(keptText(Line(start: 0, end: 3.4, text: "Never send the invoice today."), [remote]), "Never send the invoice today.")
    }

    func testAnInterjectionBetweenTwoEchoesStays() {
        let first = Line(start: 0, end: 3, text: "The rollout starts on the first of March")
        let second = Line(start: 3.2, end: 6, text: "and finishes before the end of April")
        let mic = Line(
            start: 0, end: 6,
            text: "The rollout starts on the first of March wait and finishes before the end of April"
        )
        XCTAssertEqual(keptText(mic, [first, second]), "wait")
    }

    func testAReplacedWordThatIsANegationKeepsItsPhrase() {
        let remote = Line(start: 0, end: 3, text: "nous allons vraiment livrer le projet demain")
        let mic = Line(start: 0, end: 3, text: "nous allons jamais livrer le projet demain")
        XCTAssertTrue(keptText(mic, [remote])?.contains("jamais livrer") == true)
    }

    func testAKeptReplyIsNotTimedOnTopOfTheEchoBeforeIt() {
        let remote = Line(start: 0, end: 2.8, text: "Can we ship the beta to everyone on Monday?")
        let mic = Line(start: 0, end: 5, text: "Can we ship the beta to everyone on Monday? Only after security signs off.")
        guard case .trimmed(_, let start, _, _) = outcome(mic, [remote]) else { return XCTFail("expected a trim") }
        XCTAssertGreaterThanOrEqual(start, 2.8)
    }

    func testSharedSilenceDoesNotMakeTwoVoicesLookLikeEcho() {
        // Two unrelated voices over the same second, silence all around.
        var call = [Float](repeating: 0.0001, count: 60)
        var mic = [Float](repeating: 0.0001, count: 60)
        let a = Self.syllableLoudness(frames: 12, seed: 31)
        let b = Self.syllableLoudness(frames: 12, seed: 32)
        for i in 0..<12 { call[24 + i] = a[i]; mic[24 + i] = b[i] }
        XCTAssertFalse(MicCallTurnSplitter.micFollowedCall(
            around: 2.4...3.6, callStretches: [Span(start: 2.4, end: 3.6)],
            micFrames: mic, callFrames: call, frameDuration: 0.1
        ))
    }

    func testEchoEarlyInASegmentDoesNotAuthorizeALaterCut() {
        // Echo during the first call stretch; the second stretch overlaps
        // local speech the mic didn't get from the call.
        let pieces = MicCallTurnSplitter.split(
            [Span(start: 0, end: 30)],
            callTurns: [Span(start: 0, end: 10), Span(start: 20, end: 28)],
            micHeardCall: { stretches in stretches.contains { $0.end <= 12 } },
            quietestTime: { near, _ in near }
        )
        XCTAssertEqual(pieces, [Span(start: 0, end: 10), Span(start: 10, end: 30)])
    }

    func testAQuotedPhraseInsideALocalSentenceStays() {
        let remote = Line(
            start: 0, end: 40,
            text: "First the login screen, then the billing page, then the settings and the export flow, and after that we look at analytics and the admin tools before the release."
        )
        let mic = Line(start: 12, end: 15, text: "Wait, the billing page is blocked on legal.")
        XCTAssertEqual(outcome(mic, [remote]), .unchanged)
        let japanese = Line(start: 0, end: 6, text: "明日の会議は三時からです。資料は事前に送ります。")
        XCTAssertEqual(outcome(Line(start: 0.5, end: 3, text: "明日の会議は無理です。"), [japanese]), .unchanged)
    }

    func testAKeptInterjectionIsTimedWhereItWasSaid() {
        // The call talks on past the mic line; the local user interjects
        // mid-turn, after an echoed phrase, on one mic line.
        let remote = Line(
            start: 0, end: 12,
            text: "So the plan is to finish the migration this week and then move every customer over to the new billing system next month."
        )
        let mic = Line(
            start: 0, end: 8,
            text: "So the plan is to finish the migration this week. Hang on, who is doing the data backfill?"
        )
        guard case .trimmed(let text, let start, let end, _) = outcome(mic, [remote]) else {
            return XCTFail("expected a trim")
        }
        XCTAssertTrue(text.hasPrefix("Hang on"))
        XCTAssertLessThan(start, end)
        XCTAssertLessThan(start, 8)
    }

    func testTwoWordsSaidOverALongerCallSentenceStay() {
        let remote = Line(start: 0, end: 4, text: "Sounds good, let's do that then.")
        XCTAssertEqual(outcome(Line(start: 1, end: 2, text: "Sounds good."), [remote]), .unchanged)
    }

    func testANegationReplacingACallWordLeavesTheLineWhole() {
        let remote = Line(start: 0, end: 3, text: "We can ship the release on Friday.")
        XCTAssertEqual(outcome(Line(start: 0, end: 3, text: "We cannot ship the release on Friday."), [remote]), .unchanged)
        let wants = Line(start: 0, end: 3, text: "I really do want to move the launch.")
        XCTAssertEqual(outcome(Line(start: 0, end: 3, text: "I really don't want to move the launch."), [wants]), .unchanged)
    }

    func testACorrectedNumberKeepsItsSentence() {
        let remote = Line(start: 0, end: 3, text: "We should send fifteen units to the warehouse.")
        XCTAssertEqual(outcome(Line(start: 0, end: 3, text: "We should send fifty units to the warehouse."), [remote]), .unchanged)
    }

    func testANegationBeforeAnEchoedPhraseKeepsThePhrase() {
        let remote = Line(start: 0, end: 3, text: "Please ship this build today.")
        let kept = keptText(Line(start: 0, end: 3, text: "Never ship this build today."), [remote])
        XCTAssertEqual(kept, "Never ship this build today.")
    }

    func testAJapaneseNegativeSentenceIsNotCutToItsEnding() {
        let remote = Line(start: 0, end: 3, text: "今日はこの製品を出荷します")
        let kept = keptText(Line(start: 0, end: 3, text: "今日はこの製品を出荷しません"), [remote])
        XCTAssertEqual(kept, "今日はこの製品を出荷しません")
    }

    func testAnInterruptionKeepsAPlayableTime() {
        // The remote turn runs to 6 s; the local "Wait a minute" follows an
        // echoed phrase on the same mic line.
        let remote = Line(start: 0, end: 6, text: "We could start the migration on Monday and finish it by Thursday.")
        let mic = Line(start: 0, end: 4.5, text: "We could start the migration on Monday. Wait a minute.")
        guard case .trimmed(let text, let start, let end, _) = outcome(mic, [remote]) else {
            return XCTFail("expected a trim")
        }
        XCTAssertEqual(text, "Wait a minute.")
        XCTAssertLessThan(start, end)
    }

    func testTheEchoProofChecksTheWordsAfterASwitchToHeadphones() {
        // Speakers until 3.2 s, then headphones; the local user's words at
        // 4-5 s don't follow the call.
        let call = Self.syllableLoudness(frames: 80, seed: 41)
        let other = Self.syllableLoudness(frames: 80, seed: 42)
        let mic = (0..<80).map { $0 < 32 ? 0.3 * call[$0] : other[$0] }
        XCTAssertFalse(MicCallTurnSplitter.micFollowedCall(
            around: 4...5.5, callStretches: [Span(start: 0, end: 8)], micFrames: mic, callFrames: call, frameDuration: 0.1
        ))
    }

    func testAMixedSplitMicSpeakerDropsAMatchMadeWithEcho() {
        let echo = SpeakerSegment(speakerId: 1, startTime: 0, endTime: 4, embedding: [1, 0], qualityScore: 0.9)
        let local = SpeakerSegment(speakerId: 1, startTime: 5, endTime: 9, embedding: [0, 1], qualityScore: 0.9)
        let remoteProfile = UUID()
        let plan = Transcription.MicChannelPlan(
            speakerSegments: [echo, local],
            transcribedSegments: [(segment: echo, text: "remote words"), (segment: local, text: "local words")],
            embeddingsPerSpeaker: [1: [[1, 0], [0, 1]]],
            nonGhostMeans: [1: [0.7, 0.7]],
            matchResults: [1: (remoteProfile, 0.9, 0.1, 0.9, 0.1)],
            idRemap: [:],
            newProfileSpecs: [],
            speakerThresholds: .weSpeaker
        )
        let kept = plan.keepingTranscribedSegments([(segment: local, text: "local words")])
        XCTAssertNil(kept.matchResults[1], "the local reply must not keep the remote person's identity")
        XCTAssertEqual(kept.newProfileSpecs.map(\.meanEmbedding), [[0, 1]])
    }

    func testABadDiarizerTimeDoesNotCrashTheSplitter() {
        let pieces = MicCallTurnSplitter.split(
            [Span(start: 0, end: 30)],
            callTurns: [Span(start: 2, end: .infinity), Span(start: .nan, end: 4), Span(start: 10, end: 20)],
            micHeardCall: { _ in true },
            quietestTime: { near, _ in near }
        )
        XCTAssertEqual(pieces, [Span(start: 0, end: 10), Span(start: 10, end: 20), Span(start: 20, end: 30)])
    }

    func testTheSplitterDoesNotCutWhereThereIsNoMicAudio() {
        let pieces = MicCallTurnSplitter.split(
            [Span(start: 0, end: 30)],
            callTurns: [Span(start: 0, end: 12)],
            micHeardCall: { _ in true },
            quietestTime: { _, _ in nil }
        )
        XCTAssertEqual(pieces, [Span(start: 0, end: 30)])
    }

    func testWhenTheMicLedTheCallTheMicLineStays() {
        // The call played the local user's own voice back: same words, but
        // the mic had them first.
        let returned = Line(start: 10.4, end: 16.4, text: remoteTurn.text)
        let mic = Line(start: 10, end: 16, text: remoteTurn.text)
        XCTAssertEqual(
            MicSpeakerEchoFilter.outcomes(mic: [mic], system: [returned], micLeadsCall: { _ in true }),
            [.unchanged]
        )
        XCTAssertEqual(
            MicSpeakerEchoFilter.outcomes(mic: [mic], system: [returned], micLeadsCall: { _ in false }),
            [.dropped]
        )
    }

    func testLoudnessTellsWhichTrackHadTheVoiceFirst() {
        let voice = Self.syllableLoudness(frames: 80, seed: 3)
        let late = Array(repeating: Float(0.01), count: 4) + voice.dropLast(4)   // 0.4 s later
        let quietEchoNow = voice.map { 0.3 * $0 }
        let span = 0.0...8.0
        XCTAssertTrue(MicCallTurnSplitter.micLeadsCall(during: span, micFrames: voice, callFrames: Array(late), frameDuration: 0.1))
        XCTAssertFalse(MicCallTurnSplitter.micLeadsCall(during: span, micFrames: quietEchoNow, callFrames: voice, frameDuration: 0.1))
    }

    func testLocalSpeechDuringTheCallIsKept() {
        let mic = Line(start: 11, end: 15, text: "Yeah, and the case should fit in one hand for older users.")
        XCTAssertEqual(outcome(mic, [remoteTurn]), .unchanged)
    }

    func testReplyThatRepeatsAPhraseAfterTheOtherPersonFinishedIsKept() {
        let remote = Line(start: 20, end: 23, text: "Can we meet on Tuesday at three?")
        let reply = Line(start: 23.4, end: 26, text: "Tuesday at three works for me.")
        XCTAssertEqual(outcome(reply, [remote]), .unchanged)
    }

    func testEchoNeedsTheCallToBeSpeakingThen() {
        let later = Line(start: 40, end: 46, text: remoteTurn.text)
        XCTAssertEqual(outcome(later, [remoteTurn]), .unchanged)
    }

    func testATwoWordEchoGoesOnlyWhenTheMicHeardTheCall() {
        let remote = Line(start: 0, end: 2, text: "Yeah, sounds good.")
        let mic = Line(start: 0.1, end: 1.9, text: "Sounds good.")
        XCTAssertEqual(MicSpeakerEchoFilter.outcomes(mic: [mic], system: [remote]), [.dropped])
        XCTAssertEqual(
            MicSpeakerEchoFilter.outcomes(mic: [mic], system: [remote], callReachedMic: { _ in false }),
            [.unchanged]
        )
        XCTAssertEqual(outcome(Line(start: 0.1, end: 1.9, text: "Yeah."), [remote]), .unchanged)
    }

    func testWithNoCallWordsNothingIsEcho() {
        XCTAssertEqual(outcome(Line(start: 10, end: 16, text: remoteTurn.text), []), .unchanged)
    }

    func testCommonWordsScatteredThroughALongTurnDoNotMakeAnEcho() {
        let longTurn = Line(
            start: 0, end: 60,
            text: "So I think that we should go over the plan and the budget and then we can talk about what the team needs and what we want to do next and I think that is it for me"
        )
        let mic = Line(start: 20, end: 26, text: "I really want the budget to cover the new hires and then some.")
        XCTAssertEqual(outcome(mic, [longTurn]), .unchanged)
    }

    func testACommonPhraseInALongMicLineDoesNotMatchSomethingSaidMinutesAway() {
        // Two minutes of the local user, with the call talking throughout.
        let local = "So we have to pick one supplier before the review and I would rather wait for the samples. "
        let filler = "Then there is the question of shipping and the timeline and who signs off on the budget this quarter. "
        let mic = Line(start: 0, end: 120, text: local + String(repeating: filler, count: 9))
        let system = [
            Line(start: 0, end: 60, text: "The hinge design needs another round with the factory and the finish samples look fine."),
            Line(start: 60, end: 100, text: "Marketing wants the colors locked by Friday so the photos can go out."),
            Line(start: 100, end: 120, text: "Honestly we have to pick a date and stick with it.")
        ]
        XCTAssertEqual(outcome(mic, system), .unchanged)
    }

    func testCaseAccentsAndPunctuationDoNotHideAnEcho() {
        let remote = Line(start: 0, end: 4, text: "Le café est fermé aujourd'hui, désolé.")
        let mic = Line(start: 0.1, end: 3.9, text: "le cafe est ferme aujourd'hui desole")
        XCTAssertEqual(outcome(mic, [remote]), .dropped)
    }

    // MARK: - Cutting long mic segments at call turns

    private typealias Span = MicCallTurnSplitter.Span

    func testLongMicSegmentIsCutWhereTheCallStartsAndStopsTalking() {
        let pieces = MicCallTurnSplitter.split(
            [Span(start: 0, end: 30)],
            callTurns: [Span(start: 0, end: 12), Span(start: 20, end: 30)],
            micHeardCall: { _ in true },
            quietestTime: { near, _ in near }
        )
        XCTAssertEqual(pieces, [Span(start: 0, end: 12), Span(start: 12, end: 20), Span(start: 20, end: 30)])
    }

    func testCutsLandOnTheQuietestMomentNearby() {
        let pieces = MicCallTurnSplitter.split(
            [Span(start: 0, end: 30)],
            callTurns: [Span(start: 0, end: 12)],
            micHeardCall: { _ in true },
            quietestTime: { near, _ in near + 0.3 }
        )
        XCTAssertEqual(pieces, [Span(start: 0, end: 12.3), Span(start: 12.3, end: 30)])
    }

    func testNoPieceIsShorterThanASecond() {
        let pieces = MicCallTurnSplitter.split(
            [Span(start: 0, end: 10)],
            callTurns: [Span(start: 0, end: 9.5)],
            micHeardCall: { _ in true },
            quietestTime: { near, _ in near }
        )
        XCTAssertEqual(pieces, [Span(start: 0, end: 10)])
    }

    func testBackToBackCallTurnsDoNotCutBetweenThem() {
        let pieces = MicCallTurnSplitter.split(
            [Span(start: 0, end: 30)],
            callTurns: [Span(start: 2, end: 10), Span(start: 10.2, end: 18)],
            micHeardCall: { _ in true },
            quietestTime: { near, _ in near }
        )
        XCTAssertEqual(pieces, [Span(start: 0, end: 2), Span(start: 2, end: 18), Span(start: 18, end: 30)])
    }

    func testWithoutCallSpeechMicSegmentsStayAsTheyAre() {
        let segments = [Span(start: 0, end: 30), Span(start: 31, end: 40)]
        XCTAssertEqual(
            MicCallTurnSplitter.split(segments, callTurns: [], micHeardCall: { _ in true }, quietestTime: { near, _ in near }),
            segments
        )
    }

    func testWithHeadphonesTheMicIsNotCut() {
        let segments = [Span(start: 0, end: 30)]
        let pieces = MicCallTurnSplitter.split(
            segments,
            callTurns: [Span(start: 0, end: 12), Span(start: 20, end: 30)],
            micHeardCall: { _ in false },
            quietestTime: { near, _ in near }
        )
        XCTAssertEqual(pieces, segments)
    }

    func testMicThatFollowsTheCallsLoudnessHeardIt() {
        let call = Self.syllableLoudness(frames: 60, seed: 1)
        let echo = call.enumerated().map { index, value in 0.3 * value + 0.002 * Float(index % 3) }
        let delayedEcho = [0.002, 0.002] + echo.dropLast(2)
        let otherVoice = Self.syllableLoudness(frames: 60, seed: 2)
        let stretch = Span(start: 0, end: 6)
        func heard(_ mic: [Float]) -> Bool {
            MicCallTurnSplitter.micHeardCall(during: [stretch], micFrames: mic, callFrames: call, frameDuration: 0.1)
        }
        XCTAssertTrue(heard(echo))
        XCTAssertTrue(heard(Array(delayedEcho)))
        XCTAssertFalse(heard(otherVoice))
        // Short call turns inside one mic segment add up.
        XCTAssertTrue(MicCallTurnSplitter.micHeardCall(
            during: [Span(start: 0, end: 2), Span(start: 3, end: 5.5)], micFrames: echo, callFrames: call, frameDuration: 0.1
        ))
        XCTAssertFalse(MicCallTurnSplitter.micHeardCall(
            during: [Span(start: 0, end: 3.5)], micFrames: echo, callFrames: call, frameDuration: 0.1
        ))
    }

    /// Per-frame loudness that rises and falls like speech.
    private static func syllableLoudness(frames: Int, seed: UInt64) -> [Float] {
        var state = seed
        return (0..<frames).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return 0.01 + 0.2 * Float(state >> 40) / Float(1 << 24)
        }
    }

    // MARK: - Mic activity

    func testEchoedMicStretchesDoNotCountAsTheLocalUserTalking() {
        let loud = (0..<(16_000 * 4)).map { Float(0.2 * sin(Double($0) * 0.05)) }
        let activity = MeetingMicActivity(samples: loud, analysis: nil)
        XCTAssertEqual(activity.activeFraction(startTime: 0, endTime: 4), 1, accuracy: 0.01)
        XCTAssertEqual(
            activity.activeFraction(startTime: 0, endTime: 4, excludingEchoSpans: [0...2]),
            0.5,
            accuracy: 0.05
        )
    }

    // MARK: - Whole pipeline

    @MainActor
    func testMeetingTranscriptHasTheCallOnceAndKeepsWhatTheLocalUserSaid() async throws {
        let tracks = try makeTracks()
        let engine = ScriptedEngine(
            system: [Self.remoteFirst, Self.remoteSecond],
            mic: [Self.remoteFirst, Self.localReply]
        )
        let result = try await run(tracks, engine: engine, splitLocalSpeakers: false)

        XCTAssertEqual(result.systemUtterances.map(\.transcript), [Self.remoteFirst, Self.remoteSecond])
        XCTAssertEqual(result.micUtterances.map(\.transcript), [Self.localReply])
    }

    @MainActor
    func testSplitMicNeverSavesAVoiceMadeOnlyOfTheCallsEcho() async throws {
        let tracks = try makeTracks()
        let engine = ScriptedEngine(
            system: [Self.remoteFirst, Self.remoteSecond],
            mic: [Self.remoteFirst, Self.localReply]
        )
        let result = try await run(tracks, engine: engine, splitLocalSpeakers: true)

        XCTAssertEqual(result.micUtterances.map(\.transcript), [Self.localReply])
        XCTAssertEqual(result.newlyCreatedMicProfileIds.count, 1)
        let localSpeaker = try XCTUnwrap(result.micUtterances.first?.persistentSpeakerId)
        XCTAssertEqual(result.newlyCreatedMicProfileIds, [localSpeaker])
    }

    @MainActor
    func testOneLongMicStretchIsSplitSoTheLocalReplySurvivesWithoutTheEcho() async throws {
        // The mic never goes quiet: the call's echo (0.5-5 s) runs straight
        // into the local reply (5-8.5 s), while the call side has two turns.
        let tracks = try makeEchoThenReplyTracks()
        let engine = ScriptedEngine(
            system: [Self.remoteFirst, Self.remoteSecond],
            mic: [Self.remoteFirst, Self.localReply]
        )
        let result = try await run(tracks, engine: engine, splitLocalSpeakers: false, systemTurns: [(0.5, 5.0), (9.0, 9.8)])
        XCTAssertEqual(result.micUtterances.map(\.transcript), [Self.localReply])
    }

    @MainActor
    func testWithHeadphonesEveryLocalLineIsKept() async throws {
        let tracks = try makeTracks(echo: false)
        let engine = ScriptedEngine(
            system: [Self.remoteFirst, Self.remoteSecond],
            mic: [Self.localQuestion, Self.localReply]
        )
        let result = try await run(tracks, engine: engine, splitLocalSpeakers: false)
        XCTAssertEqual(result.micUtterances.map(\.transcript), [Self.localQuestion, Self.localReply])
    }

    @MainActor
    func testWithHeadphonesSayingTheSameWordsAsTheCallIsKept() async throws {
        // Both sides say the same sentence at the same time, but the mic
        // never heard the call: its loudness doesn't follow the call's.
        let tracks = try makeTracks(echo: false)
        let engine = ScriptedEngine(
            system: [Self.remoteFirst, Self.remoteSecond],
            mic: [Self.remoteFirst, Self.localReply]
        )
        let result = try await run(tracks, engine: engine, splitLocalSpeakers: false)
        XCTAssertEqual(result.micUtterances.map(\.transcript), [Self.remoteFirst, Self.localReply])
    }

    // MARK: - Fixtures

    private static let remoteFirst = "The titanium case was marketed quite heavily in the space program."
    private static let remoteSecond = "I have not received any specific visuals for the double curved design yet."
    private static let localReply = "Sounds good, I'll send the battery numbers after lunch."
    private static let localQuestion = "Do we know what the kinetic battery weighs?"

    private struct Tracks {
        let root: URL
        let mic: URL
        let system: URL
    }

    /// 10 s, 48 kHz tracks. The call talks 0.5-4 s and 5-9.5 s, its loudness
    /// rising and falling like speech. By default the mic hears the first
    /// turn through the speakers (a third of its level) and the local user
    /// talks 6-8.5 s; `echo: false` is the headphone case, where the mic has
    /// its own speech at 1-3 s instead.
    private func makeTracks(echo: Bool = true) throws -> Tracks {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MicSpeakerEchoTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let rate = 48_000
        func envelope(_ t: Double, hz: Double) -> Double { 0.55 + 0.45 * sin(2 * Double.pi * hz * t) }
        var system = [Float](repeating: 0, count: rate * 10)
        var mic = [Float](repeating: 0, count: rate * 10)
        for (start, end, hz) in [(0.5, 4.0, 1.7), (5.0, 9.5, 2.3)] {
            for i in Int(start * Double(rate))..<Int(end * Double(rate)) {
                let t = Double(i) / Double(rate)
                system[i] = Float(0.1 * envelope(t, hz: hz) * sin(2 * Double.pi * 220 * t))
            }
        }
        if echo {
            for i in Int(0.5 * Double(rate))..<Int(4.0 * Double(rate)) { mic[i] = 0.33 * system[i] }
        }
        let local: (Double, Double) = echo ? (6.0, 8.5) : (1.0, 3.0)
        for i in Int(local.0 * Double(rate))..<Int(local.1 * Double(rate)) {
            let t = Double(i) / Double(rate)
            mic[i] = Float(0.1 * envelope(t, hz: 3.1) * sin(2 * Double.pi * 310 * t))
        }
        if !echo {
            for i in Int(6.0 * Double(rate))..<Int(8.5 * Double(rate)) {
                let t = Double(i) / Double(rate)
                mic[i] = Float(0.1 * envelope(t, hz: 2.9) * sin(2 * Double.pi * 440 * t))
            }
        }
        let tracks = Tracks(root: root, mic: root.appendingPathComponent("mic.wav"), system: root.appendingPathComponent("system.wav"))
        try writeWAV(to: tracks.mic, samples: mic)
        try writeWAV(to: tracks.system, samples: system)
        return tracks
    }

    /// Call speech 0.5-5 s (loudness rising and falling) heard by the mic at a
    /// third of its level, then the local reply 5-8.5 s with no gap, so the
    /// silence split sees one mic segment.
    private func makeEchoThenReplyTracks() throws -> Tracks {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MicSpeakerEchoTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let rate = 48_000
        func envelope(_ t: Double, hz: Double) -> Double { 0.55 + 0.45 * sin(2 * Double.pi * hz * t) }
        var system = [Float](repeating: 0, count: rate * 10)
        var mic = [Float](repeating: 0, count: rate * 10)
        for i in Int(0.5 * Double(rate))..<Int(5.0 * Double(rate)) {
            let t = Double(i) / Double(rate)
            let call = 0.1 * envelope(t, hz: 1.7) * sin(2 * Double.pi * 220 * t)
            system[i] = Float(call)
            mic[i] = Float(0.33 * call)
        }
        for i in Int(5.0 * Double(rate))..<Int(8.5 * Double(rate)) {
            let t = Double(i) / Double(rate)
            mic[i] = Float(0.1 * envelope(t, hz: 3.1) * sin(2 * Double.pi * 310 * t))
        }
        for i in Int(9.0 * Double(rate))..<Int(9.8 * Double(rate)) {
            system[i] = Float(0.05 * sin(2 * Double.pi * 220 * Double(i) / Double(rate)))
        }
        let tracks = Tracks(root: root, mic: root.appendingPathComponent("mic.wav"), system: root.appendingPathComponent("system.wav"))
        try writeWAV(to: tracks.mic, samples: mic)
        try writeWAV(to: tracks.system, samples: system)
        return tracks
    }

    @MainActor
    private func run(
        _ tracks: Tracks,
        engine: ScriptedEngine,
        splitLocalSpeakers: Bool,
        systemTurns: [(Double, Double)] = [(0.5, 4.0), (5.0, 9.5)]
    ) async throws -> TranscriptionResult {
        let dbRoot = tracks.root.appendingPathComponent("db-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dbRoot, withIntermediateDirectories: true)
        let transcription = Transcription(
            speechToText: engine,
            diarization: TwoTurnDiarizer(turns: systemTurns),
            speakerStore: SpeakerDatabase(path: dbRoot.appendingPathComponent("speakers.sqlite").path),
            speakerClipsDirectory: dbRoot.appendingPathComponent("clips")
        )
        return try await transcription.transcribeMultichannel(
            micURL: tracks.mic,
            systemURL: tracks.system,
            splitLocalSpeakers: splitLocalSpeakers
        )
    }

    private func writeWAV(to url: URL, samples: [Float], sampleRate: Double = 48_000) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        samples.withUnsafeBufferPointer { pointer in
            guard let baseAddress = pointer.baseAddress else { return }
            channel.update(from: baseAddress, count: samples.count)
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }
}

/// Returns scripted lines in call order, per channel.
@available(macOS 14.0, *)
@MainActor
private final class ScriptedEngine: SpeechToTextEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    let usesRepresentativeLanguageSamples = false
    private var system: [String]
    private var mic: [String]

    init(system: [String], mic: [String]) {
        self.system = system
        self.mic = mic
    }

    func initialize() async { isReady = true }
    func cleanup() { isReady = false }

    func resolveLanguage(representativeSamples: [[Float]], selection: TranscriptionLanguageSelection) async throws -> TranscriptionLanguageContext {
        .init(selection: selection, languageCode: nil, resolution: .unsupported)
    }

    func transcribeSegment(samples: [Float], source: AudioSource) async throws -> String {
        next(source)
    }

    func transcribeSegment(samples: [Float], source: AudioSource, language: TranscriptionLanguageContext) async throws -> String {
        next(source)
    }

    private func next(_ source: AudioSource) -> String {
        if source == .microphone {
            return mic.isEmpty ? "" : mic.removeFirst()
        }
        return system.isEmpty ? "" : system.removeFirst()
    }
}

/// Two turns on either channel, with different voiceprints.
@available(macOS 14.0, *)
@MainActor
private final class TwoTurnDiarizer: DiarizationEngine {
    nonisolated let objectWillChange = ObservableObjectPublisher()
    var isReady = true
    private let turns: [(Double, Double)]

    init(turns: [(Double, Double)]) { self.turns = turns }

    func initialize() async { isReady = true }
    func cleanup() { isReady = false }

    func diarizeOffline(samples: [Float], sampleRate: Int) async throws -> [SpeakerSegment] {
        [
            SpeakerSegment(speakerId: 0, startTime: turns[0].0, endTime: turns[0].1, embedding: [1, 0], qualityScore: 0.95),
            SpeakerSegment(speakerId: 1, startTime: turns[1].0, endTime: turns[1].1, embedding: [0, 1], qualityScore: 0.95)
        ]
    }

    func diarizeOffline(audioURL: URL) async throws -> [SpeakerSegment] {
        try await diarizeOffline(samples: [], sampleRate: 16000)
    }
}
