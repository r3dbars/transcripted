import Foundation

/// First-run steps, in order. One ask per screen, then two real dictations,
/// then the promise and Done. Calendar, agent connect and file import are not
/// setup steps. They live in Settings › General, Agent, and Meetings, respectively.
///
/// Paste access comes before the first take because the dictation key rides
/// an event tap that needs Accessibility: without it the key does nothing.
enum OnboardingStepKind: Hashable, CaseIterable {
    case welcome
    case microphone
    case accessibility
    /// First real dictation (hold the key, or tap it in tap-to-toggle mode).
    case tryIt
    /// Second real dictation, hands-free (tap, talk, tap). Only with Hold or tap.
    case tryHandsFree
    case systemAudio
    case promise
    case done

    var analyticsID: String {
        switch self {
        case .welcome: return "welcome"
        case .microphone: return "microphone"
        case .accessibility: return "accessibility"
        case .tryIt: return "try_it"
        case .tryHandsFree: return "try_hands_free"
        case .systemAudio: return "system_audio"
        case .promise: return "promise"
        case .done: return "done"
        }
    }

    var isPractice: Bool { self == .tryIt || self == .tryHandsFree }
}

/// What the onboarding footer offers on a step, and which steps apply right
/// now. The microphone is the only permission that gates finishing; once
/// macOS won't ask for it again (Don't Allow), setup offers a skip instead of
/// a dead end. `PermissionsOnboardingView` reads this; nothing here touches
/// permissions itself.
struct OnboardingNavigation: Equatable {
    static let steps: [OnboardingStepKind] = [
        .welcome, .microphone, .accessibility, .tryIt, .tryHandsFree, .systemAudio, .promise, .done,
    ]

    enum PrimaryAction: Equatable {
        case advance
        case requestMicrophone
        case requestAccessibility
        case requestSystemAudio
        case finish
    }

    enum SecondaryAction: Equatable {
        /// Jumps to Done without the microphone (only after Don't Allow).
        case skipMicrophone
        /// Moves on without this step.
        case skip
    }

    let step: OnboardingStepKind
    var microphoneGranted = false
    var microphoneBlocked = false
    var skippedMicrophone = false
    var accessibilityGranted = false
    /// Dictation shortcuts are on (a forced rerun may find them off).
    var dictationKeyEnabled = true
    var keyBehavior: DictationKeyBehavior = .holdOrTap
    var tryItDone = false
    var tryHandsFreeDone = false
    var systemAudioVerified = false
    var systemAudioChecking = false
    /// `TranscriptedPermissionKind.SystemAudioOnboardingPresentation.actionTitle`.
    var systemAudioActionTitle = "Grant"

    static func step(at index: Int) -> OnboardingStepKind {
        steps[min(max(index, 0), steps.count - 1)]
    }

    static func index(of step: OnboardingStepKind) -> Int {
        steps.firstIndex(of: step) ?? 0
    }

    /// The footer buttons stay put while the step changes under them, so the
    /// second click of a double-click would act on the next step (finish
    /// setup before Done is read, or fire a permission prompt early). Clicks
    /// this soon after a step change are dropped.
    static let actionSettleInterval: TimeInterval = 0.3

    /// Whether a footer click at `now` (system uptime) may act, given when
    /// the step last changed.
    static func acceptsFooterAction(at now: TimeInterval, lastStepChange: TimeInterval?) -> Bool {
        guard let lastStepChange, now >= lastStepChange else { return true }
        return now - lastStepChange >= actionSettleInterval
    }

    var hasRequiredPermissions: Bool {
        FirstRunExperience.hasRequiredMeetingSetup(microphoneGranted: microphoneGranted)
    }

    var canFinishSetup: Bool {
        hasRequiredPermissions || skippedMicrophone
    }

    /// A mic skip only hides the later steps while the mic is still off. If
    /// the person goes Back and grants it after all, setup shows paste access,
    /// practice and call audio again instead of jumping straight to Done.
    private var microphoneSkipApplies: Bool {
        skippedMicrophone && !microphoneGranted
    }

    /// Whether a step is part of this run. Practice needs the microphone and
    /// the dictation key; the hands-free take follows a finished first take,
    /// and only when the key does both hold and tap.
    func isShown(_ candidate: OnboardingStepKind) -> Bool {
        switch candidate {
        case .welcome, .promise, .done:
            return true
        case .microphone:
            return true
        case .accessibility, .systemAudio:
            return !microphoneSkipApplies
        case .tryIt:
            return !microphoneSkipApplies && microphoneGranted && dictationKeyEnabled
        case .tryHandsFree:
            return isShown(.tryIt) && tryItDone && keyBehavior == .holdOrTap
        }
    }

    /// The next shown step after this one, or nil on Done.
    var nextStep: OnboardingStepKind? {
        let start = Self.index(of: step) + 1
        return Self.steps.dropFirst(start).first(where: isShown)
    }

    /// The previous shown step, or nil on Welcome.
    var previousStep: OnboardingStepKind? {
        let end = Self.index(of: step)
        return Self.steps.prefix(end).last(where: isShown)
    }

    var primaryAction: PrimaryAction {
        switch step {
        case .welcome, .promise:
            return .advance
        case .microphone:
            return microphoneGranted ? .advance : .requestMicrophone
        case .accessibility:
            return accessibilityGranted ? .advance : .requestAccessibility
        case .tryIt, .tryHandsFree:
            return accessibilityGranted ? .advance : .requestAccessibility
        case .systemAudio:
            return systemAudioVerified ? .advance : .requestSystemAudio
        case .done:
            return .finish
        }
    }

    var primaryTitle: String {
        switch step {
        case .welcome:
            return "Set up"
        case .microphone:
            if microphoneGranted { return "Continue" }
            return microphoneBlocked ? "Open System Settings" : "Allow microphone"
        case .accessibility:
            return accessibilityGranted ? "Continue" : "Allow paste access"
        case .tryIt, .tryHandsFree:
            return accessibilityGranted ? "Continue" : "Allow paste access"
        case .systemAudio:
            if systemAudioVerified { return "Continue" }
            switch systemAudioActionTitle {
            case "Checking…": return "Checking…"
            case "Check": return "Check again"
            default: return "Allow call audio"
            }
        case .promise:
            return "Continue"
        case .done:
            // Done closes setup and opens Today in the main window.
            return "Done"
        }
    }

    var primaryDisabled: Bool {
        switch step {
        case .welcome, .microphone, .accessibility, .promise:
            return false
        case .tryIt:
            return accessibilityGranted && !tryItDone
        case .tryHandsFree:
            return accessibilityGranted && !tryHandsFreeDone
        case .systemAudio:
            return systemAudioChecking
        case .done:
            return !canFinishSetup
        }
    }

    var secondaryAction: SecondaryAction? {
        switch step {
        case .microphone:
            return microphoneBlocked && !microphoneGranted ? .skipMicrophone : nil
        case .accessibility:
            return accessibilityGranted ? nil : .skip
        case .tryIt:
            return tryItDone ? nil : .skip
        case .tryHandsFree:
            return tryHandsFreeDone ? nil : .skip
        case .systemAudio:
            // Skip stays while a check runs: a slow check never holds setup.
            return systemAudioVerified ? nil : .skip
        case .welcome, .promise, .done:
            return nil
        }
    }

    var secondaryTitle: String? {
        switch secondaryAction {
        case .skipMicrophone, .skip:
            return step.isPractice ? "Skip" : "Skip for now"
        case nil:
            return nil
        }
    }

    /// Whether the microphone skip may act right now.
    var canSkipMicrophone: Bool {
        step == .microphone && !microphoneGranted
    }

    /// "Step 2 of 4" across the asks and the takes, or nil on the welcome,
    /// promise and done screens. Call audio is optional and says so instead.
    var progressLabel: String? {
        switch step {
        case .welcome, .promise, .done:
            return nil
        case .systemAudio:
            return "Optional"
        case .microphone, .accessibility, .tryIt, .tryHandsFree:
            // Count eligible practice takes before the microphone is granted
            // or the first take completes, so neither event changes the total.
            var counting = self
            counting.microphoneGranted = true
            counting.tryItDone = true
            let counted: [OnboardingStepKind] = [.microphone, .accessibility, .tryIt, .tryHandsFree]
                .filter(counting.isShown)
            guard let position = counted.firstIndex(of: step) else { return nil }
            return "Step \(position + 1) of \(counted.count)"
        }
    }
}
