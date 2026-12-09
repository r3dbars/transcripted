import Foundation

func testRuntimeDiagnosticsStore() {
    runSuite("RuntimeDiagnosticsStore builds unclean shutdown context without raw dates") {
        let marker = RuntimeDiagnosticsMarker(
            launchID: "launch-1",
            appVersion: "1.2.3",
            buildVersion: "456",
            buildChannel: "local",
            buildRevision: "abc123def456",
            osMajor: 26,
            cleanShutdown: false,
            startedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_100),
            lastEvent: "dictation_recording",
            sessionKind: "dictation",
            sessionStage: "recording",
            sessionActive: true
        )

        let context = RuntimeDiagnosticsStore.contextForUncleanShutdown(
            previous: marker,
            now: Date(timeIntervalSince1970: 1_220)
        )

        assertEqual(context["app_version"], "1.2.3", "context should keep app version")
        assertEqual(context["build_version"], "456", "context should keep build version")
        assertEqual(context["build_channel"], "local", "context should keep build channel")
        assertEqual(context["build_revision"], "abc123def456", "context should keep build revision")
        assertEqual(context["heartbeat_age_bucket"], "1_4m", "context should bucket heartbeat age")
        assertEqual(context["last_event"], "dictation_recording", "context should keep last runtime event")
        assertEqual(context["session_active"], "true", "context should keep whether a session was active")
        assertEqual(context["session_duration_bucket"], "1_4m", "context should bucket previous session duration")
        assertEqual(context["session_kind"], "dictation", "context should keep coarse session kind")
        assertEqual(context["session_stage"], "recording", "context should keep coarse session stage")
        assertEqual(
            Set(context.keys),
            [
                "app_version",
                "build_channel",
                "build_revision",
                "build_version",
                "heartbeat_age_bucket",
                "last_event",
                "os_major",
                "session_active",
                "session_duration_bucket",
                "session_kind",
                "session_stage",
            ],
            "unclean shutdown context should stay limited to previous-session runtime keys"
        )
        assertNil(context["previous_clean_shutdown"], "unclean shutdown context should not include current-session-only clean state")
        assertNil(context["launch_id"], "launch IDs should not leak into unclean shutdown context")
        assertNil(context["started_at"], "raw start timestamps should not leak into unclean shutdown context")
        assertNil(context["updated_at"], "raw heartbeat timestamps should not leak into unclean shutdown context")
    }

    runSuite("RuntimeDiagnosticsStore builds current Sentry runtime context") {
        let marker = RuntimeDiagnosticsMarker(
            launchID: "launch-2",
            appVersion: "1.2.4",
            buildVersion: "457",
            buildChannel: "release",
            buildRevision: "def456abc123",
            osMajor: 26,
            cleanShutdown: false,
            startedAt: Date(timeIntervalSince1970: 2_000),
            updatedAt: Date(timeIntervalSince1970: 2_010),
            lastEvent: "meeting_transcribing",
            sessionKind: "meeting",
            sessionStage: "transcribing",
            sessionActive: true
        )

        let context = RuntimeDiagnosticsStore.contextForCurrentSession(
            marker: marker,
            now: Date(timeIntervalSince1970: 2_040)
        )

        assertEqual(context["app_version"], "1.2.4", "context should keep app version")
        assertEqual(context["build_version"], "457", "context should keep build version")
        assertEqual(context["build_channel"], "release", "context should keep build channel")
        assertEqual(context["build_revision"], "def456abc123", "context should keep build revision")
        assertEqual(context["heartbeat_age_bucket"], "15_59s", "context should bucket heartbeat age")
        assertEqual(context["last_event"], "meeting_transcribing", "context should keep last runtime event")
        assertEqual(context["previous_clean_shutdown"], "false", "context should keep current marker clean flag")
        assertEqual(context["session_active"], "true", "context should keep whether a session is active")
        assertEqual(context["session_duration_bucket"], "lt_1m", "context should bucket current session duration")
        assertEqual(context["session_kind"], "meeting", "context should keep coarse session kind")
        assertEqual(context["session_stage"], "transcribing", "context should keep coarse session stage")
    }

    runSuite("RuntimeDiagnosticsStore current Sentry context stays privacy-safe and stable") {
        let marker = RuntimeDiagnosticsMarker(
            launchID: "launch-secret",
            appVersion: "1.2.5",
            buildVersion: "458",
            buildChannel: "release",
            buildRevision: "abc123def456",
            osMajor: 26,
            cleanShutdown: true,
            startedAt: Date(timeIntervalSince1970: 3_000),
            updatedAt: Date(timeIntervalSince1970: 3_015),
            lastEvent: "clean_shutdown",
            sessionKind: "none",
            sessionStage: "idle",
            sessionActive: false
        )

        let context = RuntimeDiagnosticsStore.contextForCurrentSession(
            marker: marker,
            now: Date(timeIntervalSince1970: 3_020)
        )

        assertEqual(
            Set(context.keys),
            [
                "app_version",
                "build_channel",
                "build_revision",
                "build_version",
                "heartbeat_age_bucket",
                "last_event",
                "os_major",
                "previous_clean_shutdown",
                "session_active",
                "session_duration_bucket",
                "session_kind",
                "session_stage",
            ],
            "current Sentry context should stay limited to coarse runtime keys"
        )
        assertEqual(context["previous_clean_shutdown"], "true", "clean shutdown state should survive as a coarse boolean")
        assertEqual(context["session_duration_bucket"], "lt_1m", "session duration should stay coarse")
        assertNil(context["launch_id"], "launch IDs should not leak into crash context")
        assertNil(context["started_at"], "raw start timestamps should not leak into crash context")
        assertNil(context["updated_at"], "raw heartbeat timestamps should not leak into crash context")
    }

    runSuite("RuntimeDiagnosticsStore buckets session duration without raw timestamps") {
        let now = Date(timeIntervalSince1970: 100_000)

        assertEqual(
            RuntimeDiagnosticsStore.sessionDurationBucket(startedAt: now.addingTimeInterval(-30), now: now),
            "lt_1m",
            "sub-minute sessions should stay coarse"
        )
        assertEqual(
            RuntimeDiagnosticsStore.sessionDurationBucket(startedAt: now.addingTimeInterval(-600), now: now),
            "5_14m",
            "middle durations should use stable buckets"
        )
        assertEqual(
            RuntimeDiagnosticsStore.sessionDurationBucket(startedAt: now.addingTimeInterval(-30_000), now: now),
            "8h_plus",
            "long-running sessions should be bucketed"
        )
    }

    runSuite("RuntimeDiagnosticsStore round-trips marker files") {
        let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("RuntimeDiagnosticsStoreTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(RuntimeDiagnosticsStore.markerFileName)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let marker = RuntimeDiagnosticsStore.makeLaunchMarker(
            launchID: "roundtrip",
            appVersion: "1.0",
            buildVersion: "7",
            osMajor: 26,
            now: Date(timeIntervalSince1970: 100)
        )

        RuntimeDiagnosticsStore.save(marker, to: url)
        let loaded = RuntimeDiagnosticsStore.load(from: url)

        assertEqual(loaded, marker, "runtime diagnostics marker should round-trip through JSON")
    }

    runSuite("RuntimeDiagnosticsStore suppresses idle launch-only shutdown markers") {
        let marker = RuntimeDiagnosticsMarker(
            launchID: "launch-only",
            appVersion: "1.2.3",
            buildVersion: "456",
            osMajor: 26,
            cleanShutdown: false,
            startedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_001),
            lastEvent: "app_launched",
            sessionKind: "none",
            sessionStage: "idle",
            sessionActive: false
        )

        let shouldReport = RuntimeDiagnosticsStore.shouldReportUncleanShutdown(
            previous: marker,
            now: Date(timeIntervalSince1970: 1_002)
        )

        assertEqual(shouldReport, false, "idle launch-only markers should not pollute shutdown health")
    }

    runSuite("RuntimeDiagnosticsStore reports unclean shutdowns during active work") {
        let marker = RuntimeDiagnosticsMarker(
            launchID: "active-session",
            appVersion: "1.2.3",
            buildVersion: "456",
            osMajor: 26,
            cleanShutdown: false,
            startedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_100),
            lastEvent: "meeting_recording",
            sessionKind: "meeting",
            sessionStage: "recording",
            sessionActive: true
        )

        let shouldReport = RuntimeDiagnosticsStore.shouldReportUncleanShutdown(
            previous: marker,
            now: Date(timeIntervalSince1970: 1_120)
        )

        assertEqual(shouldReport, true, "active meeting shutdowns should stay visible")
    }

    runSuite("RuntimeDiagnosticsStore suppresses completed dictation before heartbeat cleanup") {
        let marker = RuntimeDiagnosticsMarker(
            launchID: "completed-dictation",
            appVersion: "1.2.3",
            buildVersion: "456",
            osMajor: 26,
            cleanShutdown: false,
            startedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_100),
            lastEvent: "dictation_completed",
            sessionKind: "dictation",
            sessionStage: "completed",
            sessionActive: false
        )

        let shouldReport = RuntimeDiagnosticsStore.shouldReportUncleanShutdown(
            previous: marker,
            now: Date(timeIntervalSince1970: 1_260)
        )

        assertEqual(shouldReport, false, "completed dictation should not be reported as an unclean shutdown")
    }

    runSuite("RuntimeDiagnosticsStore reports terminal dictation retained during active work") {
        let marker = RuntimeDiagnosticsMarker(
            launchID: "dictation-with-background-work",
            appVersion: "1.2.3",
            buildVersion: "456",
            osMajor: 26,
            cleanShutdown: false,
            startedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_100),
            lastEvent: "dictation_completed",
            sessionKind: "dictation",
            sessionStage: "completed",
            sessionActive: false,
            retainedForActiveWork: true
        )

        let shouldReport = RuntimeDiagnosticsStore.shouldReportUncleanShutdown(
            previous: marker,
            now: Date(timeIntervalSince1970: 1_260)
        )

        assertEqual(shouldReport, true, "terminal dictation should still report when retained because other work was active")
    }

    runSuite("RuntimeDiagnosticsStore suppresses idle terminal session events") {
        for lastEvent in [
            "dictation_microphone_start_timeout",
            "meeting_accidental_start",
            "meeting_empty_audio",
            "meeting_no_speech_detected",
            "meeting_recording_too_short",
            "meeting_skipped_low_speech",
        ] {
            let marker = RuntimeDiagnosticsMarker(
                launchID: "idle-terminal",
                appVersion: "1.2.3",
                buildVersion: "456",
                osMajor: 26,
                cleanShutdown: false,
                startedAt: Date(timeIntervalSince1970: 1_000),
                updatedAt: Date(timeIntervalSince1970: 1_100),
                lastEvent: lastEvent,
                sessionKind: "none",
                sessionStage: "idle",
                sessionActive: false
            )

            let shouldReport = RuntimeDiagnosticsStore.shouldReportUncleanShutdown(
                previous: marker,
                now: Date(timeIntervalSince1970: 1_260)
            )

            assertEqual(shouldReport, false, "\(lastEvent) should not report after the heartbeat window")
        }
    }

    runSuite("RuntimeDiagnosticsStore suppresses queued model recovery terminal event") {
        let marker = RuntimeDiagnosticsMarker(
            launchID: "queued-model-recovery-failed",
            appVersion: "1.2.3",
            buildVersion: "456",
            osMajor: 26,
            cleanShutdown: false,
            startedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_100),
            lastEvent: "meeting_model_recovery_failed",
            sessionKind: "none",
            sessionStage: "idle",
            sessionActive: false
        )

        let shouldReport = RuntimeDiagnosticsStore.shouldReportUncleanShutdown(
            previous: marker,
            now: Date(timeIntervalSince1970: 1_260)
        )

        assertEqual(shouldReport, false, "queued model recovery failures are terminal once the session is cleared")
    }

    runSuite("RuntimeDiagnosticsStore clears inactive session context on heartbeat") {
        var marker = RuntimeDiagnosticsMarker(
            launchID: "completed-dictation",
            appVersion: "1.2.3",
            buildVersion: "456",
            osMajor: 26,
            cleanShutdown: false,
            startedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_100),
            lastEvent: "heartbeat",
            sessionKind: "dictation",
            sessionStage: "completed",
            sessionActive: false
        )

        RuntimeDiagnosticsStore.clearInactiveSessionContextForHeartbeat(&marker)

        assertEqual(marker.sessionKind, "none", "inactive completed work should stop polluting later shutdown reports")
        assertEqual(marker.sessionStage, "idle", "inactive completed work should reset to idle after the next heartbeat")
    }

    runSuite("RuntimeDiagnosticsStore suppresses cleaned heartbeat-only shutdown markers") {
        var marker = RuntimeDiagnosticsMarker(
            launchID: "completed-dictation-heartbeat",
            appVersion: "1.2.3",
            buildVersion: "456",
            osMajor: 26,
            cleanShutdown: false,
            startedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_100),
            lastEvent: "heartbeat",
            sessionKind: "dictation",
            sessionStage: "completed",
            sessionActive: false
        )

        RuntimeDiagnosticsStore.clearInactiveSessionContextForHeartbeat(
            &marker,
            runtimeWorkActive: false
        )

        let shouldReport = RuntimeDiagnosticsStore.shouldReportUncleanShutdown(
            previous: marker,
            now: Date(timeIntervalSince1970: 1_220)
        )

        assertEqual(shouldReport, false, "idle heartbeat-only markers should stay suppressed after cleanup")
    }

    runSuite("RuntimeDiagnosticsStore keeps queued work attribution across heartbeat cleanup") {
        var marker = RuntimeDiagnosticsMarker(
            launchID: "queued-meeting",
            appVersion: "1.2.3",
            buildVersion: "456",
            osMajor: 26,
            cleanShutdown: false,
            startedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_100),
            lastEvent: "heartbeat",
            sessionKind: "meeting",
            sessionStage: "transcript_saved",
            sessionActive: false
        )

        RuntimeDiagnosticsStore.clearInactiveSessionContextForHeartbeat(
            &marker,
            runtimeWorkActive: true
        )

        let shouldReport = RuntimeDiagnosticsStore.shouldReportUncleanShutdown(
            previous: marker,
            now: Date(timeIntervalSince1970: 1_220)
        )

        assertEqual(marker.sessionKind, "meeting", "queued meeting work should keep its attribution across heartbeats")
        assertEqual(marker.sessionStage, "transcript_saved", "queued meeting stage should survive heartbeat cleanup")
        assertEqual(shouldReport, true, "queued work interrupted after a heartbeat should still report unclean shutdown")
    }

    runSuite("RuntimeDiagnosticsStore keeps active session context on heartbeat") {
        var marker = RuntimeDiagnosticsMarker(
            launchID: "active-dictation",
            appVersion: "1.2.3",
            buildVersion: "456",
            osMajor: 26,
            cleanShutdown: false,
            startedAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_100),
            lastEvent: "heartbeat",
            sessionKind: "dictation",
            sessionStage: "recording",
            sessionActive: true
        )

        RuntimeDiagnosticsStore.clearInactiveSessionContextForHeartbeat(&marker)

        assertEqual(marker.sessionKind, "dictation", "active work should stay attributed across heartbeats")
        assertEqual(marker.sessionStage, "recording", "active session stage should survive heartbeat persistence")
    }
}
