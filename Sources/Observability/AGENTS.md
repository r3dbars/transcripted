# Observability

Owns local logs and diagnostics, crash reporting (Sentry), anonymous analytics (PostHog) and Sparkle updates. Every other module may report into it.

## Invariants

- **Nothing sensitive leaves the device.** No transcript text, audio, titles, paths, device labels, speaker names or emails, in any sink. Sentry and PostHog get allowlisted events with bucketed or categorical values, never raw payloads. If a payload's shape changes, update `SentryPayloadSanitizer` and `AnalyticsPayloadSanitizer` in the same change.
- **Harness launches send nothing.** While `AutomatedLaunchEnvironment` is active, `AnalyticsReporter` sends nothing and `SentryRuntimeConfiguration` returns no DSN.
- **Concurrent file writes go through `LockedFileAppender`** (`flock`), so the app and the MCP helper never splice records.
- **`InstallIdentity` is app-generated and anonymous.** Never derive it from hardware, account, email or content.
- `UsageHealthStore` is fed from event enums only. It never scans captures or logs.
- The shared `AnalyticsReporter` sends nothing for the first 5 minutes after launch (`LaunchNetworkQuietPeriod`), and opting out cancels requests in flight. Keep `docs/threat-model.md`'s list of outbound hosts and timings true when either changes.

## Adding an analytics event or property

Register the event in `Resources/analytics-events.psv` (the app reads it at runtime), and any new non-bucket property name in `Resources/analytics-reviewed-properties.psv`. Emit with a literal name: `AnalyticsReporter.track("event_name", ...)`. Two traps lose data silently:

- **Keys are dropped by substring.** Any key containing `audio`, `authorization`, `bearer`, `bundle`, `credential`, `dsn`, `email`, `error`, `file`, `name`, `password`, `path`, `speaker`, `source_app`, `secret`, `text`, `title`, `token`, `transcript` or `url` (`PayloadSanitizationCore.baseSensitiveKeyFragments`) never leaves the device. Analytics has no escape list, so `error_kind`, `audio_route_kind` or `start_profile` ("profile" contains "file") just vanish. Sentry also drops `context` and `identifier` unless the key is in `SentryPayloadSanitizer.explicitlySafeKeys`.
- **Some values are validated.** Categorical keys in `AnalyticsPayloadSanitizer` (`failure_kind`, `trigger`, `capture_outcome`, ...) must match `^[a-zA-Z0-9][a-zA-Z0-9_.-]*$` and be at most 80 characters; `session_id`, `correlation_id` and `install_uuid` must be UUIDs. Anything else is dropped. Fixed value sets like `SpeakerAccuracyAnalyticsValues` and `WorkCircuitDiagnostics` are enforced the same way: add the value there when you add it in code, and never pass raw error or operation strings under those keys.

`AnalyticsEventForwardingPolicy` (in `AnalyticsEventPolicy.swift`) already forwards some `EventReporter` events to PostHog. Don't also add a direct `AnalyticsReporter.track` for those, or they double count.

## Sentry

- **Non-fatal forwarding is allowlisted** in `SentryEventPolicy`. A new `.error` event is not automatically safe to send. `forwardToSentry: false` is for occurrences the user wasn't shown as a failure, never to quiet a noisy real one.
- **The SDK privacy switches stay off** (`CrashReporterPrivacyOptions`): no default PII, no auto sessions, no network breadcrumbs, zero breadcrumbs, no stack traces, no failed-request capture. Keep `enableAutoSessionTracking` off: the SDK's tracker runs `dispatchSync` on main at terminate and keeps sending sessions after opt-out, because session envelopes bypass `beforeSend`.
- **`SentrySessionRotator` is the only caller of `startSession`/`endSession`**, on its own serial queue. Don't switch its waits to `queue.sync`; that runs the file write on the main thread.
- `RuntimeDiagnosticsContextWriter` reads the crash-reporting preference when it applies each queued update, so queued work respects opt-out.
- `UnrecognizedSelectorReason` keeps only safe receiver and selector tags, never instance pointers or free text.
- Non-HTTPS DSNs and PostHog hosts are rejected, so an insecure override fails closed.

## Local diagnostics

- **`ReliabilityPacketRecorder` must get the raw entry** from `EventReporter.capture`, not the locally blanked copy. It allowlists and redacts on its own; feeding it the blanked copy shipped `[redacted-sensitive-value]` in support bundles.
- `LocalObservabilityPayloadSanitizer.categoricalSafeKeys` escapes substring blanking for `events.jsonl` only. Add a key only when its value is an enum, boolean or number by construction. Sentry and analytics get no escape.
- `RuntimeDiagnostics` writes only coarse state: no transcript text, audio, paths, device names, titles or speaker names. Only launch and clean shutdown write synchronously. Queue session changes and heartbeats so capture never waits for disk. A crash can leave the last saved stage behind the live context.
- **Never read permissions live from a telemetry path.** Use `TelemetryPermissionSnapshot`: the live reads can block on tccd and the preferences service, and telemetry is built on the main actor. Values are `unknown` until the first read lands, not `false`.

## Updates

- Sparkle is the only in-app update path. `UpdateActionSafetyPolicy` blocks "check for updates" during capture or processing. Keep update telemetry on `UpdateFailureKind`, never on parsed Sparkle wording.
- With automatic checks off, `SparkleUpdaterController` starts offline and never reads the feed until the user asks.
- Shipped builds report release `transcripted@<CFBundleShortVersionString>` and dist `CFBundleVersion`.
