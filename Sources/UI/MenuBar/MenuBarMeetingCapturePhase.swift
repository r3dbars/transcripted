// MenuBarMeetingCapturePhase.swift
// Foundation-pure name for where a meeting capture is, so the menu bar says
// "Starting…" and "Saving…" instead of a live green "Recording" while the mic is
// still engaging or the audio is being handed off.

import Foundation

enum MenuBarMeetingCapturePhase: Equatable {
    case starting
    case recording
    case saving

    /// Nil when no capture is in flight (the same states
    /// `isCaptureSessionActive` treats as inactive).
    static func resolve(_ state: MeetingSessionState) -> MenuBarMeetingCapturePhase? {
        switch state {
        case .startingRecording:
            return .starting
        case .recording:
            return .recording
        case .stoppingRecording:
            return .saving
        case .idle, .loadingModels, .ready, .transcribing, .error:
            return nil
        }
    }

    var headerText: String {
        switch self {
        case .starting: return "Starting…"
        case .recording: return "Recording"
        case .saving: return "Saving…"
        }
    }
}

/// What the menu's meeting button does for a given session state. Starting,
/// recording, and saving all mean Stop (steady-state `isRecording` would
/// double-start during the starting and saving windows), and a Stop while
/// the mic is still engaging joins the pending start.
enum MenuBarMeetingMenuAction: Equatable {
    case start
    case stop
    case stopJoiningPendingStart

    static func resolve(_ state: MeetingSessionState) -> MenuBarMeetingMenuAction {
        switch state {
        case .startingRecording:
            return .stopJoiningPendingStart
        case .recording, .stoppingRecording:
            return .stop
        case .idle, .loadingModels, .ready, .transcribing, .error:
            return .start
        }
    }

    var analyticsActionID: String {
        self == .start ? "start_meeting" : "stop_meeting"
    }

    /// What to run for a click resolved as `clicked`, once the session is in
    /// `state` (the action runs a main-actor turn later). A click keeps its
    /// meaning: a Start never stops a capture that began meanwhile, and a
    /// Stop never starts a new recording after the capture already ended.
    /// Nil means there's nothing left to do.
    static func confirmed(
        _ clicked: MenuBarMeetingMenuAction,
        in state: MeetingSessionState
    ) -> MenuBarMeetingMenuAction? {
        let current = resolve(state)
        switch clicked {
        case .start:
            return current == .start ? .start : nil
        case .stop, .stopJoiningPendingStart:
            return current == .start ? nil : current
        }
    }
}
