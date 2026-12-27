// TranscriptedAppDelegate+SettingsActions.swift
// Settings actions, audio import queue and auto call detection preference

import SwiftUI
import AppKit
import AVFoundation
import Carbon
import Combine
import Darwin
import TranscriptedCore
import UniformTypeIdentifiers

extension TranscriptedAppDelegate {
    func configureSpeakerReviewActions(meetingSession: MeetingSessionController) {
        SpeakerNamingSheet.shared.onOpenTranscript = { [weak self] transcriptURL in
            self?.settingsWindowController.revealMeeting(
                transcriptURL: transcriptURL,
                source: "meeting_overlay"
            )
        }
        SpeakerNamingSheet.shared.onRecordingDeleted = { [weak meetingSession] transcriptID, requestID in
            await meetingSession?.taskManager.dismissDeletedSpeakerNamingRequest(
                transcriptId: transcriptID, requestId: requestID
            )
        }
        // Once a day, the anonymous shape of the saved-voice library.
        // Never while saved people move to a new voice model: the library is
        // half-moved then. nil leaves the day for a later tick.
        let speakerStore = meetingSession.speakerStoreForSettings()
        let migration = SpeakerSnapshotMigrationWatch(meetingSession.speakerMigrationForSettings)
        AnalyticsDailyTasks.shared.register(AnalyticsDailyTasks.DailyTask(
            storageKey: SpeakerLibrarySnapshotTelemetry.storageKey,
            build: {
                guard !migration.isMoving else { return .notReady }
                switch speakerStore.librarySnapshot() {
                case .send(let properties): return .send(properties)
                case .nothingToday: return .nothingToday
                case .notReady: return .notReady
                }
            },
            send: { AnalyticsReporter.track("speaker_library_snapshot", properties: $0) }
        ))
    }

    func startDictationFromSettings() {
        guard let session = appState.contextCapture.sessionController else { return }
        let sourceApp = resolvedSourceApp()
        sourceApp?.activate(options: [])
        session.startDictation(sourceApp: sourceApp, trigger: .menu)
    }

    func startMeetingFromSettings() {
        let sourceApp = resolvedSourceApp()
        sourceApp?.activate(options: [])
        Task {
            await appState.meetingSession.startRecording(trigger: .menu)
        }
    }

    func importAudioFileFromSettings() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .audiovisualContent]
        panel.prompt = "Transcribe"
        panel.message = "Choose audio files or Zoom/Teams recordings with an audio track. You can pick more than one."

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        importAudioFiles(panel.urls)
    }

    /// Shared entry for the open panel and drag and drop onto Home. Files go
    /// through `pendingAudioImports` one at a time. While a meeting is
    /// capturing they wait: meetingSession.importAudioFile(from:) refuses
    /// then without touching `state` (see its entry guard), because failing
    /// through `state` would clear the capture-active gates for a recording
    /// that's still running. They start as soon as the recording stops.
    func importAudioFiles(_ urls: [URL]) {
        let importable = AudioImportQueue.importableFiles(from: urls)
        guard !importable.isEmpty else {
            // Deferred so a drop's drag session finishes before the alert runs.
            DispatchQueue.main.async { [weak self] in
                self?.presentNoImportableFilesAlert(count: urls.count)
            }
            return
        }

        // Today's checklist counts an import any way it starts.
        TodaySetupChecklistPreferences.noteFilesImported(count: importable.count)
        pendingAudioImports.add(importable)

        if appState.meetingSession.isCaptureSessionActive {
            startAudioImportsWhenCaptureEnds()
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.appState.meetingSession.isCaptureSessionActive,
                      !self.pendingAudioImports.isEmpty else { return }
                self.presentImportQueuedBehindActiveCaptureAlert(count: self.pendingAudioImports.count)
            }
            return
        }
        pumpAudioImports()
    }

    /// Home's Cancel stops the whole batch, not just the file being
    /// transcribed. The pump loop finds the queue empty after its current
    /// hand-off and ends. Quit calls it too, so no new copy starts while the
    /// app shuts down; files not handed over yet are untouched on disk.
    func cancelPendingAudioImports() {
        audioImportGeneration += 1
        pendingAudioImports = AudioImportQueue()
        audioImportCaptureEndSubscription = nil
    }

    private func pumpAudioImports() {
        guard audioImportPumpTask == nil else { return }
        audioImportPumpTask = Task { @MainActor [weak self] in
            // Files after the first in one pump run are one batch: an earlier
            // file's preparation error stays visible past a later file's save.
            var continuingImportBatch = false
            while let self {
                guard !self.appState.meetingSession.isCaptureSessionActive else {
                    self.startAudioImportsWhenCaptureEnds()
                    break
                }
                guard let url = self.pendingAudioImports.popFirst() else { break }
                let generation = self.audioImportGeneration
                let started = await self.appState.meetingSession.importAudioFile(
                    from: url,
                    continuingImportBatch: continuingImportBatch
                )
                continuingImportBatch = true
                self.pendingAudioImports.finishHandOff(url)
                // A meeting can start while the previous file was being
                // copied. importAudioFile's entry guard refuses then; keep
                // the file and hand it over after that recording instead,
                // unless the user cancelled the batch in the meantime.
                if !started,
                   generation == self.audioImportGeneration,
                   self.appState.meetingSession.isCaptureSessionActive {
                    self.pendingAudioImports.pushFront(url)
                    self.startAudioImportsWhenCaptureEnds()
                    break
                }
            }
            self?.audioImportPumpTask = nil
        }
    }

    private func startAudioImportsWhenCaptureEnds() {
        guard audioImportCaptureEndSubscription == nil else { return }
        audioImportCaptureEndSubscription = appState.meetingSession.$state
            .map { MeetingSessionStateMachine.isCaptureSessionActive($0) }
            .removeDuplicates()
            .filter { !$0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.audioImportCaptureEndSubscription = nil
                guard !self.pendingAudioImports.isEmpty else { return }
                self.pumpAudioImports()
            }
    }

    private func presentImportQueuedBehindActiveCaptureAlert(count: Int) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = count == 1
            ? "This file will transcribe after your meeting"
            : "\(count) files will transcribe after your meeting"
        alert.informativeText = count == 1
            ? "Transcripted starts on it as soon as you stop recording. Keep Transcripted open until then."
            : "Transcripted starts on them as soon as you stop recording. Keep Transcripted open until then."
        alert.addButton(withTitle: "OK")
        ImportAlertPresenter.present(alert)
    }

    private func presentNoImportableFilesAlert(count: Int) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = count == 1
            ? "Transcripted can't transcribe that file"
            : "Transcripted can't transcribe those files"
        alert.informativeText = "Choose an audio file or a video recording with an audio track, like an .m4a, .mp3, .wav, or .mp4."
        alert.addButton(withTitle: "OK")
        ImportAlertPresenter.present(alert)
    }

    func pasteRecentDictation(_ text: String) {
        let sourceApp = resolvedSourceApp()
        let pasteTarget = DictationPasteTarget.capture(sourceApp: sourceApp)
        sourceApp?.activate(options: [])
        let outcome = settingsTextPaster.paste(text, target: pasteTarget)
        // The island shows how it went, like any take; the card by the
        // pointer is only for when a new take already has the island.
        guard !sessionController.showPasteAgainOutcome(outcome, text: text) else { return }
        PasteLastDictationFeedbackPresenter.shared.present(.presentation(for: outcome))
    }

    func applyAutoCallDetectionPreference() {
        let isEnabled = AutoCallDetectionPreferences.isEnabled()
        defer { lastAppliedAutoCallDetectionEnabled = isEnabled }
        if isEnabled {
            // Turning detection off and on again is the way back from a
            // prompt the app learned to stop showing after repeated Not nows.
            if lastAppliedAutoCallDetectionEnabled == false {
                meetingPromptDetector.resetLearnedBackoff()
                // A calendar meeting may be starting right now; don't leave
                // it to the slow poll.
                meetingPromptDetector.scheduleEvaluation()
            }
            micActivityMonitor.start()
            cameraActivityMonitor.start()
        } else {
            appState.meetingSession.disableCallEndDetection()
            micActivityMonitor.stop()
            cameraActivityMonitor.stop()
            // Drop any in-flight mic/output/camera candidates so a stale call can't prompt.
            meetingPromptDetector.updateMicInputUsers([])
            meetingPromptDetector.updateAudioOutputUsers([])
            meetingPromptDetector.updateBrowserOutputUsers([])
            meetingPromptDetector.updateCameraInUse(false)
            // A reminder already on the island goes too, without counting as
            // a Not now.
            capturePillController.dismiss(notify: false)
            meetingPromptDetector.clearUnansweredPrompts()
        }
    }

    func observeAutoCallDetectionPreference() {
        guard micPreferenceObserver == nil else { return }
        micPreferenceObserver = NotificationCenter.default.addObserver(
            forName: .autoCallDetectionPrefsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyAutoCallDetectionPreference()
            }
        }
    }
}

/// Presents informational import alerts without `runModal()` so an active
/// recording's menu-bar Stop command and hotkeys remain responsive.
@MainActor
private enum ImportAlertPresenter {
    private static var activeAlert: NonModalAlert?

    static func present(_ alert: NSAlert) {
        NSApp.activate(ignoringOtherApps: true)
        if let existing = activeAlert {
            existing.dismiss()
            activeAlert = nil
        }

        let presented = NonModalAlert(alert: alert) { _ in
            // Runs inside the panel's button action: defer dropping the last
            // reference until AppKit unwinds the click.
            let retired = activeAlert
            Task { @MainActor in
                if activeAlert === retired {
                    activeAlert = nil
                }
                withExtendedLifetime(retired) {}
            }
        }
        activeAlert = presented
        presented.show()
    }
}

/// Whether saved people are moving to a new voice model, readable from the
/// daily snapshot's utility queue. Lives as long as the task that holds it.
private final class SpeakerSnapshotMigrationWatch: @unchecked Sendable { // `moving` is guarded by `lock`
    private let lock = NSLock()
    private var moving = false
    private var subscription: AnyCancellable?

    @MainActor
    init(_ migration: SpeakerSettingsMigration) {
        moving = Self.isMoving(migration.phase)
        subscription = migration.phases.sink { [weak self] phase in
            guard let self else { return }
            self.lock.lock()
            self.moving = Self.isMoving(phase)
            self.lock.unlock()
        }
    }

    var isMoving: Bool {
        lock.lock()
        defer { lock.unlock() }
        return moving
    }

    private static func isMoving(_ phase: SpeakerSettingsMigrationPhase) -> Bool {
        if case .moving = phase { return true }
        return false
    }
}
