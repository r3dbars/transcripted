import Foundation

/// Stable, persistable classification of a pipeline failure.
///
/// This is the single source of truth for "what kind of failure was this"
/// once a typed `PipelineError` (or an error `TranscriptionTaskManager` can
/// otherwise classify) is in hand. It replaces re-deriving the same meaning
/// from `errorMessage` strings in multiple independent places.
///
/// Cases mirror the buckets `TranscriptionTaskManager.safeFailureDiagnosticMessage`
/// already distinguishes (see its switch over `PipelineError` plus its text
/// fallback), because that is the one place a typed Swift `Error` is still in
/// hand when a failure is classified. Downstream consumers such as
/// `MeetingFailureKind` fold these into their own broader taxonomy — which
/// also covers failure sources (permission gates, import preparation, stop
/// timeouts, ...) that never produce a `PipelineError` and so never populate
/// this field; those stay on the legacy string-matching fallback.
///
/// Raw values are persisted (`FailedTranscription.errorKind`) and must stay
/// stable — do not rename or reuse a raw value for a different meaning.
public enum PipelineErrorKind: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case transcriptionAlreadyInProgress = "transcription_already_in_progress"
    case missingSystemAudio = "missing_system_audio"
    case recordingTooShort = "recording_too_short"
    case emptyAudioFile = "empty_audio_file"
    case noSpeechDetected = "no_speech_detected"
    case invalidAudioFormat = "invalid_audio_format"
    case microphoneAudioUnusable = "microphone_audio_unusable"
    case saveFailed = "save_failed"
    case modelNotLoaded = "model_not_loaded"
    case diarizationFailed = "diarization_failed"
    case transcriptionInferenceFailed = "transcription_inference_failed"
    case pipelineFailed = "pipeline_failed"

    /// Whether this failure could succeed if retried, independent of
    /// message text. Mirrors `PipelineError.isRetryable`.
    public var isRetryable: Bool {
        switch self {
        case .emptyAudioFile, .microphoneAudioUnusable, .noSpeechDetected, .recordingTooShort, .invalidAudioFormat, .missingSystemAudio:
            return false
        case .transcriptionAlreadyInProgress, .modelNotLoaded, .diarizationFailed, .transcriptionInferenceFailed, .saveFailed, .pipelineFailed:
            return true
        }
    }

    /// Whether this failure describes **one capture source** breaking rather
    /// than the recording having nothing in it to transcribe.
    ///
    /// This is deliberately a different question from `isRetryable`. That
    /// property answers "was the error itself transient", which is what the
    /// pipeline needs while an error is in flight. A *saved* failed row is a
    /// different situation: the audio is still on disk, and the current
    /// pipeline drops an unusable microphone and continues with whatever else
    /// survived (`TranscriptionPipeline` — an unreadable or silent mic track
    /// becomes a system-audio-only run, not a thrown error).
    ///
    /// So a row labelled `microphoneAudioUnusable` is very often transcribable
    /// today even though the error was correctly classified as permanent when
    /// it was thrown by an older build. This property stays false for
    /// `noSpeechDetected` and `recordingTooShort` because neither names a
    /// recoverable source. Saved `noSpeechDetected` rows still offer Try
    /// again through `offersRetryForSavedAudio`, since "no speech" is a
    /// judgment about words, not proof the audio is empty.
    public var describesRecoverableSource: Bool {
        switch self {
        case .emptyAudioFile, .microphoneAudioUnusable, .invalidAudioFormat, .missingSystemAudio:
            return true
        case .noSpeechDetected, .recordingTooShort:
            return false
        case .transcriptionAlreadyInProgress, .modelNotLoaded, .diarizationFailed, .transcriptionInferenceFailed, .saveFailed, .pipelineFailed:
            return false
        }
    }

    /// Whether a *saved* failed row of this kind should offer Try Again.
    ///
    /// Everything retryable or recoverable qualifies, plus
    /// `noSpeechDetected`. "No speech found" is a judgment about the words,
    /// not the audio: short answers the old pipeline dropped, voices its
    /// speech detector missed, or a different model or language can all turn
    /// the same saved audio into a transcript. Whether the audio holds any
    /// sound at all is answered separately by `FailedRecordingSignalProbe`,
    /// and hosts hide the action when that probe reports silence.
    /// `recordingTooShort` stays permanent: there is no audio to try again.
    public var offersRetryForSavedAudio: Bool {
        isRetryable || describesRecoverableSource || self == .noSpeechDetected
    }
}

/// Represents a transcription that failed and can be retried
public struct FailedTranscription: Identifiable, Codable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let recordingDate: Date?
    public var micAudioURL: URL
    public var systemAudioURL: URL?
    public var errorMessage: String
    public let meetingTitle: String?
    public let sourceApp: String?
    public var retryCount: Int
    public var lastRetryDate: Date?
    /// Typed classification captured at the point the original error was thrown.
    /// `nil` for entries persisted before this field existed, or for failures
    /// that never carried a typed `PipelineError` (e.g. permission/import
    /// failures) — those keep classifying through the legacy string fallback.
    public var errorKind: PipelineErrorKind?
    /// Whether the original live recorded job asked the mic channel to be
    /// diarized into multiple local speakers. Imports stay `false` (they are
    /// system-channel). Missing on pre-field rows and decoded as `false`.
    public let splitLocalSpeakers: Bool
    public let languageSelection: TranscriptionLanguageSelection
    /// The user picked "Record Just My Mic", so the missing or silent system
    /// track was their choice. A retry marks the saved meeting mic-only
    /// instead of degraded. Missing on older rows and decoded as `false`.
    public let micOnlyByChoice: Bool
    /// Content-derived identity retained when an imported job fails before save.
    public var confirmationMeetingId: UUID?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        recordingDate: Date? = nil,
        micAudioURL: URL,
        systemAudioURL: URL?,
        errorMessage: String,
        meetingTitle: String? = nil,
        sourceApp: String? = nil,
        retryCount: Int = 0,
        lastRetryDate: Date? = nil,
        errorKind: PipelineErrorKind? = nil,
        splitLocalSpeakers: Bool = false,
        languageSelection: TranscriptionLanguageSelection = .automatic,
        micOnlyByChoice: Bool = false,
        confirmationMeetingId: UUID? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.recordingDate = recordingDate
        self.micAudioURL = micAudioURL
        self.systemAudioURL = systemAudioURL
        self.errorMessage = errorMessage
        self.meetingTitle = meetingTitle
        self.sourceApp = sourceApp
        self.retryCount = retryCount
        self.lastRetryDate = lastRetryDate
        self.errorKind = errorKind
        self.splitLocalSpeakers = splitLocalSpeakers
        self.languageSelection = languageSelection
        self.micOnlyByChoice = micOnlyByChoice
        self.confirmationMeetingId = confirmationMeetingId
    }

    enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case recordingDate
        case micAudioURL
        case systemAudioURL
        case errorMessage
        case meetingTitle
        case sourceApp
        case retryCount
        case lastRetryDate
        case errorKind
        case splitLocalSpeakers
        case languageSelection
        case micOnlyByChoice
        case confirmationMeetingId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        recordingDate = try container.decodeIfPresent(Date.self, forKey: .recordingDate)
        micAudioURL = try container.decode(URL.self, forKey: .micAudioURL)
        systemAudioURL = try container.decodeIfPresent(URL.self, forKey: .systemAudioURL)
        errorMessage = try container.decode(String.self, forKey: .errorMessage)
        meetingTitle = try container.decodeIfPresent(String.self, forKey: .meetingTitle)
        sourceApp = try container.decodeIfPresent(String.self, forKey: .sourceApp)
        retryCount = try container.decodeIfPresent(Int.self, forKey: .retryCount) ?? 0
        lastRetryDate = try container.decodeIfPresent(Date.self, forKey: .lastRetryDate)
        errorKind = try container.decodeIfPresent(PipelineErrorKind.self, forKey: .errorKind)
        splitLocalSpeakers = try container.decodeIfPresent(Bool.self, forKey: .splitLocalSpeakers) ?? false
        languageSelection = try container.decodeIfPresent(TranscriptionLanguageSelection.self, forKey: .languageSelection) ?? .automatic
        micOnlyByChoice = try container.decodeIfPresent(Bool.self, forKey: .micOnlyByChoice) ?? false
        confirmationMeetingId = try container.decodeIfPresent(UUID.self, forKey: .confirmationMeetingId)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encodeIfPresent(recordingDate, forKey: .recordingDate)
        try container.encode(micAudioURL, forKey: .micAudioURL)
        try container.encodeIfPresent(systemAudioURL, forKey: .systemAudioURL)
        try container.encode(errorMessage, forKey: .errorMessage)
        try container.encodeIfPresent(meetingTitle, forKey: .meetingTitle)
        try container.encodeIfPresent(sourceApp, forKey: .sourceApp)
        try container.encode(retryCount, forKey: .retryCount)
        try container.encodeIfPresent(lastRetryDate, forKey: .lastRetryDate)
        try container.encodeIfPresent(errorKind, forKey: .errorKind)
        try container.encodeIfPresent(confirmationMeetingId, forKey: .confirmationMeetingId)
        try container.encode(splitLocalSpeakers, forKey: .splitLocalSpeakers)
        try container.encode(languageSelection, forKey: .languageSelection)
        if micOnlyByChoice {
            try container.encode(micOnlyByChoice, forKey: .micOnlyByChoice)
        }
    }

    /// Returns a user-friendly formatted timestamp
    public var formattedTimestamp: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: timestamp)
    }

    /// Returns a short error summary for display
    public var shortErrorMessage: String {
        // Truncate long error messages
        if errorMessage.count > 100 {
            return String(errorMessage.prefix(97)) + "..."
        }
        return errorMessage
    }

    /// Whether this row is worth offering a retry for.
    ///
    /// A saved failed row still has its audio on disk, so the question is not
    /// "was the original error transient" but "could the current pipeline make
    /// a transcript out of what survived". Single-source failures qualify
    /// (see `PipelineErrorKind.describesRecoverableSource`), and so does "No
    /// speech found" (see `PipelineErrorKind.offersRetryForSavedAudio`);
    /// recordings too short to hold anything do not.
    ///
    /// This intentionally does not inspect the audio itself — it must stay
    /// cheap enough to evaluate on every list refresh. Whether the surviving
    /// files actually contain audible signal is answered separately and
    /// asynchronously by `FailedRecordingSignalProbe`, and callers gate the
    /// retry affordance on both.
    ///
    /// Uses the typed `errorKind` when available (captured at throw time).
    /// Legacy fallback: keyword matching for entries persisted before typed
    /// errors were introduced, used only when `errorKind` is nil.
    public var isRetryable: Bool {
        if let errorKind {
            return errorKind.offersRetryForSavedAudio
        }
        return legacyIsRetryable
    }

    /// Legacy fallback: keyword matching for pre-typed-error entries.
    ///
    /// These rows are the main reason this policy changed. They were written by
    /// builds whose pipeline aborted when one capture source broke, so their
    /// messages describe a limitation that no longer exists — a row saying the
    /// microphone was unusable is usually sitting on perfectly good system
    /// audio. Only the too-short messages stay permanent.
    private var legacyIsRetryable: Bool {
        if let kind = legacyErrorKind {
            return kind.offersRetryForSavedAudio
        }
        let permanent = [
            "at least 1 second",
            "Recording too short"
        ]
        return !permanent.contains(where: { errorMessage.localizedCaseInsensitiveContains($0) })
    }

    /// Legacy fallback: reconstruct the failure classification from the stored
    /// message via keyword matching. Returns nil for legacy entries that don't
    /// match any known pattern. Used only when `errorKind` is nil.
    private var legacyErrorKind: PipelineErrorKind? {
        let normalized = errorMessage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if normalized.contains("no samples recorded") || normalized.contains("empty audio file") {
            return .emptyAudioFile
        }
        if normalized.contains("microphone audio was not usable") {
            return .microphoneAudioUnusable
        }
        if normalized.contains("no speech detected") || normalized.contains("no speech was found") {
            return .noSpeechDetected
        }
        if Self.isRecordingTooShortMessage(normalized) {
            return .recordingTooShort
        }
        if normalized.contains("invalid audio") {
            return .invalidAudioFormat
        }
        if normalized.contains("system audio is required")
            || normalized.contains("system audio recording") {
            return .missingSystemAudio
        }
        if normalized.contains("model not loaded") {
            return .modelNotLoaded
        }
        if normalized.contains("failed to save") {
            return .saveFailed
        }
        return nil
    }

    private static func isRecordingTooShortMessage(_ message: String) -> Bool {
        let mentionsAudioMinimum = (
            message.contains("at least 1 second")
                || message.contains("at least 2 seconds")
                || message.contains("at least one second")
                || message.contains("at least two seconds")
        ) && (message.contains("audio") || message.contains("recording"))
        let mentionsTooShortAudio = (
            message.contains("audio file is too short")
                || message.contains("saved audio is too short")
                || message.contains("audio is too short")
                || message.contains("recording is too short")
                || message.contains("too short to transcribe")
        )

        return message.contains("recording too short") || mentionsTooShortAudio || mentionsAudioMinimum
    }

    /// Checks if any surviving regular audio file still exists on disk.
    /// A missing counterpart (placeholder mic, dropped system track) must not
    /// hide retry when the other file is still there.
    ///
    /// The silent microphone placeholder is a real file, but on its own it
    /// can only ever transcribe to "no speech detected", so a row whose
    /// system track is gone would otherwise return to the queue after every
    /// retry, forever. The placeholder keeps a row retryable only alongside
    /// a surviving system track.
    public func audioFilesExist() -> Bool {
        (!Self.isMicrophonePlaceholder(micAudioURL) && isSurvivingRegularFile(micAudioURL))
            || (systemAudioURL.map(isSurvivingRegularFile) ?? false)
    }

    /// Matches only the placeholder names the pipeline generates:
    /// `microphone_placeholder`, `microphone_placeholder_<UUID>`, and either
    /// with the archiver's numeric `-N` collision suffix, in any extension the
    /// failed-audio compressor may later give them. A genuine recording that
    /// merely starts with the same words (`microphone_placeholder_interview`)
    /// is not a placeholder.
    public static func isMicrophonePlaceholder(_ url: URL) -> Bool {
        let stem = url.deletingPathExtension().lastPathComponent
        return stem.range(of: placeholderStemPattern, options: .regularExpression) != nil
    }

    private static let placeholderStemPattern =
        "^microphone_placeholder(_[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})?(-[0-9]+)?$"

    private func isSurvivingRegularFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        return !isDirectory.boolValue
    }

    /// Returns the total size of audio files in bytes
    public func totalAudioSize() -> Int64? {
        var totalSize: Int64 = 0

        do {
            let micAttributes = try FileManager.default.attributesOfItem(atPath: micAudioURL.path)
            if let micSize = micAttributes[.size] as? Int64 {
                totalSize += micSize
            }

            if let systemURL = systemAudioURL {
                let systemAttributes = try FileManager.default.attributesOfItem(atPath: systemURL.path)
                if let systemSize = systemAttributes[.size] as? Int64 {
                    totalSize += systemSize
                }
            }

            return totalSize
        } catch {
            return nil
        }
    }

    /// Returns formatted file size string (e.g., "25.3 MB")
    public var formattedFileSize: String {
        guard let bytes = totalAudioSize() else { return "Unknown" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
