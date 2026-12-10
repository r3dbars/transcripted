import Foundation

extension PinnedModelAsset {
    /// The one pinned Gemma 4 E2B instruct model (Q4_K_M), shared on disk by
    /// Meeting Titles and Hybrid Smart Dictation Cleanup. Separate from
    /// Writing's model (Writing ships base builds, which can't do this job).
    static let meetingTitles = PinnedModelAsset(
        identifier: "gemma-4-e2b-it-q4km",
        repository: "unsloth/gemma-4-E2B-it-GGUF",
        revision: "0314792d7f1f7e229411f620751375812bb9faf2",
        fileName: "gemma-4-E2B-it-Q4_K_M.gguf",
        expectedBytes: 3_106_738_272,
        sha256: "740185b21d22ceb83a11c3aa62ad5842ef32c70f6096d756bbee85a1e4ec34b8"
    )
}

extension PinnedModelStore {
    /// Shared store instance for the on-device Gemma 4 E2B instruct model so
    /// Meeting Titles and Hybrid Smart Dictation Cleanup share one in-process
    /// SHA-256 verification cache instead of hashing the 3.1 GB file twice per
    /// app session.
    /// Layout: `<models/meeting-titles>/<identifier>/model.gguf`. The partial
    /// keeps the old `model.gguf.partial` name so a half-done download resumes.
    static let sharedMeetingTitles: PinnedModelStore = {
        let root = ModelCacheInventory.defaultMeetingTitlesModelsDirectory()
        return PinnedModelStore(
            asset: .meetingTitles,
            rootDirectory: root,
            modelDirectory: root.appendingPathComponent(PinnedModelAsset.meetingTitles.identifier, isDirectory: true),
            modelFileName: "model.gguf",
            partialFileName: "model.gguf.partial"
        )
    }()
}
