import AppKit
import AVFoundation
import Foundation
import TranscriptedCore

@MainActor
enum TranscriptedSupportActions {
    /// True while Email Support gathers diagnostics, so a double click
    /// can't open two drafts.
    private static var isPreparingFeedback = false

    static func sendFeedback(appState: TranscriptedAppState) async {
        guard !isPreparingFeedback else { return }
        isPreparingFeedback = true
        defer { isPreparingFeedback = false }
        SupportEmailDispatcher.open(FeedbackIssueBuilder.emailURL(
            diagnostics: SupportDiagnosticsBundle.text(snapshot: await diagnosticsSnapshot(appState: appState)),
            diagnosticReportID: lastDiagnosticReport?.idForEmail(at: Date())
        ))
    }

    /// The last diagnostic event sent this session. Email Support includes
    /// its ID for `SupportDiagnosticReport.emailWindow`.
    private static var lastDiagnosticReport: SupportDiagnosticReport?

    static func sendDiagnosticEvent(appState: TranscriptedAppState) async -> SupportDiagnosticReport? {
        let snapshot = await diagnosticsSnapshot(appState: appState)
        let context = SupportDiagnosticsBundle.sentryContext(snapshot: snapshot)

        AnalyticsReporter.track("support_diagnostic_event_sent")
        guard let eventID = CrashReporter.shared.captureSupportDiagnosticEvent(extra: context) else { return nil }
        let report = SupportDiagnosticReport(id: eventID, sentAt: Date())
        lastDiagnosticReport = report
        return report
    }

    private static func diagnosticsSnapshot(appState: TranscriptedAppState) async -> SupportDiagnosticsSnapshot {
        // The model-cache walk and bounded reliability-log tail touch disk
        // (the cache holds many CoreML files), so they run
        // off the main thread. Everything else here is cheap in-memory state.
        let diskFields = await Task.detached(priority: .userInitiated) {
            (
                storage: ModelCacheInventory.snapshot().diagnosticsFields,
                reliabilityPacketCount: ReliabilityPacketRecorder.recentPacketSummaries().count
            )
        }.value

        return SupportDiagnosticsSnapshot(
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            buildVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            crashReportingAvailable: CrashReporter.isAvailable,
            crashReportingEnabled: CrashReportingPreferences.isEnabled(),
            analyticsAvailable: AnalyticsReporter.isAvailable,
            analyticsEnabled: AnalyticsPreferences.isEnabled(),
            microphoneStatus: microphoneStatusName(TranscriptedPermissionAccess.microphoneAuthorizationStatus()),
            systemAudioRecordingGranted: TranscriptedPermissionAccess.isGranted(.systemAudioRecording),
            pastebackGranted: TranscriptedPermissionAccess.isGranted(.accessibility),
            calendarGranted: TranscriptedPermissionAccess.isGranted(.calendar),
            audioRoute: appState.sttRouter.dictationAudioRouteAnalyticsContext,
            runtime: appState.runtimeDiagnostics.currentAnalyticsContext(),
            storage: diskFields.storage,
            meetingState: appState.meetingSession.state.diagnosticName,
            meetingRecording: appState.meetingSession.isRecording,
            meetingDurationBucket: AnalyticsReporter.durationBucket(seconds: appState.meetingSession.recordingDuration),
            meetingDisplayStatus: appState.meetingSession.displayStatus.diagnosticName,
            speakerReviewPending: appState.meetingSession.isSpeakerReviewPending,
            queuedMeetingCount: appState.meetingSession.queuedTranscriptionCount,
            meetingShortcut: appState.contextCapture.meetingShortcutDisplay,
            reliabilityPacketCount: diskFields.reliabilityPacketCount,
            installUUID: InstallIdentity.id(),
            buildRevision: AnalyticsRuntimeConfiguration.buildRevision(),
            recentFailures: UsageHealthStore.shared.snapshot().failures
        )
    }

    private static func microphoneStatusName(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized:
            return "authorized"
        case .denied:
            return "denied"
        case .restricted:
            return "restricted"
        case .notDetermined:
            return "not_determined"
        @unknown default:
            return "unknown"
        }
    }
}
