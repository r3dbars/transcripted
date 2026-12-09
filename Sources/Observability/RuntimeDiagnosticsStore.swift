import Foundation

struct RuntimeDiagnosticsMarker: Codable, Equatable {
    var launchID: String
    var appVersion: String
    var buildVersion: String
    var buildChannel: String?
    var buildRevision: String?
    var osMajor: Int
    var cleanShutdown: Bool
    var startedAt: Date
    var updatedAt: Date
    var lastEvent: String
    var sessionKind: String
    var sessionStage: String
    var sessionActive: Bool
    var retainedForActiveWork: Bool? = nil
}

enum RuntimeDiagnosticsStore {
    static let markerFileName = "runtime-diagnostics.json"

    static func defaultMarkerURL(fileManager: FileManager = .default) -> URL {
        fileManager.transcriptedStateDir.appendingPathComponent(markerFileName, isDirectory: false)
    }

    static func makeLaunchMarker(
        launchID: String = UUID().uuidString,
        appVersion: String,
        buildVersion: String,
        buildChannel: String? = nil,
        buildRevision: String? = nil,
        osMajor: Int,
        now: Date = Date()
    ) -> RuntimeDiagnosticsMarker {
        RuntimeDiagnosticsMarker(
            launchID: launchID,
            appVersion: appVersion,
            buildVersion: buildVersion,
            buildChannel: buildChannel,
            buildRevision: buildRevision,
            osMajor: osMajor,
            cleanShutdown: false,
            startedAt: now,
            updatedAt: now,
            lastEvent: "app_launched",
            sessionKind: "none",
            sessionStage: "idle",
            sessionActive: false
        )
    }

    static func load(from url: URL) -> RuntimeDiagnosticsMarker? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RuntimeDiagnosticsMarker.self, from: data)
    }

    /// Writes the marker as an owner-only (0600) file via temp file + rename,
    /// the same durability as main's `.atomic` write (no fsync; a rename
    /// already survives a process crash). The temp file is created 0600, so
    /// there's no stat/chmod per save; the folder is created (0700) only when
    /// it's missing.
    static func save(_ marker: RuntimeDiagnosticsMarker, to url: URL) {
        do {
            let data = try JSONEncoder().encode(marker)
            try writeOwnerOnlyAtomically(data, to: url)
        } catch {
            fputs("Runtime diagnostics marker write failed: \(error.localizedDescription)\n", stderr)
        }
    }

    private static func writeOwnerOnlyAtomically(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let tempURL = directory.appendingPathComponent(
            ".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString).tmp",
            isDirectory: false
        )
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW
        var descriptor = open(tempURL.path, flags, 0o600)
        if descriptor < 0, errno == ENOENT {
            try FileManager.default.createPrivateDirectory(at: directory)
            descriptor = open(tempURL.path, flags, 0o600)
        }
        guard descriptor >= 0 else { throw POSIXError(posixCode(errno)) }

        var failure: Int32 = 0
        data.withUnsafeBytes { buffer in
            guard var cursor = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let written = write(descriptor, cursor, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                remaining -= written
                cursor += written
            }
        }
        if close(descriptor) != 0, failure == 0 { failure = errno }
        if failure == 0, rename(tempURL.path, url.path) != 0 { failure = errno }
        if failure != 0 {
            unlink(tempURL.path)
            throw POSIXError(posixCode(failure))
        }
    }

    private static func posixCode(_ value: Int32) -> POSIXErrorCode {
        POSIXErrorCode(rawValue: value) ?? .EIO
    }

    static func heartbeatAgeBucket(previousUpdate: Date, now: Date = Date()) -> String {
        let age = max(0, now.timeIntervalSince(previousUpdate))
        switch age {
        case ..<15:
            return "lt_15s"
        case ..<60:
            return "15_59s"
        case ..<300:
            return "1_4m"
        case ..<900:
            return "5_14m"
        case ..<3600:
            return "15_59m"
        default:
            return "1h_plus"
        }
    }

    static func sessionDurationBucket(startedAt: Date, now: Date = Date()) -> String {
        let duration = max(0, now.timeIntervalSince(startedAt))
        switch duration {
        case ..<60:
            return "lt_1m"
        case ..<300:
            return "1_4m"
        case ..<900:
            return "5_14m"
        case ..<3600:
            return "15_59m"
        case ..<10_800:
            return "1_2h"
        case ..<28_800:
            return "3_7h"
        default:
            return "8h_plus"
        }
    }

    static func contextForUncleanShutdown(
        previous marker: RuntimeDiagnosticsMarker,
        now: Date = Date()
    ) -> [String: String] {
        runtimeContext(for: marker, now: now)
    }

    static func contextForCurrentSession(
        marker: RuntimeDiagnosticsMarker,
        now: Date = Date()
    ) -> [String: String] {
        var context = runtimeContext(for: marker, now: now)
        context["previous_clean_shutdown"] = "\(marker.cleanShutdown)"
        return context
    }

    private static func runtimeContext(
        for marker: RuntimeDiagnosticsMarker,
        now: Date
    ) -> [String: String] {
        var context = [
            "app_version": marker.appVersion,
            "build_version": marker.buildVersion,
            "heartbeat_age_bucket": heartbeatAgeBucket(previousUpdate: marker.updatedAt, now: now),
            "last_event": marker.lastEvent,
            "os_major": "\(marker.osMajor)",
            "session_active": "\(marker.sessionActive)",
            "session_duration_bucket": sessionDurationBucket(startedAt: marker.startedAt, now: now),
            "session_kind": marker.sessionKind,
            "session_stage": marker.sessionStage,
        ]

        if let buildChannel = marker.buildChannel, !buildChannel.isEmpty {
            context["build_channel"] = buildChannel
        }
        if let buildRevision = marker.buildRevision, !buildRevision.isEmpty {
            context["build_revision"] = buildRevision
        }

        return context
    }

    static func shouldReportUncleanShutdown(
        previous marker: RuntimeDiagnosticsMarker,
        now: Date = Date()
    ) -> Bool {
        guard !marker.cleanShutdown else { return false }

        if marker.sessionActive {
            return true
        }

        if shouldSuppressInactiveSessionMarker(marker) {
            return false
        }

        if marker.sessionKind != "none" || marker.sessionStage != "idle" {
            return true
        }

        let launchOnlyEvents: Set<String> = ["app_launched", "heartbeat"]
        if launchOnlyEvents.contains(marker.lastEvent) {
            return false
        }

        return heartbeatAgeBucket(previousUpdate: marker.updatedAt, now: now) != "lt_15s"
    }

    private static func shouldSuppressInactiveSessionMarker(
        _ marker: RuntimeDiagnosticsMarker
    ) -> Bool {
        if marker.sessionKind == "none" && marker.sessionStage == "idle" {
            return terminalIdleEvents.contains(marker.lastEvent)
        }

        if marker.sessionKind == "dictation" {
            guard marker.retainedForActiveWork != true else { return false }
            return terminalDictationStages.contains(marker.sessionStage)
        }

        return false
    }

    private static let terminalIdleEvents: Set<String> = [
        "app_launched",
        "heartbeat",
        "clean_shutdown",
        "dictation_cancelled",
        "dictation_completed",
        "dictation_interrupted",
        "dictation_microphone_route_not_ready",
        "dictation_microphone_start_failed",
        "dictation_microphone_start_timeout",
        "dictation_model_failed",
        "dictation_model_load_timeout",
        "dictation_model_unavailable",
        "dictation_no_speech",
        "dictation_recording_too_short",
        "dictation_start_failed",
        "meeting_accidental_start",
        "meeting_cancelled",
        "meeting_empty_audio",
        "meeting_file_import_failed",
        "meeting_model_recovery_failed",
        "meeting_models_unavailable",
        "meeting_no_speech_detected",
        "meeting_recording_too_short",
        "meeting_skipped_low_speech",
        "meeting_speaker_finalization_failed",
        "meeting_start_blocked_permission",
        "meeting_start_failed",
        "meeting_stop_timeout",
        "meeting_transcript_failed",
        "meeting_transcript_saved",
        "meeting_transcription_cancelled",
    ]

    private static let terminalDictationStages: Set<String> = [
        "cancelled",
        "completed",
        "interrupted",
        "microphone_route_not_ready",
        "microphone_start_failed",
        "microphone_start_timeout",
        "model_failed",
        "model_load_timeout",
        "model_unavailable",
        "no_speech",
        "start_failed",
    ]

    static func clearInactiveSessionContextForHeartbeat(
        _ marker: inout RuntimeDiagnosticsMarker,
        runtimeWorkActive: Bool = false
    ) {
        guard !marker.sessionActive else { return }
        guard !runtimeWorkActive else { return }

        marker.sessionKind = "none"
        marker.sessionStage = "idle"
        marker.retainedForActiveWork = nil
    }
}
