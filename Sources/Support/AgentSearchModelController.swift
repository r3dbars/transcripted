import Combine
import Foundation

/// Owns "Better search for agents", which is automatic: no switch. The
/// model downloads only for someone who uses an agent (the app installed the
/// helper, or a helper asked for the model), checked at launch, when
/// Settings opens and after a Connect; nothing polls. That automatic
/// download skips expensive and constrained networks and waits for the next
/// check; "Try again" after a failure may use any network. When the helper
/// says the model failed its hash (`mcp/embedding-server/model-failure.json`
/// exists), the same check hashes it again against the app's pin and
/// downloads it again if it really is damaged. The hidden
/// `AgentSearchPreferences` key turns it all off and removes the model.
/// Nothing here logs or reports transcript text, titles, paths or names.
@MainActor
final class AgentSearchModelController: ObservableObject {
    enum ModelStatus: Equatable {
        case notDownloaded
        case downloading(received: Int64, total: Int64)
        /// The automatic download found only a hotspot or Low Data Mode
        /// network. Tried again at the next launch or Settings open.
        case waitingForNetwork
        case ready
        case failed(PinnedModelFailure)
    }

    /// The hidden support setting, read again at every check.
    @Published private(set) var isEnabled: Bool
    @Published private(set) var modelStatus: ModelStatus
    /// What the last check found; the status row shows only once it's true
    /// (or a download or the model exists).
    @Published private(set) var agentInUse = false

    /// `AgentSearchFeature.bundledServerCanLoadSearchModel` in the app.
    /// While false there's no row, no download and no marker check.
    let isFeatureAvailable: Bool
    let store: PinnedModelStore
    private let defaults: UserDefaults
    private let agentIsInUse: () -> Bool
    private let modelFailureMarker: URL?
    private let removeModelFiles: @Sendable () throws -> ModelCacheCleanupResult
    private var downloadTask: Task<Void, Never>?
    private var downloadGeneration = 0
    /// A download that was cancelled but may still be writing its last bytes.
    private var unwindingDownload: Task<Void, Never>?
    private var modelRemoval: Task<ModelCacheCleanupResult, Error>?
    /// The hash check the helper's failure file asked for.
    private var modelCheck: Task<Void, Never>?
    /// The failure file this process already answered, so a helper's file
    /// left behind costs one re-hash per launch, not one per Settings open.
    private var answeredFailureMarker: MarkerStamp?

    static let shared: AgentSearchModelController = {
        let paths = AgentSearchPaths()
        return AgentSearchModelController(
            store: paths.modelStore(asset: .agentSearch),
            defaults: .standard,
            isFeatureAvailable: AgentSearchFeature.bundledServerCanLoadSearchModel,
            // Harness launches never count as someone using an agent.
            agentIsInUse: {
                !AutomatedLaunchEnvironment.isActive() && AgentSearchUsePolicy.agentIsInUse(
                    paths: paths,
                    bundledHelperURL: ClaudeDesktopIntegrationInstaller.bundledMCPBinaryURL()
                )
            },
            modelFailureMarker: AutomatedLaunchEnvironment.isActive() ? nil : paths.modelFailureURL
        )
    }()

    init(
        store: PinnedModelStore,
        defaults: UserDefaults,
        isFeatureAvailable: Bool,
        agentIsInUse: @escaping () -> Bool,
        modelFailureMarker: URL? = nil,
        removeModelFiles: (@Sendable () throws -> ModelCacheCleanupResult)? = nil
    ) {
        self.store = store
        self.defaults = defaults
        self.isFeatureAvailable = isFeatureAvailable
        self.agentIsInUse = agentIsInUse
        self.modelFailureMarker = modelFailureMarker
        let modelsRoot = store.rootDirectory.deletingLastPathComponent()
        self.removeModelFiles = removeModelFiles ?? {
            try ModelCacheInventory.removeAgentSearchModels(modelsRootDirectory: modelsRoot)
        }
        self.isEnabled = AgentSearchPreferences.isEnabled(userDefaults: defaults)
        self.modelStatus = store.isInstalled ? .ready : .notDownloaded
    }

    /// The model is wanted on this Mac: Storage lists it as in use and Free
    /// up space leaves it alone. False with no agent in use, with the hidden
    /// setting off, or in a build without the feature.
    var modelIsInUse: Bool { isFeatureAvailable && isEnabled && agentInUse }

    // MARK: - When to download

    /// Called once at launch: resumes or starts the download, retrying one
    /// that failed or waited for a network last time, if an agent is in use.
    func launch() {
        if case .failed = modelStatus { modelStatus = store.isInstalled ? .ready : .notDownloaded }
        checkForAgentUse()
    }

    /// Settings opened (or an agent was just connected): start the download
    /// if an agent is now in use, or repair a model the helper rejected. A
    /// failed download waits for Try again; one waiting for a network goes
    /// again.
    func checkForAgentUse() {
        guard isFeatureAvailable else { return }
        guard refreshHiddenSetting() else { return }
        agentInUse = agentIsInUse()
        guard modelRemoval == nil, downloadTask == nil, modelCheck == nil else { return }
        if store.isInstalled {
            if startModelCheckIfHelperRejectedIt() { return }
            modelStatus = .ready
            return
        }
        if case .failed = modelStatus { return }
        if modelStatus == .ready { modelStatus = .notDownloaded }
        guard agentInUse else { return }
        startDownload(network: .avoidCostly)
    }

    /// "Try again" after a failed download. Someone asked, so any network.
    func retry() {
        guard isFeatureAvailable, isEnabled, downloadTask == nil, modelRemoval == nil, modelCheck == nil else { return }
        if store.isInstalled {
            modelStatus = .ready
            return
        }
        startDownload(network: .any)
    }

    /// Storage › Free up space: removes `models/agent-search` only if the
    /// model still isn't in use when the removal starts (an agent may have
    /// been connected since the click).
    func removeModelWhileOff() async throws -> ModelCacheCleanupResult {
        if isFeatureAvailable, AgentSearchPreferences.isEnabled(userDefaults: defaults) {
            agentInUse = agentIsInUse()
        }
        guard !modelIsInUse else { return .empty }
        cancelDownload()
        return try await startRemoval().value
    }

    /// Waits for a running download, check or removal (tests).
    func waitUntilIdle() async {
        while downloadTask != nil || modelRemoval != nil || modelCheck != nil {
            if let downloadTask { await downloadTask.value }
            if let modelRemoval { _ = try? await modelRemoval.value }
            if let modelCheck { await modelCheck.value }
            await Task.yield()
        }
    }

    // MARK: - Hidden setting

    /// Reads the support-only key again. Off stops a download and removes
    /// whatever is on disk; returns whether it's on.
    private func refreshHiddenSetting() -> Bool {
        isEnabled = AgentSearchPreferences.isEnabled(userDefaults: defaults)
        guard !isEnabled else { return true }
        agentInUse = false
        cancelDownload()
        if modelRemoval == nil, FileManager.default.fileExists(atPath: store.rootDirectory.path) {
            _ = startRemoval()
        }
        return false
    }

    // MARK: - Repair

    private struct MarkerStamp: Equatable {
        let inode: UInt64
        let size: Int64
        let modified: Int64
    }

    private static func stamp(of url: URL) -> MarkerStamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return MarkerStamp(
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            modified: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        )
    }

    /// The helper's failure file is there and this process hasn't answered
    /// it yet: hash the installed model again off the main thread. A match
    /// leaves everything alone; a mismatch deletes it and downloads again.
    private func startModelCheckIfHelperRejectedIt() -> Bool {
        guard let marker = modelFailureMarker, let stamp = Self.stamp(of: marker),
              stamp != answeredFailureMarker else { return false }
        answeredFailureMarker = stamp
        let store = self.store
        modelCheck = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { store.verifyInstalledModelAgain() }.value
            guard let self else { return }
            self.modelCheck = nil
            guard self.isEnabled else { return }
            if result == .valid {
                self.modelStatus = .ready
                return
            }
            self.modelStatus = .notDownloaded
            if self.agentInUse { self.startDownload(network: .avoidCostly) }
        }
        return true
    }

    // MARK: - Download

    private func cancelDownload() {
        if let downloadTask {
            downloadTask.cancel()
            unwindingDownload = downloadTask
        }
        downloadTask = nil
        switch modelStatus {
        case .downloading, .failed, .waitingForNetwork: modelStatus = .notDownloaded
        case .notDownloaded, .ready: break
        }
    }

    /// Starts (or joins) the removal at once, so a download can't start in
    /// between: it first waits for a cancelled download to let go of the
    /// partial file.
    private func startRemoval() -> Task<ModelCacheCleanupResult, Error> {
        if let modelRemoval { return modelRemoval }
        let unwinding = unwindingDownload
        let remove = removeModelFiles
        let removal = Task { () throws -> ModelCacheCleanupResult in
            await unwinding?.value
            return try await Task.detached(priority: .utility) { try remove() }.value
        }
        modelRemoval = removal
        Task { [weak self] in
            _ = try? await removal.value
            guard let self, self.modelRemoval == removal else { return }
            self.modelRemoval = nil
            self.unwindingDownload = nil
            self.modelStatus = self.store.isInstalled ? .ready : .notDownloaded
            // An agent connected while removing (Free up space) gets its
            // download now. With the hidden setting off, nothing more: a
            // removal that failed waits for the next launch.
            if AgentSearchPreferences.isEnabled(userDefaults: self.defaults) {
                self.checkForAgentUse()
            }
        }
        return removal
    }

    private func startDownload(network: PinnedModelNetworkAccess) {
        guard downloadTask == nil, modelRemoval == nil else { return }
        modelStatus = .downloading(received: store.partialBytes, total: store.asset.expectedBytes)
        let store = self.store
        let throttle = ProgressThrottle()
        let sink = ProgressSink(controller: self)
        downloadGeneration += 1
        let generation = downloadGeneration
        downloadTask = Task { [weak self] in
            let work = Task.detached(priority: .utility) { () -> ModelStatus in
                do {
                    try await store.download(network: network) { received, total in
                        guard throttle.shouldPublish(received: received, total: total) else { return }
                        sink.publish(received: received, total: total)
                    }
                    return .ready
                } catch is PinnedModelWaitingForNetwork {
                    return .waitingForNetwork
                } catch let failure as PinnedModelFailure {
                    return .failed(failure)
                } catch is CancellationError {
                    return .failed(.offline)
                } catch {
                    return .failed(.installationFailed)
                }
            }
            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            guard let self, self.downloadGeneration == generation else { return }
            self.downloadTask = nil
            guard !Task.isCancelled, self.isEnabled else { return }
            self.modelStatus = result
        }
    }

    private func downloadProgressed(received: Int64, total: Int64) {
        guard case .downloading = modelStatus else { return }
        modelStatus = .downloading(received: received, total: total)
    }

    private final class ProgressSink: @unchecked Sendable {
        private weak var controller: AgentSearchModelController?

        init(controller: AgentSearchModelController) { self.controller = controller }

        func publish(received: Int64, total: Int64) {
            Task { @MainActor [weak controller] in
                controller?.downloadProgressed(received: received, total: total)
            }
        }
    }

    /// Publishes about every 0.25% so the download doesn't flood main.
    private final class ProgressThrottle: @unchecked Sendable {
        private let lock = NSLock()
        private var last: Int64 = -1

        func shouldPublish(received: Int64, total: Int64) -> Bool {
            let step = max(total / 400, 1)
            return lock.withLock {
                guard received == total || last < 0 || received - last >= step else { return false }
                last = received
                return true
            }
        }
    }
}
