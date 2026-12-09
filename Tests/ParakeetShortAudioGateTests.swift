import Foundation

func testParakeetShortAudioGate() {
    runSuite("Each terminal dictation event sends its specific failure kind") {
        let cases: [(DictationEmptyTranscriptionReason, String)] = [
            (.noSpeech, "no_speech"), (.recordingTooShort, "recording_too_short"),
            (.modelFailure, "model_failure"), (.audioNeedsRecovery, "audio_needs_recovery"),
            (.otherLanguage, "other_language"),
        ]
        for (reason, expectedKind) in cases {
            guard let policy = AnalyticsEventPolicy.policy(forEvent: reason.analyticsEventName) else {
                assertTrue(false, "Missing analytics policy for \(reason.analyticsEventName)")
                continue
            }
            let context = reason.failureContext.merging(["duration_bucket": "1_4s", "trigger": "hotkey"]) { current, _ in current }
            let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
                context, allowedKeys: policy.allowedProperties, allowedFailureKind: policy.allowedFailureKind
            )
            assertEqual(sanitized, ["duration_bucket": "1_4s", "trigger": "hotkey", "failure_kind": expectedKind])

            let unexpected = AnalyticsPayloadSanitizer.sanitizeProperties(
                ["failure_kind": "arbitrary_device_label"],
                allowedKeys: policy.allowedProperties.union(TelemetryContext.keys),
                allowedFailureKind: policy.allowedFailureKind
            )
            assertNil(unexpected["failure_kind"], "the event accepts only its own kind")
        }
    }
    runSuite("Empty ASR keeps usable stopped audio after an empty focused retry") {
        let reason = DictationEmptyInferencePolicy.reason(hasUsableSpeechSignal: true)
        assertEqual(reason, .audioNeedsRecovery, "speech-like signal is not proof of speech, but an empty model response must not discard its WAV")
    }

    runSuite("Empty ASR keeps usable stopped audio after a failed focused retry") {
        let reason = DictationEmptyInferencePolicy.reason(hasUsableSpeechSignal: true)
        assertEqual(reason, .audioNeedsRecovery, "a retry error must preserve the captured audio for import")
    }

    runSuite("Empty ASR discards genuinely silent stopped audio") {
        let reason = DictationEmptyInferencePolicy.reason(hasUsableSpeechSignal: false)
        assertEqual(reason, .noSpeech, "quiet or silent audio must retain the ordinary no-speech behavior")
    }
    runSuite("ParakeetShortAudioGate.dictation — threshold-length audio transcribes") {
        let decision = ParakeetShortAudioGate.dictation(
            nativeSampleCount: 48_000,
            resampledSampleCount: TranscriptedConstants.parakeetMinimumInferenceSamples
        )

        assertTrue(decision.shouldTranscribe, "one second of Parakeet audio should still transcribe")
        assertNil(decision.event, "transcribable dictation should not emit a skip event")
        assertEqual(decision.context, [:], "transcribable dictation should not attach skip diagnostics")
    }

    runSuite("ParakeetShortAudioGate.dictation — short audio skips without transcription failure semantics") {
        let decision = ParakeetShortAudioGate.dictation(
            nativeSampleCount: 24_000,
            resampledSampleCount: 8_000
        )

        assertFalse(decision.shouldTranscribe, "sub-second dictation should be skipped")
        assertEqual(decision.event, "recording_too_short", "short dictation should emit the non-error skip event")
        assertEqual(decision.context["failure_kind"], "recording_too_short")
        assertEqual(decision.message, "Dictation audio too short for transcription", "short dictation should use the user-facing skip message")
        assertEqual(decision.context["native_samples"], "24000", "native sample count should be preserved for diagnostics")
        assertEqual(decision.context["samples"], "8000", "resampled sample count should be preserved for diagnostics")
        assertEqual(decision.context["audio_duration_s"], "0.50", "duration should be reported in seconds at the 16kHz inference rate")
        assertEqual(decision.context["minimum_samples"], "16000", "minimum Parakeet threshold should stay attached to the skip context")
        assertFalse(decision.event == "transcription_failed", "short dictation should not look like a transcription failure")
    }

    runSuite("ParakeetShortAudioGate.meetingSegment — short segments are skipped while threshold-length audio still transcribes") {
        let skipped = ParakeetShortAudioGate.meetingSegment(
            sampleCount: 4_000,
            sourceDescription: "system"
        )
        let transcribes = ParakeetShortAudioGate.meetingSegment(
            sampleCount: TranscriptedConstants.parakeetMinimumInferenceSamples,
            sourceDescription: "microphone"
        )

        assertFalse(skipped.shouldTranscribe, "short meeting segments should be skipped")
        assertEqual(skipped.event, "segment_too_short", "meeting segments should use the dedicated short-segment event")
        assertEqual(skipped.message, "Skipped short audio segment before Parakeet transcription", "meeting skips should preserve the existing message")
        assertEqual(skipped.context["audio_duration_s"], "0.25", "meeting skip diagnostics should include segment duration")
        assertEqual(skipped.context["source"], "system", "meeting skip diagnostics should preserve the source label")
        assertTrue(transcribes.shouldTranscribe, "threshold-length meeting segments should still transcribe")
        assertNil(transcribes.event, "transcribable segments should not attach a skip event")
        assertEqual(transcribes.context, [:], "transcribable segments should not attach skip-only diagnostics")
    }

    runSuite("ParakeetShortAudioGate.meetingSegmentFallback — protects the meeting pipeline from short-audio throws") {
        let decision = ParakeetShortAudioGate.meetingSegmentFallback(
            sampleCount: 15_500,
            sourceDescription: "microphone",
            errorMessage: "Recording too short for inference"
        )

        assertEqual(decision?.event, "segment_too_short", "meeting fallback should reuse the dedicated short-segment event")
        assertEqual(decision?.context["source"], "microphone", "meeting fallback should preserve which stream failed")
    }

    runSuite("ParakeetShortAudioGate.meetingSegmentFallback — a long segment the model rejects is a failure, not short audio") {
        let rejected = ParakeetShortAudioGate.meetingSegmentFallback(
            sampleCount: 96_000,
            sourceDescription: "system",
            errorMessage: "Invalid audio data"
        )
        let unrelated = ParakeetShortAudioGate.meetingSegmentFallback(
            sampleCount: 96_000,
            sourceDescription: "system",
            errorMessage: "Model not loaded"
        )

        assertEqual(rejected?.shouldTranscribe, false, "a rejected long segment is still skipped rather than aborting the meeting")
        assertEqual(rejected?.event, "meeting_segment_inference_failed", "a 6 s segment must not be reported as segment_too_short")
        assertEqual(rejected?.context["audio_duration_s"], "6.00", "failure diagnostics should carry the real segment duration")
        assertNil(unrelated, "other long-segment errors should still rethrow")
    }

    runSuite("DictationEmptyTranscriptionReason keeps too-short telemetry out of no-speech") {
        assertEqual(
            DictationEmptyTranscriptionReason.recordingTooShort.analyticsEventName,
            "dictation_recording_too_short",
            "short dictation should not inflate dictation_no_speech analytics"
        )
        assertEqual(
            DictationEmptyTranscriptionReason.recordingTooShort.localEventName,
            "dictation_recording_too_short",
            "local diagnostics should use the same explicit short-recording event"
        )
        assertEqual(
            DictationEmptyTranscriptionReason.noSpeech.analyticsEventName,
            "dictation_no_speech",
            "real no-speech dictation should keep the existing analytics event"
        )
        assertEqual(
            DictationEmptyTranscriptionReason.modelFailure.analyticsEventName,
            "dictation_transcription_failed",
            "model runtime errors should not inflate no-speech analytics"
        )
        assertEqual(
            DictationEmptyTranscriptionReason.modelFailure.localEventName,
            "dictation_transcription_failed",
            "local diagnostics should name model failures explicitly"
        )
    }

    runSuite("DictationEmptyTranscriptionReason treats only a quick, too-short press as a mis-tap") {
        assertTrue(
            DictationEmptyTranscriptionReason.recordingTooShort.isAccidentalStart(pressDuration: 0.4),
            "a quick press that captured under a second of audio is a mis-tap, closed like a cancel"
        )
        assertFalse(
            DictationEmptyTranscriptionReason.recordingTooShort.isAccidentalStart(pressDuration: 5),
            "a long press that captured nothing means the mic stalled; that must show an error"
        )
        for reason in [DictationEmptyTranscriptionReason.noSpeech, .modelFailure, .audioNeedsRecovery] {
            assertFalse(reason.isAccidentalStart(pressDuration: 0.4), "\(reason.rawValue) must keep its message and recovery path")
        }
    }

    // "Dictation mis-taps close like a cancel, not an error" is a behavior
    // test now: "A quick, too-short press closes like a cancel and counts as
    // cancelled" in DictationEmptyTranscriptPolicyTests.swift.
}
