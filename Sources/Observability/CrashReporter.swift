// CrashReporter.swift
// Privacy-safe Sentry reporting via the official SDK with aggressive scrubbing.
//
// HOW IT WORKS:
//   1. Reads Sentry DSN/config from Info.plist or process environment.
//   2. Uses the official Sentry crash handler for stronger crash capture.
//   3. Scrubs strings, tags, extras, contexts, requests, and breadcrumbs before send.

import AppKit
import Foundation
import Sentry

// `@unchecked Sendable`: the mutable state below is only touched on the main
// thread (session state lives in the queue-confined `SentrySessionRotator`),
// and the instance methods Sentry calls from its own threads
// (`sanitize`, the capture helpers) read no mutable state.
final class CrashReporter: @unchecked Sendable {
    static let shared = CrashReporter()

    static var isAvailable: Bool {
        SentryRuntimeConfiguration.dsn() != nil
    }

    private init() {}

    private var hasStarted = false
    // The observers and timer are only touched on the main thread: launch,
    // Settings, onboarding and termination. Session state and every SDK
    // session call live in `sessionRotator`, on its own serial queue.
    private var sessionLifecycleObservers: [NSObjectProtocol] = []
    private var sessionRotationTimer: Timer?
    private let sessionRotator = SentrySessionRotator(
        sink: SentrySDKSessionSink(),
        isCrashReportingEnabled: { CrashReportingPreferences.isEnabled() }
    )

    static func setup(dsn: String? = SentryRuntimeConfiguration.dsn()) {
        guard let dsn, !shared.hasStarted else { return }

        var options = Options()
        options.dsn = dsn
        // Release, dist and environment match what the release scripts register, so
        // Release Health sessions group with crash events per build. Auto session
        // tracking stays off; `SentrySessionRotator` owns session start/end.
        let environment = ProcessInfo.processInfo.environment
        let infoDictionary = Bundle.main.infoDictionary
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
        options.enableCrashHandler = true
        options.enableUncaughtNSExceptionReporting = true
        options.enableAppHangTracking = SentryRuntimeConfiguration.appHangTrackingEnabled()
        // Only a freeze of 5+ seconds counts, and `beforeSend` drops any hang
        // while a popup was on screen (see AppHangReportPolicy).
        options.appHangTimeoutInterval = AppHangReportPolicy.timeoutSeconds
        options.beforeBreadcrumb = { _ in nil }
        options.beforeCaptureScreenshot = { _ in false }
        options.beforeCaptureViewHierarchy = { _ in false }
        options.beforeSend = { event in
            guard CrashReportingPreferences.isEnabled() else { return nil }
            if Self.isPopupAppHang(event) { return nil }
            return shared.sanitize(event: event)
        }

        if options.enableAppHangTracking {
            if Thread.isMainThread {
                MainActor.assumeIsolated { AppHangPopupObserver.shared.start() }
            } else {
                DispatchQueue.main.async { AppHangPopupObserver.shared.start() }
            }
        }

        SentrySDK.start(options: options)
        SentrySDK.setUser(User(userId: InstallIdentity.id()))

        shared.hasStarted = true

        installUnrecognizedSelectorCapture()
    }

    /// Starts or ends the current Release Health session after the preference
    /// is settled. Fresh installs stay session-free until onboarding completes.
    static func applySessionTrackingPreference() {
        guard shared.hasStarted else { return }

        startSessionLifecycleObservers()
        shared.sessionRotator.applyPreference()
    }

    /// Ends an opted-in session before normal app termination so Release
    /// Health receives a completed session rather than only a later abnormal
    /// session marker.
    static func endSession() {
        shared.sessionRotationTimer?.invalidate()
        shared.sessionRotationTimer = nil
        shared.sessionRotator.endBeforeTermination()
    }

    // MARK: - Session rotation

    /// Sleep ends the session, wake starts a new one, and a day-old session is
    /// restarted (`SentrySessionRotationPolicy`), so a menu bar app left
    /// running for days doesn't count as one session.
    private static func startSessionLifecycleObservers() {
        guard shared.sessionLifecycleObservers.isEmpty else { return }

        let center = NSWorkspace.shared.notificationCenter
        shared.sessionLifecycleObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
                CrashReporter.rotateSession(for: .willSleep)
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                CrashReporter.rotateSession(for: .didWake)
            },
        ]

        let timer = Timer(timeInterval: SentrySessionRotationPolicy.checkInterval, repeats: true) { _ in
            CrashReporter.rotateSession(for: .periodicCheck)
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        shared.sessionRotationTimer = timer
    }

    /// Only enqueues: the SDK's session file write runs on the rotator's queue,
    /// never in the main-thread observer or timer callback.
    private static func rotateSession(for trigger: SentrySessionRotationPolicy.Trigger) {
        shared.sessionRotator.rotate(for: trigger)
    }

    // MARK: - Unrecognized-selector enrichment

    // Sentry's `enableUncaughtNSExceptionReporting` records that an
    // NSInvalidArgumentException occurred but not its `reason`, so AppKit
    // target/action faults arrive as "unrecognized selector sent to NSButton"
    // with no class/selector — undiagnosable on the dashboard. We chain an
    // uncaught-exception handler that lifts the (non-PII) class + selector onto
    // the Sentry scope so they ride on the very crash event, then forward to
    // whatever handler was already installed (Sentry's) so crash reporting is
    // fully preserved — never replaced or disabled.
    private static nonisolated(unsafe) var previousUncaughtHandler: NSUncaughtExceptionHandler?
    private static nonisolated(unsafe) var hasInstalledSelectorCapture = false

    private static func installUnrecognizedSelectorCapture() {
        guard !hasInstalledSelectorCapture else { return }
        hasInstalledSelectorCapture = true
        previousUncaughtHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(transcriptedUnrecognizedSelectorHandler)
    }

    /// Forward to whatever uncaught handler was installed before us (Sentry's),
    /// preserving the existing crash-reporting path.
    static func forwardUncaughtException(_ exception: NSException) {
        previousUncaughtHandler?(exception)
    }

    private static let runtimeContextWriter = RuntimeDiagnosticsContextWriter {
        applyRuntimeDiagnosticsContext($0)
    }

    static func setRuntimeDiagnosticsContext(_ context: [String: String]) {
        runtimeContextWriter.submit(context)
    }

    private static func applyRuntimeDiagnosticsContext(_ context: [String: String]) {
        guard Self.isAvailable, CrashReportingPreferences.isEnabled() else { return }

        let sanitizedContext = SentryPayloadSanitizer.sanitizeContext(context)
        guard !sanitizedContext.isEmpty else { return }
        let sanitizedTags = SentryPayloadSanitizer.sanitizeCrashRuntimeTags(context)

        SentrySDK.configureScope { scope in
            scope.setContext(value: sanitizedContext, key: "runtime")
            if !sanitizedTags.isEmpty {
                scope.setTags(sanitizedTags)
            }
        }
    }

    @discardableResult
    func captureSupportDiagnosticEvent(extra: [String: String]) -> String? {
        // Support-diagnostic extras are built from app state and can pick up
        // free-text values under innocuous-looking keys (e.g. the
        // `latest_reliability_packet` blob, interpolated `route_*`/`runtime_*`/
        // `storage_*` keys that the sensitive-key fragment list does not catch).
        // The off-device contract is positive-allowlist gated like
        // `captureObservabilityEvent`, not just key-drop + redaction, so we
        // filter to the known-safe key set owned by `SupportDiagnosticsBundle`
        // before send. Surviving values still pass through the text redactor
        // inside `captureMessageEvent` as defense-in-depth.
        captureMessageEvent(
            level: .warning,
            title: "support_diagnostic_event",
            message: "Manual support diagnostic event from Transcripted Settings",
            tags: [
                "source": "support_diagnostics",
                "engine": "support",
                "event": "diagnostic_event",
            ],
            extra: SupportDiagnosticsBundle.allowlistedSentryContext(extra),
            fingerprint: ["support", "diagnostic_event"]
        )
    }

    func captureObservabilityEvent(
        level: EventLevel,
        engine: String,
        event: String,
        message: String,
        context: [String: String]
    ) {
        let diagnosticTags = SentryEventPolicy.diagnosticTags(
            forEngine: engine,
            event: event,
            context: context
        )
        let tags = [
            "source": "observability",
            "engine": engine,
            "event": event,
        ].merging(diagnosticTags) { current, _ in current }

        // Extras carry only the allowlist-filtered diagnostic subset. The full
        // merged context can hold free-text values under innocuous keys (engine
        // state snapshots, device names), and the off-device contract is
        // allowlist-gated, not just key-drop + redaction.
        _ = captureMessageEvent(
            level: sentryLevel(for: level),
            title: "\(engine).\(event)",
            message: message,
            tags: tags,
            extra: diagnosticTags,
            fingerprint: [engine, event]
        )
    }

    @discardableResult
    private func captureMessageEvent(
        level: SentryLevel,
        title: String,
        message: String,
        tags: [String: String] = [:],
        extra: [String: String] = [:],
        fingerprint: [String]? = nil
    ) -> String? {
        guard Self.isAvailable, CrashReportingPreferences.isEnabled() else { return nil }

        let sanitizedTitle = SentryPayloadSanitizer.sanitizeText(title)
        let sanitizedMessage = SentryPayloadSanitizer.sanitizeText(message)
        let sanitizedTags = SentryPayloadSanitizer.sanitizeTags(tags)
        let sanitizedExtra = SentryPayloadSanitizer.sanitizeContext(extra)

        let sentryID = SentrySDK.capture(message: "\(sanitizedTitle): \(sanitizedMessage)") { scope in
            scope.clearBreadcrumbs()
            scope.setLevel(level)
            scope.setTags(sanitizedTags)
            scope.setExtras(sanitizedExtra)
            if let fingerprint, !fingerprint.isEmpty {
                scope.setFingerprint(fingerprint)
            }
            scope.setContext(
                value: [
                    "app_name": "Transcripted",
                    "app_version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
                ],
                key: "reporter"
            )
        }

        return sentryID.sentryIdString
    }

    /// Runs on Sentry's thread, possibly while the main thread is stuck, so
    /// it reads only the event and the lock-guarded popup tracker.
    private static func isPopupAppHang(_ event: Event) -> Bool {
        let mechanismType = event.exceptions?.first?.mechanism?.type
        guard AppHangReportPolicy.isAppHang(mechanismType: mechanismType) else { return false }
        return PopupPresenceTracker.shared.isPopupLikely()
    }

    private func sanitize(event: Event) -> Event {
        if let message = event.message {
            let formatted = SentryPayloadSanitizer.sanitizeText(message.formatted)
            let sanitizedMessage = SentryMessage(formatted: formatted)
            sanitizedMessage.message = message.message.map(SentryPayloadSanitizer.sanitizeText)
            event.message = sanitizedMessage
        }

        if let tags = event.tags {
            event.tags = SentryPayloadSanitizer.sanitizeTags(tags)
        }

        if let extra = event.extra {
            event.extra = SentryPayloadSanitizer.sanitizeAnyDictionary(extra)
        }

        if let context = event.context {
            event.context = SentryPayloadSanitizer.sanitizeEventContexts(context)
        }

        if let exceptions = event.exceptions {
            for exception in exceptions {
                if let value = exception.value {
                    exception.value = SentryPayloadSanitizer.sanitizeText(value)
                }
                if let type = exception.type {
                    exception.type = SentryPayloadSanitizer.sanitizeText(type)
                }
                if let module = exception.module {
                    exception.module = SentryPayloadSanitizer.sanitizeText(module)
                }
                sanitize(stacktrace: exception.stacktrace)
            }
        }

        if let threads = event.threads {
            for thread in threads {
                if let name = thread.name {
                    thread.name = SentryPayloadSanitizer.sanitizeText(name)
                }
                sanitize(stacktrace: thread.stacktrace)
            }
        }

        sanitize(stacktrace: event.stacktrace)
        if let debugMeta = event.debugMeta {
            for debugImage in debugMeta {
                debugImage.codeFile = SentryPayloadSanitizer.nativeImageCodeFile(debugImage.codeFile)
            }
        }

        event.request = nil
        // Replace the entire SDK user object; preserve only the app-generated UUID.
        event.user = User(userId: InstallIdentity.id())
        event.breadcrumbs = nil
        event.serverName = nil

        return event
    }

    private func sanitize(stacktrace: SentryStacktrace?) {
        guard let stacktrace else { return }
        stacktrace.registers = [:]

        for frame in stacktrace.frames {
            frame.fileName = nil
            frame.contextLine = nil
            frame.preContext = nil
            frame.postContext = nil
            frame.vars = nil

            if let function = frame.function {
                frame.function = SentryPayloadSanitizer.sanitizeText(function)
            }
            if let module = frame.module {
                frame.module = SentryPayloadSanitizer.sanitizeText(module)
            }
            frame.package = nil
        }
    }

    private func sentryLevel(for level: EventLevel) -> SentryLevel {
        switch level {
        case .error:
            return .error
        case .warning:
            return .warning
        case .info:
            return .info
        }
    }
}

/// Top-level handler — `NSSetUncaughtExceptionHandler` takes a `@convention(c)`
/// function pointer, so this must be a free function with no captured context.
/// It attaches the parsed class + selector (kept as crash tags, like sanitized
/// stack-frame symbols) and then forwards to the previously-installed handler.
private func transcriptedUnrecognizedSelectorHandler(_ exception: NSException) {
    if let parsed = UnrecognizedSelectorReason.parse(exception.reason) {
        let tags = SentryPayloadSanitizer.sanitizeTags([
            "unrecognized_selector": parsed.selector,
            "unrecognized_selector_class": parsed.receiver,
        ])
        SentrySDK.configureScope { scope in
            scope.setTags(tags)
        }
    }
    CrashReporter.forwardUncaughtException(exception)
}

extension Options: SentryPrivacyOptionsSettable {}

/// Forwards `SentrySessionRotator`'s calls to the SDK. Sentry's session calls
/// are thread-safe, and the rotator makes them off the main thread.
private struct SentrySDKSessionSink: SentrySessionSink {
    func startSession() { SentrySDK.startSession() }
    func endSession() { SentrySDK.endSession() }
}
