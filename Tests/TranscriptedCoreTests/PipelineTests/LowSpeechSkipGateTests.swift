import XCTest
@testable import TranscriptedCore

/// Promise: with "Skip meetings with no real talk" off, no meeting is ever
/// skipped. With it on, a meeting is skipped only when the speech its audio
/// showed is strictly under the person's minimum. Within a track, overlapping
/// ranges count once; the tracks' totals add up.
final class LowSpeechSkipGateTests: XCTestCase {

    private func utterance(_ start: Double, _ end: Double, channel: Int = 1) -> TranscriptionUtterance {
        TranscriptionUtterance(
            start: start,
            end: end,
            channel: channel,
            speakerId: 0,
            persistentSpeakerId: nil,
            matchSimilarity: nil,
            transcript: "placeholder words"
        )
    }

    // MARK: Decision

    func testSwitchOffNeverSkipsEvenWithNoSpeechAtAll() {
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: 0, minimum: nil))
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: 3, minimum: nil))
    }

    func testBelowTheMinimumIsSkipped() {
        XCTAssertTrue(LowSpeechSkipGate.shouldSkip(speechSeconds: 0, minimum: 30))
        XCTAssertTrue(LowSpeechSkipGate.shouldSkip(speechSeconds: 29.9, minimum: 30))
    }

    func testExactlyTheMinimumIsKept() {
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: 30, minimum: 30))
    }

    func testAboveTheMinimumIsKept() {
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: 30.1, minimum: 30))
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: 600, minimum: 60))
    }

    func testEachChoiceDecidesOnItsOwnAmount() {
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: 20, minimum: 15))
        XCTAssertTrue(LowSpeechSkipGate.shouldSkip(speechSeconds: 20, minimum: 30))
        XCTAssertTrue(LowSpeechSkipGate.shouldSkip(speechSeconds: 45, minimum: 60))
    }

    // MARK: Measuring speech

    func testNoUtterancesMeansNoSpeech() {
        XCTAssertEqual(LowSpeechSkipGate.speechSeconds(of: []), 0)
    }

    func testSeparateTurnsAddUp() {
        let total = LowSpeechSkipGate.speechSeconds(of: [utterance(0, 10), utterance(20, 25)])
        XCTAssertEqual(total, 15, accuracy: 0.0001)
    }

    func testTwoVoicesTalkingOverEachOtherCountOnce() {
        let total = LowSpeechSkipGate.speechSeconds(of: [
            utterance(0, 10, channel: 0),
            utterance(5, 15, channel: 1),
            utterance(6, 8, channel: 1)
        ])
        XCTAssertEqual(total, 15, accuracy: 0.0001)
    }

    func testBothChannelsCountTowardTheTotal() {
        let result = TranscriptionResult(
            micUtterances: [utterance(0, 12, channel: 0)],
            systemUtterances: [utterance(30, 48, channel: 1)],
            systemSpeakerContexts: [:],
            micSpeakerContexts: [:],
            duration: 60,
            processingTime: 1,
            droppedSegments: 0
        )
        let total = LowSpeechSkipGate.speechSeconds(of: result.micUtterances + result.systemUtterances)
        XCTAssertEqual(total, 30, accuracy: 0.0001)
        XCTAssertFalse(LowSpeechSkipGate.shouldSkip(speechSeconds: total, minimum: 30))
    }

    func testBackwardsOrNonFiniteRangesAddNothing() {
        let total = LowSpeechSkipGate.speechSeconds(of: [
            utterance(10, 5),
            utterance(.nan, 4),
            utterance(2, .infinity),
            utterance(1, 3)
        ])
        XCTAssertEqual(total, 2, accuracy: 0.0001)
    }

    func testShortPausesInsideTalkCountAsTalk() {
        let spans: [(start: TimeInterval, end: TimeInterval)] = [(0, 10), (11, 20), (25, 30)]
        XCTAssertEqual(LowSpeechSkipGate.speechSeconds(ofSpans: spans), 24, accuracy: 0.0001)
        XCTAssertEqual(
            LowSpeechSkipGate.speechSeconds(ofSpans: spans, bridgingPausesUpTo: 1.5), 25, accuracy: 0.0001,
            "a 1 s pause counts as talk, a 5 s one doesn't"
        )
    }

    // MARK: Only a clean capture may be skipped

    private func evidence(
        mic: TranscriptionResult.MicrophoneAudioOutcome = .usable,
        system: TranscriptionResult.SystemAudioOutcome = .usable,
        dropped: Int = 0,
        micSpeech: [LowSpeechSkipGate.Span] = [(start: 0, end: 2)],
        systemSpeech: [LowSpeechSkipGate.Span] = [(start: 0, end: 3)]
    ) -> LowSpeechSkipGate.Evidence {
        LowSpeechSkipGate.Evidence(
            speech: LowSpeechSkipGate.DetectedSpeech(mic: micSpeech, system: systemSpeech),
            microphoneOutcome: mic,
            systemOutcome: system,
            droppedSegments: dropped
        )
    }

    private func health(
        quality: RecordingHealthInfo.CaptureQuality = .excellent,
        gaps: Int = 0,
        switches: Int = 0,
        attenuated: Bool? = nil,
        systemMissing: Bool? = nil,
        micUnusable: Bool? = nil,
        micOnlyByChoice: Bool? = nil,
        unmeasured: Bool? = nil
    ) -> RecordingHealthInfo {
        RecordingHealthInfo(
            captureQuality: quality,
            audioGaps: gaps,
            deviceSwitches: switches,
            gapDescriptions: [],
            micAttenuatedByCallApp: attenuated,
            systemAudioMissing: systemMissing,
            microphoneAudioUnusable: micUnusable,
            systemAudioSkippedByChoice: micOnlyByChoice,
            captureGradeUnmeasured: unmeasured
        )
    }

    private func allows(
        _ evidence: LowSpeechSkipGate.Evidence,
        _ health: RecordingHealthInfo?,
        mic: Bool = true,
        system: Bool = true
    ) -> Bool {
        LowSpeechSkipGate.captureAllowsSkip(evidence, healthInfo: health, hasMicrophoneTrack: mic, hasSystemTrack: system)
    }

    func testCleanTwoTrackCaptureMaySkip() {
        XCTAssertTrue(allows(evidence(), health()))
        XCTAssertTrue(allows(evidence(), nil), "no health report counts as clean, like the accidental-start gate")
    }

    func testMicOnlyByChoiceMaySkipWithoutACallTrack() {
        XCTAssertTrue(allows(evidence(system: .notProvided), health(micOnlyByChoice: true), system: false))
    }

    func testAnyCaptureTroubleKeepsTheMeeting() {
        XCTAssertFalse(allows(evidence(), health(gaps: 1)), "gaps")
        XCTAssertFalse(allows(evidence(), health(switches: 1)), "device switches")
        XCTAssertFalse(allows(evidence(), health(quality: .degraded)), "degraded grade")
        XCTAssertFalse(allows(evidence(), health(attenuated: true)), "mic turned down by a call app")
        XCTAssertFalse(allows(evidence(), health(systemMissing: true)), "call track missing")
        XCTAssertFalse(allows(evidence(), health(micUnusable: true)), "mic unusable")
        XCTAssertFalse(allows(evidence(), health(unmeasured: true)), "nobody measured the capture")
    }

    func testAMissingTrackKeepsTheMeeting() {
        XCTAssertFalse(allows(evidence(), health(), mic: false), "a live meeting with no mic file")
        XCTAssertFalse(
            allows(evidence(system: .notProvided), health(), system: false),
            "no call track, and the person didn't choose mic-only"
        )
    }

    func testAnUnusableTrackKeepsTheMeeting() {
        XCTAssertFalse(allows(evidence(mic: .unusable), health()), "mic diarizer or STT failed and was dropped")
        XCTAssertFalse(allows(evidence(system: .unusable), health()), "call track too short or undecodable")
    }

    func testDroppedSpeechKeepsTheMeeting() {
        XCTAssertFalse(allows(evidence(dropped: 1), health()))
    }

    // MARK: The check itself

    private func check(health: RecordingHealthInfo? = nil, mic: URL? = URL(fileURLWithPath: "/scratch/mic.wav"),
                       system: URL? = URL(fileURLWithPath: "/scratch/system.wav")) -> LowSpeechSkipCheck {
        LowSpeechSkipCheck(minimumSeconds: 30, healthInfo: health, micURL: mic, systemURL: system)!
    }

    /// A stand-in waveform scan: one-minute tracks with the given spans.
    private func scans(
        duration: TimeInterval = 60,
        _ spans: @escaping (URL) -> [LowSpeechSkipGate.Span]?
    ) -> (URL) -> SpeechLikeTrackScanner.Scan? {
        { url in spans(url).map { SpeechLikeTrackScanner.Scan(duration: duration, spans: $0) } }
    }

    func testLowSpeechSkipNeverDropsARecordingOverTwentyMinutes() {
        // A forgotten recording: 20 min and 1 s of nothing on either track.
        XCTAssertNoThrow(try check().enforce(evidence(), scanTrack: scans(duration: 20 * 60 + 1) { _ in [] }))
        // One track over the limit is enough to keep it.
        XCTAssertNoThrow(try check().enforce(evidence(), scanTrack: { url in
            SpeechLikeTrackScanner.Scan(duration: url.lastPathComponent == "system.wav" ? 3_600 : 60, spans: [])
        }))
    }

    func testLowSpeechSkipStillDropsAnEmptyRecordingOfExactlyTwentyMinutes() {
        XCTAssertThrowsError(try check().enforce(evidence(), scanTrack: scans(duration: 20 * 60) { _ in [] }))
    }

    func testNoMinimumBuildsNoCheck() {
        XCTAssertNil(LowSpeechSkipCheck(minimumSeconds: nil, healthInfo: nil, micURL: nil, systemURL: nil))
        XCTAssertNil(LowSpeechSkipCheck(minimumSeconds: 0, healthInfo: nil, micURL: nil, systemURL: nil))
    }

    func testCleanShortMeetingThrowsTheSkipWithTheMinimumUsed() {
        XCTAssertThrowsError(try check().enforce(evidence(), scanTrack: scans { _ in [] })) { error in
            XCTAssertEqual((error as? LowSpeechSkip)?.minimumSeconds, 30)
        }
    }

    func testEnoughSpeechNeverThrows() {
        XCTAssertNoThrow(try check().enforce(
            evidence(systemSpeech: [(start: 0, end: 31)]), scanTrack: scans { _ in [] }
        ))
    }

    func testLowSpeechSkipAddsTheTracksTogether() {
        // 16 s on the mic and 16 s on the call at the same time: 32 s, over
        // the minimum, though either track alone is under it.
        let both = evidence(micSpeech: [(start: 0, end: 16)], systemSpeech: [(start: 0, end: 16)])
        XCTAssertEqual(both.speechSeconds, 32, accuracy: 0.0001)
        XCTAssertNoThrow(try check().enforce(both, scanTrack: scans { _ in [] }))
    }

    func testLowSpeechSkipCountsDetectedSpeechEvenWithNoWordsAnywhere() throws {
        // The diarizer heard 40 s of call speech and STT read none of it.
        let check = try XCTUnwrap(LowSpeechSkipCheck(minimumSeconds: 30, healthInfo: nil,
            micURL: URL(fileURLWithPath: "/scratch/mic.wav"), systemURL: URL(fileURLWithPath: "/scratch/system.wav")))
        let turns = (0..<20).map { turn in
            SpeakerSegment(speakerId: 1, startTime: Double(turn) * 2.5, endTime: Double(turn) * 2.5 + 2,
                           embedding: [], qualityScore: 1)
        }
        XCTAssertNoThrow(try Transcription.enforceLowSpeechSkip(
            check,
            detected: LowSpeechSkipGate.DetectedSpeech(mic: [(start: 0, end: 2)], system: LowSpeechSkipGate.spans(of: turns)),
            micActivity: nil,
            micUtterances: [],
            micPlan: nil,
            outcomes: (.usable, .usable),
            droppedSegments: 0
        ))
    }

    func testUnhealthyShortMeetingIsKept() {
        XCTAssertNoThrow(try check().enforce(evidence(mic: .unusable), scanTrack: scans { _ in [] }))
    }

    func testATrackWithNoDetectedSpeechThatSoundsLikeSpeechKeepsTheMeeting() {
        XCTAssertNoThrow(try check().enforce(evidence(systemSpeech: []), scanTrack: scans { url in
            url.lastPathComponent == "system.wav" ? [(start: 4, end: 4.5)] : []
        }))
    }

    func testLowSpeechSkipScansEveryTrackBeforeSkipping() {
        var scanned: [String] = []
        XCTAssertThrowsError(try check().enforce(evidence(), scanTrack: scans { url in
            scanned.append(url.lastPathComponent)
            return []
        }))
        XCTAssertEqual(scanned, ["mic.wav", "system.wav"], "tracks with detected speech are scanned too")
    }

    func testLowSpeechSkipCountsScannedSpeechTheDetectorsMissed() {
        // The diarizer heard 3 s of the call; the waveform scan hears a
        // syllable every half second for 40 s, all bridged into talk.
        let syllables = (0..<80).map { beat -> LowSpeechSkipGate.Span in
            (start: Double(beat) * 0.5, end: Double(beat) * 0.5 + 0.12)
        }
        XCTAssertNoThrow(try check().enforce(evidence(), scanTrack: scans { url in
            url.lastPathComponent == "system.wav" ? syllables : []
        }))
    }

    func testLowSpeechSkipStillSkipsWhenTheScanFindsOnlyAShortStretch() {
        // 10 s of talk on the mic, then nothing: under 30 s either way.
        XCTAssertThrowsError(try check().enforce(evidence(), scanTrack: scans { url in
            url.lastPathComponent == "mic.wav" ? [(start: 0, end: 10)] : []
        })) { error in
            XCTAssertEqual((error as? LowSpeechSkip)?.speechSeconds ?? 0, 13, accuracy: 0.0001)
        }
    }

    func testLowSpeechSkipKeepsAMeetingWhoseTrackCannotBeScanned() {
        XCTAssertNoThrow(try check().enforce(evidence(), scanTrack: scans { url in
            url.lastPathComponent == "system.wav" ? nil : []
        }))
    }
}
