import Foundation

/// Cohere voice model downloads in the model-cache inventory. They live in
/// the app cache (`cache/<variant folder>`), so without this they'd only show
/// as unlabeled "App cache" that Free up space can't reclaim.
extension ModelCacheSnapshot {
    func cohereBytes(for variant: CohereModelVariant) -> Int64 {
        cohereModelBytes[variant] ?? 0
    }

    /// Cohere downloads that can go: every variant but the selected Voice
    /// model's. The removal itself still refuses one a job is using.
    func reclaimableCohereVariants(selected: CohereModelVariant?) -> [CohereModelVariant] {
        CohereModelVariant.allCases.filter { $0 != selected && cohereBytes(for: $0) > 0 }
    }

    /// The Storage breakdown line for `variant`, or nil when nothing's on disk.
    func cohereStorageLine(for variant: CohereModelVariant, selected: CohereModelVariant?) -> String? {
        let bytes = cohereBytes(for: variant)
        guard bytes > 0 else { return nil }
        let size = ModelCacheInventory.formattedByteCount(bytes)
        return variant == selected ? "\(size), in use" : "\(size), can go"
    }
}

extension ModelCacheSnapshot {
    func formattedReclaimableSize(
        includeWhisper: Bool,
        includeMeetingTitles: Bool = false,
        includeAgentSearch: Bool = false
    ) -> String {
        ModelCacheInventory.formattedByteCount(
            reclaimableBytes(
                includeWhisper: includeWhisper,
                includeMeetingTitles: includeMeetingTitles,
                includeAgentSearch: includeAgentSearch
            )
        )
    }
}

extension ModelCacheInventory {
    /// Bytes per variant folder: the model, any partial download, and any
    /// load link a crash left behind. A folder that is a link is skipped,
    /// like the rest of the cache walk.
    static func measureCohereModels(
        in transcriptedCacheDirectory: URL,
        fileManager: FileManager = .default
    ) -> [CohereModelVariant: Int64] {
        var result: [CohereModelVariant: Int64] = [:]
        for variant in CohereModelVariant.allCases {
            let folder = transcriptedCacheDirectory.appendingPathComponent(variant.cacheFolderName, isDirectory: true)
            let isLink = (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
            guard !isLink else { continue }
            let bytes = directorySize(at: folder, fileManager: fileManager)
            if bytes > 0 { result[variant] = bytes }
        }
        return result
    }
}
