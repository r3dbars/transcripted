import Foundation

/// Words for "Smarter search" (`AgentSearchModelController`), kept
/// out of the views so they can be tested.
enum AgentSearchSettingsCopy {
    static let title = "Smart search"

    static let info = "Smart search downloads a 310 MB local model when you connect an AI tool. It helps AI tools find your notes by meaning even when you word things differently, and runs on this Mac."

    enum State: Equatable {
        case caption(String)
        case progress(Double, String)
        case failed(String)
    }

    static func state(status: AgentSearchModelController.ModelStatus) -> State {
        switch status {
        case .notDownloaded:
            return .caption("Off")
        case .downloading(let received, let total):
            let fraction = total > 0 ? min(1, max(0, Double(received) / Double(total))) : 0
            return .progress(fraction, "\(wholeMegabytes(received)) of \(wholeMegabytes(total))")
        case .waitingForNetwork:
            return .caption("Waiting for Wi-Fi")
        case .ready:
            return .caption("On")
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

    static let storageTitle = "Smart search"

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
