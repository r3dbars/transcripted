// CrashReporterPrivacyOptions.swift
// The Sentry SDK switches that decide what leaves the device on their own.
// Each one is a privacy or noise boundary; CrashReporter applies them to the
// SDK options before SentrySDK.start. Kept free of `import Sentry` so the fast
// tests can check the values against a fake.

import Foundation

/// The six Sentry `Options` properties CrashReporter must keep off.
/// `Sentry.Options` conforms in CrashReporter.swift.
protocol SentryPrivacyOptionsSettable {
    var sendDefaultPii: Bool { get set }
    var enableAutoSessionTracking: Bool { get set }
    var enableNetworkBreadcrumbs: Bool { get set }
    var maxBreadcrumbs: UInt { get set }
    var attachStacktrace: Bool { get set }
    var enableCaptureFailedRequests: Bool { get set }
}

enum CrashReporterPrivacyOptions {
    static func apply(to options: inout some SentryPrivacyOptionsSettable) {
        options.sendDefaultPii = false
        // Keep the SDK's automatic SessionTracker off: SentrySessionRotator is
        // the sole off-main owner of Release Health sessions. Sentry's
        // SessionTracker runs dispatchSync on main in willTerminate, races
        // endCachedSession() against the rotator at launch, double-starts on
        // activation, and keeps sending sessions after Settings opt-out
        // because session envelopes bypass beforeSend. SentryCrashIntegration
        // still closes a crashed session on next launch without auto tracking.
        options.enableAutoSessionTracking = false
        options.enableNetworkBreadcrumbs = false
        options.maxBreadcrumbs = 0
        options.attachStacktrace = false
        // The SDK otherwise files every URLSession 5xx as its own error issue
        // (`HTTPClientError: HTTP Client Error with status code: 503`) with no
        // URL attached. Those are the appcast or analytics endpoints having a
        // bad hour, not app failures, and they bury the real issues.
        options.enableCaptureFailedRequests = false
    }
}
