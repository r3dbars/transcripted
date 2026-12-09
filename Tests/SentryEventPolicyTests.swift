import Foundation

func testSentryEventPolicy() {
    runSuite("Meeting measurement scope survives support diagnostics without widening event forwarding") {
        let scope = MeetingCaptureVolumeDiagnostics.measurementScope
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting", event: "recording_stop_timeout", context: scope
        )
        for (key, value) in scope {
            assertEqual(tags[key], value, "scope descriptors should survive existing Sentry event policy")
        }
        assertEqual(SentryEventPolicy.diagnosticTags(
            forEngine: "meeting", event: "meeting_recording_started", context: scope
        ), [:], "scope descriptors must not enable new Sentry events")
        let event = ObservabilityEvent(
            timestamp: "2026-01-01T00:00:00Z", level: "info", engine: "meeting",
            event: "meeting_recording_stopped", message: "Stopped", context: scope,
            appVersion: "test", osVersion: "test"
        )
        assertEqual(LocalObservabilityPayloadSanitizer.sanitize(event).context, scope, "local diagnostics must retain the same scope")
    }

    runSuite("SentryEventPolicy returns policies only for explicitly allowlisted events") {
        let transcriptionFailure = SentryEventPolicy.policy(
            forEngine: "parakeet",
            event: "transcription_failed"
        )
        let uncleanShutdown = SentryEventPolicy.policy(
            forEngine: "app",
            event: "unclean_shutdown_detected"
        )
        let sessionStall = SentryEventPolicy.policy(
            forEngine: "app",
            event: "session_stall_detected"
        )
        let audioStartFailure = SentryEventPolicy.policy(
            forEngine: "parakeet",
            event: "audio_engine_start_failed"
        )
        let recoverableAudioFormatReadTimeout = SentryEventPolicy.policy(
            forEngine: "parakeet",
            event: "audio_format_read_timeout"
        )
        let audioEngineStartTimeout = SentryEventPolicy.policy(
            forEngine: "parakeet",
            event: "audio_engine_start_timeout"
        )
        let audioEngineWorkCircuitOpen = SentryEventPolicy.policy(
            forEngine: "parakeet",
            event: "audio_engine_work_circuit_open"
        )
        let zombieEngineRecoveryFailed = SentryEventPolicy.policy(
            forEngine: "parakeet",
            event: "zombie_engine_recovery_failed"
        )
        let microphoneStartTimeout = SentryEventPolicy.policy(
            forEngine: "dictation",
            event: "microphone_start_timeout"
        )
        let deviceRecoveryTimeout = SentryEventPolicy.policy(
            forEngine: "parakeet",
            event: "device_change_recovery_timeout"
        )
        let recordingInterrupted = SentryEventPolicy.policy(
            forEngine: "parakeet",
            event: "recording_interrupted"
        )
        let meetingStartFailed = SentryEventPolicy.policy(
            forEngine: "meeting",
            event: "meeting_start_failed"
        )
        let meetingCaptureDegraded = SentryEventPolicy.policy(
            forEngine: "meeting",
            event: "recording_capture_degraded"
        )
        let meetingStopTimeout = SentryEventPolicy.policy(
            forEngine: "meeting",
            event: "recording_stop_timeout"
        )
        let meetingTranscriptFailed = SentryEventPolicy.policy(
            forEngine: "meeting",
            event: "meeting_transcript_failed"
        )
        let meetingTranscriptSkipped = SentryEventPolicy.policy(
            forEngine: "meeting",
            event: "meeting_transcript_skipped"
        )
        let speakerFinalizationFailed = SentryEventPolicy.policy(
            forEngine: "meeting",
            event: "speaker_finalization_failed"
        )
        let modelInitFailure = SentryEventPolicy.policy(
            forEngine: "parakeet",
            event: "model_init_failed"
        )
        let modelDownloadStalled = SentryEventPolicy.policy(
            forEngine: "parakeet",
            event: "model_download_stalled"
        )
        let audioEngineRebuildChurn = SentryEventPolicy.policy(
            forEngine: "parakeet",
            event: "audio_engine_rebuild_churn_detected"
        )
        let audioEngineRetirementLimit = SentryEventPolicy.policy(
            forEngine: "parakeet",
            event: "audio_engine_retirement_limit_reached"
        )
        let stoppedAudioPersistenceFailure = SentryEventPolicy.policy(
            forEngine: "dictation",
            event: "dictation_stopped_audio_persistence_failed"
        )
        let dictationDeliveryFailure = SentryEventPolicy.policy(
            forEngine: "dictation",
            event: "dictation_delivery_completed"
        )
        let meetingMissingAudio = SentryEventPolicy.policy(
            forEngine: "meeting",
            event: "meeting_recording_missing_audio"
        )
        let unknown = SentryEventPolicy.policy(
            forEngine: "dictation",
            event: "dictation_export_failed"
        )
        let importFailed = SentryEventPolicy.policy(
            forEngine: "meeting",
            event: "meeting_file_import_failed"
        )

        assertEqual(transcriptionFailure?.summary, "Speech transcription failed.", "transcription failure should use the normalized summary")
        assertNil(uncleanShutdown, "unclean shutdown markers should stay local and analytics-only")
        assertEqual(sessionStall?.summary, "Transcripted detected a stalled runtime session.", "session stalls should be visible in Sentry")
        assertEqual(audioStartFailure?.summary, "Speech audio engine failed to start.", "audio-start failures should stay allowlisted with a privacy-safe summary")
        assertNil(recoverableAudioFormatReadTimeout, "recoverable format-read timeouts should stay local; final microphone timeouts carry richer Sentry context")
        assertEqual(audioEngineStartTimeout?.summary, "Speech audio engine start timed out.", "audio start timeouts should be visible in Sentry")
        assertEqual(audioEngineWorkCircuitOpen?.summary, "Speech audio engine start was blocked by a prior timed operation.", "circuit-open starts should stay distinct from true timeouts")
        assertEqual(zombieEngineRecoveryFailed?.summary, "Speech engine zombie-state recovery failed.", "zombie recovery failures should be visible in Sentry")
        assertEqual(microphoneStartTimeout?.summary, "Dictation microphone start timed out.", "microphone start timeouts should be visible in Sentry without raw device names")
        assertEqual(meetingMissingAudio?.summary, "Meeting recording stopped without usable audio.", "terminal no-audio meeting failures should be visible in Sentry")
        assertEqual(deviceRecoveryTimeout?.summary, "Speech engine device-change recovery timed out.", "device recovery timeouts should be visible in Sentry with privacy-safe route context")
        assertEqual(recordingInterrupted?.summary, "Dictation recording was interrupted by audio device recovery.", "recording interruptions should be visible in Sentry with privacy-safe route context")
        assertEqual(meetingStartFailed?.summary, "Meeting recording could not start.", "meeting start failures should be visible without raw device names")
        assertNil(meetingCaptureDegraded, "completed degradation must never open a Sentry error even if a caller logs at error")
        assertEqual(meetingStopTimeout?.summary, "Meeting recording stop timed out.", "stop timeouts should be visible without raw device names")
        assertEqual(meetingTranscriptFailed?.summary, "Meeting transcription failed.", "meeting transcript failures should be visible with sanitized context")
        assertNil(meetingTranscriptSkipped, "expected empty/no-speech meeting outcomes should stay out of Sentry")
        assertEqual(speakerFinalizationFailed?.summary, "Meeting speaker naming finalization failed.", "speaker finalization failures should not masquerade as full transcript failures")
        assertEqual(modelInitFailure?.summary, "Speech model initialization failed.", "model-init failures should stay allowlisted with a privacy-safe summary")
        assertEqual(modelDownloadStalled?.summary, "Speech model download stopped making progress.", "stalled downloads should be visible without user content")
        assertEqual(audioEngineRebuildChurn?.summary, "Speech audio engine entered a repeated rebuild loop.", "audio-engine rebuild loops should be visible in Sentry")
        assertEqual(audioEngineRetirementLimit?.summary, "Speech audio engine recovery reached its safety limit.", "audio-engine recovery safety limits should be visible in Sentry")
        assertEqual(stoppedAudioPersistenceFailure?.summary, "Stopped dictation audio could not be preserved for recovery.", "failed stopped-audio recovery checkpoints should be visible in Sentry")
        assertEqual(dictationDeliveryFailure?.summary, "Dictation delivery failed.", "terminal dictation delivery failures should be visible in Sentry")
        assertNil(unknown, "unknown events should stay local-only by default")
        assertNil(importFailed, "file import preparation failures should stay local/analytics-only unless explicitly allowlisted")
    }

    runSuite("SentryEventPolicy reports Whisper and Cohere hard failures like Parakeet's") {
        let expected: [(engine: String, event: String, summary: String)] = [
            ("whisper", "model_init_failed", "Speech model initialization failed."),
            ("whisper", "asr_manager_unavailable", "Speech transcription manager was unavailable."),
            ("whisper", "transcription_failed", "Speech transcription failed."),
            ("whisper", "dictation_model_unavailable", "The selected speech model was not loaded for dictation."),
            ("cohere_nano", "model_init_failed", "Speech model initialization failed."),
            ("cohere_nano", "dictation_model_unavailable", "The selected speech model was not loaded for dictation."),
            ("cohere_nano", "dictation_transcription_failed", "Speech transcription failed."),
            ("cohere_transcribe_2b", "model_init_failed", "Speech model initialization failed."),
            ("cohere_transcribe_2b", "dictation_model_unavailable", "The selected speech model was not loaded for dictation."),
            ("cohere_transcribe_2b", "dictation_transcription_failed", "Speech transcription failed."),
        ]
        for item in expected {
            let policy = SentryEventPolicy.policy(forEngine: item.engine, event: item.event)
            assertEqual(policy?.engine, item.engine, "\(item.engine).\(item.event) keeps its own engine name")
            assertEqual(policy?.summary, item.summary, "\(item.engine).\(item.event) uses a fixed summary")
        }
        assertNil(
            SentryEventPolicy.policy(forEngine: "whisper", event: "dictation_transcription_failed"),
            "Whisper's engine already reports a dictation failure once"
        )
        assertNil(
            SentryEventPolicy.policy(forEngine: "cohere_nano", event: "partial_transcript"),
            "a partial Nano transcript is a warning, not a hard failure"
        )
        for model in [TranscriptionModelChoice.whisperLargeV3Turbo, .cohereNano, .cohereTranscribe2B] {
            let engine = model.engineName
            let plan = ObservabilityEventCapturePlan.make(
                level: .error, engine: engine, event: "model_init_failed", message: "Synthetic failure",
                context: ["failure_kind": "load_failed"], engineState: nil, infoDictionary: [:],
                timestamp: "2026-01-01T00:00:00Z", appVersion: "test", osVersion: "test", forwardToSentry: true,
                permissions: [:]
            )
            assertTrue(plan.forwardsToSentry, "\(engine) model init failures reach Sentry and reliability events")
        }
    }

    runSuite("SentryEventPolicy diagnosticTags keeps timeout triage searchable and safe") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "dictation",
            event: "microphone_start_timeout",
            context: [
                "audio_device": "Justin's AirPods",
                "default_input_class": "bluetooth",
                "default_output_class": "bluetooth",
                "failure_kind": "microphone_start_timeout",
                "forced_readiness_recoveries": "2",
                "format_ready": "false",
                "hfp_suspected": "false",
                "input_device_class": "built_in",
                "output_device_class": "bluetooth",
                "readiness_refreshes": "8",
                "recovering": "false",
                "recovery_start_attempts": "2",
                "route_shape": "built_in_input_to_bluetooth_output",
                "sample_flow_started": "false",
                "selected_input_class": "built_in",
                "selection_overrode_default": "true",
                "selection_reason": "preferredBuiltInForBluetoothHeadset",
                "start_attempts": "4",
                "start_failure_stage": "microphone_graph",
                "stt_model": "parakeet-tdt-v3",
                "transcript_text": "private words",
                "trigger": "physical_key",
                "wait_ms": "6000",
            ]
        )

        assertEqual(tags["default_input_class"], "bluetooth", "default input class should be queryable")
        assertEqual(tags["default_output_class"], "bluetooth", "default output class should be queryable")
        assertEqual(tags["failure_kind"], "microphone_start_timeout", "failure kind should be queryable")
        assertEqual(tags["format_ready"], "false", "format readiness should be queryable")
        assertEqual(tags["hfp_suspected"], "false", "HFP suspicion should be queryable")
        assertEqual(tags["recovering"], "false", "recovery state should be queryable")
        assertEqual(tags["input_device_class"], "built_in", "coarse device class should be queryable")
        assertEqual(tags["output_device_class"], "bluetooth", "coarse output class should be queryable")
        assertEqual(tags["route_shape"], "built_in_input_to_bluetooth_output", "coarse route shape should be queryable")
        assertEqual(tags["sample_flow_started"], "false", "sample-flow state should be queryable")
        assertEqual(tags["selected_input_class"], "built_in", "selected input class should be queryable")
        assertEqual(tags["selection_overrode_default"], "true", "input override state should be queryable")
        assertEqual(tags["selection_reason"], "preferredBuiltInForBluetoothHeadset", "selection reason should be queryable")
        assertEqual(tags["start_attempts"], "4", "bounded retry count should be queryable")
        assertEqual(tags["start_failure_stage"], "microphone_graph", "typed meeting start stage should be queryable")
        assertEqual(tags["stt_model"], "parakeet-tdt-v3", "selected STT model should be queryable")
        assertEqual(tags["readiness_refreshes"], "8", "readiness refresh count should be queryable")
        assertEqual(tags["recovery_start_attempts"], "2", "recovery start count should be queryable")
        assertEqual(tags["forced_readiness_recoveries"], "2", "forced recovery count should be queryable")
        assertEqual(tags["trigger"], "physical_key", "coarse trigger should be queryable")
        assertEqual(tags["wait_bucket"], "lt_10s", "raw wait time should be bucketed")
        assertNil(tags["audio_device"], "raw device names should stay out of Sentry tags")
        assertNil(tags["transcript_text"], "transcript text should stay out of Sentry tags")
    }

    runSuite("SentryEventPolicy keeps zombie recovery stage and result categorical") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "parakeet",
            event: "zombie_engine_recovery_failed",
            context: [
                "audio_device": "Private microphone name",
                "failure_kind": "no_sample_callbacks",
                "input_device_class": "built_in",
                "output_device_class": "bluetooth",
                "result": "failed",
                "route_shape": "built_in_input_to_bluetooth_output",
                "sample_count": "0",
                "stage": "restart",
            ]
        )

        assertEqual(tags["failure_kind"], "no_sample_callbacks", "zombie trigger should be queryable")
        assertEqual(tags["result"], "failed", "terminal recovery result should be queryable")
        assertEqual(tags["stage"], "restart", "terminal recovery stage should be queryable")
        assertNil(tags["audio_device"], "raw device labels must stay out of Sentry")
        assertNil(tags["sample_count"], "exact callback counts must stay out of Sentry")
    }

    runSuite("SentryEventPolicy diagnosticTags keeps meeting failure triage searchable") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "meeting_transcript_failed",
            context: [
                "audio_device": "Jane's AirPods Pro",
                "audio_path": "/Users/jane/Private/customer.wav",
                "email": "person@example.com",
                "failure_kind": "transcription_inference_failed",
                "file_path": "/Users/jane/Private/customer.md",
                "input_device_class": "usb",
                "meeting_title": "Customer Roadmap",
                "queue_depth_bucket": "zero",
                "raw_url": "https://meet.example.com/private-room",
                "speaker_name": "Alice Customer",
                "system_status": "healthy",
                "token": "sk-private",
                "transcript_text": "private transcript words",
                "trigger": "hotkey",
            ]
        )

        assertEqual(tags["failure_kind"], "transcription_inference_failed", "meeting failure kind should be searchable")
        assertEqual(tags["input_device_class"], "usb", "coarse input class should be searchable")
        assertEqual(tags["queue_depth_bucket"], "zero", "queue depth should stay bucketed")
        assertEqual(tags["system_status"], "healthy", "system capture status should be queryable")
        assertEqual(tags["trigger"], "hotkey", "trigger should be queryable")
        assertNil(tags["audio_device"], "raw device names should stay out of Sentry tags")
        assertNil(tags["audio_path"], "audio paths should stay out of Sentry tags")
        assertNil(tags["email"], "emails should stay out of Sentry tags")
        assertNil(tags["file_path"], "file paths should stay out of Sentry tags")
        assertNil(tags["meeting_title"], "meeting titles should stay out of Sentry tags")
        assertNil(tags["raw_url"], "raw URLs should stay out of Sentry tags")
        assertNil(tags["speaker_name"], "speaker names should stay out of Sentry tags")
        assertNil(tags["token"], "tokens should stay out of Sentry tags")
        assertNil(tags["transcript_text"], "transcript text should stay out of Sentry tags")
    }

    runSuite("SentryEventPolicy keeps bounded meeting route state searchable") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "meeting_start_failed",
            context: [
                "start_failure_cause": "bluetooth_unready",
                "start_failure_stage": "system_audio",
                "system_failed": "true",
                "voice_processing": "true",
                "voice_processing_active": "false",
                "voice_processing_start_fallback": "attempted",
                "transcript_text": "private words",
            ]
        )

        assertEqual(tags["start_failure_cause"], "bluetooth_unready", "specific start-failure cause should stay searchable")
        assertEqual(tags["start_failure_stage"], "system_audio", "typed start stage should stay searchable")
        assertEqual(tags["system_failed"], "true", "system-audio failure state should stay searchable")
        assertEqual(tags["voice_processing"], "true", "VPIO request state should stay searchable")
        assertEqual(tags["voice_processing_active"], "false", "VPIO active state should stay searchable")
        assertEqual(tags["voice_processing_start_fallback"], "attempted", "VPIO fallback state should stay searchable")
        assertNil(tags["transcript_text"], "transcript text should stay out of Sentry tags")
    }

    runSuite("SentryEventPolicy diagnosticTags ignores skipped meeting transcripts") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "meeting_transcript_skipped",
            context: [
                "failure_kind": "no_speech_detected",
                "trigger": "menu",
            ]
        )

        assertTrue(tags.isEmpty, "skipped empty/no-speech meeting outcomes should not create Sentry tags")
    }

    runSuite("SentryEventPolicy diagnosticTags keeps speaker finalization failure separate") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "speaker_finalization_failed",
            context: [
                "failure_kind": "speaker_finalization_failed",
                "queue_depth_bucket": "zero",
                "session_stage": "save",
                "speaker_name": "Private Person",
                "trigger": "unknown",
            ]
        )

        assertEqual(tags["failure_kind"], "speaker_finalization_failed", "speaker finalization should keep its stable failure kind")
        assertEqual(tags["queue_depth_bucket"], "zero", "queue depth should stay bucketed")
        assertEqual(tags["session_stage"], "save", "save-stage failures should be queryable separately from transcription failures")
        assertEqual(tags["trigger"], "unknown", "trigger should stay queryable")
        assertNil(tags["speaker_name"], "speaker names must stay out of Sentry tags")
    }

    runSuite("SentryEventPolicy diagnosticTags keeps coarse speaker finalization failure reasons") {
        let reasons = SpeakerFinalizationFailureReason.allCases.map(\.rawValue)
        assertFalse(reasons.isEmpty, "every speaker finalization reason should be checked")

        for reason in reasons {
            let tags = SentryEventPolicy.diagnosticTags(
                forEngine: "meeting",
                event: "speaker_finalization_failed",
                context: [
                    "failure_kind": "speaker_name_finalization_failed",
                    "finalization_reason": reason,
                    "is_retry": "true",
                    "review_mode": "review_later",
                ]
            )
            assertEqual(tags["finalization_reason"], reason, "\(reason) should reach Sentry unchanged")
            assertEqual(tags["review_mode"], "review_later", "review mode should stay queryable")
            assertEqual(tags["is_retry"], "true", "retry flag should stay queryable")
        }

        let freeText = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "speaker_finalization_failed",
            context: [
                "finalization_reason": "Could not save Private Person",
                "review_mode": "Private Person review",
            ]
        )
        assertEqual(freeText["finalization_reason"], "unknown", "free-text reasons never leave as an excerpt")
        assertEqual(freeText["review_mode"], "unknown", "free-text review modes never leave as an excerpt")

        let unrelated = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "meeting_transcript_skipped",
            context: [
                "finalization_reason": "name_rewrite_failed",
                "is_retry": "true",
                "review_mode": "save",
            ]
        )
        assertTrue(unrelated.isEmpty, "events outside the Sentry allowlist should not carry speaker finalization tags")
    }

    runSuite("SentryEventPolicy diagnosticTags keeps issue 500 volume-drop flags searchable") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "meeting_transcript_failed",
            context: [
                "default_output_volume_dropped": "true",
                "default_system_output_volume_dropped": "true",
                "default_input_volume_dropped": "false",
                "buffer_success_bucket": "98_100",
                "output_ducking_detected": "true",
                "quiet_mic_recovered": "false",
                "quiet_mic_unrecovered": "true",
                "mic_boost_prompt": "declined",
                "mic_file_available": "true",
                "reason": "user_stop",
                "stop_timed_out": "false",
                "system_stream_present": "false",
                "system_failed": "true",
                "system_status": "failed",
            ]
        )

        assertEqual(tags["default_output_volume_dropped"], "true", "output volume drops should be queryable on hard failures")
        assertEqual(tags["default_system_output_volume_dropped"], "true", "system output drops should be queryable on hard failures")
        assertEqual(tags["default_input_volume_dropped"], "false", "input volume state should stay available as a control")
        assertEqual(tags["buffer_success_bucket"], "98_100", "coarse buffer success should distinguish expected silence from write loss")
        assertEqual(tags["output_ducking_detected"], "true", "ducking classification should stay queryable")
        assertEqual(tags["quiet_mic_recovered"], "false", "quiet mic recovery state should stay queryable")
        assertEqual(tags["quiet_mic_unrecovered"], "true", "unrecovered quiet mic state should stay queryable")
        assertEqual(tags["mic_boost_prompt"], "declined", "issue 500 mic-boost prompt outcome should ride degraded-capture events")
        assertEqual(tags["mic_file_available"], "true", "mic file presence should stay queryable for degraded captures")
        assertEqual(tags["reason"], "user_stop", "stop reason should stay queryable for degraded captures")
        assertEqual(tags["stop_timed_out"], "false", "stop timeout state should stay queryable for degraded captures")
        assertEqual(tags["system_stream_present"], "false", "system file presence should stay queryable for degraded captures")
        assertEqual(tags["system_failed"], "true", "system capture failure should stay queryable for degraded captures")
        assertEqual(tags["system_status"], "failed", "existing meeting health tags should still survive")
    }

    runSuite("SentryEventPolicy diagnosticTags keeps stop-timeout file-presence flags searchable") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "recording_stop_timeout",
            context: [
                "audio_path": "/Users/redbars/Library/Application Support/Transcripted/captures/meetings/private.wav",
                "mic_file_available": "true",
                "stop_timeout_seconds": "45.0",
                "system_file_available": "false",
                "transcript_text": "private words",
            ]
        )

        assertEqual(tags["mic_file_available"], "true", "mic file presence should stay queryable for stop timeouts")
        assertEqual(tags["system_file_available"], "false", "system file presence should stay queryable for stop timeouts")
        assertNil(tags["audio_path"], "raw audio paths should stay out of Sentry tags")
        assertNil(tags["stop_timeout_seconds"], "raw timeout seconds should stay out of Sentry tags")
        assertNil(tags["transcript_text"], "transcript text should stay out of Sentry tags")
    }

    runSuite("SentryEventPolicy diagnosticTags ignores non-allowlisted events") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "dictation",
            event: "dictation_export_failed",
            context: ["format_ready": "false"]
        )

        assertTrue(tags.isEmpty, "local-only events should not get Sentry diagnostic tags")
    }

    runSuite("SentryEventPolicy keeps terminal dictation delivery failure searchable and safe") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "dictation",
            event: "dictation_delivery_completed",
            context: [
                "delivery": "failed",
                "failure_kind": "fallback_clipboard_recovery_unverified",
                "dictation_session_id": "private-session-id",
                "route_shape": "built_in_input_to_bluetooth_output",
                "source_app_name": "Private App",
                "transcript_text": "private words",
                "trigger": "physical_key",
            ]
        )

        assertEqual(tags["delivery"], "failed", "terminal delivery state should be queryable")
        assertEqual(tags["failure_kind"], "fallback_clipboard_recovery_unverified", "typed clipboard failure should be queryable without raw clipboard contents")
        assertEqual(tags["route_shape"], "built_in_input_to_bluetooth_output", "coarse route shape should remain available")
        assertEqual(tags["trigger"], "physical_key", "coarse trigger should remain available")
        assertNil(tags["dictation_session_id"], "session identifiers must stay out of Sentry")
        assertNil(tags["source_app_name"], "source app names must stay out of Sentry")
        assertNil(tags["transcript_text"], "transcript text must stay out of Sentry")

        let snapshotTags = SentryEventPolicy.diagnosticTags(
            forEngine: "dictation",
            event: "dictation_delivery_completed",
            context: [
                "delivery": "failed",
                "failure_kind": "clipboard_snapshot_incomplete",
                "clipboard_snapshot_cause": "timeout",
                "transcript_text": "private words",
            ]
        )
        assertEqual(snapshotTags["failure_kind"], "clipboard_snapshot_incomplete", "snapshot failures keep their existing kind")
        assertEqual(snapshotTags["clipboard_snapshot_cause"], "timeout", "the snapshot cause is queryable next to failure_kind")
        assertNil(snapshotTags["transcript_text"], "dictation text must stay out of Sentry")
    }

    runSuite("SentryEventPolicy diagnosticTags rejects free-text reason tags") {
        let enumReason = "preferred_built_in_for_bluetooth_headset"
        let shortTags = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "meeting_transcript_failed",
            context: ["reason": enumReason]
        )
        assertEqual(shortTags["reason"], enumReason, "short enum-style reasons should pass through untruncated")

        let freeText = String(repeating: "a", count: 400)
        let cappedTags = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "meeting_transcript_failed",
            context: ["reason": freeText]
        )
        assertEqual(cappedTags["reason"], "unknown", "free-text reasons never leave as a truncated excerpt")
        let privateReason = SentryEventPolicy.diagnosticTags(forEngine: "meeting", event: "meeting_transcript_failed", context: ["reason": "Confidential meeting words"])
        assertEqual(privateReason["reason"], "unknown", "short free text is also excluded")
    }

    runSuite("Every allowlisted Sentry tag key permits a contract-valid value") {
        // `start_profile` was added to the allowlist and still arrived nil,
        // because "profile" contains "file" and the shared sensitive-key
        // fragment list drops any key containing it. A key that is
        // allowlisted and then silently dropped looks exactly like working
        // code from either side, so check the two lists agree instead of
        // trusting that they do. `explicitlySafeKeys` is the intended escape
        // hatch when a key genuinely needs one.
        let keys = SentryEventPolicy.allowedDiagnosticTagKeys.sorted()
        assertTrue(keys.count > 50, "the allowlist should have more than 50 keys; got \(keys.count)")
        let fixedVocabularyFixtures = [
            "work_source": "system_input",
            "work_step": "selection",
            "inflight_bucket": "2_3",
            "persist_cause": "disk_full",
        ]

        for key in keys {
            let value = fixedVocabularyFixtures[key] ?? "sample_value"
            assertEqual(
                SentryPayloadSanitizer.sanitizeTags([key: value])[key],
                value,
                "\(key) is allowlisted but the sanitizer rejects its contract-valid fixture"
            )
        }
    }

    runSuite("The mic-not-ready cancel reaches Sentry with a usable start timing") {
        // Issue #1743. Allowlisting this event is only half of it — see the
        // level assertion at the end, and the comment on the record call.
        assertEqual(
            SentryEventPolicy.policy(
                forEngine: "dictation",
                event: "dictation_cancelled_before_microphone_ready"
            )?.summary,
            "Dictation ended before the microphone finished opening.",
            "the error users actually report should be visible in Sentry"
        )

        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "dictation",
            event: "dictation_cancelled_before_microphone_ready",
            context: [
                "app_active": "false",
                "audio_device": "Justin's AirPods",
                "duration_ms": "2870",
                "failure_kind": "microphone_not_ready",
                "pending_for_ms": "2870",
                "pending_stage": "opening_microphone",
                "shortcut_mode": "hands_free",
                "stage_pending_for_ms": "2705",
                "start_plan": "background",
                "transcript_text": "private words",
                "trigger": "physical_key",
            ]
        )

        assertEqual(tags["pending_stage"], "opening_microphone", "which stage was pending is the whole point")
        assertEqual(tags["shortcut_mode"], "hands_free", "push-to-talk and hands-free both arrive as physical_key")
        assertEqual(tags["start_plan"], "background", "foreground and background starts must be separable")
        assertEqual(tags["app_active"], "false", "whether Transcripted was frontmost")
        assertEqual(tags["failure_kind"], "microphone_not_ready", "distinct from a start timeout")
        assertEqual(tags["trigger"], "physical_key", "coarse trigger should be queryable")
        assertEqual(tags["pending_bucket"], "2_5s", "a genuinely stalled start")
        assertEqual(tags["stage_pending_bucket"], "2_5s", "and the stage it stalled in")
        assertNil(tags["pending_for_ms"], "raw timings stay local; Sentry gets the bucket")
        assertNil(tags["stage_pending_for_ms"], "same for the per-stage timing")
        assertNil(tags["duration_ms"], "the legacy raw key must not leak either")
        assertNil(tags["audio_device"], "raw device names stay out of Sentry tags")
        assertNil(tags["transcript_text"], "transcript text stays out of Sentry tags")

        // The discrimination the whole issue turns on: a fast hotkey beating a
        // normal start has to land in a different bucket from a stalled one.
        // `durationBucket` would put both in `lt_10s`, which is why these use
        // `latencyBucket`.
        let fastTap = SentryEventPolicy.diagnosticTags(
            forEngine: "dictation",
            event: "dictation_cancelled_before_microphone_ready",
            context: ["pending_for_ms": "90", "stage_pending_for_ms": "70"]
        )
        assertEqual(fastTap["pending_bucket"], "lt_100ms", "a quick tap that beat a normal start")
        assertTrue(
            fastTap["pending_bucket"] != tags["pending_bucket"],
            "the two readings of #1743 must not collapse into one bucket"
        )
        assertEqual(
            AnalyticsReporter.durationBucket(fromMilliseconds: "90"),
            AnalyticsReporter.durationBucket(fromMilliseconds: "2870"),
            "durationBucket cannot tell them apart, which is why it is not used here"
        )

        // Forwarding is gated on `.error` in EventReporter, so an allowlist
        // entry alone sends nothing. If this ever drops back to `.info` the
        // event silently stops reaching Sentry with no other symptom.
        assertEqual(
            DictationEarlyReleaseCancelReport.level,
            .error,
            "the cancel event must be recorded at .error or it never leaves the machine"
        )
        assertNotNil(
            SentryEventPolicy.policy(
                forEngine: DictationEarlyReleaseCancelReport.engine,
                event: DictationEarlyReleaseCancelReport.event
            ),
            "the event the controller records is the one Sentry allows"
        )
        let recorded = SentryEventPolicy.diagnosticTags(
            forEngine: DictationEarlyReleaseCancelReport.engine,
            event: DictationEarlyReleaseCancelReport.event,
            context: DictationEarlyReleaseCancelReport.context(
                trigger: "physical_key",
                shortcutMode: .handsFree,
                pendingForMs: 2870,
                pendingStage: "opening_microphone",
                stagePendingForMs: 2705,
                startPlan: "background",
                appActive: false
            )
        )
        assertEqual(recorded, tags, "the context the controller records yields the same Sentry tags as the hand-built one")
    }

    runSuite("Meeting stop emits one canonical Sentry terminal before generic degraded capture") {
        let mic = URL(fileURLWithPath: "/synthetic/mic.wav")
        let system = URL(fileURLWithPath: "/synthetic/system.wav")
        func run(_ result: CaptureStopResult) -> (MeetingStopSequence.StopTerminal, [String]) {
            var fired: [String] = []
            let terminal = MeetingStopSequence.stopTerminal(
                stopResult: result,
                files: (micURL: result.micURL, systemURL: result.systemURL),
                onTimeout: { fired.append("timeout") },
                onNoAudio: { fired.append("no_audio") },
                report: { fired.append("degraded_report") }
            )
            return (terminal, fired)
        }

        let timedOut = run(CaptureStopResult(micURL: mic, systemURL: nil, didTimeOut: true))
        assertEqual(timedOut.0, .timedOut)
        assertEqual(timedOut.1, ["timeout"], "a timed-out stop is one typed issue, with no degraded-capture report")

        let timedOutEmpty = run(CaptureStopResult(micURL: nil, systemURL: nil, didTimeOut: true))
        assertEqual(timedOutEmpty.0, .timedOut, "timeout wins over no-audio so the preallocated failed row is kept")
        assertEqual(timedOutEmpty.1, ["timeout"])

        let noAudio = run(CaptureStopResult(micURL: nil, systemURL: nil, didTimeOut: false))
        assertEqual(noAudio.0, .noAudio)
        assertEqual(noAudio.1, ["no_audio"], "a stop with no files is one typed issue, with no degraded-capture report")

        for partial in [
            CaptureStopResult(micURL: mic, systemURL: nil, didTimeOut: false),
            CaptureStopResult(micURL: nil, systemURL: system, didTimeOut: false),
            CaptureStopResult(micURL: mic, systemURL: system, didTimeOut: false),
        ] {
            let kept = run(partial)
            assertEqual(kept.0, .continueToTranscription)
            assertEqual(kept.1, ["degraded_report"], "a stop that kept audio still reports degraded capture")
        }
    }

    runSuite("Meeting failures stay splittable by mic backend without raw pinned counts") {
        let context = [
            "mic_backend": "pinned_ioproc",
            "pinned_mic_restart_bucket": "2_3",
            "pinned_mic_gap_bucket": "4_9",
            "pinned_mic_padded_bucket": "1_9s",
            "pinned_mic_dropped_callback_bucket": "1",
            "pinned_mic_restart_count": "3",
            "pinned_mic_gap_count": "6",
            "pinned_mic_padded_seconds": "4",
            "pinned_mic_dropped_callback_count": "1",
            "audio_device": "Jane's AirPods Pro",
        ]
        for event in ["meeting_start_failed", "recording_stop_timeout", "meeting_recording_missing_audio", "meeting_capture_stopped_under_controller"] {
            let tags = SentryEventPolicy.diagnosticTags(forEngine: "meeting", event: event, context: context)
            assertEqual(tags["mic_backend"], "pinned_ioproc", "\(event) should say which recorder captured the mic")
            assertEqual(tags["pinned_mic_restart_bucket"], "2_3", "\(event) keeps bucketed restarts")
            assertEqual(tags["pinned_mic_gap_bucket"], "4_9", "\(event) keeps bucketed gaps")
            assertEqual(tags["pinned_mic_padded_bucket"], "1_9s", "\(event) keeps bucketed padding")
            assertEqual(tags["pinned_mic_dropped_callback_bucket"], "1", "\(event) keeps bucketed dropped callbacks")
            assertNil(tags["pinned_mic_restart_count"], "raw counts stay local")
            assertNil(tags["pinned_mic_gap_count"], "raw counts stay local")
            assertNil(tags["pinned_mic_padded_seconds"], "raw padding stays local")
            assertNil(tags["pinned_mic_dropped_callback_count"], "raw counts stay local")
            assertNil(tags["audio_device"], "device names stay out of Sentry tags")
        }

        // The tag allowlist alone must not create new Sentry issues: the
        // meeting start and stop successes stay local.
        assertEqual(
            SentryEventPolicy.diagnosticTags(forEngine: "meeting", event: "meeting_recording_stopped", context: context),
            [:],
            "a successful stop is not a Sentry event"
        )
    }

    runSuite("Unexpected capture-stop Sentry events name the mic write failure code") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "meeting_capture_stopped_under_controller",
            context: ["stop_cause": "mic_write_failed", "mic_write_status": "posix_5", "mic_write_reopens_bucket": "2_3"]
        )
        assertEqual(tags["mic_write_status"], "posix_5", "the failing code must be searchable")
        assertEqual(tags["mic_write_reopens_bucket"], "2_3")
        let junk = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "meeting_capture_stopped_under_controller",
            context: ["mic_write_status": "Input/output error on /Users/example"]
        )
        assertEqual(junk["mic_write_status"], "unknown", "raw error text is never a tag")
    }

    runSuite("Unexpected capture-stop Sentry events keep stop_cause on tags and extras") {
        let tags = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "meeting_capture_stopped_under_controller",
            context: [
                "stop_cause": "mic_write_failed",
                "failure_kind": "unexpected_capture_stop",
                "audio_device": "Jane's AirPods Pro",
            ]
        )
        assertEqual(tags["stop_cause"], "mic_write_failed", "cause must be searchable")
        assertEqual(tags["failure_kind"], "unexpected_capture_stop")
        assertNil(tags["audio_device"], "device names stay out of Sentry")

        let timeout = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "recording_stop_timeout",
            context: ["stop_cause": "unrecorded"]
        )
        assertEqual(timeout["stop_cause"], "unrecorded")

        let junk = SentryEventPolicy.diagnosticTags(
            forEngine: "meeting",
            event: "meeting_capture_stopped_under_controller",
            context: ["stop_cause": "Confidential meeting words"]
        )
        assertEqual(junk["stop_cause"], "unrecorded", "free text must not become a cause")
    }
}
