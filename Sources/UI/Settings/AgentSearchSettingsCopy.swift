import Foundation

/// Words for "Better search for agents" (`AgentSearchModelController`), kept
/// out of the views so they can be tested.
enum AgentSearchSettingsCopy {
    static let title = "Better search for agents"

    static let info = "Downloads a 310 MB model so agents find things even when you word them differently. It runs on this Mac. The download starts once you connect an agent. Turning this off removes the model, and agents go back to matching your exact words."

    enum State: Equatable {
        case caption(String)
        case progress(Double, String)
        case failed(String)
    }

    static func state(
        isEnabled: Bool,
        status: AgentSearchModelController.ModelStatus,
        agentInUse: Bool
    ) -> State {
        guard isEnabled else { return .caption(AgentSearchFeature.downloadSizeLabel) }
        switch status {
        case .notDownloaded:
            return .caption(agentInUse ? AgentSearchFeature.downloadSizeLabel : "Starts when you connect an agent")
        case .downloading(let received, let total):
            let fraction = total > 0 ? min(1, max(0, Double(received) / Double(total))) : 0
            let text = "\(ModelCacheInventory.formattedByteCount(received)) of \(ModelCacheInventory.formattedByteCount(total))"
            return .progress(fraction, text)
        case .ready:
            return .caption("On")
        case .failed(let failure):
            return .failed(message(for: failure))
        }
    }

    static func message(for failure: PinnedModelFailure) -> String {
        switch failure {
        case .offline: return "Download stopped"
        case .insufficientDiskSpace: return "Not enough disk space"
        case .serverRejectedRequest: return "Download failed"
        case .checksumMismatch, .invalidModel: return "Download was damaged"
        case .installationFailed: return "Couldn't save the model"
        }
    }

    static func help(isEnabled: Bool, status: AgentSearchModelController.ModelStatus) -> String {
        guard isEnabled else { return "Agents match your exact words." }
        if case .downloading = status { return "Downloading the search model." }
        return "Agents find things even when you word them differently."
    }

    // MARK: - Storage

    static let storageTitle = "Agent search"
    static let storageRemoveHelp = "Removes the agent search model and turns Better search for agents off."

    struct StorageLine: Equatable {
        let value: String
        /// A Remove of its own: shown only while the model is in use, since
        /// Free up space leaves models you use alone.
        let offersRemove: Bool
    }

    /// The Free up space breakdown line. In a build without the feature it
    /// shows only when an old download is still on disk.
    static func storageLine(bytes: Int64, featureAvailable: Bool, isReclaimable: Bool) -> StorageLine? {
        guard featureAvailable || bytes > 0 else { return nil }
        guard bytes > 0 else { return StorageLine(value: "None", offersRemove: false) }
        let size = ModelCacheInventory.formattedByteCount(bytes)
        if isReclaimable {
            return StorageLine(value: "\(size), can go", offersRemove: false)
        }
        return StorageLine(value: "\(size), in use", offersRemove: true)
    }
}
