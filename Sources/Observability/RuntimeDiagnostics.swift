import Foundation

@MainActor
final class RuntimeDiagnostics {
    private let markerURL: URL
    private let markerWriter: RuntimeDiagnosticsMarkerWriter
    private var marker: RuntimeDiagnosticsMarker?
    private var heartbeatTimer: Timer?
    private var activeWorkProvider: (() -> Bool)?
    private var openScreenProvider: (() -> String)?
    private var publishedOpenScreen: String?
    private var lastPublishedContext: [String: String]?
    private let isDisabled: Bool

    init(
        markerURL: URL = RuntimeDiagnosticsStore.defaultMarkerURL(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.markerURL = markerURL
        self.markerWriter = RuntimeDiagnosticsMarkerWriter(url: markerURL)
        self.isDisabled = environment["TRANSCRIPTED_DISABLE_RUNTIME_DIAGNOSTICS"] == "1"
    }

    func start() {
        guard !isDisabled else { return }
        guard marker == nil else { return }

        if let previous = RuntimeDiagnosticsStore.load(from: markerURL),
           RuntimeDiagnosticsStore.shouldReportUncleanShutdown(previous: previous) {
            let context = RuntimeDiagnosticsStore.contextForUncleanShutdown(previous: previous)
            EventReporter.shared.capture(
                level: .warning,
                engine: "app",
                event: "unclean_shutdown_detected",
                message: "Previous app session did not shut down cleanly",
                context: context
            )
            AnalyticsReporter.track("app_unclean_shutdown_detected", properties: context)
        }

        marker = RuntimeDiagnosticsStore.makeLaunchMarker(
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            buildVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            buildChannel: AnalyticsRuntimeConfiguration.buildChannel(
                environment: AnalyticsRuntimeConfiguration.processBuildMetadataEnvironment
            ),
            buildRevision: TelemetryContext.currentBuildRevision,
            osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        )
        persist(event: "app_launched")
        startHeartbeatTimer()
    }

    func markCleanShutdown() {
        guard !isDisabled else { return }
        guard var marker else { return }
        marker.cleanShutdown = true
        marker.updatedAt = Date()
        marker.lastEvent = "clean_shutdown"
        self.marker = marker
        markerWriter.writeNow(marker)
        publishContext(for: marker, now: marker.updatedAt)
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    func setActiveWorkProvider(_ provider: (() -> Bool)?) {
        activeWorkProvider = provider
    }

    /// Supplies the `open_screen` value (`OpenScreenDiagnostics`) for crash
    /// and hang reports. Read on main at every marker update, so the heartbeat
    /// catches up within a minute even if a screen change wasn't refreshed.
    func setOpenScreenProvider(_ provider: (() -> String)?) {
        openScreenProvider = provider
        refreshOpenScreen()
    }

    /// Call when a window, popover or Settings page changes. Republishes the
    /// Sentry runtime context only when the open screen changed, with the
    /// other values exactly as the last marker update published them. Writes
    /// nothing to disk.
    func refreshOpenScreen() {
        guard !isDisabled, let marker else { return }
        guard currentOpenScreen() != publishedOpenScreen else { return }
        publishContext(for: marker, now: marker.updatedAt)
    }

    func recordSession(kind: String, stage: String, active: Bool = true) {
        guard !isDisabled else { return }
        if marker == nil {
            start()
        }
        guard marker != nil else { return }
        updateMarker { marker in
            marker.sessionKind = kind
            marker.sessionStage = stage
            marker.sessionActive = active
            marker.lastEvent = "\(kind)_\(stage)"
            marker.retainedForActiveWork = nil
        }
    }

    func clearSession(kind: String, outcome: String, resetToIdle: Bool = false) {
        guard !isDisabled else { return }
        if marker == nil {
            start()
        }
        guard marker != nil else { return }
        let shouldResetToIdle = resetToIdle || !(activeWorkProvider?() ?? false)
        updateMarker { marker in
            marker.sessionActive = false
            marker.lastEvent = "\(kind)_\(outcome)"
            if shouldResetToIdle {
                marker.sessionKind = "none"
                marker.sessionStage = "idle"
                marker.retainedForActiveWork = nil
            } else {
                marker.sessionKind = kind
                marker.sessionStage = outcome
                marker.retainedForActiveWork = true
            }
        }
    }

    func recordStall(
        kind: String,
        stage: String,
        durationSeconds: Double,
        extra: [String: String] = [:]
    ) {
        guard !isDisabled else { return }
        recordSession(kind: kind, stage: stage, active: true)
        var context = currentAnalyticsContext()
        context["duration_bucket"] = AnalyticsReporter.durationBucket(seconds: durationSeconds)
        context["stall_kind"] = kind
        context["stall_stage"] = stage
        for (key, value) in extra {
            context[key] = value
        }

        EventReporter.shared.capture(
            level: .error,
            engine: "app",
            event: "session_stall_detected",
            message: "Runtime session appears stalled",
            context: context
        )
        AnalyticsReporter.track("app_session_stall_detected", properties: context)
    }

    func currentAnalyticsContext(now: Date = Date()) -> [String: String] {
        guard let marker else {
            return [
                "last_event": "unknown",
                "session_active": "false",
                "session_kind": "none",
                "session_stage": "idle",
            ]
        }

        return [
            "heartbeat_age_bucket": RuntimeDiagnosticsStore.heartbeatAgeBucket(previousUpdate: marker.updatedAt, now: now),
            "last_event": marker.lastEvent,
            "previous_clean_shutdown": "\(marker.cleanShutdown)",
            "session_active": "\(marker.sessionActive)",
            "session_kind": marker.sessionKind,
            "session_stage": marker.sessionStage,
        ]
    }

    private static let idleHeartbeatIntervalSeconds: TimeInterval = 30 * 60

    private func startHeartbeatTimer() {
        heartbeatTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleHeartbeatTick()
            }
        }
        // The heartbeat only needs coarse "app is alive" granularity; a generous
        // tolerance lets the system coalesce the wakeup instead of firing exactly
        // on the minute. Dirty-shutdown detection buckets heartbeat age far more
        // coarsely than 10s, so this costs nothing.
        timer.tolerance = 10
        heartbeatTimer = timer
    }

    private func handleHeartbeatTick() {
        guard let marker else { return }
        let now = Date()
        let elapsed = now.timeIntervalSince(marker.updatedAt)
        let runtimeWorkActive = activeWorkProvider?() ?? false
        let isNormalizedIdleEvent = marker.lastEvent == "heartbeat" || marker.lastEvent == "app_launched"
        let isAlreadyIdle = isNormalizedIdleEvent
            && !marker.sessionActive
            && marker.retainedForActiveWork != true
            && !runtimeWorkActive
            && marker.sessionKind == "none"
            && marker.sessionStage == "idle"
        if isAlreadyIdle,
           elapsed >= 0,
           elapsed < Self.idleHeartbeatIntervalSeconds {
            // Avoid an atomic SSD rewrite every minute when already in a clean
            // idle marker state; still refresh openScreen if a window changed.
            refreshOpenScreen()
            return
        }
        persist(event: "heartbeat", durably: false)
    }

    private func persist(event: String, durably: Bool = true) {
        updateMarker(durably: durably) { marker in
            marker.lastEvent = event
            if event == "heartbeat" {
                RuntimeDiagnosticsStore.clearInactiveSessionContextForHeartbeat(
                    &marker,
                    runtimeWorkActive: activeWorkProvider?() ?? false
                )
            }
        }
    }

    /// Launch, stage and clean-shutdown markers are on disk before this
    /// returns, as on main, so crash evidence is never a stage behind. Only
    /// the periodic heartbeat goes to the marker queue (off main, in order,
    /// latest wins); `writeNow` lands behind anything already queued.
    private func updateMarker(durably: Bool = true, _ update: (inout RuntimeDiagnosticsMarker) -> Void) {
        guard var marker else { return }
        update(&marker)
        marker.cleanShutdown = false
        marker.updatedAt = Date()
        self.marker = marker
        if durably {
            markerWriter.writeNow(marker)
        } else {
            markerWriter.submit(marker)
        }
        publishContext(for: marker, now: marker.updatedAt)
    }

    private func currentOpenScreen() -> String {
        OpenScreenDiagnostics.normalized(openScreenProvider?())
    }

    private func publishContext(for marker: RuntimeDiagnosticsMarker, now: Date) {
        var context = RuntimeDiagnosticsStore.contextForCurrentSession(marker: marker, now: now)
        let openScreen = currentOpenScreen()
        context[OpenScreenDiagnostics.key] = openScreen
        publishedOpenScreen = openScreen
        let reportingEnabled = CrashReportingPreferences.isEnabled()
        if reportingEnabled, context == lastPublishedContext {
            return
        }
        lastPublishedContext = reportingEnabled ? context : nil
        CrashReporter.setRuntimeDiagnosticsContext(context)
    }
}
