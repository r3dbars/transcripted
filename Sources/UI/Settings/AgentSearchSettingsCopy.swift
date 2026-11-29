import Foundation

/// Words for "Better search for agents" (`AgentSearchModelController`), kept
/// out of the views so they can be tested. The row only reports what's
/// happening; there is nothing to turn on or off.
enum AgentSearchSettingsCopy {
    static let title = "Better search for agents"

    static let info = "Transcripted downloads a 310 MB model by itself the first time you connect an agent. It lets agents find things even when you word them differently, and it runs on this Mac. On a hotspot or in Low Data Mode, the download waits for another network."

    enum State: Equatable {
        case caption(String)
        case progress(Double, String)
        case failed(String)
    }

    /// The row shows once an agent is in use, or a download or the model
    /// exists; never in a build without the feature or with the support-only
    /// setting off.
    static func showsRow(
        featureAvailable: Bool,
        isEnabled: Bool,
        status: AgentSearchModelController.ModelStatus,
        agentInUse: Bool
    ) -> Bool {
        featureAvailable && isEnabled && (agentInUse || status != .notDownloaded)
    }

    static func state(status: AgentSearchModelController.ModelStatus) -> State {
        switch status {
        case .notDownloaded:
            return .caption("Not downloaded yet")
        case .downloading(let received, let total):
            let fraction = total > 0 ? min(1, max(0, Double(received) / Double(total))) : 0
            return .progress(fraction, "\(wholeMegabytes(received)) of \(wholeMegabytes(total))")
        case .waitingForNetwork:
            return .caption("Waiting for Wi-Fi")
        case .ready:
            return .caption("On for your agents")
        case .failed(let failure):
            return .failed(message(for: failure))
        }
    }

    /// "124 MB": whole megabytes, so the total reads 310 MB, not 309.9 MB.
    static func wholeMegabytes(_ bytes: Int64) -> String {
        "\(Int((Double(max(0, bytes)) / 1_000_000).rounded())) MB"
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

    // MARK: - Storage

    static let storageTitle = "Agent search"

    /// The Free up space breakdown line, sized like the other models. In a
    /// build without the feature it shows only when an old download is
    /// still on disk. No Remove of its own: the app would download a model
    /// in use again at the next launch.
    static func storageLine(bytes: Int64, featureAvailable: Bool, isReclaimable: Bool) -> String? {
        guard featureAvailable || bytes > 0 else { return nil }
        guard bytes > 0 else { return "None" }
        let size = ModelCacheInventory.formattedByteCount(bytes)
        return isReclaimable ? "\(size), can go" : "\(size), in use"
    }
}
