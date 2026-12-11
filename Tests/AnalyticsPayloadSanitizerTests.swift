import Foundation

func testAnalyticsPayloadSanitizer() {
    runSuite("Analytics taxonomy drops free text instead of forwarding redacted excerpts") {
        for key in ["failure_kind", "failure_stage", "trigger", "capture_outcome", "stop_cause"] {
            let safe = AnalyticsPayloadSanitizer.sanitizeProperties([key: "Confidential words /Users/example/private.txt"], allowedKeys: [key])
            assertNil(safe[key], "taxonomy values must be codes")
        }
    }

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
            ["diagnostic_value": "Saved to /Users/alex/Library/Application Support/Transcripted/logs/app.jsonl by person@example.com on Alexs-MacBook-Pro.local"],
            allowedKeys: ["diagnostic_value"]
        )

        let value = sanitized["diagnostic_value"] ?? ""
        assertFalse(value.contains("/Users/alex/"), "user paths should be redacted")
        assertFalse(value.contains("person@example.com"), "emails should be redacted")
        assertFalse(value.contains("Alexs-MacBook-Pro.local"), "local hostnames should be redacted")
        assertTrue(value.contains("[redacted-path]"), "path marker should remain")
        assertTrue(value.contains("[redacted-email]"), "email marker should remain")
        assertTrue(value.contains("[redacted-host]"), "host marker should remain")
    }

    runSuite("AnalyticsPayloadSanitizer redacts raw URLs and common secret values") {
        let sanitized = AnalyticsPayloadSanitizer.sanitizeProperties(
            ["diagnostic_value": "Upload failed at https://example.com/path?token=abc123 with github_pat_abcdefghijklmnopqrstuvwxyz_1234567890 and api_key=secret-value password=hunter2"],
            allowedKeys: ["diagnostic_value"]
        )

        let value = sanitized["diagnostic_value"] ?? ""
        assertFalse(value.contains("https://example.com/path?token=abc123"), "raw URLs should be redacted")
        assertFalse(value.contains("github_pat_abcdefghijklmnopqrstuvwxyz_1234567890"), "GitHub tokens should be redacted")
        assertFalse(value.contains("api_key=secret-value"), "inline secret assignments should be redacted")
        assertFalse(value.contains("hunter2"), "password assignment values should be redacted")
        assertTrue(value.contains("[redacted-url]"), "URL marker should remain")
        assertTrue(value.contains("[redacted-secret]"), "secret marker should remain")
    }

    runSuite("AnalyticsPayloadSanitizer matches the shared regression corpus") {
        let corpus = loadJSONFixture("Tests/Fixtures/ObservabilitySanitizerCorpus.json", as: ObservabilitySanitizerCorpus.self)
        for testCase in corpus.cases {
            let sanitized = AnalyticsPayloadSanitizer.redact(testCase.input)
            for forbidden in testCase.mustNotContain {
                assertFalse(sanitized.contains(forbidden), "shared case \(testCase.id) should redact \(forbidden)")
            }
            for required in testCase.mustContain {
                assertTrue(sanitized.contains(required), "shared case \(testCase.id) should keep marker \(required)")
            }
        }
    }
}
