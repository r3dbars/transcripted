import Foundation

func testAnalyticsPayloadSanitizer() {
    runSuite("Unverified capture outcome survives existing reviewed analytics policies") {
        for event in ["meeting_recording_stopped", "meeting_capture_health_snapshot"] {
            let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
                ["capture_outcome": "system_audio_unverified"],
                allowedKeys: AnalyticsEventPolicy.policy(forEvent: event)?.allowedProperties ?? []
            )
            assertEqual(sanitized["capture_outcome"], "system_audio_unverified", "bounded outcome must remain visible for \(event)")
        }
    }
    runSuite("stop_cause survives capture-stop analytics policies") {
        for event in [
            "meeting_capture_stopped_under_controller",
            "meeting_capture_health_snapshot",
            "meeting_recording_stopped",
            "meeting_recording_cancelled",
        ] {
            let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
                ["stop_cause": "mic_write_failed"],
                allowedKeys: AnalyticsEventPolicy.policy(forEvent: event)?.allowedProperties ?? []
            )
            assertEqual(
                sanitized["stop_cause"],
                "mic_write_failed",
                "stop_cause must remain visible for \(event)"
            )
        }
    }
    runSuite("The mic write failure code reaches meeting capture analytics, and only as a code") {
        for event in [
            "meeting_capture_stopped_under_controller",
            "meeting_capture_health_snapshot",
            "meeting_recording_stopped",
            "meeting_recording_start_failed",
        ] {
            let allowed = AnalyticsEventPolicy.policy(forEvent: event)?.allowedProperties ?? []
            let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
                ["mic_write_status": "osstatus_neg36", "mic_write_reopens_bucket": "1"],
                allowedKeys: allowed
            )
            assertEqual(sanitized["mic_write_status"], "osstatus_neg36", "the code must remain visible for \(event)")
            assertEqual(sanitized["mic_write_reopens_bucket"], "1", "reopens must remain visible for \(event)")
            let raw = AnalyticsPayloadSanitizer.sanitizeProperties(
                ["mic_write_status": "The operation couldn't be completed /Users/example/mic.wav"],
                allowedKeys: allowed
            )
            assertNil(raw["mic_write_status"], "raw error text never leaves the device for \(event)")
        }
    }
    runSuite("Meeting measurement scope survives the real analytics policy") {
        for event in ["meeting_recording_started", "meeting_recording_stopped", "meeting_recording_start_failed", "meeting_recording_cancelled", "meeting_capture_health_snapshot", "meeting_capture_stopped_under_controller", "meeting_transcript_failed", "meeting_transcript_skipped"] {
            let scope = MeetingCaptureVolumeDiagnostics.measurementScope
            let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
                scope, allowedKeys: AnalyticsEventPolicy.policy(forEvent: event)?.allowedProperties ?? []
            )
            assertEqual(sanitized, scope, "scope descriptors must reach analytics for \(event)")
        }
    }

    runSuite("Analytics taxonomy drops free text instead of forwarding redacted excerpts") {
        for key in ["failure_kind", "failure_stage", "start_failure_stage", "start_failure_cause", "trigger", "quality_reason", "capture_outcome", "selection_reason", "finalization_reason", "review_mode", "stop_cause"] {
            let safe = AnalyticsPayloadSanitizer.sanitizeProperties([key: "Confidential words /Users/example/private.txt"], allowedKeys: [key])
            assertNil(safe[key], "taxonomy values must be codes")
        }
    }

    let corpus = loadJSONFixture("Tests/Fixtures/ObservabilitySanitizerCorpus.json", as: ObservabilitySanitizerCorpus.self)

    runSuite("AnalyticsPayloadSanitizer keeps only allowlisted coarse properties") {
        let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
            [
                "duration_bucket": "10_29s",
                "source_app_name": "Safari",
                "title": "Customer call",
                "word_count_bucket": "50_149",
            ],
            allowedKeys: ["duration_bucket", "source_app_name", "word_count_bucket"]
        )

        assertEqual(sanitized["duration_bucket"], "10_29s", "coarse duration buckets should remain")
        assertEqual(sanitized["word_count_bucket"], "50_149", "coarse word count buckets should remain")
        assertNil(sanitized["source_app_name"], "sensitive source app properties should be dropped even if a caller asks for them")
        assertNil(sanitized["title"], "non-allowlisted properties should be dropped")
    }

    runSuite("AnalyticsPayloadSanitizer redacts file paths and emails from values") {
        let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
            [
                "diagnostic_value": "Saved to /Users/redbars/Library/Application Support/Transcripted/logs/app.jsonl by person@example.com on Redbarss-MacBook-Pro.local",
            ],
            allowedKeys: ["diagnostic_value"]
        )

        let value = sanitized["diagnostic_value"] ?? ""
        assertFalse(value.contains("/Users/redbars/"), "user paths should be redacted")
        assertFalse(value.contains("Application Support/Transcripted/logs/app.jsonl"), "app support paths should be fully redacted")
        assertFalse(value.contains("person@example.com"), "emails should be redacted")
        assertFalse(value.contains("Redbarss-MacBook-Pro.local"), "local hostnames should be redacted")
        assertTrue(value.contains("[redacted-path]"), "path marker should remain")
        assertTrue(value.contains("[redacted-email]"), "email marker should remain")
        assertTrue(value.contains("[redacted-host]"), "host marker should remain")
    }

    runSuite("AnalyticsPayloadSanitizer redacts synthetic-root macOS paths from values") {
        let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
            [
                "diagnostic_value": "Saved to /System/Volumes/Data/Users/redbars/Library/Application Support/Transcripted/logs/app.jsonl before retry",
            ],
            allowedKeys: ["diagnostic_value"]
        )

        let value = sanitized["diagnostic_value"] ?? ""
        assertFalse(value.contains("/System/Volumes/Data/Users/redbars/"), "synthetic-root home paths should be redacted")
        assertFalse(value.contains("Application Support/Transcripted/logs/app.jsonl"), "synthetic-root app support path should be fully redacted")
        assertTrue(value.contains("[redacted-path]"), "path marker should remain")
    }

    runSuite("AnalyticsPayloadSanitizer drops authorization-like keys even if allowlisted") {
        let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
            [
                "authorization_header": "Bearer abc123",
                "bearer_source": "settings",
                "duration_bucket": "10_29s",
            ],
            allowedKeys: ["authorization_header", "bearer_source", "duration_bucket"]
        )

        assertNil(sanitized["authorization_header"], "authorization headers should never become analytics properties")
        assertNil(sanitized["bearer_source"], "bearer-like properties should never become analytics properties")
        assertEqual(sanitized["duration_bucket"], "10_29s", "unrelated coarse properties should remain")
    }

    runSuite("AnalyticsPayloadSanitizer scrubs support-facing diagnostic context") {
        let sanitized = AnalyticsPayloadSanitizer.sanitizeDiagnosticContextForDisplay([
            "audio_device": "Private AirPods",
            "duration_bucket": "10_29s",
            "error": "Failed on /Users/redbars/private.md for person@example.com",
            "input_device_class": "bluetooth",
            "title": "Private customer call",
            "trigger": "hotkey",
            "url": "https://example.com/private",
        ])

        assertEqual(sanitized["duration_bucket"], "10_29s", "coarse duration buckets should remain")
        assertEqual(sanitized["input_device_class"], "bluetooth", "coarse device class should remain")
        assertEqual(sanitized["trigger"], "hotkey", "stable trigger enums should remain")
        assertNil(sanitized["audio_device"], "raw device names should not enter support-facing diagnostics")
        assertNil(sanitized["error"], "free-form errors should not enter support-facing diagnostics")
        assertNil(sanitized["title"], "meeting titles should not enter support-facing diagnostics")
        assertNil(sanitized["url"], "raw URLs should not enter support-facing diagnostics")
    }

    runSuite("AnalyticsPayloadSanitizer redacts raw URLs and common secret values") {
        let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
            [
                "diagnostic_value": "Upload failed at https://example.com/path?token=abc123 with github_pat_abcdefghijklmnopqrstuvwxyz_1234567890 AKIAIOSFODNN7EXAMPLE AIzaSyA-BCDEFGHIJKLMNOPQRSTUVWXYZ123456 and api_key=secret-value password=hunter2 client_secret:supersecret credential=temp-pass",
            ],
            allowedKeys: ["diagnostic_value"]
        )

        let value = sanitized["diagnostic_value"] ?? ""
        assertFalse(value.contains("https://example.com/path?token=abc123"), "raw URLs should be redacted")
        assertFalse(value.contains("github_pat_abcdefghijklmnopqrstuvwxyz_1234567890"), "GitHub fine-grained tokens should be redacted")
        assertFalse(value.contains("AKIAIOSFODNN7EXAMPLE"), "AWS access key IDs should be redacted")
        assertFalse(value.contains("AIzaSyA-BCDEFGHIJKLMNOPQRSTUVWXYZ123456"), "Google API keys should be redacted")
        assertFalse(value.contains("api_key=secret-value"), "inline secret assignments should be redacted")
        assertFalse(value.contains("hunter2"), "password assignment values should be redacted")
        assertFalse(value.contains("supersecret"), "client secret assignment values should be redacted")
        assertFalse(value.contains("temp-pass"), "credential assignment values should be redacted")
        assertTrue(value.contains("[redacted-url]"), "URL marker should remain")
        assertTrue(value.contains("[redacted-secret]"), "secret marker should remain")
    }

    runSuite("AnalyticsPayloadSanitizer redacts bearer headers and sk-style keys") {
        let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
            [
                "diagnostic_value": "Request used Bearer abc123 and sk-proj-secret-value while retrying",
            ],
            allowedKeys: ["diagnostic_value"]
        )

        let value = sanitized["diagnostic_value"] ?? ""
        assertFalse(value.contains("Bearer abc123"), "bearer headers should be redacted")
        assertFalse(value.contains("sk-proj-secret-value"), "sk-style API keys should be redacted")
        assertTrue(value.contains("Bearer ****"), "bearer marker should remain")
        assertTrue(value.contains("sk-****"), "sk-style marker should remain")
    }

    runSuite("AnalyticsPayloadSanitizer redacts case-insensitive bearer variants with tabs and multi-space") {
        for raw in ["bearer\ttokenabc", "BEARER   abc.def_ghi", "Bearer\t token-123", "beArEr  mixed_case_token"] {
            let sanitized = AnalyticsPayloadSanitizer.sanitizeText(raw)
            assertFalse(sanitized.lowercased().contains("tokenabc"), "case-insensitive bearer should still redact token part in '\(raw)'")
            assertFalse(sanitized.contains("abc.def_ghi"), "bearer with whitespace variants should redact token in '\(raw)'")
            assertFalse(sanitized.contains("mixed_case_token"), "mixed-case bearer should redact in '\(raw)'")
        }
    }

    runSuite("AnalyticsPayloadSanitizer redacts basic auth headers and authorization assignments") {
        let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
            [
                "diagnostic_value": "Authorization: Basic dXNlcjpwYXNz Basic ZGVtbzpwYXNz",
            ],
            allowedKeys: ["diagnostic_value"]
        )

        let value = sanitized["diagnostic_value"] ?? ""
        assertFalse(value.contains("dXNlcjpwYXNz"), "basic auth payloads should be redacted")
        assertFalse(value.contains("ZGVtbzpwYXNz"), "standalone basic auth values should be redacted")
        assertTrue(value.contains("Authorization=[redacted-secret]"), "authorization assignments should collapse to a redacted marker")
        assertTrue(value.contains("Basic ****"), "standalone basic auth marker should remain")
    }

    runSuite("AnalyticsPayloadSanitizer redacts PEM private key material") {
        let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
            [
                "diagnostic_value": """
                Failure included:
                -----BEGIN RSA PRIVATE KEY-----
                MIIEpAIBAAKCAQEAz7i9W5tQ3k3FdemoKeyMaterial
                -----END RSA PRIVATE KEY-----
                """,
            ],
            allowedKeys: ["diagnostic_value"]
        )

        let value = sanitized["diagnostic_value"] ?? ""
        assertFalse(value.contains("BEGIN RSA PRIVATE KEY"), "private key header should be redacted")
        assertFalse(value.contains("MIIEpAIBAAKCAQEA"), "private key body should be redacted")
        assertFalse(value.contains("END RSA PRIVATE KEY"), "private key footer should be redacted")
        assertTrue(value.contains("[redacted-secret]"), "private key content should collapse to a secret marker")
    }

    runSuite("AnalyticsPayloadSanitizer.redact scrubs without the analytics length cap") {
        // Build a multi-line log blob longer than maxValueLength (80 chars) so
        // the feedback path can verify redaction happens but length is preserved.
        let rawLines = [
            "2026-04-15 User signed in from /Users/redbars/Documents/session.log",
            "Request used Bearer abc123.def456_ghi to contact https://api.example.com/v1/resource",
            "Error reported to person@example.com — see api_key=supersecret for correlation",
            "Final handoff: github_pat_abcdefghijklmnopqrstuvwxyz_1234567890 recorded",
        ]
        let raw = rawLines.joined(separator: "\n")
        let redacted = AnalyticsPayloadSanitizer.redact(raw)

        assertTrue(redacted.count > 80, "redact must not truncate; expected output longer than analytics cap, got \(redacted.count) chars")
        assertTrue(redacted.contains("\n"), "redact must preserve newlines so multi-line log blobs stay readable")
        assertFalse(redacted.contains("/Users/redbars/"), "redact must scrub user paths in multi-line input")
        assertFalse(redacted.contains("person@example.com"), "redact must scrub emails")
        assertFalse(redacted.contains("Bearer abc123.def456_ghi"), "redact must scrub bearer headers")
        assertFalse(redacted.contains("api_key=supersecret"), "redact must scrub inline secret assignments")
        assertFalse(redacted.contains("github_pat_abcdefghijklmnopqrstuvwxyz_1234567890"), "redact must scrub GitHub PAT")
        assertFalse(redacted.contains("https://api.example.com/v1/resource"), "redact must scrub URLs")
    }

    runSuite("AnalyticsPayloadSanitizer.sanitizeText still truncates single-value input") {
        let long = String(repeating: "a", count: 200)
        let sanitized = AnalyticsPayloadSanitizer.sanitizeText(long)
        assertTrue(sanitized.count <= 83, "sanitizeText should still enforce the 80-char cap + \"...\" marker; got \(sanitized.count)")
        assertTrue(sanitized.hasSuffix("..."), "sanitizeText should append the truncation marker")
    }

    runSuite("AnalyticsPayloadSanitizer matches the shared regression corpus") {
        for testCase in corpus.cases {
            let sanitized = AnalyticsPayloadSanitizer.redact(testCase.input)
            for forbidden in testCase.mustNotContain {
                assertFalse(
                    sanitized.contains(forbidden),
                    "shared case \(testCase.id) should redact \(forbidden)"
                )
            }
            for required in testCase.mustContain {
                assertTrue(
                    sanitized.contains(required),
                    "shared case \(testCase.id) should keep marker \(required)"
                )
            }
        }
    }
}
