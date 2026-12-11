// Calls AnalyticsEventPolicy and AnalyticsPayloadSanitizer directly: the allowlist must never
// admit a sensitive property name, and private fields must be dropped from meeting outcomes.

import Foundation

func testAnalyticsEventPolicy() {
    runSuite("AnalyticsEventPolicy taxonomy blocks sensitive property names") {
        let forbiddenFragments = Array(
            Set(PayloadSanitizationCore.baseSensitiveKeyFragments).union([
                "audio_path",
                "audio_ref",
                "device_id",
                "distinct_id",
                "filename",
                "identity",
                "invitee",
                "meeting_title",
                "person_id",
                "raw_url",
                "referrer",
                "user_id",
            ])
        ).sorted()
        let properties = allAllowedAnalyticsPropertyNames()

        for property in properties {
            let normalized = property.lowercased()
            for fragment in forbiddenFragments {
                assertFalse(
                    normalized.contains(fragment),
                    "\(property) should not include forbidden analytics fragment \(fragment)"
                )
            }
        }
    }

    runSuite("AnalyticsEventPolicy and SentryEventPolicy keys survive their sanitizers") {
        let analyticsKeys = Set(allAllowedAnalyticsPropertyNames())
            .union(PayloadSanitizationCore.commonTelemetryKeys)
            .sorted()
        for key in analyticsKeys {
            let sampleValue = validTelemetrySampleValue(for: key)
            let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
                [key: sampleValue],
                allowedKeys: [key]
            )
            assertEqual(
                sanitized[key],
                sampleValue,
                "analytics key '\(key)' must survive AnalyticsPayloadSanitizer without being silently dropped"
            )
        }

        let sentryTagKeys = SentryEventPolicy.allowedDiagnosticTagKeys
            .union(PayloadSanitizationCore.commonTelemetryKeys)
            .sorted()
        for key in sentryTagKeys {
            let sampleValue = validTelemetrySampleValue(for: key)
            let sanitized = SentryPayloadSanitizer.sanitizeTags([key: sampleValue])
            assertEqual(
                sanitized[key],
                sampleValue,
                "Sentry tag key '\(key)' must survive SentryPayloadSanitizer without being silently dropped"
            )
        }

        let crashRuntimeInputs: [String: String] = [
            "build_channel": "release",
            "build_revision": "abc1234",
            "last_event": "dictation_started",
            OpenScreenDiagnostics.key: OpenScreenDiagnostics.menuBar,
        ]
        let sanitizedRuntime = SentryPayloadSanitizer.sanitizeCrashRuntimeTags(crashRuntimeInputs)
        for (key, value) in crashRuntimeInputs {
            assertEqual(
                sanitizedRuntime[key],
                value,
                "crash runtime tag '\(key)' must survive SentryPayloadSanitizer.sanitizeCrashRuntimeTags"
            )
        }
    }

    runSuite("AnalyticsEventPolicy meeting outcomes drop adversarial private fields") {
        let privateFields = [
            "audio_device": "Jane's AirPods Pro",
            "audio_path": "/Users/jane/Private/customer.wav",
            "email": "person@example.com",
            "file_path": "/Users/jane/Private/customer.md",
            "meeting_title": "Customer Roadmap",
            "raw_url": "https://meet.example.com/private-room",
            "speaker_name": "Alice Customer",
            "token": "sk-private",
            "transcript_text": "private transcript words",
        ]

        let saved = AnalyticsPayloadSanitizer.sanitizeProperties(
            privateFields.merging(
                [
                    "duration_bucket": "10_29m",
                    "participant_count_bucket": "2_3",
                    "queue_depth_bucket": "1",
                    "trigger": "hotkey",
                    "word_count_bucket": "300_plus",
                ],
                uniquingKeysWith: { _, new in new }
            ),
            allowedKeys: AnalyticsEventPolicy.policy(forEvent: "meeting_transcript_saved")?.allowedProperties ?? []
        )
        assertEqual(saved["duration_bucket"], "10_29m", "saved meetings should keep duration bucket")
        assertEqual(saved["participant_count_bucket"], "2_3", "saved meetings should keep participant bucket")
        assertEqual(saved["trigger"], "hotkey", "saved meetings should keep trigger")
        assertEqual(saved["word_count_bucket"], "300_plus", "saved meetings should keep word bucket")

        let failed = AnalyticsPayloadSanitizer.sanitizeProperties(
            privateFields.merging(
                [
                    "failure_kind": "transcription_inference_failed",
                    "queue_depth_bucket": "1",
                    "trigger": "hotkey",
                ],
                uniquingKeysWith: { _, new in new }
            ),
            allowedKeys: AnalyticsEventPolicy.policy(forEvent: "meeting_transcript_failed")?.allowedProperties ?? []
        )
        assertEqual(failed["failure_kind"], "transcription_inference_failed", "meeting failures should keep normalized failure kind")
        assertEqual(failed["queue_depth_bucket"], "1", "meeting failures should keep queue bucket")

        let skipped = AnalyticsPayloadSanitizer.sanitizeProperties(
            privateFields.merging(
                [
                    "failure_kind": "no_speech_detected",
                    "queue_depth_bucket": "0",
                    "trigger": "hotkey",
                ],
                uniquingKeysWith: { _, new in new }
            ),
            allowedKeys: AnalyticsEventPolicy.policy(forEvent: "meeting_transcript_skipped")?.allowedProperties ?? []
        )
        assertEqual(skipped["failure_kind"], "no_speech_detected", "skipped meetings should keep normalized reason")

        let importFailed = AnalyticsPayloadSanitizer.sanitizeProperties(
            privateFields.merging(
                [
                    "failure_kind": "unsupported_format",
                    "import_stage": "preparation",
                ],
                uniquingKeysWith: { _, new in new }
            ),
            allowedKeys: AnalyticsEventPolicy.policy(forEvent: "meeting_file_import_failed")?.allowedProperties ?? []
        )
        assertEqual(importFailed["failure_kind"], "unsupported_format", "import failures should keep normalized kind")
        assertEqual(importFailed["import_stage"], "preparation", "import failures should keep coarse stage")

        for sanitized in [saved, failed, skipped, importFailed] {
            for key in privateFields.keys {
                assertNil(sanitized[key], "\(key) should not be emitted for meeting outcome analytics")
            }
        }
    }
}

private func allAllowedAnalyticsPropertyNames() -> [String] {
    Set(AnalyticsEventPolicy.allPolicies.flatMap { $0.allowedProperties }).sorted()
}

private func validTelemetrySampleValue(for key: String) -> String {
    if let allowed = SpeakerAccuracyAnalyticsValues.allowedValues[key]?.sorted().first {
        return allowed
    }
    switch key {
    case "session_id", "correlation_id", "install_uuid", "save_id":
        return "00000000-0000-4000-8000-000000000001"
    case "work_source":
        return WorkCircuitDiagnostics.Source.engineGraph.rawValue
    case "work_step":
        return WorkCircuitDiagnostics.Step.start.rawValue
    case "inflight_bucket":
        return "1"
    case StoppedAudioPersistCause.key:
        return StoppedAudioPersistCause.diskFull.rawValue
    case OpenScreenDiagnostics.key:
        return OpenScreenDiagnostics.menuBar
    default:
        return "ok"
    }
}
