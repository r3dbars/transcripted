# Observability

Module `Observability` in `.agents/modules.json`. It owns local logs, diagnostics, crash reporting (Sentry), anonymous analytics (PostHog), and Sparkle update plumbing. May depend on Support and Core `core-vocab`. Every other module may report into it. Sink map, config and retention: `docs/observability.md`; taxonomy and privacy rules: `docs/privacy-first-observability.md`.

## Invariants

- **Nothing sensitive leaves the device.** No transcript text, audio, titles, paths, device labels, speaker names or emails, in any sink. Sentry and PostHog get allowlisted events with bucketed or categorical values, not raw payloads.
- **Harness launches send nothing.** With `AutomatedLaunchEnvironment` active, `AnalyticsReporter` sends nothing and `SentryRuntimeConfiguration` returns no DSN. `TRANSCRIPTED_DISABLE_FILE_LOGGER=1` stops `app.jsonl` writes for tests and smokes.
- **Concurrent file writes go through `LockedFileAppender`** (`flock`), so app and helper processes never splice records.
- **Don't assume old draft/style/analysis event flows are live** just because they show up in old docs or event logs.

## Adding an analytics event or property

Checklist: "Analytics taxonomy review checklist" in `docs/privacy-first-observability.md`. Add the event to `Resources/analytics-events.psv`, and any new reviewed non-bucket property name to `Resources/analytics-reviewed-properties.psv`. Two traps lose data silently:

- **Key names are dropped by substring.** Any key containing `audio`, `authorization`, `bearer`, `bundle`, `credential`, `dsn`, `email`, `error`, `file`, `name`, `password`, `path`, `speaker`, `source_app`, `secret`, `text`, `title`, `token`, `transcript` or `url` (`PayloadSanitizationCore.baseSensitiveKeyFragments`) never leaves the device. Analytics has no escape list, so `error_kind` or `audio_route_kind` just vanishes. Sentry also drops `context` and `identifier`, except keys in `SentryPayloadSanitizer.explicitlySafeKeys`.
- **Some values are validated.** The categorical keys in `AnalyticsPayloadSanitizer` (`failure_kind`, `trigger`, `capture_outcome`, ...) must match `^[a-zA-Z0-9][a-zA-Z0-9_.-]*$` and be at most 80 characters; `session_id`, `correlation_id`, `install_uuid` must be UUIDs. Otherwise the value is dropped.

Emit with a literal name (`AnalyticsReporter.track("event_name", ...)`) so `python3 scripts/dev/check-analytics-emitters.py` sees it. Then run it, `python3 scripts/ops/normalize-analytics-taxonomy.py --check` (also after union merges) and `python3 scripts/dev/check-telemetry-keys.py`. All work on Linux; `bash scripts/dev/linux-checks.sh` runs them together. Route activation events (artifact actions, agent prompt/setup, saved-recent return proxy) through `ActivationTelemetry` so names, targets and buckets stay stable.

## Rules by area

**Event routing**
- `EventReporter.capture` builds an `ObservabilityEventCapturePlan` (no side effects, fast-tested) and runs it: local `events.jsonl`, reliability packet, PostHog forward, Sentry.
- Non-fatal Sentry forwarding is allowlisted (`SentryEventPolicy`). A new `.error` event is not automatically safe to send.
- An allowlisted `.error` always counts in PostHog as `reliability_failure_observed`. `forwardToSentry: false` on `DiagnosticsTrail.record` / `EventReporter.capture` keeps one occurrence out of Sentry; level, local log, packet and PostHog are unchanged. Only the dictation early-release cancel uses it (`DictationEarlyReleaseCancelReport`, tapped Push to Talk keys). Use it for occurrences the user wasn't shown as a failure, never to quiet a noisy real one.
- `AnalyticsEventForwardingPolicy` (in `AnalyticsEventPolicy.swift`) is the only path from an `EventReporter` event to PostHog besides `reliability_failure_observed`. It reads the caller's own context (never the merged engine-state context), checks every value against a fixed set or buckets it, and maps anything unexpected to `unknown`. Its PostHog names go through a variable, so `check-analytics-emitters.py` can't see them; `Tests/AnalyticsEventForwardingPolicyTests.swift` pins that each is registered. Don't also add a direct `AnalyticsReporter.track` for those events or they double count.
- `dictation_zombie_recovery_finished` is the single terminal event per zombie-engine attempt. Keep trigger, stage, result and route categorical; no raw device labels or exact sample counts.

`WorkCircuitDiagnostics` owns the fixed work-source/step/inflight vocabularies for native work failures. Both off-device sanitizers validate them as exact enums, including untyped Sentry dictionaries. Never pass raw operation/error strings under those keys. The step names the attempted operation, not the earlier call that may still be stuck.

**Reliability packets**
- `ReliabilityPacketRecorder` must get the **raw** entry from `EventReporter.capture`, not the locally blanked copy. It positive-allowlists every key and redacts every value itself; feeding it the blanked copy shipped `[redacted-sensitive-value]` in support bundles and made the `recovered` outcome unreachable. Keep its context allowlist coarse and bucketed: no raw error text, transcript text, audio, paths, device names, titles, speaker names, emails, tokens or source app names.

**Local sanitizer escapes (events.jsonl only)**
- `LocalObservabilityPayloadSanitizer.categoricalSafeKeys` is an exact-key escape from substring blanking for device-class enums, booleans and audio-signal numbers (`input_device_class`, `audio_has_signal`, `audio_peak`...). It applies only while the value still looks categorical; a raw device label stays redacted. Add a key only when its value is an enum, boolean or number by construction.
- `measurementKeySuffixes` is the second escape: a bare number (signed decimal, no exponent, units or grouping) under a `_ms`/`_s`/`_hz`/`_bytes`/`_count`-style key survives, so stage timings stay readable. Non-numeric values under those keys stay redacted.
- Sentry and Analytics sanitize `mergedContext` separately and get neither escape.

**Runtime diagnostics**
- `RuntimeDiagnostics` writes only coarse state under app-owned state: no transcript text, audio, paths, device names, titles or speaker names.
- Sentry context updates run on a serial utility queue (`RuntimeDiagnosticsContextWriter`). Read the crash-reporting preference when applying each update so queued work respects opt-out; the scope can lag during a preferences stall.
- Only the periodic heartbeat write is queued off main, on `RuntimeDiagnosticsMarkerWriter` (serial, latest wins). The launch marker, every session stage and clean shutdown use `writeNow`, synchronously and behind anything queued, so crash evidence is never a stage behind. The heartbeat Timer stays on main so `heartbeat_age_bucket` shows main-thread hangs.
- `RuntimeDiagnosticsStore.save` writes a 0600 temp file with `O_EXCL`, then renames (no fsync), and creates the 0700 folder only when missing.
- Shutdown: `LocalEventShutdownFlush` awaits buffered events, then reliability packets, so Quit replies to AppKit with nothing left in memory.

**Crash reporting (Sentry)**
- `CrashReporterPrivacyOptions` holds the six SDK switches that stay off: no default PII, no auto sessions, no network breadcrumbs, zero breadcrumbs, no stack traces, no failed-request capture. `SentrySDKOptionsBuilder` sets release/dist/environment and applies those switches. `Sentry.Options` conforms to `SentrySDKOptionsSettable` so tests check values on a fake.
- Release Health sessions: `SentrySessionRotationPolicy` decides sleep/wake and day-old rotation; `SentrySessionRotator` is the sole owner of `SentrySDK.startSession`/`endSession` calls and makes every one (a file write) on its own serial utility queue, so the main-thread sleep/wake observers, rotation timer and Settings only enqueue. Sleep enqueues and waits at most `sleepEndGrace` (200 ms), because `endSession` stamps the end time when it runs and an end that lands after suspension would count the sleep as session time. Termination enqueues and waits; don't switch either to `queue.sync`, which runs the block on the calling main thread. Keep SDK `enableAutoSessionTracking` off: `SentryCrashIntegration` already closes a crashed cached session on the next launch without auto tracking, whereas the SDK's `SessionTracker` runs `dispatchSync` on main in `willTerminate`, races `endCachedSession()` against the rotator, double-starts on activation, and keeps sending sessions after Settings opt-out (session envelopes bypass `beforeSend`). Two known limits: nothing calls `closeCachedSession`, so a force-quit or power loss leaves its session unmarked rather than `abnormal` (crash-free rates are right, abnormal counts are low); and Quit still blocks main, bounded, until the rotator's end-session write finishes. Turning crash reporting off sends one final `exited` update for the open session. As of 2026-11-29 no release shows session data in Sentry although the client sends sessions; see `docs/release-guardrails.md`.
- Config comes from `Info.plist` (`TranscriptedSentryDSN`, `TranscriptedSentryEnvironment`, `TranscriptedSentryReleasePrefix`, `TranscriptedSentryAppHangTrackingEnabled`) or env (`SENTRY_DSN`, `SENTRY_ENVIRONMENT`, `SENTRY_RELEASE`, `SENTRY_DIST`, `SENTRY_ENABLE_APP_HANG_TRACKING`). Non-HTTPS DSNs are rejected, so an insecure override fails closed.
- Shipped builds report release `transcripted@<CFBundleShortVersionString>` and dist `CFBundleVersion`; release packaging registers it with `scripts/release/register-sentry-release.sh`. `build_revision` and `build_channel` ride along as crash tags (`SentryPayloadSanitizer.crashRuntimeTagKeys`).
- App-hang reports: `AppHangReportPolicy` keeps only freezes of 5+ seconds and drops any hang while a modal popup was showing (`AppHangPopupObserver` feeds the tracker), because a modal run loop looks like a freeze to Sentry's watchdog.
- Crash and hang reports carry `open_screen` (runtime context and tag): the front-most screen from the fixed `OpenScreenDiagnostics` vocabulary (`none`, `menubar`, `onboarding`, a Settings page id, else `unknown`). Idle hangs have no app frames, so this is how they point at a window. `RuntimeDiagnostics` reads it through a provider the app shell sets (`TranscriptedAppDelegate+OpenScreenDiagnostics.swift`) at every marker update and on window, popover and page changes; `refreshOpenScreen` republishes the context without writing the marker. Add a new Settings page to `OpenScreenDiagnostics.settingsPages`.
- `UnrecognizedSelectorReason` keeps only safe receiver/selector tags, never instance pointers or trailing free text.

**PostHog and telemetry shape**
- Config: `Info.plist` (`TranscriptedPostHogAPIKey`, `TranscriptedPostHogHost`) or env (`POSTHOG_API_KEY`, `POSTHOG_HOST`); hosts must be HTTPS.
- `InstallIdentity` is app-generated and anonymous; never derive it from hardware, account, email or content. `TelemetryContext.enrich` adds version, build revision, OS major, session/correlation UUIDs, categorical device classes and permission booleans. The permission values come from `TelemetryPermissionSnapshot`, an in-memory snapshot refreshed on a utility queue (on first use, when older than 5 s, and on `transcriptedPermissionsDidChange`), because the live reads can block on tccd and the preferences service and telemetry is built on the main actor. Before the first read lands they are `unknown`, not `false`. Never read permissions live from an enrichment path; action-time checks stay in `TranscriptedPermissionAccess`.
- `UsageHealthStore` is a bounded `UserDefaults` ledger fed from event enums only. It never scans captures or logs.
- `app_first_launch` (`FirstLaunchTelemetry`): once per brand-new install, never for upgrades. The "existing install" baseline is read in `TranscriptedApp.init` because the updater and `InstallIdentity` write their keys earlier than `app_launched`; don't move that call later.
- `app_active_day` (`AnalyticsActiveDay`): one event per local day while running, so idle installs differ from quit ones.
- `dictation_started` carries `start_latency_bucket`; both dictation start events carry `first_since_launch`. Dictation start/stop events also carry categorical `hold_key`, `toggle_key`, and `key_behavior` (ascii ids like `fn` / `right_option`, never display names). `build_channel` is already on every capture via `AnalyticsReporter.defaultProperties`.
- `launch_models_warmed` fires once per launch with `LaunchTimingTelemetry` marks (process start to menu bar icon, shortcuts registered, warmup start, each warmup step, rounded to 10 ms) plus `login_launch`. Marks are set once per process, so wake and model-switch rewarms don't overwrite them. `MachineClassTelemetry` adds a coarse chip-family and memory class, no model identifier.
- Meeting events carry the call-audio tap's upkeep (`system_*_reconnects_bucket`, `system_rebuild_retries_bucket`, `system_sleep_count_bucket`, `system_silent_unresolved`, `system_end_reason`), `mic_format_rebuilds_bucket`, and `mic_write_status`, built from `AudioPipelineDiagnosticsSnapshot` in `meetingCaptureAnalyticsProperties`. `meeting_recording_started` adds `mic_only_by_choice`, `system_permission_check`, `models_warm`. `meeting_system_audio_prompt_answered` records the pre-start prompt; its `outcome` separates `turn_on_without_macos_answer` from `mic_only_before_macos_answer`. A mic-only-by-choice stop reports capture_outcome `mic_only_by_choice` with `system_file_present` / `system_stream_present` false, since the silent stand-in track isn't captured audio.
- `mic_write_status` is the code of the mic write failure that made ten writes in a row fail and stopped the meeting (`stop_cause=mic_write_failed`): an error family plus number from `MicWriteFailureStatus`, like `posix_5` or `osstatus_neg36`, else `none`. It's `none` on every other stop, and a short streak that a later write cleared never sets it. Format mismatches (`-50`, `'fmt?'`) are recovered before the cap, so they don't show up here. It resets when `start()` is called, before preflight, so `meeting_recording_start_failed` never carries the last meeting's code. Codes only: both sanitizers drop or replace anything that isn't a category.
- Update telemetry uses `UpdateFailureKind`, never ad hoc string parsing, so dashboards survive Sparkle wording changes. `UpdateInstallDetection` decides first launch of a newer version (`update_installed.install_kind`: `restart`, `quit`, `unattributed`).

**Updates (Sparkle)**
- Sparkle is the only in-app update path; the old beta DMG self-update is gone. `SparkleUpdaterController` is the live controller. `UpdateActionSafetyPolicy` blocks "check for updates" during capture or processing; `UpdateAttentionPolicy` decides the orange badge; `BackgroundUpdateDeferralPolicy` defers background downloads on a busy Mac, hotspot or Low Data Mode. Release flow: `docs/sparkle-updates.md`.

## Where things are

- Local logs and events: `AppLogSink` (local `debug.log` user-action trail; how it differs from `TranscriptedCore`'s `AppLogger` is in `docs/observability.md`), `EventReporter`, `EventFileWriter` (actor; info events batch briefly, warnings and errors flush at once, per `EventFileWritePolicy`), `ObservabilityLogRotation` (rename-based, one rotated generation), `ObservabilityTextRedactor` (adapter over Core's `PrivacyTextRedactor`), `ObservabilityEvent`, `LockedFileAppender`, `DiagnosticsTrail`.
- Sanitizers: `PayloadSanitizationCore` (shared `shouldDrop(key:)` and `redactAndCap`), `SentryPayloadSanitizer`, `AnalyticsPayloadSanitizer`, `LocalObservabilityPayloadSanitizer`. Policies: `SentryEventPolicy`, `AnalyticsEventPolicy`.
- Reporters: `CrashReporter`, `CrashReportingPreferences`, `AnalyticsReporter` (its retry buffer is `AnalyticsDeliveryBufferStore`, its config `AnalyticsRuntimeConfiguration`), `SentryRuntimeConfiguration`, `SentrySDKOptionsBuilder`.
- Support and runtime state: `SupportDiagnosticsBundle` (privacy-safe summary for feedback emails and manual diagnostic events; manual events include a bounded recent reliability-packet count, not packets), `ReliabilityPacketRecorder`, `RuntimeDiagnostics*`.
- Telemetry helpers: `ActivationTelemetry`, `AgentSetupLifecycleTelemetry`, `FeatureDiscoveryTelemetry` (`settingsFeatureDiscovered.` prefix), `ProductUsageTelemetry`, `RetentionTelemetry`, `SpeakerRecognitionTelemetry` (buckets aligned with the matcher's thresholds), `WorkflowRecoveryTelemetry` (takes a `track` closure so tests record), `UsageHealthModels`.
- Updates: `SparkleUpdaterController` (plus `+UpdateStatus`, `+Telemetry`, `+SparkleDelegates`), `UpdateFailureKind`, `UpdateActionSafetyPolicy`, `UpdateInstallDetection`.

## Verification

```bash
bash build.sh --no-open
bash run-tests.sh
```

Direct coverage in `Tests/`: `Analytics{EventPolicy,EventForwardingPolicy,PayloadSanitizer,Reporter}Tests`, `SpeakerRecognitionTelemetryTests`, `ObservabilityPreferencesTests`, `Sentry{EventPolicy,PayloadSanitizer,RuntimeConfiguration,SDKOptionsBuilder,SessionRotationPolicy,SessionRotator}Tests`, `CrashReporterOptionsTests`, `SupportDiagnosticsBundleTests`, `UnrecognizedSelectorReasonTests`, `Observability{TextRedactor,LogWriter,LogRotation}Tests`, `ReliabilityPacketRecorderTests`, `RuntimeDiagnosticsStoreTests`, `Update{FailureKind,ActionSafetyPolicy,InstallDetection}Tests`.

Files to read while testing, under `~/Library/Application Support/Transcripted/logs/`: `debug.log`, `events.jsonl`, `reliability.jsonl` (local outcome packets; support diagnostics include only a bounded count), `app.jsonl` (embedded `TranscriptedCore` logs, QA validation).
