// DictationReadinessWaitPolicy.swift
// Small policy for deciding how dictation should react while waiting for
// Parakeet input readiness.

import Combine
import Foundation

enum DictationReadinessWaitAction: Equatable {
    case waitForRecovery
    case refreshInputReadiness
    case forceInputRecovery
    case startRecording
    case startRecoveryRecording
}

struct DictationReadinessWaitPolicy {
    private static let refreshesBeforeRecoveryStart = 4
    private static let startFailuresBeforeForcedRecovery = 2
    private static let maxRecoveryStartAttempts = 2
    private static let forcedRecoveryRefreshThreshold = TranscriptedConstants.dictationReadinessForcedRecoveryRefreshes
    private static let maxForcedRecoveryAttempts = TranscriptedConstants.dictationReadinessForcedRecoveryAttempts

    static func readyInputChanges(
        isRecovering: AnyPublisher<Bool, Never>,
        inputFormatReady: AnyPublisher<Bool, Never>
    ) -> AnyPublisher<Void, Never> {
        isRecovering.combineLatest(inputFormatReady)
            .filter { !$0.0 && $0.1 }
            .first()
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    static func action(
        isRecovering: Bool,
        inputFormatReady: Bool,
        readyStartFailures: Int = 0,
        readinessRefreshes: Int = 0,
        forcedRecoveryAttempts: Int = 0,
        recoveryStartAttempts: Int = 0,
        readinessRefreshTimedOut: Bool = false
    ) -> DictationReadinessWaitAction {
        if isRecovering {
            return .waitForRecovery
        }

        if inputFormatReady {
            let nextForcedRecoveryThreshold = startFailuresBeforeForcedRecovery * (forcedRecoveryAttempts + 1)
            if readyStartFailures >= nextForcedRecoveryThreshold,
               forcedRecoveryAttempts < maxForcedRecoveryAttempts {
                return .forceInputRecovery
            }
            return .startRecording
        }

        let refreshedEnoughForRecoveryStart = readinessRefreshes >= refreshesBeforeRecoveryStart
        let shouldTryRecoveryStart = readinessRefreshTimedOut
            || refreshedEnoughForRecoveryStart
        if shouldTryRecoveryStart,
           recoveryStartAttempts == 0 {
            return .startRecoveryRecording
        }

        if refreshedEnoughForRecoveryStart,
           forcedRecoveryAttempts > 0,
           forcedRecoveryAttempts < maxForcedRecoveryAttempts,
           recoveryStartAttempts < maxRecoveryStartAttempts {
            return .startRecoveryRecording
        }

        if readinessRefreshes >= forcedRecoveryRefreshThreshold,
           forcedRecoveryAttempts < maxForcedRecoveryAttempts {
            return .forceInputRecovery
        }

        return .refreshInputReadiness
    }
}

struct DictationReadinessRefreshTimeoutPolicy {
    static func timedOut(
        startedAt: TimeInterval?,
        now: TimeInterval
    ) -> Bool {
        let timeout = TranscriptedConstants.dictationReadinessRefreshTimeout
        guard timeout > 0, let startedAt else { return false }
        return now - startedAt >= timeout
    }
}
