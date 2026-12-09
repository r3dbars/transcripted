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
    /// Each Cohere Transcribe on-demand download (`cache/<variant folder>`),
    /// plus any partial. Counted inside `transcriptedCacheBytes`.
    var cohereModelBytesByVariant: [CohereModelVariant: Int64] = [:]
    /// Whisper and Cohere bytes that sit inside the app cache. Storage lists
    /// them on their own lines, so App cache leaves them out.
    var cacheBytesListedSeparately: Int64 = 0

    var totalKnownBytes: Int64 {
        fluidAudioModelsBytes + transcriptedCacheBytes + meetingTitlesModelBytes + writingModelBytes
            + agentSearchModelBytes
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

    /// The app cache without the models Storage lists on their own lines,
    /// so the breakdown never counts a model twice.
    var appCacheOnlyBytes: Int64 {
        max(0, transcriptedCacheBytes - cacheBytesListedSeparately)
    }

    var formattedAppCacheOnlySize: String {
        ModelCacheInventory.formattedByteCount(appCacheOnlyBytes)
    }

    func cohereModelBytes(for variant: CohereModelVariant) -> Int64 {
        cohereModelBytesByVariant[variant] ?? 0
    }

    func formattedCohereModelSize(for variant: CohereModelVariant) -> String {
        ModelCacheInventory.formattedByteCount(cohereModelBytes(for: variant))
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
    /// that aren't the selected Voice model. Any leftover writing autocomplete
    /// models are always reclaimable.
    func reclaimableBytes(
        includeWhisper: Bool,
        includeMeetingTitles: Bool = false,
        includeAgentSearch: Bool = false,
        includeCohere: Set<CohereModelVariant> = []
    ) -> Int64 {
        staleFluidAudioModelBytes
            + (includeWhisper ? whisperModelsBytes : staleWhisperModelBytes)
            + (includeMeetingTitles ? meetingTitlesModelBytes : 0)
            + (includeAgentSearch ? agentSearchModelBytes : 0)
            + includeCohere.reduce(0) { $0 + cohereModelBytes(for: $1) }
            + writingModelBytes
    }

    func formattedReclaimableSize(
        includeWhisper: Bool,
        includeMeetingTitles: Bool = false,
        includeAgentSearch: Bool = false,
        includeCohere: Set<CohereModelVariant> = []
    ) -> String {
        ModelCacheInventory.formattedByteCount(
            reclaimableBytes(
                includeWhisper: includeWhisper,
                includeMeetingTitles: includeMeetingTitles,
                includeAgentSearch: includeAgentSearch,
                includeCohere: includeCohere
            )
        )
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
