import Foundation

/// Tracks observed local LLM throughput and prompt-prefill overhead using an
/// exponential moving average so admission can predict per-take latency.
struct DictationSmartCleanupTimingEstimator: Sendable, Equatable {
    private static let defaultTokensPerSecond = 55.0
    private static let defaultPrefillMs = 120.0
    private static let minValidTokensPerSecond = 5.0
    private static let maxValidTokensPerSecond = 1000.0
    private static let minValidPromptMs = 0.0
    private static let maxValidPromptMs = 10_000.0
    private static let emaAlpha = 0.35
    private static let estimatedTokensPerWord = 1.35

    private(set) var tokensPerSecond: Double
    private(set) var prefillMs: Double
    private(set) var tpsSampleCount: Int
    private(set) var prefillSampleCount: Int
    private(set) var sampleCount: Int

    init(tokensPerSecond: Double = 55.0, prefillMs: Double = 120.0, sampleCount: Int = 0) {
        self.tokensPerSecond = (tokensPerSecond.isFinite && tokensPerSecond > 0)
            ? tokensPerSecond
            : Self.defaultTokensPerSecond
        self.prefillMs = (prefillMs.isFinite && prefillMs >= 0)
            ? prefillMs
            : Self.defaultPrefillMs
        let safeCount = max(0, sampleCount)
        self.sampleCount = safeCount
        self.tpsSampleCount = safeCount
        self.prefillSampleCount = safeCount
    }

    mutating func record(predictedTokensPerSecond: Double?, promptMs: Double?) {
        let validTps: Double?
        if let tps = predictedTokensPerSecond,
           tps.isFinite,
           tps > Self.minValidTokensPerSecond,
           tps <= Self.maxValidTokensPerSecond
        {
            validTps = tps
        } else {
            validTps = nil
        }

        let validPrompt: Double?
        if let prompt = promptMs,
           prompt.isFinite,
           prompt >= Self.minValidPromptMs,
           prompt <= Self.maxValidPromptMs
        {
            validPrompt = prompt
        } else {
            validPrompt = nil
        }

        guard validTps != nil || validPrompt != nil else { return }

        let alpha = Self.emaAlpha
        if let tps = validTps {
            if tpsSampleCount == 0 {
                tokensPerSecond = tps
            } else {
                tokensPerSecond = alpha * tps + (1.0 - alpha) * tokensPerSecond
            }
            tpsSampleCount += 1
        }
        if let prompt = validPrompt {
            if prefillSampleCount == 0 {
                prefillMs = prompt
            } else {
                prefillMs = alpha * prompt + (1.0 - alpha) * prefillMs
            }
            prefillSampleCount += 1
        }
        sampleCount += 1
    }

    func estimatedMilliseconds(wordCount: Int) -> Int {
        let words = max(0, wordCount)
        let effectiveTps = tokensPerSecond.isFinite ? max(1.0, tokensPerSecond) : Self.defaultTokensPerSecond
        let effectivePrefill = prefillMs.isFinite ? max(0.0, prefillMs) : Self.defaultPrefillMs
        let estimatedTokens = Double(words) * Self.estimatedTokensPerWord
        let decodeMs = (estimatedTokens / effectiveTps) * 1000.0
        return Int((effectivePrefill + decodeMs).rounded())
    }
}

/// Hardware, power, thermal, warm-server, and latency-budget admission gate for
/// local smart dictation cleanup.
enum DictationSmartCleanupAdmission {
    static let minimumMemoryBytes: UInt64 = 16 * 1024 * 1024 * 1024
    static let prewarmDelaySeconds: TimeInterval = 4.5

    private static let highMemoryThresholdBytes: UInt64 = 32 * 1024 * 1024 * 1024
    private static let fastMachineTokensPerSecondThreshold = 90.0

    enum SkipReason: String, Sendable, Equatable {
        case cleanupDisabled
        case insufficientMemory
        case modelNotInstalled
        case thermalThrottled
        case lowPowerMode
        case serverNotWarm
        case predictedLatencyExceeded
    }

    struct EnvironmentSnapshot: Sendable, Equatable {
        let cleanupEnabled: Bool
        let modelInstalled: Bool
        let physicalMemoryBytes: UInt64
        let thermalState: ProcessInfo.ThermalState
        let isLowPowerModeEnabled: Bool
        let isServerWarm: Bool
    }

    struct Decision: Sendable, Equatable {
        let admitted: Bool
        let skipReason: SkipReason?
        let estimatedMs: Int
        let budgetMs: Int
        let hardTimeoutSeconds: TimeInterval
    }

    static func idleTTLSeconds(physicalMemoryBytes: UInt64) -> TimeInterval {
        physicalMemoryBytes < highMemoryThresholdBytes ? 300 : 900
    }

    static func cacheRAMMiB(physicalMemoryBytes: UInt64) -> Int {
        physicalMemoryBytes < highMemoryThresholdBytes ? 512 : 2048
    }

    static func latencyBudgetMs(tokensPerSecond: Double) -> Int {
        tokensPerSecond >= fastMachineTokensPerSecondThreshold ? 1500 : 1800
    }

    static func canPrewarm(snapshot: EnvironmentSnapshot) -> SkipReason? {
        guard snapshot.cleanupEnabled else {
            return .cleanupDisabled
        }
        guard snapshot.physicalMemoryBytes >= minimumMemoryBytes else {
            return .insufficientMemory
        }
        guard snapshot.modelInstalled else {
            return .modelNotInstalled
        }
        if snapshot.thermalState == .serious || snapshot.thermalState == .critical {
            return .thermalThrottled
        }
        guard !snapshot.isLowPowerModeEnabled else {
            return .lowPowerMode
        }
        return nil
    }

    static func evaluate(
        wordCount: Int,
        snapshot: EnvironmentSnapshot,
        estimator: DictationSmartCleanupTimingEstimator
    ) -> Decision {
        let estimatedMs = estimator.estimatedMilliseconds(wordCount: wordCount)
        let budgetMs = latencyBudgetMs(tokensPerSecond: estimator.tokensPerSecond)
        let hardTimeoutSeconds = Double(budgetMs) * 1.2 / 1000.0

        if let prewarmSkip = canPrewarm(snapshot: snapshot) {
            return Decision(
                admitted: false,
                skipReason: prewarmSkip,
                estimatedMs: estimatedMs,
                budgetMs: budgetMs,
                hardTimeoutSeconds: hardTimeoutSeconds
            )
        }

        guard snapshot.isServerWarm else {
            return Decision(
                admitted: false,
                skipReason: .serverNotWarm,
                estimatedMs: estimatedMs,
                budgetMs: budgetMs,
                hardTimeoutSeconds: hardTimeoutSeconds
            )
        }

        guard estimatedMs <= budgetMs else {
            return Decision(
                admitted: false,
                skipReason: .predictedLatencyExceeded,
                estimatedMs: estimatedMs,
                budgetMs: budgetMs,
                hardTimeoutSeconds: hardTimeoutSeconds
            )
        }

        return Decision(
            admitted: true,
            skipReason: nil,
            estimatedMs: estimatedMs,
            budgetMs: budgetMs,
            hardTimeoutSeconds: hardTimeoutSeconds
        )
    }
}
