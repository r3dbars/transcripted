import Foundation

/// Identity and privacy fields `CrashReporter` sets on Sentry `Options` before
/// `SentrySDK.start`. `Sentry.Options` conforms in `CrashReporter.swift` so
/// tests apply this to a fake.
protocol SentrySDKOptionsSettable: SentryPrivacyOptionsSettable {
    var environment: String { get set }
    var releaseName: String? { get set }
    var dist: String? { get set }
}

enum SentrySDKOptionsBuilder {
    /// Release, dist, and environment use the same `SentryRuntimeConfiguration`
    /// values the release-packaging scripts register, so Release Health
    /// sessions group with crash events per shipped build. All automatic SDK
    /// reporting switches—including `enableAutoSessionTracking`—stay off via
    /// `CrashReporterPrivacyOptions`; `SentrySessionRotator` is the single
    /// off-main owner of session start/end calls.
    static func apply(
        to options: inout some SentrySDKOptionsSettable,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) {
        options.environment = SentryRuntimeConfiguration.environment(
            environment: environment,
            infoDictionary: infoDictionary
        )
        options.releaseName = SentryRuntimeConfiguration.releaseName(
            environment: environment,
            infoDictionary: infoDictionary
        )
        options.dist = SentryRuntimeConfiguration.dist(
            environment: environment,
            infoDictionary: infoDictionary
        )
        CrashReporterPrivacyOptions.apply(to: &options)
    }
}
