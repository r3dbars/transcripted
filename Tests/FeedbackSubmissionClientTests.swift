import Foundation

@MainActor
func testFeedbackSubmissionClient() async {
    runSuite("Feedback sends only the reviewed content to the fixed support endpoint") {
        var draft = feedbackTestDraft()
        draft.message = " \nThe button was difficult to find. \n"
        draft.replyEmail = " person@example.com "
        do {
            let first = try FeedbackSubmissionClient.request(for: draft)
            let second = try FeedbackSubmissionClient.request(for: draft)
            assertEqual(first.url?.absoluteString, "https://transcripted.app/api/feedback", "the destination is fixed")
            assertEqual(first.httpMethod, "POST", "feedback uses an explicit submission")
            assertEqual(first.value(forHTTPHeaderField: "Content-Type"), "application/json", "request format is explicit")
            assertEqual(first.value(forHTTPHeaderField: "Idempotency-Key"), draft.id.uuidString, "retry key belongs to this reviewed draft")
            assertEqual(first.value(forHTTPHeaderField: "Idempotency-Key"), second.value(forHTTPHeaderField: "Idempotency-Key"), "unchanged retries retain the same key")
            let body = try JSONSerialization.jsonObject(with: first.httpBody ?? Data()) as? [String: Any]
            let retryBody = try JSONSerialization.jsonObject(with: second.httpBody ?? Data()) as? NSDictionary
            assertEqual(body.map { $0 as NSDictionary }, retryBody, "unchanged retries contain the same reviewed payload")
            assertNil(body?["diagnostics"], "opting out omits diagnostics completely")
            assertEqual(body?["message"] as? String, "The button was difficult to find.", "message is normalized before encoding")
            assertEqual(body?["replyEmail"] as? String, "person@example.com", "optional reply address is normalized")
            assertEqual((body?["attachments"] as? [[String: Any]])?.count, 0, "unselected images are never included")
            assertNil(body?["recipient"], "the client cannot choose a mail recipient")

            let selected = feedbackTestJPEG()
            draft.attachments = [selected]
            draft.diagnostics = FeedbackDiagnostics(osVersion: "macOS synthetic", buildRevision: "abc123")
            let withAttachment = try FeedbackSubmissionClient.request(for: draft)
            let selectedBody = try JSONSerialization.jsonObject(with: withAttachment.httpBody ?? Data()) as? [String: Any]
            let images = selectedBody?["attachments"] as? [[String: Any]]
            assertEqual(images?.count, 1, "only the selected screenshot is attached")
            assertEqual(images?.first?["data"] as? String, selected.data.base64EncodedString(), "the reviewed screenshot bytes are sent")
            let diagnostics = selectedBody?["diagnostics"] as? [String: Any]
            assertEqual(Set(diagnostics?.keys.map { $0 } ?? []), Set(["osVersion", "buildRevision"]), "diagnostics contain only the reviewed schema")
        } catch { assertTrue(false, "valid reviewed content should produce a request") }
    }

    runSuite("Optional feedback logs accept only three bounded categorical entries") {
        let valid = FeedbackLogEntry(kind: "capture_timeout", stage: "recording", version: "1.1.73")
        assertTrue(valid.isValid, "safe categories can be included after explicit review")
        var draft = feedbackTestDraft()
        draft.diagnostics = FeedbackDiagnostics(osVersion: "macOS synthetic", buildRevision: "abc123", logs: [valid, valid, valid])
        do {
            let request = try FeedbackSubmissionClient.request(for: draft)
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            let diagnostics = body?["diagnostics"] as? [String: Any]
            let logs = diagnostics?["logs"] as? [[String: Any]]
            assertEqual(logs?.count, 3, "the reviewed entries are encoded")
            assertEqual(Set(logs?.first?.keys.map { $0 } ?? []), Set(["kind", "stage", "version"]), "log entries cannot carry raw lines, timestamps, identifiers, or paths")
            assertEqual(logs?.first?["kind"] as? String, valid.kind, "wire categories match the reviewed values")
            assertTrue(draft.copyText.contains(valid.preview), "the complete copy fallback includes the same chosen categories")
        } catch { assertTrue(false, "valid categorical logs should encode") }
        draft.diagnostics = FeedbackDiagnostics(osVersion: "macOS synthetic", buildRevision: "abc123", logs: [valid, valid, valid, valid])
        feedbackExpectError(.invalidReport) { try draft.validate() }
        for unsafe in ["", "two words", "timeout\n", "timeout\r", "/Users/private", "person@example.com", "https://example.com", "päätös", String(repeating: "x", count: 81)] {
            for entry in [FeedbackLogEntry(kind: unsafe, stage: valid.stage, version: valid.version),
                          FeedbackLogEntry(kind: valid.kind, stage: unsafe, version: valid.version),
                          FeedbackLogEntry(kind: valid.kind, stage: valid.stage, version: unsafe)] {
                assertFalse(entry.isValid, "every log field rejects unsafe values")
                draft.diagnostics = FeedbackDiagnostics(osVersion: "macOS synthetic", buildRevision: "abc123", logs: [entry])
                feedbackExpectError(.invalidReport) { try draft.validate() }
            }
        }
    }
}

private func feedbackTestDraft() -> FeedbackDraft {
    FeedbackDraft(message: "The button was difficult to find.", replyEmail: "", appVersion: "1.1.73", diagnostics: nil)
}

private func feedbackTestJPEG() -> FeedbackAttachment {
    let id = UUID()
    return FeedbackAttachment(id: id, data: Data([255, 216, 255, 0, 255, 217]), mimeType: "image/jpeg", filename: "screenshot-\(id.uuidString).jpg")
}

private func feedbackExpectError(_ expected: FeedbackSubmissionError, operation: () throws -> Void) {
    do {
        try operation()
        assertTrue(false, "expected the report to be rejected with \(expected)")
    } catch { assertEqual(error as? FeedbackSubmissionError, expected, "rejected feedback gives the expected validation result") }
}
