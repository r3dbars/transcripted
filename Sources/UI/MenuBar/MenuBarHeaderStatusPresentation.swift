// MenuBarHeaderStatusPresentation.swift
// Foundation-pure presentation policy for the menubar header's status line.

import Foundation

/// Decides what the header's status dot and label communicate, so the
/// recording / ready / warmup precedence lives outside view code and stays
/// unit-testable. The view maps `Tone` onto its dot colors.
struct MenuBarHeaderStatusPresentation: Equatable {
    enum Tone: Equatable {
        case recording
        case ready
        case working
        case caution
    }

    let text: String
    let tone: Tone

    /// A failed warmup needs attention. Otherwise capture takes priority,
    /// followed by transcription, readiness, and warmup progress.
    static func resolve(
        isReady: Bool,
        isMeetingRecording: Bool,
        warmupSubtitle: String,
        transcribingStatus: String? = nil,
        capturePhase: MenuBarMeetingCapturePhase? = nil,
        dictationStatus: String? = nil,
        meetingsStatus: String? = nil
    ) -> MenuBarHeaderStatusPresentation {
        if dictationStatus == "Failed" || meetingsStatus == "Failed" {
            return MenuBarHeaderStatusPresentation(text: warmupSubtitle, tone: .caution)
        }
        if isMeetingRecording {
            let phase = capturePhase ?? .recording
            return MenuBarHeaderStatusPresentation(
                text: phase.headerText,
                tone: phase == .recording ? .recording : .working
            )
        }
        if isReady, let transcribingStatus, !transcribingStatus.isEmpty {
            return MenuBarHeaderStatusPresentation(text: transcribingStatus, tone: .working)
        }
        if isReady {
            return MenuBarHeaderStatusPresentation(text: "Ready", tone: .ready)
        }
        return MenuBarHeaderStatusPresentation(text: warmupSubtitle, tone: .working)
    }
}
