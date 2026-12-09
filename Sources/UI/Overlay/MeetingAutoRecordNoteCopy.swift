import Foundation

/// Island copy and routing for an auto-started detected call. Stop and
/// Discard sit together here on purpose: the recording began without a
/// prompt, so discarding must be one tap (then the island's own
/// confirmation) rather than buried in the right-click menu.
enum MeetingAutoRecordNoteCopy {
    static let title = "Recording automatically"
    /// No second line: the title already says it.
    static let detail = ""
    static let primaryTitle = "Stop"
    static let secondaryTitle = "Discard"
    /// Short enough to get out of the way of the call-audio ask.
    static let visibleDuration: TimeInterval = 8

    static func isVisible(
        duration: TimeInterval,
        asksAboutCallAudio: Bool,
        noteEnabled: Bool
    ) -> Bool {
        noteEnabled && !asksAboutCallAudio && duration < visibleDuration
    }

    /// The note's drop-down while it is visible on a recording, else nil.
    static func drop(for meeting: NotchIslandMeetingContent?) -> NotchIslandDrop? {
        guard let meeting, meeting.isRecording,
              isVisible(duration: meeting.duration, asksAboutCallAudio: meeting.asksAboutCallAudio,
                        noteEnabled: meeting.autoRecordNote) else { return nil }
        var note = prompt
        note.identity = meeting.recordingID.map(MeetingIslandPromptIdentity.autoRecord)
        return .meetingPrompt(note)
    }

    static var prompt: NotchIslandMeetingContent.Prompt {
        NotchIslandMeetingContent.Prompt(
            title: title,
            detail: detail,
            countdown: "",
            primaryTitle: primaryTitle,
            secondaryTitle: secondaryTitle,
            tertiaryTitle: nil,
            // Stop keeps the recording, so it's the safe primary. Discard
            // only asks ("Discard this recording?"); red is saved for the
            // answer that actually deletes it.
            primaryRole: .primary,
            secondaryRole: .standard
        )
    }
}

enum MeetingAutoRecordIslandActionPolicy {
    enum Route: Equatable {
        case stop
        case discard
        case inherit
    }

    /// While the consent note is up and no overlay warning owns the island,
    /// Stop ends the recording and Discard asks to delete it.
    static func route(
        action: NotchIslandAction,
        noteVisible: Bool,
        recordingID: UUID?
    ) -> Route {
        guard noteVisible, case .meetingPrompt(let button, .autoRecord(let id)) = action,
              recordingID == id else { return .inherit }
        switch button {
        case .primary:
            return .stop
        case .secondary:
            return .discard
        default:
            return .inherit
        }
    }
}
