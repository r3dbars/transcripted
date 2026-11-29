import Foundation

/// Crash-free session rates only mean something if Release Health sessions
/// carry the same release and environment as crash events, and only one owner
/// (`SentrySessionRotator`, off main) starts and ends them.
func testSentrySDKOptionsBuilder() {
    runSuite("the options builder groups sessions with crash events and keeps SDK auto session tracking off") {
        let info: [String: Any] = [
            SentryRuntimeConfiguration.environmentInfoKey: "production",
            SentryRuntimeConfiguration.releasePrefixInfoKey: "transcripted",
            "CFBundleShortVersionString": "1.2.3",
            "CFBundleVersion": "456",
        ]

        var options = FakeSentrySDKOptions()
        SentrySDKOptionsBuilder.apply(
            to: &options,
            environment: [:],
            infoDictionary: info
        )
        assertEqual(options.environment, "production", "sessions should use the same environment as crash events")
        assertEqual(options.releaseName, "transcripted@1.2.3", "sessions should use the shipped release name")
        assertEqual(options.dist, "456", "crash events should use CFBundleVersion as dist")
        assertFalse(
            options.enableAutoSessionTracking,
            "SDK auto session tracking must stay off so SentrySessionRotator is the sole off-main session owner"
        )
        assertFalse(options.sendDefaultPii, "default PII stays off")
        assertFalse(options.enableNetworkBreadcrumbs, "network breadcrumbs stay off")
        assertEqual(options.maxBreadcrumbs, UInt(0), "breadcrumbs stay disabled")
        assertFalse(options.attachStacktrace, "non-crash stack traces stay off")
        assertFalse(options.enableCaptureFailedRequests, "HTTP 5xx auto-capture stays off")
    }

    runSuite("environment overrides flow through the options builder while privacy switches stay off") {
        let env: [String: String] = [
            SentryRuntimeConfiguration.environmentEnvironmentKey: "staging",
            SentryRuntimeConfiguration.releaseEnvironmentKey: "transcripted@2.0.0-beta.1",
            SentryRuntimeConfiguration.distEnvironmentKey: "999",
        ]

        var options = FakeSentrySDKOptions()
        SentrySDKOptionsBuilder.apply(
            to: &options,
            environment: env,
            infoDictionary: [:]
        )
        assertEqual(options.environment, "staging", "environment override should reach SDK options")
        assertEqual(options.releaseName, "transcripted@2.0.0-beta.1", "release override should reach SDK options")
        assertEqual(options.dist, "999", "dist override should reach SDK options")
        assertFalse(options.enableAutoSessionTracking, "SDK auto session tracking stays off even with overrides")
    }
}

/// Starts at the SDK's permissive defaults so a missing builder line shows up.
private struct FakeSentrySDKOptions: SentrySDKOptionsSettable {
    var environment = "unset"
    var releaseName: String? = "unset@0"
    var dist: String? = "unset"
    var sendDefaultPii = true
    var enableAutoSessionTracking = true
    var enableNetworkBreadcrumbs = true
    var maxBreadcrumbs: UInt = 100
    var attachStacktrace = true
    var enableCaptureFailedRequests = true
}
