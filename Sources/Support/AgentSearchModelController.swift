import Combine
import Foundation

/// Owns "Better search for agents": the switch, the model download and its
/// removal. The download starts only for someone who uses an agent (the
/// app installed the helper, or a helper asked for the model), and only at
/// launch, when Settings opens, or when the switch goes on; nothing polls.
/// Turning it off cancels a download and removes the model. Nothing here
/// logs or reports transcript text, titles, paths or names.
@MainActor
final class AgentSearchModelController: ObservableObject {
    enum ModelStatus: Equatable {
        case notDownloaded
        case downloading(received: Int64, total: Int64)
        case ready
        case failed(PinnedModelFailure)
    }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var modelStatus: ModelStatus
    /// What the last check found; the switch's caption says when it waits.
    @Published private(set) var agentInUse = false

    /// `AgentSearchFeature.bundledServerCanLoadSearchModel` in the app.
    /// While false there's no switch, no download and no marker check.
    let isFeatureAvailable: Bool
    let store: PinnedModelStore
    private let defaults: UserDefaults
    private let agentIsInUse: () -> Bool
    private let removeModelFiles: @Sendable () throws -> ModelCacheCleanupResult
    private var downloadTask: Task<Void, Never>?
    private var downloadGeneration = 0
    /// A download that was cancelled but may still be writing its last bytes.
    private var unwindingDownload: Task<Void, Never>?
    private var modelRemoval: Task<ModelCacheCleanupResult, Error>?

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
            }
        )
    }()

    init(
        store: PinnedModelStore,
        defaults: UserDefaults,
        isFeatureAvailable: Bool,
        agentIsInUse: @escaping () -> Bool,
        removeModelFiles: (@Sendable () throws -> ModelCacheCleanupResult)? = nil
    ) {
        self.store = store
        self.defaults = defaults
        self.isFeatureAvailable = isFeatureAvailable
        self.agentIsInUse = agentIsInUse
        let modelsRoot = store.rootDirectory.deletingLastPathComponent()
        self.removeModelFiles = removeModelFiles ?? {
            try ModelCacheInventory.removeAgentSearchModels(modelsRootDirectory: modelsRoot)
        }
        self.isEnabled = AgentSearchPreferences.isEnabled(userDefaults: defaults)
        self.modelStatus = store.isInstalled ? .ready : .notDownloaded
    }

    /// The model is wanted on this Mac: Storage lists it as in use and Free
    /// up space leaves it alone.
    var modelIsInUse: Bool { isFeatureAvailable && isEnabled }

    var isRemovingModel: Bool { modelRemoval != nil }

    // MARK: - When to download

    /// Called once at launch: resumes or starts the download, retrying one
    /// that failed last time, if an agent is in use.
    func launch() {
        if case .failed = modelStatus { modelStatus = store.isInstalled ? .ready : .notDownloaded }
        checkForAgentUse()
    }

    /// Settings opened (or an agent was just connected): start the download
    /// if an agent is now in use. A failed download waits for Try again.
    func checkForAgentUse() {
        guard isFeatureAvailable, isEnabled else { return }
        agentInUse = agentIsInUse()
        guard modelRemoval == nil, downloadTask == nil else { return }
        if store.isInstalled {
            modelStatus = .ready
            return
        }
        if case .failed = modelStatus { return }
        guard agentInUse else { return }
        startDownload()
    }

    // MARK: - Settings

    /// On waits for an agent to be in use before downloading. Off cancels a
    /// download and removes the model.
    func setEnabled(_ enabled: Bool) {
        guard isFeatureAvailable, enabled != isEnabled else { return }
        isEnabled = enabled
        AgentSearchPreferences.setEnabled(enabled, userDefaults: defaults)
        if enabled {
            if case .failed = modelStatus { modelStatus = store.isInstalled ? .ready : .notDownloaded }
            // A removal in progress checks again itself once it's done.
            checkForAgentUse()
        } else {
            cancelDownload()
            _ = startRemoval()
        }
    }

    /// "Try again" after a failed download.
    func retry() {
        guard isFeatureAvailable, isEnabled, downloadTask == nil, modelRemoval == nil else { return }
        if store.isInstalled {
            modelStatus = .ready
            return
        }
        startDownload()
    }

    /// Storage › Free up space: removes `models/agent-search` only if the
    /// model still isn't in use when the removal starts (the switch may have
    /// gone on since the click), and never touches the switch. Turning it on
    /// during the removal starts the download once the removal is done.
    func removeModelWhileOff() async throws -> ModelCacheCleanupResult {
        guard !modelIsInUse else { return .empty }
        cancelDownload()
        return try await startRemoval().value
    }

    /// Storage's own Remove on the agent search line: turns the switch off
    /// (so it doesn't come back), cancels a download, waits for it to let go
    /// of the partial file, then removes `models/agent-search`.
    @discardableResult
    func removeModel() async throws -> ModelCacheCleanupResult {
        if isFeatureAvailable, isEnabled {
            isEnabled = false
            AgentSearchPreferences.setEnabled(false, userDefaults: defaults)
        }
        cancelDownload()
        return try await startRemoval().value
    }

    /// Waits for a running download or removal (tests).
    func waitUntilIdle() async {
        while downloadTask != nil || modelRemoval != nil {
            if let downloadTask { await downloadTask.value }
            if let modelRemoval { _ = try? await modelRemoval.value }
            await Task.yield()
        }
    }

    // MARK: - Download

    private func cancelDownload() {
        if let downloadTask {
            downloadTask.cancel()
            unwindingDownload = downloadTask
        }
        downloadTask = nil
        if case .downloading = modelStatus { modelStatus = .notDownloaded }
        if case .failed = modelStatus { modelStatus = .notDownloaded }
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
            // Turned back on while removing: check again now.
            self.checkForAgentUse()
        }
        return removal
    }

    private func startDownload() {
        guard downloadTask == nil, modelRemoval == nil else { return }
        modelStatus = .downloading(received: store.partialBytes, total: store.asset.expectedBytes)
        let store = self.store
        let throttle = ProgressThrottle()
        let sink = ProgressSink(controller: self)
        downloadGeneration += 1
        let generation = downloadGeneration
        downloadTask = Task { [weak self] in
            let work = Task.detached(priority: .utility) { () -> Result<Void, PinnedModelFailure> in
                do {
                    try await store.download { received, total in
                        guard throttle.shouldPublish(received: received, total: total) else { return }
                        sink.publish(received: received, total: total)
                    }
                    return .success(())
                } catch let failure as PinnedModelFailure {
                    return .failure(failure)
                } catch is CancellationError {
                    return .failure(.offline)
                } catch {
                    return .failure(.installationFailed)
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
            switch result {
            case .success:
                self.modelStatus = .ready
            case .failure(let failure):
                self.modelStatus = .failed(failure)
            }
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
