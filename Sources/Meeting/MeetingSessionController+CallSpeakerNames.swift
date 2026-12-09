// MeetingSessionController+CallSpeakerNames.swift
// Call-app speaker names: while a meeting records, `CallSpeakerActivityRecorder`
// reads who the call app shows as speaking. The finished activity waits in a
// small store, keyed by the recording's start date, until the pipeline asks
// for it (`TranscriptionTaskManager.callSpeakerActivityProvider`).
//
// Lifecycle: starts when state enters `.recording`, stops whenever state
// leaves it (stop, cancel, unexpected stop, termination all go through
// `transition`), and again from the capture-stopped sink as a backstop. A
// confirmed discard drops the activity.
//
// Privacy: names never reach logs or telemetry. The one log line per
// recording carries counts and status names only.

import ApplicationServices
import Foundation
import TranscriptedCore

/// Owns the recorder and the hand-off store for one controller.
@MainActor
final class MeetingCallSpeakerNames {
    let recorder: CallSpeakerActivityRecorder
    private var store = CallSpeakerActivityStore()
    /// In-flight background alignments keyed by `CallSpeakerActivityStore.Entry.id`.
    /// Pre-aligning on `recordingFinalized` lets us release the up-to-40 MiB
    /// `RecordedSystemAudioTimeline` right after stop instead of holding it
    /// while a meeting sits queued or failed.
    private var alignmentTasks: [UUID: (alignmentID: UUID, task: Task<CallSpeakerActivity, Never>)] = [:]
    /// Roster cues for finished recordings, newest last. Unlike the store's
    /// activity these are read without being consumed: the speaker cap and
    /// the lineup both ask before the pipeline takes the activity.
    private var rosterCues: [(recordingStartedAt: Date, cue: CallRosterCue)] = []
    /// Read again at hand-out, not only while recording.
    private let isEnabled: @MainActor () -> Bool

    init(
        recorder: CallSpeakerActivityRecorder? = nil,
        isEnabled: @escaping @MainActor () -> Bool = { CallSpeakerNamesPreferences.isEnabled() }
    ) {
        self.isEnabled = isEnabled
        self.recorder = recorder ?? CallSpeakerActivityRecorder(environment: .init(
            isEnabled: { CallSpeakerNamesPreferences.isEnabled() },
            isAccessibilityTrusted: { AXIsProcessTrusted() },
            reader: CallSpeakerAXTreeReader(),
            clock: .live
        ))
    }

    isolated deinit {
        alignmentTasks.values.forEach { $0.task.cancel() }
        alignmentTasks.removeAll()
        store.clear()
    }

    func recordingStarted(at recordingStartedAt: Date) {
        cancelAlignment(for: recordingStartedAt)
        store.drop(recordingStartedAt: recordingStartedAt)
        pruneEvictedAlignmentTasks()
        dropRosterCue(recordingStartedAt: recordingStartedAt)
        recorder.start(recordingStartedAt: recordingStartedAt)
    }

    /// Stops the recorder (if running) and keeps what it saw for the pipeline.
    func recordingEnded() {
        guard recorder.isRunning, let key = recorder.recordingStartedAt else { return }
        let activity = recorder.stop()
        Self.logSummary(recorder.lastSummary, kept: activity != nil)
        if let summary = recorder.lastSummary {
            CallSpeakerReaderTelemetry.track(summary: summary, axTrusted: AXIsProcessTrusted(), hintsEnabled: isEnabled())
        }
        if let activity {
            store.put(activity, recordingStartedAt: key)
            pruneEvictedAlignmentTasks()
            if let summary = recorder.lastSummary,
               let cue = CallRosterCuePolicy.cue(activity: activity.relativeActivity, summary: summary) {
                rosterCues.append((key, cue))
                if rosterCues.count > CallSpeakerActivityStore.defaultCapacity {
                    rosterCues.removeFirst(rosterCues.count - CallSpeakerActivityStore.defaultCapacity)
                }
            }
        }
    }

    /// Who the call app showed on a finished recording, or nil when it showed
    /// nobody or the setting is off now. Not consumed by reading.
    func rosterCue(recordingDate: Date?) -> CallRosterCue? {
        guard let recordingDate, isEnabled() else { return nil }
        return rosterCues.last {
            abs($0.recordingStartedAt.timeIntervalSince(recordingDate)) <= CallSpeakerActivityStore.matchTolerance
        }?.cue
    }

    private func dropRosterCue(recordingStartedAt: Date?) {
        guard let recordingStartedAt else { return }
        rosterCues.removeAll {
            abs($0.recordingStartedAt.timeIntervalSince(recordingStartedAt)) <= CallSpeakerActivityStore.matchTolerance
        }
    }

    func discard(recordingStartedAt: Date?) {
        if recorder.isRunning, recorder.recordingStartedAt == recordingStartedAt {
            _ = recorder.stop()
        }
        cancelAlignment(for: recordingStartedAt)
        store.drop(recordingStartedAt: recordingStartedAt)
        pruneEvictedAlignmentTasks()
        dropRosterCue(recordingStartedAt: recordingStartedAt)
    }

    /// Nil when the setting is off by the time the pipeline asks.
    func take(recordingDate: Date?) async -> CallSpeakerActivity? {
        guard let entry = store.takeEntry(recordingStartedAt: recordingDate) else { return nil }
        let pendingAlignment = alignmentTasks.removeValue(forKey: entry.id)?.task
        guard isEnabled() else {
            pendingAlignment?.cancel()
            return nil
        }
        if let pendingAlignment {
            return await pendingAlignment.value
        }
        if let activity = entry.activity, entry.observation == nil {
            return activity
        }
        return await Task.detached(priority: .utility) { entry.alignedActivity() }.value
    }

    func recordingFinalized(timeline: RecordedSystemAudioTimeline?, at recordingDate: Date?) {
        cancelAlignment(for: recordingDate)
        store.attach(timeline, recordingStartedAt: recordingDate)
        guard let entry = store.entry(for: recordingDate),
              let observation = entry.observation,
              let attachedTimeline = entry.timeline else { return }
        let entryID = entry.id
        let alignmentID = UUID()
        let task = Task.detached(priority: .utility) {
            observation.aligned(to: attachedTimeline)
        }
        alignmentTasks[entryID] = (alignmentID, task)
        Task { @MainActor [weak self] in
            let aligned = await task.value
            guard let self, !Task.isCancelled else { return }
            guard self.alignmentTasks[entryID]?.alignmentID == alignmentID else { return }
            self.alignmentTasks.removeValue(forKey: entryID)
            self.store.storeAligned(aligned, forEntryID: entryID)
        }
    }

    private func cancelAlignment(for recordingStartedAt: Date?) {
        guard let entryID = store.entry(for: recordingStartedAt)?.id else { return }
        alignmentTasks.removeValue(forKey: entryID)?.task.cancel()
    }

    private func pruneEvictedAlignmentTasks() {
        let liveIDs = Set(store.entries.map(\.id))
        for (entryID, pending) in alignmentTasks where !liveIDs.contains(entryID) {
            pending.task.cancel()
            alignmentTasks.removeValue(forKey: entryID)
        }
    }

    private static func logSummary(_ summary: CallSpeakerRecorderSummary?, kept: Bool) {
        guard let summary else { return }
        var context: [String: String] = [
            "polls": "\(summary.polls)",
            "gated_checks": "\(summary.gatedChecks)",
            "intervals": "\(summary.intervalCount)",
            "roster_count": "\(summary.rosterCount)",
            "saw_indicator": summary.sawSpeakingIndicator ? "true" : "false",
            "kept": kept ? "true" : "false",
        ]
        for (status, count) in summary.statusCounts {
            context["status_\(status.rawValue)"] = "\(count)"
        }
        // AX error codes and limit reasons only, never titles or names.
        context.merge(summary.scanDiagnostics.logContext) { current, _ in current }
        AppLogger.pipeline.info("Call app activity finished", context)
    }
}

@available(macOS 14.0, *)
extension MeetingSessionController {
    /// Hands the pipeline each recording's call-app activity once.
    func wireCallSpeakerNames() {
        let names = callSpeakerNames
        taskManager.callSpeakerActivityProvider = { [weak names] recordingDate in
            await names?.take(recordingDate: recordingDate)
        }
    }

    /// Called from `transition` before `state` changes. Also hands the live
    /// meeting words this recording's capture on entering `.recording`.
    func recordingStateHooks(from oldState: State, to newState: State) {
        if case .recording = newState {
            beginLiveTranscriptCaptureIfNeeded()
            if oldState != .recording, let startedAt = activeRecordingStartedAt {
                callSpeakerNames.recordingStarted(at: startedAt)
            }
        } else if case .recording = oldState {
            callSpeakerNames.recordingEnded()
        }
    }
}
