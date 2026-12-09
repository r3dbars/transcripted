import Foundation

/// Opt-in "skip meetings with no real talk": decides, from what Phase 1
/// transcription found, whether a live meeting held enough speech to keep.
/// The rule is "when in doubt, keep": a meeting is dropped only when the
/// speech is under the person's minimum AND capture and transcription were
/// healthy, so a short total can't come from a broken track. The decisions
/// are pure so every case is tested without audio or models.
public enum LowSpeechSkipGate {
    /// Pauses this short between two stretches of talk count as talk. It
    /// matches the pipeline's merge of one speaker's turns (1.5 s), applied
    /// across speakers too, which can only count more speech, never less.
    public static let bridgedPause: TimeInterval = 1.5

    /// Seconds with at least one voice talking. Overlapping or touching
    /// ranges count once, so two people talking over each other are not
    /// counted twice; gaps up to `bridgingPausesUpTo` count as talk.
    public static func speechSeconds(
        ofSpans spans: [(start: TimeInterval, end: TimeInterval)],
        bridgingPausesUpTo gap: TimeInterval = 0
    ) -> TimeInterval {
        let ranges = spans
            .filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }
            .sorted { $0.start < $1.start }
        guard var current = ranges.first else { return 0 }
        var total: TimeInterval = 0
        for range in ranges.dropFirst() {
            if range.start <= current.end + max(0, gap) {
                current.end = max(current.end, range.end)
            } else {
                total += current.end - current.start
                current = range
            }
        }
        return total + (current.end - current.start)
    }

    /// `speechSeconds(ofSpans:)` over the utterances' own time ranges.
    public static func speechSeconds(of utterances: [TranscriptionUtterance]) -> TimeInterval {
        speechSeconds(ofSpans: utterances.map { (start: $0.start, end: $0.end) })
    }

    /// True only when the setting is on (`minimum` non-nil) and the speech is
    /// strictly under it. Exactly the minimum keeps the meeting.
    public static func shouldSkip(speechSeconds: TimeInterval, minimum: TimeInterval?) -> Bool {
        guard let minimum, minimum > 0 else { return false }
        return speechSeconds < minimum
    }

    /// What Phase 1 knows right before its first speaker-directory write.
    public struct Evidence: Sendable {
        public var speechSpans: [(start: TimeInterval, end: TimeInterval)]
        public var microphoneOutcome: TranscriptionResult.MicrophoneAudioOutcome
        public var systemOutcome: TranscriptionResult.SystemAudioOutcome
        /// Speech regions STT dropped (too short, or no words). Any of them
        /// might be a missed word, so any at all keeps the meeting.
        public var droppedSegments: Int
        /// Speech of a second or more that STT returned no words for, on a
        /// track that may have words elsewhere: a partial STT miss. Any at
        /// all keeps the meeting.
        public var unrecognizedSpeechSegments: Int
        public var microphoneHasWords: Bool
        public var systemHasWords: Bool

        public init(
            speechSpans: [(start: TimeInterval, end: TimeInterval)],
            microphoneOutcome: TranscriptionResult.MicrophoneAudioOutcome,
            systemOutcome: TranscriptionResult.SystemAudioOutcome,
            droppedSegments: Int,
            unrecognizedSpeechSegments: Int = 0,
            microphoneHasWords: Bool,
            systemHasWords: Bool
        ) {
            self.speechSpans = speechSpans
            self.microphoneOutcome = microphoneOutcome
            self.systemOutcome = systemOutcome
            self.droppedSegments = droppedSegments
            self.unrecognizedSpeechSegments = unrecognizedSpeechSegments
            self.microphoneHasWords = microphoneHasWords
            self.systemHasWords = systemHasWords
        }

        public var speechSeconds: TimeInterval {
            LowSpeechSkipGate.speechSeconds(ofSpans: speechSpans, bridgingPausesUpTo: LowSpeechSkipGate.bridgedPause)
        }
    }

    /// Whether capture and transcription were healthy enough that a short
    /// speech total can be trusted. Any of these keeps the meeting:
    /// - a capture report with gaps, device switches, a degraded grade, a
    ///   missing or unusable track, an unmeasured grade, or a mic turned
    ///   down by a call app;
    /// - no call track when the person didn't choose mic-only;
    /// - a track Phase 1 marked unusable (failed to decode, no signal, or a
    ///   mic whose diarizer or STT threw and was dropped);
    /// - any dropped speech region, or speech STT returned no words for.
    /// The caller still checks tracks with no words for speech-like sound.
    public static func captureAllowsSkip(
        _ evidence: Evidence,
        healthInfo: RecordingHealthInfo?,
        hasMicrophoneTrack: Bool,
        hasSystemTrack: Bool
    ) -> Bool {
        guard TranscriptionTaskManager.hasCleanCaptureHealth(healthInfo),
              healthInfo?.micAttenuatedByCallApp != true,
              healthInfo?.captureGradeUnmeasured != true else { return false }
        guard hasMicrophoneTrack else { return false }
        guard hasSystemTrack || healthInfo?.systemAudioSkippedByChoice == true else { return false }
        guard evidence.microphoneOutcome == .usable,
              evidence.systemOutcome != .unusable else { return false }
        return evidence.droppedSegments == 0 && evidence.unrecognizedSpeechSegments == 0
    }
}

/// The minimum a live meeting was started with, plus what Core needs to
/// judge its capture. Built by the runner only for live recordings started
/// with a minimum; imports and retries never carry one.
struct LowSpeechSkipCheck: Sendable {
    let minimumSeconds: TimeInterval
    let healthInfo: RecordingHealthInfo?
    let micURL: URL?
    let systemURL: URL?

    init?(minimumSeconds: TimeInterval?, healthInfo: RecordingHealthInfo?, micURL: URL?, systemURL: URL?) {
        guard let minimumSeconds, minimumSeconds > 0 else { return nil }
        self.minimumSeconds = minimumSeconds
        self.healthInfo = healthInfo
        self.micURL = micURL
        self.systemURL = systemURL
    }

    /// Throws `LowSpeechSkip` only when the meeting is under the minimum,
    /// capture was healthy, and no track that produced no words holds sound
    /// that rises and falls like a voice (quiet remote speech the diarizer
    /// missed, for one). Otherwise returns and the meeting is kept.
    func enforce(
        _ evidence: LowSpeechSkipGate.Evidence,
        tracksHaveSpeechLikeSignal: ([URL]) -> Bool = TranscriptionTaskManager.tracksHaveSpeechLikeSignal
    ) throws {
        let seconds = evidence.speechSeconds
        guard LowSpeechSkipGate.shouldSkip(speechSeconds: seconds, minimum: minimumSeconds) else { return }
        guard LowSpeechSkipGate.captureAllowsSkip(
            evidence,
            healthInfo: healthInfo,
            hasMicrophoneTrack: micURL != nil,
            hasSystemTrack: systemURL != nil
        ) else {
            AppLogger.pipeline.info("Kept a low-speech meeting: capture or transcription was not clean")
            return
        }
        var silentTracks: [URL] = []
        if let micURL, !evidence.microphoneHasWords { silentTracks.append(micURL) }
        if let systemURL, !evidence.systemHasWords { silentTracks.append(systemURL) }
        guard silentTracks.isEmpty || !tracksHaveSpeechLikeSignal(silentTracks) else {
            AppLogger.pipeline.info("Kept a low-speech meeting: a track with no words still sounds like speech")
            return
        }
        throw LowSpeechSkip(speechSeconds: seconds, minimumSeconds: minimumSeconds)
    }
}

/// Thrown from Phase 1, before any speaker-directory write, when a live
/// meeting held less speech than the person's minimum and its capture was
/// clean. Carries no content; the task manager turns it into a quiet discard.
struct LowSpeechSkip: Error {
    let speechSeconds: TimeInterval
    let minimumSeconds: TimeInterval
}

extension Transcription {
    /// Phase 1's hook, called after every STT stage and sweep and before the
    /// first speaker-directory write, so a skipped meeting changes no voice
    /// profile. A nil check (switch off, import, retry) does nothing.
    nonisolated static func enforceLowSpeechSkip(
        _ check: LowSpeechSkipCheck?,
        systemSegments: [(segment: SpeakerSegment, text: String)] = [],
        systemUtterances: [TranscriptionUtterance] = [],
        micUtterances: [TranscriptionUtterance],
        micPlan: MicChannelPlan?,
        outcomes: (TranscriptionResult.MicrophoneAudioOutcome, TranscriptionResult.SystemAudioOutcome),
        droppedSegments: Int,
        unrecognizedSpeechSegments: Int = 0
    ) throws {
        guard let check else { return }
        let micPlanSegments = micPlan?.transcribedSegments.map(\.segment) ?? []
        let spans = systemSegments.map { (start: $0.segment.startTime, end: $0.segment.endTime) }
            + micPlanSegments.map { (start: $0.startTime, end: $0.endTime) }
            + (systemUtterances + micUtterances).map { (start: $0.start, end: $0.end) }
        try check.enforce(LowSpeechSkipGate.Evidence(
            speechSpans: spans,
            microphoneOutcome: outcomes.0,
            systemOutcome: outcomes.1,
            droppedSegments: droppedSegments,
            unrecognizedSpeechSegments: unrecognizedSpeechSegments,
            microphoneHasWords: !micUtterances.isEmpty || !micPlanSegments.isEmpty,
            systemHasWords: !systemSegments.isEmpty || !systemUtterances.isEmpty
        ))
    }
}

extension Transcription {
    /// Whether a mic piece cut on silence (not by the diarizer) that STT
    /// returned no words for still rises and falls like a voice: a missed
    /// word, not steady room noise. Only then does it keep the meeting.
    nonisolated static func isUnrecognizedSpeech(_ samples: [Float]) -> Bool {
        AudioSignalRecovery.hasSpeechLikeModulation(samples: samples, sampleRate: 16_000)
    }
}

extension TranscriptionTaskManager {
    /// Deletes a skipped meeting's scratch audio (only inside the roots the
    /// app owns) and journal. Off the main actor: the files can be large.
    nonisolated func removeLowSpeechScratch(micURL: URL?, systemURL: URL?) {
        if let micURL {
            removeRecordingFile(micURL, label: "low-speech mic recording")
        }
        if let systemURL {
            removeRecordingFile(systemURL, label: "low-speech system recording")
        }
        MeetingRecordingJournalStore.removeJournal(
            micAudioURL: micURL,
            systemAudioURL: systemURL,
            allowedRoots: cleanupDirectories
        )
    }

    /// Publishes `.skippedLowSpeech`, with the minimum Core actually used in
    /// `lastLowSpeechSkipMinimumSeconds` so the host never shows a later edit
    /// of the setting. Keeps no failed row and no transcript.
    func publishLowSpeechSkip(minimumSeconds: TimeInterval) {
        lastLowSpeechSkipMinimumSeconds = Int(minimumSeconds.rounded())
        AppLogger.pipeline.info("Skipped a meeting with too little speech")
        publishNonFailureStatus(.skippedLowSpeech)
        scheduleStatusReset(delay: 3)
    }
}
