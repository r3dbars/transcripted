import Foundation

/// What each voice model store takes on disk, measured by
/// `ModelCacheInventory.snapshot`, and what a Free up space removal freed.
struct ModelCacheSnapshot: Equatable {
    let fluidAudioModelsBytes: Int64
    let transcriptedCacheBytes: Int64
    let whisperModelsBytes: Int64
    let staleFluidAudioModelBytes: Int64
    let staleFluidAudioModelNames: [String]
    /// Retired Whisper model folders (such as the removed non-turbo
    /// Whisper Large V3) that can be reclaimed even while Whisper Turbo stays
    /// selected. Counted inside `whisperModelsBytes`, so never added on top of
    /// `whisperModelsBytes` when `includeWhisper` is true.
    var staleWhisperModelBytes: Int64 = 0
    var staleWhisperModelNames: [String] = []
    /// The on-device meeting titles model (Settings > Meetings > Titles and
    /// summaries), plus any partial download.
    var meetingTitlesModelBytes: Int64 = 0
    /// Leftover GGUF models under `models/writing/` from older builds that
    /// offered local writing autocomplete. Always reclaimable.
    var writingModelBytes: Int64 = 0
    /// The agent search model (Settings > Agent > Better search for agents),
    /// plus any partial download.
    var agentSearchModelBytes: Int64 = 0
    /// Cohere downloads per variant; inside the app cache, not in `transcriptedCacheBytes`.
    var cohereModelBytes: [CohereModelVariant: Int64] = [:]
    /// Whisper bytes that sit inside the app cache, so inside
    /// `transcriptedCacheBytes`. Storage lists Whisper on its own line, so
    /// App cache leaves them out.
    var whisperBytesInAppCache: Int64 = 0

    var totalKnownBytes: Int64 {
        fluidAudioModelsBytes + transcriptedCacheBytes + meetingTitlesModelBytes + writingModelBytes
            + agentSearchModelBytes + cohereModelBytes.values.reduce(0, +)
    }

    var formattedAgentSearchModelSize: String {
        ModelCacheInventory.formattedByteCount(agentSearchModelBytes)
    }

    var formattedMeetingTitlesModelSize: String {
        ModelCacheInventory.formattedByteCount(meetingTitlesModelBytes)
    }

    var formattedWritingModelSize: String {
        ModelCacheInventory.formattedByteCount(writingModelBytes)
    }

    var formattedTotalKnownSize: String {
        ModelCacheInventory.formattedByteCount(totalKnownBytes)
    }

    var formattedFluidAudioModelsSize: String {
        ModelCacheInventory.formattedByteCount(fluidAudioModelsBytes)
    }

    var formattedTranscriptedCacheSize: String {
        ModelCacheInventory.formattedByteCount(transcriptedCacheBytes)
    }

    /// The app cache without the Whisper models Storage lists on their own
    /// line, so the breakdown never counts a model twice.
    var appCacheOnlyBytes: Int64 {
        max(0, transcriptedCacheBytes - whisperBytesInAppCache)
    }

    var formattedAppCacheOnlySize: String {
        ModelCacheInventory.formattedByteCount(appCacheOnlyBytes)
    }

    var formattedWhisperModelsSize: String {
        ModelCacheInventory.formattedByteCount(whisperModelsBytes)
    }

    var formattedStaleFluidAudioModelSize: String {
        ModelCacheInventory.formattedByteCount(staleFluidAudioModelBytes)
    }

    /// `includeMeetingTitles` is true while nothing uses the shared titles
    /// model, so it is no longer needed; `includeAgentSearch` the same for
    /// Better search for agents, and `includeCohere` names the Cohere variants
    /// that can go. Any leftover writing autocomplete models are always
    /// reclaimable.
    func reclaimableBytes(
        includeWhisper: Bool,
        includeMeetingTitles: Bool = false,
        includeAgentSearch: Bool = false,
        includeCohere: [CohereModelVariant] = []
    ) -> Int64 {
        staleFluidAudioModelBytes
            + (includeWhisper ? whisperModelsBytes : staleWhisperModelBytes)
            + (includeMeetingTitles ? meetingTitlesModelBytes : 0)
            + (includeAgentSearch ? agentSearchModelBytes : 0)
            + writingModelBytes
            + Set(includeCohere).reduce(0) { $0 + cohereBytes(for: $1) }
    }

    var staleModelSummary: String {
        staleFluidAudioModelNames.isEmpty ? "none" : staleFluidAudioModelNames.joined(separator: ", ")
    }

    var diagnosticsFields: [String: String] {
        [
            "model_cache_total": formattedTotalKnownSize,
            "fluid_audio_models": formattedFluidAudioModelsSize,
            "transcripted_cache": formattedTranscriptedCacheSize,
            "whisper_models": formattedWhisperModelsSize,
            "known_stale_model_count": "\(staleFluidAudioModelNames.count)",
            "known_stale_model_size": formattedStaleFluidAudioModelSize,
            "known_stale_models": staleModelSummary,
        ]
    }
}

struct ModelCacheCleanupResult: Equatable {
    let removedBytes: Int64
    let removedNames: [String]

    static let empty = ModelCacheCleanupResult(removedBytes: 0, removedNames: [])

    func merging(_ other: ModelCacheCleanupResult) -> ModelCacheCleanupResult {
        ModelCacheCleanupResult(
            removedBytes: removedBytes + other.removedBytes,
            removedNames: removedNames + other.removedNames
        )
    }
}
