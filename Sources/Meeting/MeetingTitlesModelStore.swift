import Foundation

// The meeting titles model's pin and folder layout. The download, resume and
// verification engine is `PinnedModelStore` in `Sources/Support/`, shared
// with agent search; these names keep the titles code reading as before.
typealias MeetingTitlesModelAsset = PinnedModelAsset
typealias MeetingTitlesModelFailure = PinnedModelFailure
typealias MeetingTitlesModelNetworkPolicy = PinnedModelNetworkPolicy
typealias MeetingTitlesModelFetching = PinnedModelFetching
typealias URLSessionMeetingTitlesModelFetcher = URLSessionPinnedModelFetcher
typealias MeetingTitlesModelStore = PinnedModelStore

extension PinnedModelAsset {
    /// The one pinned model for meeting titles: Gemma 4 E2B instruct, Q4_K_M.
    /// Separate from Writing's model (Writing ships base builds, which can't
    /// do this job). Pinned the same way Writing pins its model.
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
    /// `models/meeting-titles` under Application Support; the model-cache
    /// inventory measures and removes the same folder.
    static var meetingTitlesRootDirectory: URL {
        ModelCacheInventory.defaultMeetingTitlesModelsDirectory()
    }

    /// The titles layout: `<root>/<identifier>/model.gguf`. The asset is
    /// always named by the caller (`.meetingTitles` in the app).
    convenience init(
        asset: MeetingTitlesModelAsset,
        rootDirectory: URL = MeetingTitlesModelStore.meetingTitlesRootDirectory,
        fetcher: any MeetingTitlesModelFetching = URLSessionMeetingTitlesModelFetcher(),
        availableDiskSpace: @escaping @Sendable (URL) -> Int64? = MeetingTitlesModelStore.defaultDiskSpace,
        retryDelays: [Duration] = [.seconds(2), .seconds(8), .seconds(30)]
    ) {
        self.init(
            asset: asset,
            rootDirectory: rootDirectory,
            modelDirectory: rootDirectory.appendingPathComponent(asset.identifier, isDirectory: true),
            modelFileName: "model.gguf",
            partialFileName: Self.meetingTitlesPartialFileName(for: asset),
            fetcher: fetcher,
            availableDiskSpace: availableDiskSpace,
            retryDelays: retryDelays
        )
    }

    /// The pin every titles download so far used, when partials were all
    /// called `model.gguf.partial`. That pin keeps the old name, so a
    /// half-finished 3 GB download still resumes after an update; any later
    /// pin gets a pin-named partial like agent search's.
    static let meetingTitlesUnnamedPartialSHA256 = "740185b21d22ceb83a11c3aa62ad5842ef32c70f6096d756bbee85a1e4ec34b8"

    static func meetingTitlesPartialFileName(for asset: MeetingTitlesModelAsset) -> String {
        asset.sha256.lowercased() == meetingTitlesUnnamedPartialSHA256
            ? "model.gguf.partial"
            : pinnedPartialFileName(modelFileName: "model.gguf", asset: asset)
    }
}
