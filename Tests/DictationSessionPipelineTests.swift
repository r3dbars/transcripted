import AppKit
import Foundation

// Behavior tests for Sources/UI/Overlay/DictationSessionPipeline.swift: a
// dictation take is checkpointed to a recovery WAV before anything waits on the
// model, and its audio is never dropped while it's the only copy (failed
// checkpoint write, no snapshot, Quit). A fake controller conforms to
// DictationSessionPipelineHost and the real pipeline code runs against it.
//
// Synthetic only: nothing here opens a mic, writes a real recovery WAV under
// Application Support, or pastes.

@MainActor
func testDictationSessionPipeline() async {
    await runSuite("The take is saved before anything waits on the model, then that snapshot is transcribed") {
        let host = PipelineFakeHost()
        let result = await host.runStopUntilTranscribed(taskSessionID: host.currentDictationSessionID, host.stopSteps())

        assertEqual(result.outcome, .transcribed("hello"))
        assertEqual(host.events.all, [
            "stop requested", "stop mic", "stop click", "snapshot", "write checkpoint",
            "checkpoint settled", "model wait", "transcribing", "transcribe snapshot-1",
        ], "checkpoint, then the model wait, then transcription of the checkpointed snapshot")
        assertEqual(host.stoppedAudioRecovery?.sessionID, host.currentDictationSessionID, "the take keeps its checkpoint until delivered")
    }

    await runSuite("No snapshot while audio is still in memory ends the take before the model") {
        let host = PipelineFakeHost()
        host.snapshotValue = nil
        host.recoverableRecording = true
        let result = await host.runStopUntilTranscribed(taskSessionID: host.currentDictationSessionID, host.stopSteps())

        assertEqual(result.outcome, .ended)
        assertEqual(Array(host.events.all.suffix(2)), ["clear audio_checkpoint_unavailable", "retry saving error"])
        assertFalse(host.events.all.contains("model wait"), "inference would consume the only copy")
        assertFalse(host.events.all.contains { $0.hasPrefix("transcribe ") })
        assertEqual(host.dictatingWhenRetrySavingShown, [false], "the session ends first, so Retry Saving can be offered")
    }

    await runSuite("A failed checkpoint write ends the take with Retry Saving before the model") {
        let host = PipelineFakeHost()
        host.checkpointWriteFails = true
        let result = await host.runStopUntilTranscribed(taskSessionID: host.currentDictationSessionID, host.stopSteps())

        assertEqual(result.outcome, .ended)
        assertEqual(Array(host.events.all.suffix(3)), ["report checkpoint failure", "clear audio_persistence_failed", "retry saving error"])
        assertFalse(host.events.all.contains("model wait"))
        assertEqual(host.dictatingWhenRetrySavingShown, [false])
    }

    await runSuite("Quit marks the take, waits for its checkpoint, then cancels it keeping the audio") {
        let host = PipelineFakeHost()
        let signal = DictationStoppedAudioCheckpointSignal()
        host.stoppedAudioCheckpointSignal = signal
        host.currentStoppedAudioRecoveryWAVExists = true
        // The stop task's checkpoint settles only once Quit has marked the take.
        let checkpoint = Task { @MainActor in
            while host.stoppedAudioRecoveryPreservationSessionID == nil {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            host.events.append("checkpoint settled")
            await signal.complete()
        }
        defer { checkpoint.cancel() }

        let quits = await host.finishDictationForTermination(
            gracePolls: 1,
            pollNanoseconds: 1_000_000,
            checkpointTimeoutNanoseconds: 3_000_000_000
        )

        assertTrue(quits)
        assertEqual(host.events.all, ["drop queued start", "stop", "checkpoint settled", "cancel preserve=true"],
                    "stop, then (marked) wait for the WAV, then cancel without discarding it")
        assertEqual(host.preservationWhenCancelled, [host.currentDictationSessionID], "the cancel happens with this take marked")
    }
}

// MARK: - Fake controller

@MainActor
private final class PipelineFakeHost: DictationSessionPipelineHost {
    let events = PipelineEvents()
    var dictatingWhenRetrySavingShown: [Bool] = []
    var preservationWhenCancelled: [UUID?] = []

    // Host state
    var isDictating = true
    var currentDictationSessionID = UUID()
    var currentDictationTrigger: DictationTrigger = .unknown
    var currentDictationShortcutMode: DictationShortcutMode? = .pushToTalk
    var sessionSourceApp: NSRunningApplication?
    var lastCompletedText: String?
    var recordingStartRetryTask: Task<Void, Never>?
    var queuedStartGate = DictationQueuedStartGate()
    var didPlayStartCue = false
    var startActivationRecoveryGate = DictationStartActivationRecoveryGate()
    var currentStartReadinessProfile = DictationStartReadinessProfile.foreground
    var appIsActive = false
    var activeMeetingMicCheck: (() -> Bool)? { nil }
    var isPreviousTakeTranscribing = false
    var stoppedAudioRecovery: DictationStoppedAudioRecovery?
    var stoppedAudioRecoveryPreservationSessionID: UUID?
    var stoppedAudioCheckpointSignal: DictationStoppedAudioCheckpointSignal?
    var dictationHasRecoverableRecording = false
    var currentStoppedAudioRecoveryWAVExists = false

    // Stop-stage knobs
    var snapshotValue: String? = "snapshot-1"
    var recoverableRecording = false
    var checkpointWriteFails = false

    func stopSteps() -> DictationStopTranscriptionSteps<String> {
        let events = events
        let fails = checkpointWriteFails
        let sessionID = currentDictationSessionID
        return DictationStopTranscriptionSteps<String>(
            markStopRequested: { events.append("stop requested") },
            stopMicrophone: { events.append("stop mic") },
            playStopCue: { events.append("stop click") },
            snapshot: { events.append("snapshot"); return self.snapshotValue },
            checkpointWork: { _ in
                {
                    events.append("write checkpoint")
                    if fails { throw PipelineFakeError() }
                    return DictationStoppedAudioRecovery(
                        url: URL(fileURLWithPath: "/tmp/pipeline-fake.wav"),
                        sessionID: sessionID,
                        createdAt: Date(timeIntervalSince1970: 0)
                    )
                }
            },
            discardWork: { _ in { events.append("discard checkpoint") } },
            hasRecoverableRecording: { self.recoverableRecording },
            checkpointSettled: { events.append("checkpoint settled") },
            reportCheckpointFailure: { _ in events.append("report checkpoint failure") },
            clearSession: { events.append("clear \($0)") },
            waitForModel: { isCurrent in
                events.append("model wait")
                return DictationPostStopModelWait.Result(
                    outcome: isCurrent() ? .alreadyLoaded : .abandoned,
                    marks: .init()
                )
            },
            reportModelUnavailable: { events.append("report model unavailable") },
            showMessage: { message, _, _ in events.append("message: \(message)") },
            startTranscribing: { events.append("transcribing") },
            transcribe: { events.append("transcribe \($0 ?? "none")"); return "hello" },
            now: { 0 }
        )
    }

    // Host methods (only the stop and Quit paths are exercised)
    func startDictation(sourceApp: NSRunningApplication?, trigger: DictationTrigger, shortcutMode: DictationShortcutMode?, isRetry: Bool) {}
    func rememberStartPressIfFinishing(sourceApp: NSRunningApplication?, trigger: DictationTrigger, shortcutMode: DictationShortcutMode?, isRetry: Bool) -> Bool { false }
    func showIslandStartingState(near sourceApp: NSRunningApplication?) {}
    func trackDictationStartRequested(trigger: DictationTrigger, isRetry: Bool) {}
    func trackDictationStartRefused(trigger: DictationTrigger, failureKind: String) {}
    func dictationStartUnavailableReason() -> String? { nil }
    func playDictationStartSound() {}
    func prepareStartActivation(sourceApp: NSRunningApplication?, isCurrent: () -> Bool) async {}

    func stopDictationAndPaste(trigger: DictationTrigger, shortcutMode: DictationShortcutMode?, autoPaste: Bool) {
        events.append("stop")
    }

    func cancelDictation(preserveStoppedAudio: Bool) {
        preservationWhenCancelled.append(stoppedAudioRecoveryPreservationSessionID)
        events.append("cancel preserve=\(preserveStoppedAudio)")
        isDictating = false
    }

    func dropQueuedDictationStart(showMessage: Bool) { events.append("drop queued start") }

    func showFailedCheckpointRecoveryError() {
        dictatingWhenRetrySavingShown.append(isDictating)
        events.append("retry saving error")
    }

    func showDictationError(_ message: String) { events.append("error: \(message)") }
    func savedDictationAudioAction(for url: URL) -> (title: String, action: () -> Void) { ("Transcribe It", {}) }

    func discardStoppedAudioRecovery(transcriptPersisted: Bool, explicitDiscard: Bool) {
        events.append("discard explicit=\(explicitDiscard)")
    }

    func pasteWithClipboardRestore(_ text: String, followCurrentFocus: Bool) -> TextPasteOutcome { .pasted }
    func presentDelivery(_ presentation: DictationDeliveryPresentation, of text: String) {}

    func startPersistingDictationTranscript(
        text: String,
        delivery: DictationDelivery,
        recovery: DictationStoppedAudioRecovery?
    ) -> Task<DictationTranscriptPersistenceResult, Never> {
        Task {
            DictationTranscriptPersistenceResult.measure {
                SavedDictationTranscript(url: URL(fileURLWithPath: "/tmp/pipeline-fake.md"), title: "Fake")
            }
        }
    }

    func publishDictationTranscriptPersistence(
        _ result: DictationTranscriptPersistenceResult,
        delivery: DictationDelivery,
        context: [String: String]
    ) {}

    func showPendingAudioRetention(_ result: DictationTranscriptPersistenceResult) {}
    func dictationContext(extra: [String: String]) -> [String: String] { extra }
}

private struct PipelineFakeError: Error {}

/// Written from the main actor and from the detached checkpoint write.
private final class PipelineEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ event: String) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
