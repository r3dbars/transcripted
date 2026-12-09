import Foundation

struct ReliabilityPacket: Codable, Equatable {
    let timestamp: String
    let feature: String
    let stage: String
    let outcome: String
    let event: String
    let appVersion: String
    let osMajor: String
    let context: [String: String]

    var summaryLine: String {
        let contextSummary = context
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        let prefix = "\(timestamp) \(feature).\(stage) \(outcome) event=\(event)"
        return contextSummary.isEmpty ? prefix : "\(prefix) \(contextSummary)"
    }
}

private actor ReliabilityPacketFileWriter {
    private let fileURL: URL
    private var handle: FileHandle?
    private var isPrepared = false
    private var approximateSize: UInt64 = 0

    init(fileURL: URL = ReliabilityPacketRecorder.defaultFileURL()) {
        self.fileURL = fileURL
    }

    func append(_ packet: ReliabilityPacket) {
        guard let lineData = ReliabilityPacketRecorder.encodedLine(for: packet) else { return }

        guard prepareIfNeeded() else { return }

        if let handle {
            LockedFileAppender.append(lineData, to: handle)
            approximateSize += UInt64(lineData.count)
            if approximateSize > TranscriptedConstants.jsonlLogRotationThreshold {
                // Close so the next append re-prepares, which rotates the file.
                try? handle.synchronize()
                try? handle.close()
                self.handle = nil
                isPrepared = false
            }
        }
    }

    func flushForShutdown() {
        guard isPrepared, let handle else { return }
        try? handle.synchronize()
    }

    private func prepareIfNeeded() -> Bool {
        guard !isPrepared else { return true }

        guard let opened = ReliabilityPacketRecorder.openPreparedHandle(at: fileURL) else {
            return false
        }

        handle = opened
        // seekToEnd() (error-returning) instead of the legacy seekToEndOfFile(),
        // which raises an uncatchable ObjC NSException on failure and hard-crashes.
        // On failure, fall back to a zero size estimate; appends stay crash-safe.
        do {
            approximateSize = try opened.seekToEnd()
        } catch {
            fputs("⚠️ RELIABILITY | failed to seek reliability log: \(ObservabilityTextRedactor.redact(error.localizedDescription))\n", stderr)
            approximateSize = 0
        }
        isPrepared = true
        return true
    }

    deinit {
        try? handle?.close()
    }
}

enum ReliabilityPacketRecorder {
    static let fileName = "reliability.jsonl"
    static let defaultRecentLimit = 8

    private static let writer = ReliabilityPacketFileWriter()
    private static let decoder = JSONDecoder()
    private static let encoderLock = NSLock()
    private static let encoder = JSONEncoder()
    private static let pendingRecordTasks = PendingReliabilityTaskTracker()
    /// Tail of the append chain: packets are built off main in parallel, then
    /// each waits for the one before it so `reliability.jsonl` keeps record order.
    @MainActor private static var lastRecordTask: Task<Void, Never>?

    static func defaultFileURL() -> URL {
        FileManager.default.transcriptedLogsDirURL.appendingPathComponent(fileName)
    }

    @MainActor
    static func record(event: ObservabilityEvent) {
        guard taxonomy(forEngine: event.engine, event: event.event) != nil else { return }
        let recordTaskID = pendingRecordTasks.reserveID()
        let tracker = pendingRecordTasks
        let previousRecord = lastRecordTask
        let recordTask = Task.detached(priority: .utility) { [event, tracker] in
            let packet = packet(from: event)
            await previousRecord?.value
            if let packet {
                await writer.append(packet)
            }
            tracker.finish(id: recordTaskID)
        }
        pendingRecordTasks.attach(recordTask, id: recordTaskID)
        lastRecordTask = recordTask
    }

    @MainActor
    static func flushForShutdown() async {
        while true {
            let tasks = pendingRecordTasks.drainSnapshot()
            if tasks.isEmpty { break }
            for task in tasks {
                await task.value
            }
        }
        await writer.flushForShutdown()
    }

    // MARK: - Shared append primitives

    /// Encode a packet into the newline-terminated JSONL record that gets written to
    /// disk, or `nil` if encoding fails. Shared by the production writer actor and the
    /// synchronous test seam so the on-disk line framing stays identical.
    static func encodedLine(for packet: ReliabilityPacket) -> Data? {
        let data: Data
        do {
            data = try encoderLock.withLock { try encoder.encode(packet) }
        } catch {
            fputs("⚠️ RELIABILITY | failed to encode packet '\(packet.event)': \(error.localizedDescription)\n", stderr)
            return nil
        }
        var lineData = data
        lineData.append(0x0A)
        return lineData
    }

    /// Prepare the reliability log directory + file (tightened to owner-only) and return
    /// an open write handle, or `nil` if preparation failed. Shared by the production
    /// writer actor and the synchronous test seam so the create/rotate/restrict/open
    /// sequence — including `restrictFileToOwnerOnly(at:)` before opening the handle —
    /// stays identical.
    static func openPreparedHandle(at fileURL: URL) -> FileHandle? {
        ObservabilityLogFilePreparation.openPreparedHandle(
            at: fileURL,
            onDirectoryError: { fputs("⚠️ RELIABILITY | failed to create reliability directory: \($0)\n", stderr) },
            onOpenError: { fputs("⚠️ RELIABILITY | failed to open reliability log: \($0)\n", stderr) }
        )
    }

    /// Test seam: synchronously append a single packet to a caller-supplied file using
    /// the exact same prepare/append logic as the production writer actor (the actor
    /// keeps a persistent handle; this opens and closes one per call). Not used on the
    /// production path. Returns `true` if the line was written.
    @discardableResult
    static func appendForTesting(_ packet: ReliabilityPacket, to fileURL: URL) -> Bool {
        guard let lineData = encodedLine(for: packet),
              let handle = openPreparedHandle(at: fileURL) else {
            return false
        }
        defer { try? handle.close() }
        LockedFileAppender.append(lineData, to: handle)
        return true
    }

    static let recentReadByteLimit = 512 * 1024

    /// Parse only a bounded tail. Oversized, torn, or unreadable records can
    /// reduce the result; an empty result does not prove the log is empty.
    static func recentPacketSummaries(limit: Int = defaultRecentLimit, fileURL: URL = defaultFileURL()) -> [String] {
        guard limit > 0, let handle = try? FileHandle(forReadingFrom: fileURL) else { return [] }
        defer { try? handle.close() }
        do {
            let end = try handle.seekToEnd()
            let count = min(end, UInt64(recentReadByteLimit))
            let offset = end - count
            try handle.seek(toOffset: offset)
            guard var data = try handle.read(upToCount: Int(count)) else { return [] }
            if offset > 0 {
                // Discard the first partial row before decoding: the byte
                // boundary may also split a UTF-8 scalar.
                guard let newline = data.firstIndex(of: 0x0A) else { return [] }
                data = Data(data.suffix(from: data.index(after: newline)))
            }
            guard let text = String(data: data, encoding: .utf8) else { return [] }
            return packetSummaries(fromJSONL: text, limit: limit)
        } catch {
            return []
        }
    }

    static func packetSummaries(fromJSONL text: String, limit: Int = defaultRecentLimit) -> [String] {
        guard limit > 0 else { return [] }
        return text
            .split(separator: "\n")
            .suffix(limit)
            .compactMap { line -> String? in
                guard let data = String(line).data(using: .utf8),
                      let packet = try? decoder.decode(ReliabilityPacket.self, from: data) else {
                    return nil
                }
                return packet.summaryLine
            }
    }

    static func packet(from event: ObservabilityEvent) -> ReliabilityPacket? {
        guard let taxonomy = taxonomy(forEngine: event.engine, event: event.event) else { return nil }
        let context = sanitizedReliabilityContext(event.context ?? [:], taxonomy: taxonomy)
        return ReliabilityPacket(
            timestamp: event.timestamp,
            feature: taxonomy.feature,
            stage: taxonomy.stage,
            outcome: outcome(for: taxonomy, context: event.context ?? [:]),
            event: event.event,
            appVersion: event.appVersion,
            osMajor: "\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)",
            context: context
        )
    }

    private struct Taxonomy {
        let feature: String
        let stage: String
        let defaultOutcome: String
        var fallbackFailureKind: String? = nil
    }

    private static func taxonomy(forEngine engine: String, event: String) -> Taxonomy? {
        switch (engine, event) {
        case ("meeting", "meeting_recording_started"):
            return .init(feature: "meeting", stage: "start", defaultOutcome: "success")
        case ("meeting", "meeting_start_failed"),
             ("meeting", "meeting_recording_start_failed"),
             ("meeting", "meeting_start_blocked_permission"):
            return .init(feature: "meeting", stage: "start", defaultOutcome: "failed_retryable")
        case ("meeting", "meeting_recording_stopped"):
            return .init(feature: "meeting", stage: "stop", defaultOutcome: "success")
        case ("meeting", "meeting_recording_cancelled"):
            return .init(feature: "meeting", stage: "stop", defaultOutcome: "cancelled")
        case ("meeting", "meeting_transcript_saved"):
            return .init(feature: "meeting", stage: "save", defaultOutcome: "success")
        case ("meeting", "meeting_transcript_skipped"):
            return .init(feature: "meeting", stage: "transcribe", defaultOutcome: "skipped_expected")
        case ("meeting", "meeting_transcript_failed"):
            return .init(feature: "meeting", stage: "transcribe", defaultOutcome: "failed_retryable")
        case ("meeting", "speaker_finalization_failed"):
            return .init(feature: "meeting", stage: "save", defaultOutcome: "failed_retryable")
        case ("dictation", "dictation_started"):
            return .init(feature: "dictation", stage: "start", defaultOutcome: "success")
        case ("dictation", "dictation_cancelled"):
            return .init(feature: "dictation", stage: "stop", defaultOutcome: "cancelled")
        case ("dictation", "dictation_recording_interrupted"):
            return .init(feature: "dictation", stage: "recording", defaultOutcome: "failed_retryable")
        case ("dictation", "dictation_delivery_completed"):
            return .init(feature: "dictation", stage: "paste_back", defaultOutcome: "success")
        case ("overlay", "dictation_recording_too_short"):
            return .init(feature: "dictation", stage: "transcribe", defaultOutcome: "skipped_expected",
                         fallbackFailureKind: "recording_too_short")
        case ("overlay", "no_voice_input"):
            return .init(feature: "dictation", stage: "transcribe", defaultOutcome: "failed_retryable",
                         fallbackFailureKind: "no_speech")
        case ("overlay", "dictation_timeout"),
             ("overlay", "session_timeout"):
            // The session cap is an expected, informational stop (the audio
            // is saved without paste); it is not a retryable failure.
            return .init(feature: "dictation", stage: "recording", defaultOutcome: "skipped_expected")
        case ("parakeet", "recording_recovered_device_change"),
             ("parakeet", "transcription_recovered"),
             ("parakeet", "zombie_engine_recovered"):
            return .init(feature: "dictation", stage: "device_change", defaultOutcome: "recovered")
        case ("parakeet", "device_change_rewarm_failed"),
             ("parakeet", "device_change_recovery_timeout"):
            return .init(feature: "dictation", stage: "device_change", defaultOutcome: "failed_retryable")
        case ("parakeet", "audio_engine_work_circuit_open"),
             ("dictation", "microphone_start_timeout"):
            return .init(feature: "dictation", stage: "start", defaultOutcome: "failed_retryable")
        case ("parakeet", "transcription_complete"):
            return .init(feature: "dictation", stage: "transcribe", defaultOutcome: "success")
        case ("parakeet", "transcription_empty"):
            return .init(feature: "dictation", stage: "transcribe", defaultOutcome: "failed_retryable",
                         fallbackFailureKind: "empty_transcript")
        case ("parakeet", "transcription_failed"), ("parakeet", "asr_manager_unavailable"):
            return .init(feature: "dictation", stage: "transcribe", defaultOutcome: "failed_retryable",
                         fallbackFailureKind: event)
        case ("app", "unclean_shutdown_detected"):
            return .init(feature: "app", stage: "shutdown", defaultOutcome: "failed_retryable")
        case ("app", "session_stall_detected"):
            return .init(feature: "app", stage: "runtime", defaultOutcome: "failed_retryable")
        default:
            return nil
        }
    }

    private static func outcome(for taxonomy: Taxonomy, context: [String: String]) -> String {
        if taxonomy.feature == "meeting", taxonomy.stage == "stop" {
            switch context["capture_outcome"] {
            case "timed_out", "no_audio":
                return "failed_retryable"
            case "mic_only", "system_only":
                return "degraded_success"
            default:
                break
            }
            if context["stop_timed_out"] == "true" {
                return "failed_retryable"
            }
            // Only a stop whose default is `success` gets a derived verdict.
            // A cancellation discards its files on purpose and must stay
            // `cancelled`; a failed stop already says so.
            if taxonomy.defaultOutcome == "success" {
                // No audio at all is a failure, not a success with an empty
                // context.
                if context["mic_file_present"] == "false", context["system_file_present"] == "false" {
                    return "failed_retryable"
                }
                // The grade is the app's own verdict on the recording; a
                // packet must not say `success` above a `degraded` context.
                if context["capture_quality"] == "degraded" {
                    return "degraded_success"
                }
            }
            // Retained silent PCM cannot prove system capture succeeded. Keep
            // known failures/partial capture above, and do not promote absent
            // signal evidence to `recovered` just because a route changed.
            if context["capture_outcome"] == "system_audio_unverified" {
                return taxonomy.defaultOutcome == "success" ? "unknown" : taxonomy.defaultOutcome
            }
            if intValue(context["audio_gaps"]) > 0 || intValue(context["device_switches"]) > 0 {
                return "recovered"
            }
        }

        if taxonomy.feature == "dictation", taxonomy.stage == "paste_back" {
            switch context["delivery"] {
            case "pasted":
                return "success"
            case "copied":
                return "degraded_success"
            case "failed":
                return "failed_retryable"
            default:
                break
            }
        }

        return taxonomy.defaultOutcome
    }

    private static let reliabilityContextAllowedKeys: Set<String> = [
        "attenuation_kind",
        "auto_send",
        "auto_send_block_reason",
        "auto_send_expected",
        "auto_send_key",
        "build_version",
        "build_channel",
        "build_revision",
        "calendar_granted",
        "capture_quality",
        "capture_outcome",
        "captured_input_volume_before",
        "captured_input_volume_changed",
        "captured_input_volume_dropped",
        "captured_input_volume_during",
        "crash_reporting_enabled",
        "default_input_volume_after",
        "default_input_volume_before",
        "default_input_volume_changed",
        "default_input_volume_dropped",
        "default_input_volume_during",
        "default_input_class",
        "default_output_volume_after",
        "default_output_volume_before",
        "default_output_volume_changed",
        "default_output_volume_dropped",
        "default_output_volume_during",
        "default_output_class",
        "default_system_output_volume_after",
        "default_system_output_volume_before",
        "default_system_output_volume_changed",
        "default_system_output_volume_dropped",
        "default_system_output_volume_during",
        "delivery",
        "display_status",
        "clipboard_snapshot_cause",
        "failure_kind",
        "work_source",
        "work_step",
        "inflight_bucket",
        "format_ready",
        "hfp_suspected",
        "input_channels",
        "input_device_class",
        "input_rate_hz",
        "input_volume_scalar_available",
        "meeting_state",
        "mic_backend",
        "mic_boost_prompt",
        "mic_file_present",
        "mic_processing",
        "mic_processed_peak",
        "mic_raw_peak",
        "mic_recovering",
        "microphone_status",
        "output_ducking_detected",
        "capture_health_scope",
        "cross_app_capture_status",
        "output_ducking_measurement",
        "output_channels",
        "output_device_class",
        "output_rate_hz",
        "pasteback_granted",
        "pinned_mic_dropped_callback_bucket",
        "pinned_mic_gap_bucket",
        "pinned_mic_padded_bucket",
        "pinned_mic_restart_bucket",
        "quiet_mic_recovered",
        "quiet_mic_unrecovered",
        "quality_reason",
        "reason",
        "realtime_agc",
        "recovering",
        "recovery_attempt_bucket",
        "recovery_latency_bucket",
        "route_shape",
        "sample_flow_started",
        "selected_input_class",
        "selection_overrode_default",
        "selection_reason",
        "start_failure_cause",
        "start_failure_stage",
        "session_active",
        "session_duration_bucket",
        "session_kind",
        "session_stage",
        "stt_model",
        "stop_timed_out",
        "system_audio_recording_granted",
        "system_peak",
        "system_backend",
        "system_failed",
        "system_file_present",
        "system_output_device_class",
        "system_output_rate_hz",
        "system_rate_hz",
        "system_status",
        "target_confirmation_mode",
        "trigger",
        "voice_processing",
        "voice_processing_active",
        "voice_processing_start_fallback",
    ]

    private static func sanitizedReliabilityContext(_ context: [String: String], taxonomy: Taxonomy) -> [String: String] {
        var safe: [String: String] = [
            "feature": taxonomy.feature,
            "stage": taxonomy.stage,
        ]


        for (key, value) in context where reliabilityContextAllowedKeys.contains(key) {
            guard WorkCircuitDiagnostics.allows(key: key, value: value) else { continue }
            let sanitized = AnalyticsPayloadSanitizer.sanitizeText(value)
            if !sanitized.isEmpty {
                safe[key] = sanitized
            }
        }

        if let durationBucket = AnalyticsReporter.durationBucket(fromMilliseconds: context["duration_ms"]) {
            safe["duration_bucket"] = durationBucket
        }
        if let queueDepth = context["queue_depth"] {
            safe["queue_depth_bucket"] = AnalyticsReporter.queueDepthBucket(intValue(queueDepth))
        }
        if let words = context["words"] {
            safe["word_count_bucket"] = AnalyticsReporter.wordCountBucket(intValue(words))
        }
        if let gaps = context["audio_gaps"] {
            safe["gap_count_bucket"] = AnalyticsReporter.countBucket(intValue(gaps))
        }
        if let switches = context["device_switches"] ?? context["route_change_count"] {
            safe["route_change_count_bucket"] = AnalyticsReporter.countBucket(intValue(switches))
        }
        if let systemFilePresent = context["system_file_present"] {
            safe["system_stream_present"] = systemFilePresent == "true" ? "true" : "false"
        }
        if let fallback = taxonomy.fallbackFailureKind,
           TelemetryContext.category(safe["failure_kind"]) == nil || safe["failure_kind"] == "unknown" {
            safe["failure_kind"] = fallback
        } else if taxonomy.defaultOutcome.hasPrefix("failed"), safe["failure_kind"] == nil {
            safe["failure_kind"] = "unknown"
        }

        return safe
    }

    private static func intValue(_ value: String?) -> Int {
        guard let value,
              let intValue = Int(value) else {
            return 0
        }
        return intValue
    }
}

private final class PendingReliabilityTaskTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Int: Task<Void, Never>?] = [:]
    private var nextID = 0

    func reserveID() -> Int {
        lock.withLock {
            let id = nextID
            nextID += 1
            tasks[id] = .some(nil)
            return id
        }
    }

    func attach(_ task: Task<Void, Never>, id: Int) {
        lock.withLock {
            if tasks.index(forKey: id) != nil {
                tasks[id] = .some(task)
            }
        }
    }

    func finish(id: Int) {
        lock.withLock {
            _ = tasks.removeValue(forKey: id)
        }
    }

    func drainSnapshot() -> [Task<Void, Never>] {
        lock.withLock {
            var snapshot: [Task<Void, Never>] = []
            snapshot.reserveCapacity(tasks.count)
            var keysToRemove: [Int] = []
            for (id, maybeTask) in tasks {
                if let task = maybeTask {
                    snapshot.append(task)
                    keysToRemove.append(id)
                }
            }
            for id in keysToRemove {
                tasks.removeValue(forKey: id)
            }
            return snapshot
        }
    }
}
