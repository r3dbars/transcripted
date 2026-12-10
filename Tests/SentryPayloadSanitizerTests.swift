import Foundation

func testSentryPayloadSanitizer() {
    let corpus = loadJSONFixture("Tests/Fixtures/ObservabilitySanitizerCorpus.json", as: ObservabilitySanitizerCorpus.self)

    runSuite("SentryPayloadSanitizer.sanitizeText redacts paths and secrets") {
        let input = "Saved to /Users/redbars/Private/notes.md with token sk-ant-secret and header Bearer abc123"
        let sanitized = SentryPayloadSanitizer.sanitizeText(input)

        assertFalse(sanitized.contains("/Users/redbars/"), "username should be redacted")
        assertFalse(sanitized.contains("sk-ant-secret"), "API keys should be redacted")
        assertFalse(sanitized.contains("Bearer abc123"), "bearer tokens should be redacted")
        assertTrue(sanitized.contains("[redacted-path]"), "sanitized path marker should remain")
        assertTrue(sanitized.contains("sk-****"), "sanitized API key marker should remain")
        assertTrue(sanitized.contains("Bearer ****"), "sanitized bearer marker should remain")
    }

    runSuite("SentryPayloadSanitizer.sanitizeContext drops obviously sensitive keys") {
        let sanitized = SentryPayloadSanitizer.sanitizeContext([
            "client_secret": "plain-secret",
            "context": "Customer transcript line that should stay local",
            "dsn": "https://example@sentry.invalid/1",
            "duration_ms": "123",
            "meeting_state": "transcribing",
            "meeting_name": "Weekly roadmap call",
            "name": "Customer name",
            "password": "hunter2",
            "title": "Private customer call",
            "transcript_url": "/Users/redbars/Library/Application Support/Draft/meetings/demo.md",
            "error": "meeting title leaked",
            "source_app_bundle_id": "com.apple.Safari",
        ])

        assertEqual(sanitized["duration_ms"], "123", "coarse numeric values should remain")
        assertEqual(sanitized["meeting_state"], "transcribing", "non-sensitive state should remain")
        assertNil(sanitized["client_secret"], "client secrets should be dropped")
        assertNil(sanitized["context"], "free-form context strings should be dropped")
        assertNil(sanitized["dsn"], "DSNs should be dropped")
        assertNil(sanitized["meeting_name"], "meeting names should be dropped")
        assertNil(sanitized["name"], "generic names should be dropped")
        assertNil(sanitized["password"], "password fields should be dropped")
        assertNil(sanitized["title"], "title should be dropped")
        assertNil(sanitized["transcript_url"], "transcript path should be dropped")
        assertNil(sanitized["error"], "free-form error payloads should be dropped")
        assertNil(sanitized["source_app_bundle_id"], "source app bundle IDs should be dropped")
    }

    runSuite("SentryPayloadSanitizer matches the shared regression corpus") {
        for testCase in corpus.cases {
            let sanitized = SentryPayloadSanitizer.sanitizeText(testCase.input)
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
