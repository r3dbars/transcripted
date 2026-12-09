import Foundation

/// Opt-in "skip meetings with no real talk": decides whether a live meeting
/// held enough speech to keep. Speech is measured from the audio itself (the
/// speech detectors' segments and the mic's loudness frames), never from what
/// speech-to-text read, so STT returning little or nothing can't cause a
/// skip. The rule is "when in doubt, keep": a meeting is dropped only when
/// that detected speech is under the person's minimum AND capture was
/// healthy. The decisions are pure so every case is tested without audio or
/// models.
public enum LowSpeechSkipGate {
    public typealias Span = (start: TimeInterval, end: TimeInterval)

    /// Pauses this short between two stretches of talk count as talk. It
    /// matches the pipeline's merge of one speaker's turns (1.5 s).
    public static let bridgedPause: TimeInterval = 1.5

    /// Seconds with at least one voice talking. Overlapping or touching
    /// ranges count once, so two people talking over each other are not
    /// counted twice; gaps up to `bridgingPausesUpTo` count as talk.
    public static func speechSeconds(
        ofSpans spans: [Span],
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

    /// Where the audio itself showed speech on each track: the diarizers'
    /// segments (kept even when STT read nothing in them), the last-chance
    /// pass's speech pieces, and the mic's loud frames. Words STT read are
    /// added on top, so they can only raise the total.
    public struct DetectedSpeech: Sendable {
        public var mic: [Span]
        public var system: [Span]

        public init(mic: [Span] = [], system: [Span] = []) {
            self.mic = mic
            self.system = system
        }
    }

    /// What Phase 1 knows right before its first speaker-directory write.
    public struct Evidence: Sendable {
        public var speech: DetectedSpeech
        public var microphoneOutcome: TranscriptionResult.MicrophoneAudioOutcome
        public var systemOutcome: TranscriptionResult.SystemAudioOutcome
        /// Speech regions STT never got to read (too short or too faint to
        /// prepare). Any of them might be a missed word, so any at all keeps
        /// the meeting.
        public var droppedSegments: Int

        public init(
            speech: DetectedSpeech,
            microphoneOutcome: TranscriptionResult.MicrophoneAudioOutcome,
            systemOutcome: TranscriptionResult.SystemAudioOutcome,
            droppedSegments: Int
        ) {
            self.speech = speech
            self.microphoneOutcome = microphoneOutcome
            self.systemOutcome = systemOutcome
            self.droppedSegments = droppedSegments
        }

        /// Each track's detected speech, pauses up to `bridgedPause` bridged,
        /// summed across tracks. Summing (not overlapping the tracks) can
        /// only count more, so it errs toward keeping.
        public var speechSeconds: TimeInterval {
            LowSpeechSkipGate.speechSeconds(ofSpans: speech.mic, bridgingPausesUpTo: LowSpeechSkipGate.bridgedPause)
                + LowSpeechSkipGate.speechSeconds(ofSpans: speech.system, bridgingPausesUpTo: LowSpeechSkipGate.bridgedPause)
        }
    }

    /// Whether capture was healthy enough that a short speech total can be
    /// trusted. Any of these keeps the meeting:
    /// - a capture report with gaps, device switches, a degraded grade, a
    ///   missing or unusable track, an unmeasured grade, or a mic turned
    ///   down by a call app;
    /// - no call track when the person didn't choose mic-only;
    /// - a track Phase 1 marked unusable (failed to decode, no signal, or a
    ///   mic whose diarizer or STT threw and was dropped);
    /// - any dropped speech region.
    /// The caller then scans every track's waveform for sound that rises and
    /// falls like a voice and counts it too (`LowSpeechSkipCheck.enforce`).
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
        return evidence.droppedSegments == 0
    }

    /// The time ranges of diarizer segments, whatever STT later read in them.
    static func spans(of segments: [SpeakerSegment]) -> [Span] {
        segments.map { (start: $0.startTime, end: $0.endTime) }
    }
}

extension MeetingMicActivity {
    /// Every 100 ms frame at or above the mic's speech threshold (the one the
    /// silence splitter uses), as a time range. Measured on the raw track, so
    /// it doesn't depend on any speech detector or STT.
    nonisolated var activeSpans: [LowSpeechSkipGate.Span] {
        energyPerFrame.indices.compactMap { frame in
            guard energyPerFrame[frame] >= activeThreshold else { return nil }
            return (start: Double(frame) * Self.frameDuration, end: Double(frame + 1) * Self.frameDuration)
        }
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

    /// The longest recording the skip may ever delete (a product default).
    /// Anything longer is kept whatever its speech total: a backstop so a
    /// forgotten multi-hour recording is never lost to a wrong scan.
    static let maximumSkippableDuration: TimeInterval = 20 * 60

    /// Throws `LowSpeechSkip` only when the detected speech is under the
    /// minimum, capture was healthy, no track is longer than
    /// `maximumSkippableDuration`, and a waveform scan of every track agrees.
    /// The scan (`SpeechLikeTrackScanner`: 30 ms frames over each 30 s
    /// window's own quiet floor, or at a steady speech level) catches speech
    /// the detectors miss: quiet remote voices the diarizer only partly
    /// heard, quiet mic speech under the fixed speech threshold, quiet talk
    /// next to one loud knock or a louder voice, and continuous or compressed
    /// speech. Its spans are added to each track's detected speech before the
    /// minimum is checked again. A track with no detected speech that the
    /// scan hears anything on, or a track the scan can't fully read, keeps
    /// the meeting outright. Runs only when a meeting is about to be dropped,
    /// so kept meetings read no audio.
    func enforce(
        _ evidence: LowSpeechSkipGate.Evidence,
        scanTrack: (URL) -> SpeechLikeTrackScanner.Scan? = LowSpeechSkipCheck.scanTrack(_:)
    ) throws {
        guard LowSpeechSkipGate.shouldSkip(speechSeconds: evidence.speechSeconds, minimum: minimumSeconds) else { return }
        guard LowSpeechSkipGate.captureAllowsSkip(
            evidence,
            healthInfo: healthInfo,
            hasMicrophoneTrack: micURL != nil,
            hasSystemTrack: systemURL != nil
        ) else {
            AppLogger.pipeline.info("Kept a low-speech meeting: capture was not clean")
            return
        }
        var scanned = evidence
        for (url, isMic) in [(micURL, true), (systemURL, false)] {
            guard let url else { continue }
            guard let scan = scanTrack(url) else {
                AppLogger.pipeline.info("Kept a low-speech meeting: a track could not be read for a speech scan")
                return
            }
            guard scan.duration <= Self.maximumSkippableDuration else {
                AppLogger.pipeline.info("Kept a low-speech meeting: the recording is too long to skip")
                return
            }
            let detected = isMic ? evidence.speech.mic : evidence.speech.system
            guard detected.isEmpty == false || scan.spans.isEmpty else {
                AppLogger.pipeline.info("Kept a low-speech meeting: a track with no detected speech still sounds like speech")
                return
            }
            if isMic { scanned.speech.mic += scan.spans } else { scanned.speech.system += scan.spans }
        }
        let seconds = scanned.speechSeconds
        guard LowSpeechSkipGate.shouldSkip(speechSeconds: seconds, minimum: minimumSeconds) else {
            AppLogger.pipeline.info("Kept a low-speech meeting: the waveform scan found enough speech-like sound")
            return
        }
        throw LowSpeechSkip(speechSeconds: seconds, minimumSeconds: minimumSeconds)
    }

    /// Streams the track from disk at its own rate, one 30 s window at a
    /// time; nil (keep) when it can't be fully read. A track over
    /// `maximumSkippableDuration` isn't read past its header. Called only
    /// right before a skip.
    nonisolated static func scanTrack(_ url: URL) -> SpeechLikeTrackScanner.Scan? {
        SpeechLikeTrackScanner.scan(url: url, maximumDuration: maximumSkippableDuration)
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
    /// `detected` and `micActivity` decide; the words STT read are only added
    /// on top, so missing words can never make a meeting look shorter.
    nonisolated static func enforceLowSpeechSkip(
        _ check: LowSpeechSkipCheck?,
        detected: LowSpeechSkipGate.DetectedSpeech,
        micActivity: MeetingMicActivity?,
        systemSegments: [(segment: SpeakerSegment, text: String)] = [],
        systemUtterances: [TranscriptionUtterance] = [],
        micUtterances: [TranscriptionUtterance],
        micPlan: MicChannelPlan?,
        outcomes: (TranscriptionResult.MicrophoneAudioOutcome, TranscriptionResult.SystemAudioOutcome),
        droppedSegments: Int
    ) throws {
        guard let check else { return }
        var speech = detected
        speech.mic += (micActivity?.activeSpans ?? [])
            + LowSpeechSkipGate.spans(of: micPlan?.transcribedSegments.map(\.segment) ?? [])
            + micUtterances.map { (start: $0.start, end: $0.end) }
        speech.system += LowSpeechSkipGate.spans(of: systemSegments.map(\.segment))
            + systemUtterances.map { (start: $0.start, end: $0.end) }
        try check.enforce(LowSpeechSkipGate.Evidence(
            speech: speech,
            microphoneOutcome: outcomes.0,
            systemOutcome: outcomes.1,
            droppedSegments: droppedSegments
        ))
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
