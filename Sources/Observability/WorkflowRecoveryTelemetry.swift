import Foundation

enum WorkflowRecoveryTelemetry {
    static func attempted(
        workflowKind: String,
        failureKind: String,
        retrySource: String,
        attempt: Int = 1,
        surface: String,
        artifactRetained: Bool?
    ) {
        AnalyticsReporter.track(
            "workflow_recovery_attempted",
            properties: baseProperties(
                workflowKind: workflowKind,
                failureKind: failureKind,
                retrySource: retrySource,
                attempt: attempt,
                surface: surface,
                artifactRetained: artifactRetained
            )
        )
    }

    static func finished(
        workflowKind: String,
        failureKind: String,
        retrySource: String,
        attempt: Int = 1,
        result: String,
        elapsedSeconds: TimeInterval? = nil,
        surface: String,
        artifactRetained: Bool?,
        retryOutcomeKind: String? = nil
    ) {
        var properties = baseProperties(
            workflowKind: workflowKind,
            failureKind: failureKind,
            retrySource: retrySource,
            attempt: attempt,
            surface: surface,
            artifactRetained: artifactRetained
        )
        properties["result"] = result
        // `failure_kind` names the failure being recovered from; this names
        // what the recovery attempt itself ended as, so a failed retry says why.
        if let retryOutcomeKind {
            properties["retry_outcome_kind"] = retryOutcomeKind
        }
        if let elapsedSeconds {
            properties["elapsed_bucket"] = AnalyticsReporter.durationBucket(seconds: elapsedSeconds)
        }

        AnalyticsReporter.track("workflow_recovery_finished", properties: properties)

        if result == "failed" {
            AnalyticsReporter.track("workflow_recovery_failed", properties: properties)
        }
    }

    static func baseProperties(
        workflowKind: String,
        failureKind: String,
        retrySource: String,
        attempt: Int,
        surface: String,
        artifactRetained: Bool?
    ) -> [String: String] {
        var properties = [
            "workflow_kind": workflowKind,
            "failure_kind": failureKind,
            "retry_source": retrySource,
            "recovery_attempt_bucket": AnalyticsReporter.countBucket(attempt),
            "surface": surface,
        ]
        // Unknown evidence must not count as either a retained or a lost recording.
        if let artifactRetained {
            properties["artifact_retained"] = artifactRetained ? "true" : "false"
        }
        return properties
    }
}
