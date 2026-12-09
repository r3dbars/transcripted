import Foundation

struct MeetingWarmupStatus: Equatable {
    let title: String
    let subtitle: String
    let detail: String
    let progress: Double
    let dictationStatus: String
    let meetingsStatus: String

    var isReadyForMenuHeader: Bool {
        guard progress >= 1.0 else { return false }
        return !Self.blockingDictationStatuses.contains(dictationStatus)
            && !Self.blockingMeetingStatuses.contains(meetingsStatus)
    }

    static let ready = MeetingWarmupStatus(
        title: "Transcripted is ready",
        subtitle: "Dictation and meetings are available",
        detail: "",
        progress: 1.0,
        dictationStatus: "Ready",
        meetingsStatus: "Ready"
    )

    static let dictationReadyMeetingsOnDemand = MeetingWarmupStatus(
        title: "Dictation is ready",
        subtitle: "Meetings load when started",
        detail: "",
        progress: 1.0,
        dictationStatus: "Ready",
        meetingsStatus: "On demand"
    )

    static let modelsOnDemand = MeetingWarmupStatus(
        title: "Transcripted is ready",
        subtitle: "Dictation and meetings load when started",
        detail: "The first use may download the local voice model once. The model is saved outside app updates after that.",
        progress: 1.0,
        dictationStatus: "On demand",
        meetingsStatus: "On demand"
    )

    private static let blockingDictationStatuses: Set<String> = [
        "Downloading",
        "Loading",
        "Failed",
    ]

    private static let blockingMeetingStatuses: Set<String> = [
        "Waiting",
        "Loading",
        "Starting",
        "Failed",
    ]
}

enum MeetingWarmupMeetingState: Equatable {
    case notLoaded
    case loading
    case ready
    case failed(String)
}

enum MeetingWarmupStatusPolicy {
    static func status(
        dictationState: ParakeetModelState,
        meetingState: MeetingWarmupMeetingState,
        isMeetingWarmupInFlight: Bool,
        shouldSurfaceMeetingWarmupFailure: Bool,
        separateMeetingSpeechState: ParakeetModelState? = nil
    ) -> MeetingWarmupStatus {
        guard let separateMeetingSpeechState else {
            return sharedStatus(
                dictationState: dictationState,
                meetingState: meetingState,
                isMeetingWarmupInFlight: isMeetingWarmupInFlight,
                shouldSurfaceMeetingWarmupFailure: shouldSurfaceMeetingWarmupFailure
            )
        }

        let speechAndDiarization: MeetingWarmupMeetingState
        var isMeetingLoading = isMeetingWarmupInFlight
        switch (separateMeetingSpeechState, meetingState) {
        case (.ready, _), (_, .failed):
            speechAndDiarization = meetingState
        case (.failed(let message), _):
            speechAndDiarization = .failed(message)
        case (.downloading, _), (.loading, _):
            speechAndDiarization = .loading
            isMeetingLoading = true
        case (.notLoaded, _), (.cached, _):
            speechAndDiarization = .notLoaded
        }
        let meetings = meetingStatus(
            speechAndDiarization,
            isMeetingWarmupInFlight: isMeetingLoading,
            shouldSurfaceMeetingWarmupFailure: shouldSurfaceMeetingWarmupFailure
        )
        if dictationState == .ready { return meetings }

        let dictation = sharedStatus(
            dictationState: dictationState,
            meetingState: .notLoaded,
            isMeetingWarmupInFlight: false,
            shouldSurfaceMeetingWarmupFailure: false
        )
        let primary: MeetingWarmupStatus
        switch dictationState {
        case .cached, .notLoaded:
            primary = meetings.meetingsStatus == "Failed" ? meetings : dictation
        default:
            primary = dictation
        }
        return MeetingWarmupStatus(
            title: primary.title,
            subtitle: primary == .modelsOnDemand ? "Dictation loads when started" : primary.subtitle,
            detail: primary.detail,
            progress: primary.progress,
            dictationStatus: dictation.dictationStatus,
            meetingsStatus: meetings.meetingsStatus
        )
    }

    private static func sharedStatus(
        dictationState: ParakeetModelState,
        meetingState: MeetingWarmupMeetingState,
        isMeetingWarmupInFlight: Bool,
        shouldSurfaceMeetingWarmupFailure: Bool
    ) -> MeetingWarmupStatus {
        if case .ready = dictationState, case .ready = meetingState {
            return .ready
        }

        switch dictationState {
        case .downloading(let progress):
            let percentage = clampedDownloadPercentage(progress)
            return MeetingWarmupStatus(
                title: "Getting ready",
                subtitle: "Downloading voice model",
                detail: "One-time download. Keep Transcripted open.",
                progress: max(0.08, min(0.62, 0.08 + progress * 0.54)),
                dictationStatus: percentage > 0 ? "Downloading \(percentage)%" : "Downloading",
                meetingsStatus: "Waiting"
            )
        case .loading:
            return MeetingWarmupStatus(
                title: "Getting ready",
                subtitle: "Loading voice model",
                detail: "Almost ready.",
                progress: 0.68,
                dictationStatus: "Loading",
                meetingsStatus: "Waiting"
            )
        case .cached:
            return MeetingWarmupStatus(
                title: "Dictation model cached",
                subtitle: "Dictation loads when started",
                detail: "The voice model is downloaded. It loads the first time you dictate.",
                progress: 1.0,
                dictationStatus: "Cached",
                meetingsStatus: "On demand"
            )
        case .failed(let message):
            return MeetingWarmupStatus(
                title: "Couldn't start dictation",
                subtitle: "The local dictation model failed to load",
                // Instruction first: the header clips at two lines, and the
                // raw loader message is the least useful part. A failed model
                // puts its Voice model card at the top of Settings, out of Advanced.
                detail: "Try dictation again, or press Retry download in Settings › Voice model. \(message)",
                progress: 0,
                dictationStatus: "Failed",
                meetingsStatus: "Waiting"
            )
        case .ready:
            return meetingStatus(
                meetingState,
                isMeetingWarmupInFlight: isMeetingWarmupInFlight,
                shouldSurfaceMeetingWarmupFailure: shouldSurfaceMeetingWarmupFailure
            )
        case .notLoaded:
            return .modelsOnDemand
        }
    }

    private static func clampedDownloadPercentage(_ progress: Double) -> Int {
        max(0, min(100, Int(progress * 100)))
    }

    private static func meetingStatus(
        _ meetingState: MeetingWarmupMeetingState,
        isMeetingWarmupInFlight: Bool,
        shouldSurfaceMeetingWarmupFailure: Bool
    ) -> MeetingWarmupStatus {
        switch meetingState {
        case .ready:
            return .ready
        case .failed(let message):
            guard shouldSurfaceMeetingWarmupFailure else {
                return .dictationReadyMeetingsOnDemand
            }
            return MeetingWarmupStatus(
                title: "Couldn't load meetings",
                subtitle: "Meeting transcription models failed to load",
                detail: message,
                progress: 0.72,
                dictationStatus: "Ready",
                meetingsStatus: "Failed"
            )
        case .loading:
            guard isMeetingWarmupInFlight else {
                return .ready
            }
            return MeetingWarmupStatus(
                title: "Getting ready",
                subtitle: "Loading transcription",
                detail: "Dictation is ready. Transcripted is still warming up meeting transcription in the background.",
                progress: 0.86,
                dictationStatus: "Ready",
                meetingsStatus: "Loading"
            )
        case .notLoaded:
            guard isMeetingWarmupInFlight else {
                return .dictationReadyMeetingsOnDemand
            }
            return MeetingWarmupStatus(
                title: "Getting ready",
                subtitle: "Loading transcription",
                detail: "Dictation is ready. Meeting transcription is still starting up.",
                progress: 0.76,
                dictationStatus: "Ready",
                meetingsStatus: "Starting"
            )
        }
    }
}
