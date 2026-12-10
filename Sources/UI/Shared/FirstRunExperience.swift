import Foundation

struct FirstRunModelCardState: Equatable {
    enum Tone: Equatable {
        case ready
        case working
        case failed
    }

    let title: String
    let detail: String
    let status: String
    let progress: Double?
    let tone: Tone
}

/// The one button on the voice model card. Most states start or retry the
/// selected model's load; a model this Mac can never run offers another one.
enum VoiceModelStatusAction: Equatable {
    case load(title: String)
    case pickModel(TranscriptionModelChoice, title: String)

    var title: String {
        switch self {
        case .load(let title), .pickModel(_, let title):
            return title
        }
    }
}

/// What setup's last screen says about the voice model. The model downloads
/// in the background at launch, so "You're set." used to show while the first
/// dictation or meeting would still have to wait for it.
struct OnboardingDoneModelPresentation: Equatable {
    let headline: String
    /// One line naming the model and where it is, or nil when it's ready.
    let statusLine: String?
    let detail: String?
    let progress: Double?
    let isFailed: Bool
}

struct MenuBarPrimaryActionState: Equatable {
    let title: String
    let symbolName: String
    let isEnabled: Bool
    let subtitle: String

    init(
        title: String,
        symbolName: String,
        isEnabled: Bool,
        subtitle: String
    ) {
        self.title = title
        self.symbolName = symbolName
        self.isEnabled = isEnabled
        self.subtitle = subtitle
    }
}

enum FirstRunCompletionPath: String, Equatable {
    case meetings
    case dictation
}

enum FirstRunExperience {
    private static let failedModelSetupDetail = "Local voice setup needs another try. Retry download will try the same one-time local model setup again."

    static func modelPersistenceDetail(for model: TranscriptionModelChoice) -> String {
        "One-time \(model.approximateDownloadSize) download. The model is saved on this Mac outside the app bundle, so normal Transcripted updates do not download it again."
    }

    private static let downloadSourceDetail = "Downloading from huggingface.co."

    static func hasRequiredMeetingSetup(
        microphoneGranted: Bool
    ) -> Bool {
        microphoneGranted
    }

    static func onboardingCompletionAnalyticsProperties(
        completionPath: FirstRunCompletionPath,
        microphoneGranted: Bool = false,
        microphoneSkipped: Bool = false,
        systemAudioGranted: Bool,
        calendarGranted: Bool,
        meetingPromptsEnabled: Bool,
        firstDictationSaved: Bool,
        anonymousUsageEnabled: Bool,
        crashReportingEnabled: Bool,
        elapsedSeconds: Double?
    ) -> [String: String] {
        var properties: [String: String] = [
            "microphone_skipped": booleanString(microphoneSkipped),
            "dictation_ready": booleanString(microphoneGranted),
            "anonymous_usage_enabled": booleanString(anonymousUsageEnabled),
            "calendar_status": calendarStatus(
                calendarGranted: calendarGranted,
                meetingPromptsEnabled: meetingPromptsEnabled
            ),
            "completion_flow": completionPath.rawValue,
            "crash_reporting_enabled": booleanString(crashReportingEnabled),
            "first_dictation_saved": booleanString(firstDictationSaved),
            "meeting_recording_ready": booleanString(systemAudioGranted),
            "step_id": "done",
        ]

        if let elapsedSeconds {
            properties["flow_elapsed_bucket"] = AnalyticsReporter.durationBucket(seconds: elapsedSeconds)
        }

        return properties
    }

    private static func booleanString(_ value: Bool) -> String {
        value ? "true" : "false"
    }

    private static func calendarStatus(
        calendarGranted: Bool,
        meetingPromptsEnabled: Bool
    ) -> String {
        guard meetingPromptsEnabled else { return "disabled" }
        return calendarGranted ? "granted" : "not_granted"
    }

    /// Whether the voice model needs the person now, so Settings shows it
    /// at the top instead of inside Advanced: it failed (or its install is
    /// missing), or it is downloading. Idle ("On demand"), cached and loading
    /// are normal and stay put, so the card doesn't sit up top and then jump.
    static func modelNeedsAttention(_ state: ParakeetModelState, card: FirstRunModelCardState) -> Bool {
        if case .downloading = state { return true }
        return card.tone == .failed
    }

    /// True when `model` is Cohere Transcribe 2B on a Mac under the memory
    /// gate. The loader refuses it every time, so a retry can never work.
    static func modelExceedsThisMacMemory(
        _ model: TranscriptionModelChoice,
        physicalMemoryBytes: UInt64
    ) -> Bool {
        guard let variant = model.cohereVariant else { return false }
        return TranscriptionModelVisibilityPolicy.cohereLoadRefusal(
            for: variant, physicalMemoryBytes: physicalMemoryBytes
        ) != nil
    }

    static func modelStatusAction(
        for modelState: ParakeetModelState,
        model: TranscriptionModelChoice,
        isLocallyInstalled: Bool,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> VoiceModelStatusAction? {
        if modelExceedsThisMacMemory(model, physicalMemoryBytes: physicalMemoryBytes) {
            // Nano covers the same 14 languages, so it's the closest pick.
            return .pickModel(.cohereNano, title: "Use \(TranscriptionModelChoice.cohereNano.title)")
        }
        // Script-installed models can't be downloaded; the button only
        // re-checks the install or retries the load.
        if model.parakeetVariant?.isLocalInstallOnly == true {
            switch modelState {
            case .notLoaded, .failed:
                guard isLocallyInstalled else { return .load(title: "Check again") }
                if case .failed = modelState { return .load(title: "Try again") }
                return .load(title: "Load now")
            case .cached:
                return .load(title: "Load now")
            case .downloading, .loading, .ready:
                return nil
            }
        }
        switch modelState {
        case .notLoaded:
            return .load(title: "Download now")
        case .cached:
            return .load(title: "Load now")
        case .failed:
            return .load(title: "Retry download")
        case .downloading, .loading, .ready:
            return nil
        }
    }

    static func modelCard(
        for modelState: ParakeetModelState,
        model: TranscriptionModelChoice = .parakeetTDTv3,
        isLocallyInstalled: Bool = true,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> FirstRunModelCardState {
        // A 2B pick synced or managed from a bigger Mac stays selected, but
        // it can't load here in any state, so say why instead of "Retry".
        if modelExceedsThisMacMemory(model, physicalMemoryBytes: physicalMemoryBytes) {
            let minimum = TranscriptionModelVisibilityPolicy.cohereTranscribe2BMinimumMemoryGB
            return FirstRunModelCardState(
                title: "\(model.title) needs \(minimum) GB of memory",
                detail: "This Mac has less than \(minimum) GB, so \(model.title) can't run here. \(TranscriptionModelChoice.cohereNano.title) handles the same languages, or pick \(TranscriptionModelChoice.parakeetTDTv3.title), the default, in Voice model.",
                status: "Needs \(minimum) GB",
                progress: nil,
                tone: .failed
            )
        }
        // A script-installed model has nothing to download, so Retry download
        // and download sizes don't apply. Say whether the install is missing
        // or present but failed to load, since only one needs a reinstall.
        if model.parakeetVariant?.isLocalInstallOnly == true {
            switch modelState {
            case .notLoaded where !isLocallyInstalled, .failed where !isLocallyInstalled:
                return FirstRunModelCardState(
                    title: "\(model.title) isn't installed",
                    detail: "This experimental model is installed by a script, not downloaded. Install it with scripts/models/parakeet-ultra, or pick Parakeet V3.",
                    status: "Not installed",
                    progress: nil,
                    tone: .failed
                )
            case .notLoaded:
                return FirstRunModelCardState(
                    title: "\(model.title) starts on first use",
                    detail: "This experimental model is installed on this Mac. Transcripted loads it into memory when dictation, a meeting, or an import starts.",
                    status: "On demand",
                    progress: nil,
                    tone: .working
                )
            case .failed(let message):
                // Only our own path-free text reaches the card; anything else
                // may be raw Core ML output.
                let known = ParakeetLocalModelError.allCases.map(\.localizedDescription)
                let reason = known.contains(message)
                    ? message
                    : ParakeetLocalModelError.loadFailed.localizedDescription
                return FirstRunModelCardState(
                    title: "Couldn't load \(model.title)",
                    detail: "\(reason) You can also pick Parakeet V3.",
                    status: "Retry needed",
                    progress: nil,
                    tone: .failed
                )
            case .downloading, .cached, .loading, .ready:
                break
            }
        }
        switch modelState {
        case .notLoaded:
            return FirstRunModelCardState(
                title: "\(model.title) starts on first use",
                detail: "The voice model isn't on this Mac yet. \(modelPersistenceDetail(for: model)) It downloads the first time you dictate, record, or import, or use Download now to get it ready.",
                status: "On demand",
                progress: nil,
                tone: .working
            )
        case .downloading(let progress):
            let percentage = max(0, min(100, Int(progress * 100)))
            return FirstRunModelCardState(
                title: "Downloading \(model.title)",
                detail: "\(modelPersistenceDetail(for: model)) \(downloadSourceDetail) Keep Transcripted open; if the download fails, use Retry download.",
                status: progress > 0 ? "\(percentage)% complete" : "Starting download",
                progress: max(0.12, min(0.84, 0.12 + progress * 0.72)),
                tone: .working
            )
        case .cached:
            return FirstRunModelCardState(
                title: "\(model.title) cached on device",
                detail: "Downloaded to this Mac. It loads into memory when you dictate, record, or import.",
                status: "Cached",
                progress: nil,
                tone: .ready
            )
        case .loading:
            return FirstRunModelCardState(
                title: "Loading \(model.title)",
                detail: "Transcripted has the model files on this Mac and is loading them into memory.",
                status: "Almost ready",
                progress: 0.92,
                tone: .working
            )
        case .ready:
            return FirstRunModelCardState(
                title: "\(model.title) ready on device",
                detail: "Saved on this Mac, so app updates don't download it again.",
                status: "Ready",
                // No progress: a finished model has nothing to report, and a
                // 1.0 bar kept the Settings card on screen forever.
                progress: nil,
                tone: .ready
            )
        case .failed(let message):
            return FirstRunModelCardState(
                title: "Couldn't load \(model.title)",
                // Cohere models say why (offline, disk space, failed check).
                detail: model.isCohere && !message.isEmpty ? message : failedModelSetupDetail,
                status: "Retry needed",
                progress: nil,
                tone: .failed
            )
        }
    }

    static func onboardingDoneModelPresentation(
        for modelState: ParakeetModelState,
        model: TranscriptionModelChoice = .parakeetTDTv3,
        isLocallyInstalled: Bool = true
    ) -> OnboardingDoneModelPresentation {
        let card = modelCard(for: modelState, model: model, isLocallyInstalled: isLocallyInstalled)
        // A script-installed model is already on this Mac and loads on
        // demand, so there's nothing to wait for.
        if model.parakeetVariant?.isLocalInstallOnly == true,
           isLocallyInstalled,
           case .notLoaded = modelState {
            return OnboardingDoneModelPresentation(
                headline: "You're set.",
                statusLine: nil,
                detail: nil,
                progress: nil,
                isFailed: false
            )
        }
        switch card.tone {
        case .ready:
            return OnboardingDoneModelPresentation(
                headline: "You're set.",
                statusLine: nil,
                detail: nil,
                progress: nil,
                isFailed: false
            )
        case .failed:
            return OnboardingDoneModelPresentation(
                headline: "Almost set.",
                statusLine: card.title,
                detail: model.parakeetVariant?.isLocalInstallOnly == true
                    ? card.detail
                    : "Try again from the voice model in Settings. Dictation and meetings need it.",
                progress: nil,
                isFailed: true
            )
        case .working:
            let statusLine: String
            switch modelState {
            case .downloading, .loading:
                statusLine = "\(card.title) · \(card.status)"
            default:
                statusLine = "Getting \(model.title) ready"
            }
            return OnboardingDoneModelPresentation(
                headline: "Almost set.",
                statusLine: statusLine,
                detail: "It keeps going after you click Done. Your first dictation waits for it.",
                progress: card.progress,
                isFailed: false
            )
        }
    }

    static func dictationAction(
        for modelState: ParakeetModelState,
        isDictating: Bool = false
    ) -> MenuBarPrimaryActionState {
        if isDictating {
            // Clicking "Start Dictation" mid-dictation did nothing, so the
            // button offers Stop here. The menu bar shows it as "Done" with a
            // checkmark, so it doesn't read as a second meeting Stop.
            return MenuBarPrimaryActionState(
                title: "Stop Dictation",
                symbolName: "checkmark.circle.fill",
                isEnabled: true,
                subtitle: ""
            )
        }

        // Steady states stay quiet: subtitles only carry setup/failure state,
        // so the everyday popover reads as clean single-line actions.
        let subtitle: String
        switch modelState {
        case .ready:
            subtitle = ""
        case .failed:
            subtitle = "Couldn't load the voice model. Try again."
        case .notLoaded:
            subtitle = "Sets up the first time you use it"
        case .downloading:
            subtitle = "Downloading the voice model, one time"
        case .cached:
            subtitle = "Ready. Loads when you start."
        case .loading:
            subtitle = "Loading the voice model"
        }

        return MenuBarPrimaryActionState(
            title: "Start Dictation",
            symbolName: "mic.fill",
            isEnabled: true,
            subtitle: subtitle
        )
    }

    static func meetingAction(
        dictationReady: Bool,
        meetingsStatus: String,
        isRecording: Bool = false,
        isSaving: Bool = false
    ) -> MenuBarPrimaryActionState {
        if isRecording && isSaving {
            // Stop already happened; the audio is being handed off. Clicking
            // again would do nothing, so say so instead of offering Stop.
            return MenuBarPrimaryActionState(
                title: "Saving Meeting…",
                symbolName: "stop.circle",
                isEnabled: false,
                subtitle: ""
            )
        }
        if isRecording {
            // The red row tone and elapsed timer already say "recording";
            // a subtitle would repeat them.
            return MenuBarPrimaryActionState(
                title: "Stop Meeting",
                symbolName: "stop.circle.fill",
                isEnabled: true,
                subtitle: ""
            )
        }

        let subtitle: String
        switch meetingsStatus {
        case "Ready":
            subtitle = ""
        case "Failed":
            subtitle = "Couldn't load the voice model for meetings. Try again."
        default:
            subtitle = dictationReady
                ? "Loading the voice model for meetings"
                : "Sets up the first time you use it"
        }

        return MenuBarPrimaryActionState(
            title: "Record Meeting",
            symbolName: "record.circle.fill",
            isEnabled: true,
            subtitle: subtitle
        )
    }
}
