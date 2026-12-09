// Pinned-device mic rollout telemetry: which local EventReporter events are
// forwarded to PostHog, with which bounded values, and which meeting
// snapshot fields reach the meeting analytics events.
//
// `AnalyticsEventForwardingPolicy`, `AnalyticsPayloadSanitizer`, and
// `ObservabilityEventCapturePlan` (what EventReporter.capture sends where) are
// in run-tests.sh's APP_SOURCES, so these are all behavioral checks.

import Foundation

func testAnalyticsEventForwardingPolicy() {
    let pinnedSourceEvents = [
        "pinned_microphone_recording_started",
        "pinned_microphone_restarted",
        "pinned_microphone_device_switched",
        "pinned_microphone_fell_back_to_engine",
        "pinned_microphone_silent_input",
    ]

    runSuite("Every forwarded pinned-mic event is a registered PostHog event") {
        for name in AnalyticsEventForwardingPolicy.forwardedEventNames {
            assertNotNil(
                AnalyticsEventPolicy.policy(forEvent: name),
                "\(name) must be in Resources/analytics-events.psv or AnalyticsReporter drops it"
            )
        }

        var produced: Set<String> = []
        let sources = pinnedSourceEvents.map { ("parakeet", $0) } + [
            ("cohere_nano", "partial_transcript"),
            ("cohere_transcribe_2b", "partial_transcript"),
        ]
        for (engine, event) in sources {
            let forwarded = AnalyticsEventForwardingPolicy.forwardedEvent(engine: engine, event: event, context: [:])
            assertNotNil(forwarded, "\(engine).\(event) should be forwarded")
            if let forwarded { produced.insert(forwarded.name) }
        }
        assertEqual(
            produced,
            Set(AnalyticsEventForwardingPolicy.forwardedEventNames),
            "forwardedEventNames must list exactly what the table produces"
        )
    }

    runSuite("Forwarded pinned-mic properties are all allowlisted and survive the sanitizer") {
        let contexts: [String: [String: String]] = [
            "pinned_microphone_recording_started": [
                "backend": "pinned_ioproc",
                "reason": DictationInputDeviceSelectionReason.preferredBuiltInForBluetoothHeadset.rawValue,
                "selected_input_class": "built_in",
                "default_input_overridden": "true",
                "start_ms": "180",
            ],
            "pinned_microphone_restarted": ["trigger": "stall"],
            "pinned_microphone_device_switched": ["reason": DictationInputDeviceSelectionReason.defaultIsSafe.rawValue],
            "pinned_microphone_fell_back_to_engine": [
                "stage": "empty_takes",
                "input_channels": "1",
                "input_rate_hz": "48000",
                "restarts": "1",
                "gaps": "4",
                "dropped_callbacks": "0",
            ],
            "pinned_microphone_silent_input": ["selected_input_class": "external", "action": "switched"],
        ]

        for (event, context) in contexts {
            guard let forwarded = AnalyticsEventForwardingPolicy.forwardedEvent(
                engine: "parakeet", event: event, context: context
            ), let policy = AnalyticsEventPolicy.policy(forEvent: forwarded.name) else {
                assertTrue(false, "\(event) should forward to a registered event")
                continue
            }
            for key in forwarded.properties.keys {
                assertTrue(policy.allowedProperties.contains(key), "\(forwarded.name) must allowlist \(key)")
            }
            let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
                forwarded.properties,
                allowedKeys: policy.allowedProperties
            )
            assertEqual(sanitized, forwarded.properties, "\(forwarded.name) properties should reach PostHog unchanged")
        }
    }

    runSuite("Pinned-mic start forwards bounded selection facts and a start latency bucket") {
        let forwarded = AnalyticsEventForwardingPolicy.forwardedEvent(
            engine: "parakeet",
            event: "pinned_microphone_recording_started",
            context: [
                "backend": "pinned_ioproc",
                "reason": DictationInputDeviceSelectionReason.preferredBuiltInForBluetoothHeadset.rawValue,
                "selected_input_class": "built_in",
                "default_input_overridden": "true",
                "start_ms": "180",
            ]
        )

        assertEqual(forwarded?.name, "dictation_pinned_microphone_recording_started")
        assertEqual(forwarded?.properties, [
            "mic_backend": "pinned_ioproc",
            "selection_reason": "preferredBuiltInForBluetoothHeadset",
            "selected_input_class": "built_in",
            "selection_overrode_default": "true",
            "start_latency_bucket": "100_249ms",
        ], "start should carry exactly the reviewed rollout facts")
    }

    runSuite("Pinned-mic values outside their sets become unknown or are left out") {
        let started = AnalyticsEventForwardingPolicy.forwardedEvent(
            engine: "parakeet",
            event: "pinned_microphone_recording_started",
            context: [
                "backend": "Jane's AirPods Pro",
                "reason": "picked /Users/jane/Library/whatever",
                "selected_input_class": "Jane's AirPods Pro",
                "default_input_overridden": "maybe",
                "start_ms": "slow",
                "audio_device": "Jane's AirPods Pro",
                "device_uid": "BuiltInMicrophoneDevice",
                "file_path": "/Users/jane/private.wav",
            ]
        )
        assertEqual(started?.properties, [
            "mic_backend": "unknown",
            "selection_reason": "unknown",
            "selected_input_class": "unknown",
        ], "free text must never be forwarded, and unparseable fields are dropped")

        assertEqual(
            AnalyticsEventForwardingPolicy.forwardedEvent(
                engine: "parakeet", event: "pinned_microphone_restarted", context: ["trigger": "format_change"]
            )?.properties,
            ["restart_trigger": "format_change"]
        )
        assertEqual(
            AnalyticsEventForwardingPolicy.forwardedEvent(
                engine: "parakeet", event: "pinned_microphone_restarted", context: ["trigger": "user pulled the cable"]
            )?.properties,
            ["restart_trigger": "unknown"]
        )
        for stage in ["setup_timeout", "unavailable", "start_failed", "empty_takes"] {
            assertEqual(
                AnalyticsEventForwardingPolicy.forwardedEvent(
                    engine: "parakeet", event: "pinned_microphone_fell_back_to_engine", context: ["stage": stage]
                )?.properties,
                ["stage": stage],
                "\(stage) is a reviewed fallback stage"
            )
        }
        assertEqual(
            AnalyticsEventForwardingPolicy.forwardedEvent(
                engine: "parakeet",
                event: "pinned_microphone_fell_back_to_engine",
                context: ["stage": "prepare: The operation couldn't be completed. (OSStatus error 560227702.)"]
            )?.properties,
            ["stage": "unknown"],
            "a raw error must not ride in the stage"
        )
        assertEqual(
            AnalyticsEventForwardingPolicy.forwardedEvent(
                engine: "parakeet",
                event: "pinned_microphone_fell_back_to_engine",
                context: [
                    "stage": "empty_takes",
                    "input_channels": "3",
                    "input_rate_hz": "48000",
                    "restarts": "0",
                    "gaps": "2",
                    "dropped_callbacks": "40",
                ]
            )?.properties,
            [
                "stage": "empty_takes",
                "input_channels": "3",
                "input_rate_hz": "48000",
                "pinned_mic_restart_bucket": "0",
                "pinned_mic_gap_bucket": "2_3",
                "pinned_mic_dropped_callback_bucket": "10_plus",
            ],
            "the empty-takes fallback carries the last take's format and bucketed health"
        )
        assertEqual(
            AnalyticsEventForwardingPolicy.forwardedEvent(
                engine: "parakeet",
                event: "pinned_microphone_fell_back_to_engine",
                context: ["stage": "empty_takes", "input_channels": "999", "input_rate_hz": "47999", "gaps": "many"]
            )?.properties,
            ["stage": "empty_takes", "input_rate_hz": "other"],
            "odd values are dropped or collapsed, never passed through"
        )
        assertEqual(
            AnalyticsEventForwardingPolicy.forwardedEvent(
                engine: "parakeet", event: "pinned_microphone_device_switched", context: ["reason": "Studio Display Microphone"]
            )?.properties,
            ["selection_reason": "unknown"]
        )
        assertEqual(
            AnalyticsEventForwardingPolicy.forwardedEvent(
                engine: "parakeet",
                event: "pinned_microphone_silent_input",
                context: ["selected_input_class": "bluetooth", "action": "kept"]
            )?.properties,
            ["selected_input_class": "bluetooth", "action": "kept"]
        )
        assertEqual(
            AnalyticsEventForwardingPolicy.forwardedEvent(
                engine: "parakeet",
                event: "pinned_microphone_silent_input",
                context: ["selected_input_class": "USB Audio CODEC", "action": "unplug"]
            )?.properties,
            ["selected_input_class": "unknown", "action": "unknown"]
        )
    }

    runSuite("Only the pinned-mic lifecycle is forwarded") {
        for (engine, event) in [
            ("parakeet", "recording_interrupted"),
            ("parakeet", "audio_samples_detected"),
            ("parakeet", "transcription_failed"),
            ("meeting", "pinned_microphone_recording_started"),
            ("dictation", "pinned_microphone_restarted"),
        ] {
            assertNil(
                AnalyticsEventForwardingPolicy.forwardedEvent(engine: engine, event: event, context: ["trigger": "stall"]),
                "\(engine).\(event) must not be forwarded"
            )
        }
    }

    runSuite("A Cohere Nano early stop reaches PostHog as a reason, never anything else") {
        for reason in ["repetition", "truncated"] {
            let forwarded = AnalyticsEventForwardingPolicy.forwardedEvent(
                engine: "cohere_nano",
                event: "partial_transcript",
                context: ["reason": reason]
            )
            assertEqual(
                forwarded,
                AnalyticsEventForwardingPolicy.ForwardedEvent(name: "cohere_nano_partial", properties: ["reason": reason])
            )
            guard let forwarded, let policy = AnalyticsEventPolicy.policy(forEvent: forwarded.name) else {
                assertTrue(false, "cohere_nano_partial must be a registered PostHog event")
                continue
            }
            assertEqual(
                AnalyticsPayloadSanitizer.sanitizeProperties(forwarded.properties, allowedKeys: policy.allowedProperties),
                forwarded.properties,
                "the reason survives the sanitizer unchanged (\(reason))"
            )
        }

        let leaky = AnalyticsEventForwardingPolicy.forwardedEvent(
            engine: "cohere_nano",
            event: "partial_transcript",
            context: [
                "reason": "repetition",
                "language": "fr",
                "text": "Bonjour Camille, on se voit demain",
                "path": "/Users/example/Meetings/standup.md",
                "duration_ms": "4200",
            ]
        )
        assertEqual(leaky?.properties, ["reason": "repetition"], "only the reason key leaves the Mac")
    }

    runSuite("A Cohere early-stop reason outside the known set is sent as unknown, not verbatim") {
        for (engine, expectedEvent) in [
            ("cohere_nano", "cohere_nano_partial"),
            ("cohere_transcribe_2b", "cohere_transcribe_2b_partial"),
        ] {
            for context in [
                ["reason": "Bonjour Camille"],
                ["reason": "REPETITION"],
                ["reason": ""],
                [:],
            ] as [[String: String]] {
                assertEqual(
                    AnalyticsEventForwardingPolicy.forwardedEvent(engine: engine, event: "partial_transcript", context: context),
                    AnalyticsEventForwardingPolicy.ForwardedEvent(name: expectedEvent, properties: ["reason": "unknown"]),
                    "\(engine) reason \(context["reason"] ?? "(missing)") becomes unknown"
                )
            }
        }
    }

    runSuite("Only Cohere early stops are forwarded for Cohere engines") {
        for (engine, event) in [
            ("cohere_nano", "transcription_failed"),
            ("cohere_nano", "model_load_failed"),
            ("cohere_transcribe_2b", "transcription_failed"),
            ("cohere_transcribe_2b", "model_load_failed"),
            ("whisper", "partial_transcript"),
            ("parakeet", "partial_transcript"),
            ("dictation", "partial_transcript"),
        ] {
            assertNil(
                AnalyticsEventForwardingPolicy.forwardedEvent(engine: engine, event: event, context: ["reason": "repetition"]),
                "\(engine).\(event) must not be forwarded"
            )
        }
    }

    runSuite("EventReporter forwards a Nano early-stop warning as cohere_nano_partial") {
        let plan = ObservabilityEventCapturePlan.make(
            level: .warning,
            engine: TranscriptionModelChoice.cohereNano.engineName,
            event: "partial_transcript",
            message: "stopped early",
            context: ["reason": "truncated"],
            engineState: ["selected_input_class": "built_in"],
            infoDictionary: nil,
            timestamp: "2026-05-26T12:00:00.000Z",
            appVersion: "1.2.3",
            osVersion: "Version 26.0"
        )
        assertEqual(
            plan.forwarded,
            AnalyticsEventForwardingPolicy.ForwardedEvent(name: "cohere_nano_partial", properties: ["reason": "truncated"]),
            "engine state never rides along on the forwarded event"
        )
    }

    runSuite("EventReporter forwards a Cohere 2B early-stop warning as cohere_transcribe_2b_partial") {
        let plan = ObservabilityEventCapturePlan.make(
            level: .warning,
            engine: TranscriptionModelChoice.cohereTranscribe2B.engineName,
            event: "partial_transcript",
            message: "stopped early",
            context: [
                "reason": "repetition",
                "text": "sensitive transcript text must never leave",
            ],
            engineState: ["selected_input_class": "built_in"],
            infoDictionary: nil,
            timestamp: "2026-05-26T12:00:00.000Z",
            appVersion: "1.2.3",
            osVersion: "Version 26.0"
        )
        assertEqual(
            plan.forwarded,
            AnalyticsEventForwardingPolicy.ForwardedEvent(name: "cohere_transcribe_2b_partial", properties: ["reason": "repetition"]),
            "only the bounded reason leaves the Mac for Cohere Transcribe 2B"
        )
    }

    runSuite("Pinned-mic dictation events are PostHog-only, never Sentry issues") {
        for event in pinnedSourceEvents {
            assertNil(
                SentryEventPolicy.policy(forEngine: "parakeet", event: event),
                "\(event) is a rollout rate, not a failure; keep it out of Sentry"
            )
        }
    }

    runSuite("Meeting analytics events carry the mic backend and pinned health buckets") {
        let meetingEvents = [
            "meeting_capture_health_snapshot",
            "meeting_capture_stopped_under_controller",
            "meeting_recording_cancelled",
            "meeting_recording_start_failed",
            "meeting_recording_started",
            "meeting_recording_stopped",
            "meeting_transcript_failed",
            "meeting_transcript_skipped",
        ]
        let snapshotFields = [
            "mic_backend": "pinned_ioproc",
            "pinned_mic_dropped_callback_bucket": "10_plus",
            "pinned_mic_gap_bucket": "2_3",
            "pinned_mic_padded_bucket": "lt_1s",
            "pinned_mic_restart_bucket": "1",
        ]
        let rawCounts = [
            "pinned_mic_dropped_callback_count": "14",
            "pinned_mic_gap_count": "3",
            "pinned_mic_padded_seconds": "0",
            "pinned_mic_restart_count": "1",
        ]

        for event in meetingEvents {
            guard let policy = AnalyticsEventPolicy.policy(forEvent: event) else {
                assertTrue(false, "\(event) should be registered")
                continue
            }
            // Same set as the comparable mic-health field.
            assertTrue(policy.allowedProperties.contains("mic_recovering"), "\(event) carries mic health")
            let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
                snapshotFields.merging(rawCounts) { current, _ in current },
                allowedKeys: policy.allowedProperties
            )
            assertEqual(sanitized, snapshotFields, "\(event) keeps the backend and buckets and drops raw counts")
        }

        assertEqual(
            AnalyticsPayloadSanitizer.sanitizeProperties(
                ["mic_backend": "Jane's MacBook Pro Microphone"],
                allowedKeys: ["mic_backend"]
            ),
            [:],
            "mic_backend must be a code, not a device label"
        )
        assertEqual(
            AnalyticsPayloadSanitizer.sanitizeProperties(["mic_backend": "av_audio_engine"], allowedKeys: ["mic_backend"]),
            ["mic_backend": "av_audio_engine"]
        )

        let everyAllowed = Set(AnalyticsEventPolicy.allPolicies.flatMap { $0.allowedProperties })
        for key in rawCounts.keys {
            assertFalse(everyAllowed.contains(key), "raw pinned count \(key) must stay local")
        }
    }

    runSuite("EventReporter forwards the caller's context, not the merged engine state") {
        // Engine state carries a pinned backend and input class; the caller's
        // context does not. The forwarded event must not pick them up.
        let plan = ObservabilityEventCapturePlan.make(
            level: .info,
            engine: "parakeet",
            event: "pinned_microphone_recording_started",
            message: "pinned mic started",
            context: ["reason": DictationInputDeviceSelectionReason.defaultIsSafe.rawValue],
            engineState: [
                "backend": "pinned_ioproc",
                "selected_input_class": "built_in",
                "default_input_overridden": "true",
                "start_ms": "180",
            ],
            infoDictionary: nil,
            timestamp: "2026-05-26T12:00:00.000Z",
            appVersion: "1.2.3",
            osVersion: "Version 26.0"
        )
        assertEqual(
            plan.mergedContext["backend"],
            "pinned_ioproc",
            "engine state still enriches the local and Sentry context"
        )
        assertEqual(
            plan.forwarded,
            AnalyticsEventForwardingPolicy.ForwardedEvent(
                name: "dictation_pinned_microphone_recording_started",
                properties: [
                    "mic_backend": "unknown",
                    "selection_reason": "defaultIsSafe",
                    "selected_input_class": "unknown",
                ]
            ),
            "the policy gets the caller's context; mergedContext carries engine state it has no business reading"
        )

        let notForwarded = ObservabilityEventCapturePlan.make(
            level: .error,
            engine: "parakeet",
            event: "recording_interrupted",
            message: "interrupted",
            context: ["trigger": "stall"],
            engineState: nil,
            infoDictionary: nil,
            timestamp: "2026-05-26T12:00:00.000Z",
            appVersion: "1.2.3",
            osVersion: "Version 26.0"
        )
        assertNil(notForwarded.forwarded, "events outside the pinned-mic lifecycle stay off PostHog's forwarding path")
    }
}
