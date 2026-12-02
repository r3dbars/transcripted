import Combine
import Foundation

/// Owns the opt-in "Smarter search" (EmbeddingGemma 2) model lifecycle.
///
/// Off by default until the user explicitly clicks Turn on in Transcripted › Search
/// (existing installs that already have the pinned model on disk stay on).
/// When off, `launch()` and `checkForAgentUse()` do no network work and no
/// helper-marker scans so app launch stays completely free of overhead.
///
/// When the helper reports a hash mismatch (`mcp/embedding-server/model-failure.json`),
/// a launch or Settings check re-hashes the model off the main thread once per
/// failure file and re-downloads it only if it is actually damaged.
/// Nothing here logs or reports transcript text, titles, paths, or names.
@MainActor
final class AgentSearchModelController: ObservableObject {
    enum ModelStatus: Equatable {
        case notDownloaded
        case downloading(received: Int64, total: Int64)
        /// A resumed background download found only a hotspot or Low Data Mode
        /// network. Tried again at the next launch or Settings open.
        case waitingForNetwork
        case ready
        case failed(PinnedModelFailure)
    }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var modelStatus: ModelStatus
    /// Whether an MCP agent helper is installed on this Mac (informational only;
    /// users may opt into Smarter search before or after connecting an agent).
    @Published private(set) var agentInUse = false

    /// `AgentSearchFeature.bundledServerCanLoadSearchModel` in the app.
    let isFeatureAvailable: Bool
    let store: PinnedModelStore
    private let defaults: UserDefaults
    private let agentIsInUse: () -> Bool
    private let ensureProgramInstalled: @Sendable () -> Bool
    private let modelFailureMarker: URL?
    private let wantedMarkerURL: URL?
    private let removeModelFiles: @Sendable () throws -> ModelCacheCleanupResult
    private var downloadTask: Task<Void, Never>?
    private var downloadGeneration = 0
    /// A download that was cancelled but may still be writing its last bytes.
    private var unwindingDownload: Task<Void, Never>?
    private var modelRemoval: Task<ModelCacheCleanupResult, Error>?
    /// The hash check the helper's failure file asked for.
    private var modelCheck: Task<Void, Never>?
    /// Background copy/verify of `mcp/llama-server` before download/ready.
    private var programSyncTask: Task<Void, Never>?
    private var programSyncGeneration = 0
    private var hasSyncedProgramThisLaunch = false
    /// The failure file this process already answered, so a helper's file
    /// left behind costs one re-hash per launch, not one per Settings open.
    private var answeredFailureMarker: MarkerStamp?

    static let shared: AgentSearchModelController = {
        let paths = AgentSearchPaths()
        return AgentSearchModelController(
            store: paths.modelStore(asset: .agentSearch),
            defaults: .standard,
            isFeatureAvailable: AgentSearchFeature.bundledServerCanLoadSearchModel,
            agentIsInUse: {
                // Stat-only check on main actor — never read or copy multi-MB binaries here.
                guard !AutomatedLaunchEnvironment.isActive() else { return false }
                let fm = FileManager.default
                return fm.fileExists(atPath: paths.installedHelperURL.path)
                    || fm.fileExists(atPath: paths.wantedMarkerURL.path)
            },
            ensureProgramInstalled: {
                guard !AutomatedLaunchEnvironment.isActive() else { return true }
                let outcome = AgentSearchProgramSync.sync(
                    bundledHelperURL: ClaudeDesktopIntegrationInstaller.bundledMCPBinaryURL(),
                    programURL: paths.programURL,
                    featureAvailable: AgentSearchFeature.bundledServerCanLoadSearchModel
                )
                return outcome == .installed || outcome == .unchanged
            },
            modelFailureMarker: AutomatedLaunchEnvironment.isActive() ? nil : paths.modelFailureURL,
            wantedMarkerURL: AutomatedLaunchEnvironment.isActive() ? nil : paths.wantedMarkerURL
        )
    }()

    init(
        store: PinnedModelStore,
        defaults: UserDefaults,
        isFeatureAvailable: Bool,
        agentIsInUse: @escaping () -> Bool,
        ensureProgramInstalled: (@Sendable () -> Bool)? = nil,
        modelFailureMarker: URL? = nil,
        wantedMarkerURL: URL? = nil,
        removeModelFiles: (@Sendable () throws -> ModelCacheCleanupResult)? = nil
    ) {
        self.store = store
        self.defaults = defaults
        self.isFeatureAvailable = isFeatureAvailable
        self.agentIsInUse = agentIsInUse
        self.ensureProgramInstalled = ensureProgramInstalled ?? { true }
        self.modelFailureMarker = modelFailureMarker
        self.wantedMarkerURL = wantedMarkerURL
        let modelsRoot = store.rootDirectory.deletingLastPathComponent()
        self.removeModelFiles = removeModelFiles ?? {
            try ModelCacheInventory.removeAgentSearchModels(modelsRootDirectory: modelsRoot)
        }
        let installed = store.isInstalled
        self.isEnabled = AgentSearchPreferences.isEnabled(
            userDefaults: defaults,
            modelInstalledOnDisk: installed
        )
        self.modelStatus = installed ? .ready : .notDownloaded
    }

    /// True while Smarter search is opted in on a build that supports it.
    /// Storage lists the model as in use and Free up space leaves it alone.
    var modelIsInUse: Bool { isFeatureAvailable && isEnabled }

    // MARK: - Opt-in lifecycle

    /// Explicit user opt-in from Transcripted › Agent ("Turn on").
    /// Verifies/copies `mcp/llama-server` off-main first, then downloads over any network.
    func enable() {
        guard isFeatureAvailable else { return }
        AgentSearchPreferences.setEnabled(true, userDefaults: defaults)
        isEnabled = true
        guard modelRemoval == nil, downloadTask == nil, modelCheck == nil, programSyncTask == nil else { return }
        syncProgramThenProceed(network: .any, forceSync: true)
    }

    /// Called right after an AI tool is connected: turns Smart search on
    /// automatically over Wi-Fi unless the user previously opted out.
    func enableOnAgentConnect() {
        guard isFeatureAvailable else { return }
        agentInUse = true
        guard !AgentSearchPreferences.explicitOptOut(userDefaults: defaults) else { return }
        isEnabled = true
        guard modelRemoval == nil, downloadTask == nil, modelCheck == nil, programSyncTask == nil else { return }
        syncProgramThenProceed(network: .avoidCostly, forceSync: true)
    }

    /// Explicit user opt-out from Transcripted › Search ("Turn off & remove").
    /// Cancels any active download/check/sync and removes the model files off the main thread.
    func disableAndRemoveModel() {
        AgentSearchPreferences.setEnabled(false, userDefaults: defaults)
        isEnabled = false
        programSyncTask?.cancel()
        programSyncTask = nil
        cancelDownload()
        if let wantedMarkerURL {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: wantedMarkerURL)
            }
        }
        let needsCleanup = unwindingDownload != nil
            || modelCheck != nil
            || FileManager.default.fileExists(atPath: store.rootDirectory.path)
        if modelRemoval == nil, needsCleanup {
            _ = startRemoval()
        } else {
            modelStatus = .notDownloaded
        }
    }

    /// Called once at launch: zero work when Smarter search is off.
    /// When already opted in, resumes an interrupted download or repairs a damaged model.
    func launch() {
        if case .failed = modelStatus { modelStatus = store.isInstalled ? .ready : .notDownloaded }
        checkForAgentUse()
    }

    /// Settings opened (or an agent was just connected):
    /// - No agent connected & not opted in: does zero network/program work.
    /// - Agent connected (unless user explicitly opted out) or opted in:
    ///   verifies/repairs the installed model, or downloads/resumes over Wi-Fi.
    func checkForAgentUse() {
        guard isFeatureAvailable else { return }
        guard refreshEnabledSetting() else { return }
        guard modelRemoval == nil, downloadTask == nil, modelCheck == nil, programSyncTask == nil else { return }
        if !hasSyncedProgramThisLaunch {
            syncProgramInBackgroundOnce()
        }
        if store.isInstalled {
            if startModelCheckIfHelperRejectedIt() { return }
            modelStatus = .ready
            return
        }
        if case .failed = modelStatus { return }
        if modelStatus == .ready { modelStatus = .notDownloaded }
        startDownload(network: .avoidCostly)
    }

    /// "Try again" / "Download on this network" after a failure or wait. User asked directly, so any network.
    func retry() {
        guard isFeatureAvailable, isEnabled, downloadTask == nil, modelRemoval == nil, modelCheck == nil, programSyncTask == nil else { return }
        syncProgramThenProceed(network: .any, forceSync: !hasSyncedProgramThisLaunch)
    }

    /// Storage › Free up space: removes `models/agent-search` only while Smarter search is off.
    func removeModelWhileOff() async throws -> ModelCacheCleanupResult {
        _ = refreshEnabledSetting()
        guard !modelIsInUse else { return .empty }
        programSyncTask?.cancel()
        programSyncTask = nil
        cancelDownload()
        return try await startRemoval().value
    }

    /// Waits for a running download, check, program sync, or removal (tests & view model).
    func waitUntilIdle() async {
        while downloadTask != nil || modelRemoval != nil || modelCheck != nil || programSyncTask != nil {
            if let programSyncTask { await programSyncTask.value }
            if let downloadTask { await downloadTask.value }
            if let modelRemoval { _ = try? await modelRemoval.value }
            if let modelCheck { await modelCheck.value }
            await Task.yield()
        }
    }

    // MARK: - Preference sync

    private func refreshEnabledSetting() -> Bool {
        let installed = store.isInstalled
        let explicitOptOut = AgentSearchPreferences.explicitOptOut(userDefaults: defaults)
        let inUse = explicitOptOut ? false : agentIsInUse()
        agentInUse = inUse
        isEnabled = AgentSearchPreferences.isEnabled(
            userDefaults: defaults,
            modelInstalledOnDisk: installed,
            agentConnected: inUse
        )
        guard !isEnabled else { return true }
        programSyncTask?.cancel()
        programSyncTask = nil
        cancelDownload()
        // Only auto-remove if the user explicitly set the preference to false.
        if explicitOptOut,
           modelRemoval == nil,
           FileManager.default.fileExists(atPath: store.rootDirectory.path) {
            _ = startRemoval()
        }
        return false
    }

    private func syncProgramInBackgroundOnce() {
        let ensureProgram = self.ensureProgramInstalled
        hasSyncedProgramThisLaunch = true
        Task { [weak self] in
            let ok = await Task.detached(priority: .utility) {
                ensureProgram()
            }.value
            if !ok {
                self?.hasSyncedProgramThisLaunch = false
            }
        }
    }

    private func syncProgramThenProceed(network: PinnedModelNetworkAccess, forceSync: Bool) {
        if !forceSync && hasSyncedProgramThisLaunch {
            if store.isInstalled {
                modelStatus = .ready
            } else {
                startDownload(network: network)
            }
            return
        }
        let ensureProgram = self.ensureProgramInstalled
        programSyncGeneration += 1
        let generation = programSyncGeneration
        if !store.isInstalled {
            modelStatus = .downloading(received: store.partialBytes, total: store.asset.expectedBytes)
        }
        programSyncTask = Task { [weak self] in
            let ok = await Task.detached(priority: .utility) {
                ensureProgram()
            }.value
            guard let self, self.programSyncGeneration == generation else { return }
            self.programSyncTask = nil
            guard !Task.isCancelled, self.isEnabled else { return }
            guard ok else {
                self.hasSyncedProgramThisLaunch = false
                self.modelStatus = .failed(.installationFailed)
                return
            }
            self.hasSyncedProgramThisLaunch = true
            if self.store.isInstalled {
                self.modelStatus = .ready
            } else {
                self.startDownload(network: network)
            }
        }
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
        // Persist opt-in explicitly before any repair deletion so an upgraded
        // user whose preference key was unset doesn't silently opt out if the
        // app quits while re-downloading.
        AgentSearchPreferences.setEnabled(true, userDefaults: defaults)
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
            self.startDownload(network: .avoidCostly)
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
    /// between: it first waits for a cancelled download or hash check to finish.
    private func startRemoval() -> Task<ModelCacheCleanupResult, Error> {
        if let modelRemoval { return modelRemoval }
        let unwinding = unwindingDownload
        let pendingCheck = modelCheck
        let remove = removeModelFiles
        let removal = Task { () throws -> ModelCacheCleanupResult in
            await unwinding?.value
            await pendingCheck?.value
            return try await Task.detached(priority: .utility) { try remove() }.value
        }
        modelRemoval = removal
        Task { [weak self] in
            _ = try? await removal.value
            guard let self, self.modelRemoval == removal else { return }
            self.modelRemoval = nil
            self.unwindingDownload = nil
            self.modelStatus = self.store.isInstalled ? .ready : .notDownloaded
            // If the user opted back in while removal was finishing, honor it now.
            if self.isEnabled {
                self.syncProgramThenProceed(network: .any, forceSync: true)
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
