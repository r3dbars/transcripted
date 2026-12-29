import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// A saved status can also describe an older meeting's speaker review. Only a
/// pipeline save owned by the running job may consume its recovery/telemetry.
enum MeetingTranscriptSavedPolicy {
    static func completesPipelineJob(
        origin: TranscriptSaveOrigin?, savedTaskID: UUID?, queuedTaskID: UUID?
    ) -> Bool {
        guard origin == .pipeline else { return false }
        // Direct retries and saved-audio retranscriptions have no queued ID.
        return queuedTaskID == nil || savedTaskID == queuedTaskID
    }
}

/// A recording and its pipeline job have different identities. Keep their
/// association only until the job ends. A speaker review may publish another
/// meeting's save while a job is running, and a fresh recording can already
/// own the live UI while an earlier one is still queued.
struct LiveMeetingTranscriptJobs {
    private var sessions: [UUID: UUID] = [:]
    private(set) var runningJobID: UUID?

    mutating func enqueue(jobID: UUID, sessionID: UUID?) {
        sessions[jobID] = sessionID
    }

    mutating func start(jobID: UUID) {
        runningJobID = sessions[jobID] == nil ? nil : jobID
    }

    mutating func takeSaved(origin: TranscriptSaveOrigin?, savedTaskID: UUID?) -> UUID? {
        guard origin == .pipeline, let savedTaskID, savedTaskID == runningJobID else { return nil }
        return remove(jobID: savedTaskID)
    }

    mutating func remove(jobID: UUID) -> UUID? {
        if runningJobID == jobID { runningJobID = nil }
        return sessions.removeValue(forKey: jobID)
    }

    mutating func cancelAll() -> [UUID] {
        defer { self = Self() }
        return Array(sessions.values)
    }
}
