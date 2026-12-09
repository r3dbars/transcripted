import Foundation

/// Opt-in "skip meetings with no real talk": after Phase 1 transcription of a
/// live meeting, decides from the utterances' own time ranges whether there was
/// enough speech to keep. The check is pure so the on / off / below / at /
/// above cases are tested without any audio or models.
public enum LowSpeechSkipGate {
    /// Seconds with at least one voice talking, from the transcribed
    /// utterances of both channels. Overlapping or touching ranges count once,
    /// so two people talking over each other are not counted twice. Utterances
    /// are the pipeline's merged turns, so a short pause inside one turn
    /// (the merge allows 1.5 s) counts as talk.
    public static func speechSeconds(of utterances: [TranscriptionUtterance]) -> TimeInterval {
        let ranges = utterances
            .filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }
            .map { (start: $0.start, end: $0.end) }
            .sorted { $0.start < $1.start }
        guard var current = ranges.first else { return 0 }
        var total: TimeInterval = 0
        for range in ranges.dropFirst() {
            if range.start <= current.end {
                current.end = max(current.end, range.end)
            } else {
                total += current.end - current.start
                current = range
            }
        }
        return total + (current.end - current.start)
    }

    /// True only when the setting is on (`minimum` non-nil) and the speech is
    /// strictly under it. Exactly the minimum keeps the meeting.
    public static func shouldSkip(speechSeconds: TimeInterval, minimum: TimeInterval?) -> Bool {
        guard let minimum, minimum > 0 else { return false }
        return speechSeconds < minimum
    }
}

extension TranscriptionResult {
    /// See `LowSpeechSkipGate.speechSeconds(of:)`.
    public var speechSeconds: TimeInterval {
        LowSpeechSkipGate.speechSeconds(of: micUtterances + systemUtterances)
    }
}

/// Thrown after Phase 1 when a live meeting held less speech than the person's
/// minimum. Carries no content; the task manager turns it into a quiet discard.
struct LowSpeechSkip: Error {
    let speechSeconds: TimeInterval
}

extension TranscriptionTaskManager {
    /// Called right after Phase 1, before any speaker classification or save,
    /// so a skipped meeting writes no Markdown and archives no audio. Only live
    /// meetings started with a minimum are checked.
    nonisolated func enforceLowSpeechGate(result: TranscriptionResult, taskId: UUID) async throws {
        guard let minimum = await MainActor.run(body: { self.lowSpeechMinimumByTask[taskId] }) else { return }
        let seconds = result.speechSeconds
        guard LowSpeechSkipGate.shouldSkip(speechSeconds: seconds, minimum: minimum) else { return }
        // Phase 1 may have added voices to the speaker directory. The same
        // prune a saved meeting runs drops the weak ones, keeping any a
        // pending review still points at.
        let speakerDB = await MainActor.run { transcription.speakerDB }
        speakerDB.pruneWeakProfiles(protecting: speakerReviewProfileProtection.protectedProfileIds)
        throw LowSpeechSkip(speechSeconds: seconds)
    }

    /// Drops a live meeting with less speech than the person's minimum:
    /// deletes its scratch audio (only inside the roots the app owns) and
    /// journal, keeps no failed row and no transcript, and publishes
    /// `.skippedLowSpeech`.
    func discardLowSpeechMeeting(micURL: URL?, systemURL: URL?) {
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
        AppLogger.pipeline.info("Skipped a meeting with too little speech")
        publishNonFailureStatus(.skippedLowSpeech)
        scheduleStatusReset(delay: 3)
    }
}
