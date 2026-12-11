import Foundation

/// One of the Storage page's confirmation prompts.
///
/// They share a single `.alert` presenter. Stacking several alert modifiers on
/// one SwiftUI view shadows all but the last (see `HomeRootAlertPolicy`), and
/// that silently killed the "Delete meeting audio after" and "Keep dictation
/// audio" confirmations: the picker set its pending window, no alert appeared,
/// and the segment snapped back to the old value.
enum StorageConfirmationSlot: String, Equatable {
    case captureLibrary
    case meetingAudio
    case failedMeetingAudio
    case dictationAudio
    case freeUpSpace
}

/// Which Storage confirmation states are currently set.
struct StorageConfirmationStates: Equatable {
    var hasCaptureLibraryChoice: Bool = false
    var pendingFailedWindow: AudioRetentionWindow? = nil
    var pendingMeetingAudioWindow: AudioRetentionWindow? = nil
    var pendingDictationAudioWindow: DictationAudioKeepWindow? = nil
    var wantsFreeUpSpace: Bool = false
}

/// Routing and copy for the single Storage presenter. Foundation-pure so the
/// priority, dismissal and wording can be tested without SwiftUI.
enum StorageConfirmationPolicy {
    /// The prompt that should present, in priority order. Normally only one is
    /// set. The capture-library choice comes first because the parent owns it
    /// and it can arrive while the page is open; the others come from a click
    /// on this page. This is also the one slot dismissal clears.
    static func activeSlot(_ states: StorageConfirmationStates) -> StorageConfirmationSlot? {
        if states.hasCaptureLibraryChoice { return .captureLibrary }
        if states.pendingMeetingAudioWindow != nil { return .meetingAudio }
        if states.pendingFailedWindow != nil { return .failedMeetingAudio }
        if states.pendingDictationAudioWindow != nil { return .dictationAudio }
        if states.wantsFreeUpSpace { return .freeUpSpace }
        return nil
    }

    static func title(for slot: StorageConfirmationSlot, states: StorageConfirmationStates) -> String {
        switch slot {
        case .captureLibrary:
            return "Bring your saved captures along?"
        case .meetingAudio:
            return states.pendingMeetingAudioWindow == .dontKeep
                ? "Stop keeping meeting audio?"
                : "Delete old meeting audio?"
        case .failedMeetingAudio:
            return "Keep failed recordings for 7 days?"
        case .dictationAudio:
            return states.pendingDictationAudioWindow == .off
                ? "Delete kept dictation audio?"
                : "Delete old dictation audio?"
        case .freeUpSpace:
            return "Free up space?"
        }
    }

    static let failedMeetingWarning = "Starting next launch, failed recordings older than 7 days will be deleted instead of waiting 30 days. This may erase the only copy of a meeting with no transcript."

    /// Body copy for the meeting and dictation prompts. The capture-library and
    /// free-up-space prompts keep their own copy at the call site.
    static func meetingAudioMessage(for window: AudioRetentionWindow) -> String {
        guard let days = window.days else { return "Meeting recordings stay, including failed recordings." }
        let warning = "At launch, failed recordings older than \(days) days are deleted even if they have no transcript. This may erase the only copy."
        if window == .dontKeep {
            return "Your transcripts and saved voices stay, and starred meetings keep their audio. A meeting's audio is deleted once its transcript is saved and its speakers are named, or after \(AudioRetentionWindow.dontKeepFallbackDays) days if they never are. Meetings that are already done lose theirs now. \(warning)"
        }
        return "Your transcripts and saved voices stay, and starred meetings keep their audio. Meeting audio older than \(window.title) is deleted now, and again automatically from then on. \(warning)"
    }

    /// The agent search model can go only while no agent uses it.
    static func freeUpSpaceMessage(
        whisperIsSelected: Bool,
        removesMeetingTitlesModel: Bool,
        removesWritingModels: Bool = false,
        removesAgentSearchModel: Bool = false,
        removedCohereModelTitles: [String] = []
    ) -> String {
        var message = whisperIsSelected
            ? "Transcripted will remove known old Parakeet folders. Whisper stays because it is selected."
            : "Transcripted will remove known old Parakeet folders and downloaded Whisper model files. The Voice model you use stays."
        if !removedCohereModelTitles.isEmpty {
            let names = removedCohereModelTitles.joined(separator: " and ")
            message += removedCohereModelTitles.count == 1
                ? " The \(names) download goes too, since it isn't your Voice model; picking it again downloads it again."
                : " The \(names) downloads go too, since neither is your Voice model; picking one again downloads it again."
        }
        if removesMeetingTitlesModel {
            message += " The meeting titles model goes too, since Titles and summaries is off. Your saved titles and summaries stay."
        }
        if removesWritingModels {
            message += " Leftover writing autocomplete models go too; your saved writing Markdown files stay."
        }
        if removesAgentSearchModel {
            message += " Smart search is off, so its download goes too. You can turn it back on anytime in Agent."
        }
        return message
    }

    static func dictationAudioMessage(for window: DictationAudioKeepWindow) -> String {
        window == .off
            ? "Your dictation text stays. All kept dictation audio is deleted now, and new dictations won't keep any."
            : "Your dictation text stays. Dictation audio older than \(window.title) is deleted now, and again automatically from then on."
    }
}

/// The one audio-window change a Storage pick or prompt answer makes. A meeting
/// choice can only ever produce `.applyMeeting` and a dictation choice only
/// `.applyDictation`, so one row can't change the other's window.
enum StorageRetentionEffect: Equatable {
    case none
    case applyMeeting(AudioRetentionWindow)
    case applyDictation(DictationAudioKeepWindow)

    /// Hands the window to the matching setting's apply callback, and only that one.
    func perform(
        applyMeeting: (AudioRetentionWindow) -> Void,
        applyDictation: (DictationAudioKeepWindow) -> Void
    ) {
        switch self {
        case .none:
            break
        case .applyMeeting(let window):
            applyMeeting(window)
        case .applyDictation(let window):
            applyDictation(window)
        }
    }
}

/// The Storage page's pending "Delete meeting audio after" and "Keep dictation
/// audio" choices, each in its own slot. Foundation-pure so the pick → prompt →
/// Delete/Cancel flow can be tested without SwiftUI.
struct StorageRetentionPrompts: Equatable {
    private(set) var pendingFailedWindow: AudioRetentionWindow?
    private(set) var pendingMeeting: AudioRetentionWindow?
    private(set) var pendingDictation: DictationAudioKeepWindow?

    mutating func requestShortFailedWindow(_ current: AudioRetentionWindow) {
        if current.days == 7 { pendingFailedWindow = current }
    }

    /// A pick on the meeting row. A window that can delete audio waits for the
    /// prompt; any other change applies right away.
    mutating func pickMeeting(_ window: AudioRetentionWindow, current: AudioRetentionWindow) -> StorageRetentionEffect {
        guard window != current else { return .none }
        if window.days != nil {
            pendingMeeting = window
            return .none
        }
        return .applyMeeting(window)
    }

    /// A pick on the dictation row. A shorter window (or Don't keep) can
    /// delete audio already kept, so it waits for the prompt.
    mutating func pickDictation(_ window: DictationAudioKeepWindow, current: DictationAudioKeepWindow) -> StorageRetentionEffect {
        guard window != current else { return .none }
        if current.deletesKeptAudio(switchingTo: window) {
            pendingDictation = window
            return .none
        }
        return .applyDictation(window)
    }

    /// What the destructive button on `slot`'s prompt applies. It reads only
    /// that slot, and is built with the alert so it doesn't depend on whether
    /// SwiftUI runs the button before or after dismissal.
    func confirmEffect(for slot: StorageConfirmationSlot) -> StorageRetentionEffect {
        switch slot {
        case .meetingAudio:
            return pendingMeeting.map(StorageRetentionEffect.applyMeeting) ?? .none
        case .dictationAudio:
            return pendingDictation.map(StorageRetentionEffect.applyDictation) ?? .none
        case .captureLibrary, .failedMeetingAudio, .freeUpSpace:
            return .none
        }
    }

    /// The prompt for `slot` closed (either button). Clears only that slot.
    mutating func dismiss(_ slot: StorageConfirmationSlot) {
        switch slot {
        case .meetingAudio:
            pendingMeeting = nil
        case .failedMeetingAudio:
            pendingFailedWindow = nil
        case .dictationAudio:
            pendingDictation = nil
        case .captureLibrary, .freeUpSpace:
            break
        }
    }

    /// The presenter's view of these prompts, merged with the page's others.
    func states(hasCaptureLibraryChoice: Bool = false, wantsFreeUpSpace: Bool = false) -> StorageConfirmationStates {
        StorageConfirmationStates(
            hasCaptureLibraryChoice: hasCaptureLibraryChoice,
            pendingFailedWindow: pendingFailedWindow,
            pendingMeetingAudioWindow: pendingMeeting,
            pendingDictationAudioWindow: pendingDictation,
            wantsFreeUpSpace: wantsFreeUpSpace
        )
    }
}
