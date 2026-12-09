import Foundation

enum AnalyticsPayloadSanitizer {
    private static let maxValueLength = 80
    // Analytics drops exactly the shared base fragments; see
    // `PayloadSanitizationCore.baseSensitiveKeyFragments`.
    private static let sensitiveKeyFragments = PayloadSanitizationCore.baseSensitiveKeyFragments
    private static let uuidValuedKeys: Set<String> = ["session_id", "correlation_id", "install_uuid", "save_id"]
    private static let categoryValuedKeys: Set<String> = [
        "failure_kind", "failure_stage", "start_failure_stage", "start_failure_cause", "selection_reason", "trigger",
        "quality_reason", "capture_outcome", "finalization_reason", "review_mode", "mic_backend",
        "stop_cause", "mic_write_status",
        "hold_key", "toggle_key", "key_behavior", "retry_outcome_kind",
        "call_app_kind", "reader_outcome", "scan_issue", "ax_trusted", "hints_enabled",
    ]

    static func sanitizeProperties(
        _ properties: [String: String],
        allowedKeys: Set<String>,
        allowedFailureKind: String? = nil
    ) -> [String: String] {
        var sanitized: [String: String] = [:]

        for (key, value) in properties {
            guard allowedKeys.contains(key) else { continue }
            guard !shouldDrop(key: key) else { continue }
            guard WorkCircuitDiagnostics.allows(key: key, value: value) else { continue }
            guard SpeakerAccuracyAnalyticsValues.allows(key: key, value: value) else { continue }
            if key == "failure_kind", let allowedFailureKind, value != allowedFailureKind { continue }
            if uuidValuedKeys.contains(key), PayloadSanitizationCore.uuid(value) == nil { continue }
            if categoryValuedKeys.contains(key), PayloadSanitizationCore.category(value) == nil { continue }

            let cleaned = sanitizeText(value)
            guard !cleaned.isEmpty else { continue }
            sanitized[key] = cleaned
        }

        return sanitized
    }

    static func sanitizeDiagnosticContextForDisplay(_ context: [String: String]) -> [String: String] {
        var sanitized: [String: String] = [:]

        for (key, value) in context {
            guard !shouldDrop(key: key) else { continue }
            guard WorkCircuitDiagnostics.allows(key: key, value: value) else { continue }

            let cleaned = sanitizeText(value)
            guard !cleaned.isEmpty else { continue }
            sanitized[key] = cleaned
        }

        return sanitized
    }

    static func sanitizeText(_ text: String) -> String {
        PayloadSanitizationCore.redactAndCap(text, maxValueLength: maxValueLength)
    }

    /// Apply regex-based redaction without the analytics length cap.
    /// Use this for feedback / diagnostic contexts where multi-line log
    /// blobs must be scrubbed but not truncated. `sanitizeText` calls
    /// this and then applies the `maxValueLength` cap.
    static func redact(_ text: String) -> String {
        ObservabilityTextRedactor.redact(text)
    }

    private static func shouldDrop(key: String) -> Bool {
        PayloadSanitizationCore.shouldDrop(key: key, sensitiveFragments: sensitiveKeyFragments)
    }
}
