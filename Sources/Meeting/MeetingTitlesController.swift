import Combine
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Owns the switch, the model download, the titles queue and its helper.
/// The feature is on unless the person turned it off, on Macs
/// `MeetingTitlesDefault` allows (`MeetingTitlesPreferences`). While it is on
/// only because the app turned it on, its 3.1 GB download holds back: it
/// waits for a first meeting, for room on the disk and for a network that
/// isn't a hotspot or Low Data Mode (`ModelStatus.waiting`), and goes again
/// at launch, at a saved meeting and when Home or the Settings row shows.
/// A download the person asked for (the switch, Try again, Download now)
/// starts at once on any network. Transcript text, titles and summaries
/// never leave this Mac and are never logged; nothing here reports analytics.
@MainActor
final class MeetingTitlesController: ObservableObject {
    enum ModelStatus: Equatable, Sendable {
        case notDownloaded
        case downloading(received: Int64, total: Int64)
        /// A download nobody asked for is holding off.
        case waiting(MeetingTitlesDownloadWait)
        case ready
        case failed(MeetingTitlesModelFailure)
    }

    /// Where a save came from, as the meeting session knows it at the save.
    enum SaveOrigin: Equatable, Sendable {
        /// A live recording's pipeline save. A title it kept came with the
        /// recording (a calendar event's or a requested one).
        case recording
        /// An import's pipeline save: the title is the import's own name.
        case importedFile
        /// "Transcribe again" replaced the file.
        case transcribedAgain
        /// Anything else (a speaker review's save, a recovery).
        case other
    }

    nonisolated static let downloadSizeLabel = "3.1 GB download"

    @Published private(set) var isEnabled: Bool
    @Published private(set) var modelStatus: ModelStatus
    @Published private(set) var activity: MeetingTitlesQueue.Activity = .idle

    /// True while a meeting is recording, a dictation is running, or a
    /// meeting is being transcribed. Set by the app at launch, which also
    /// calls `noteBusyStarted`/`noteBusyChanged` from the same published state.
    var busyProvider: @MainActor () -> Bool = { false }
    /// True while that meeting (file, capture id) has a speaker review
    /// waiting for answers. Set by the app at launch.
    var speakerReviewProvider: @MainActor (URL, UUID?) -> Bool = { _, _ in false }
    /// Runs right before the titles helper starts so another local LLM helper
    /// (such as dictation smart cleanup) can yield RAM first. Returning `false`
    /// keeps the titles queue waiting instead of launching a second helper.
    var beforeServerStart: (@MainActor () async -> Bool)?
    /// Memory `beforeServerStart` would free (a warm, idle dictation helper),
    /// counted before asking it to stop so it isn't stopped for nothing.
    var memoryFreedByYield: @MainActor () -> UInt64 = { 0 }
    /// Runs before removing the shared Gemma model files from disk.
    var beforeModelRemoval: (@Sendable () async -> Void)?

    let store: MeetingTitlesModelStore
    private(set) var queue: MeetingTitlesQueue!
    private let host: any MeetingTitlesEngineHost
    private let defaults: UserDefaults
    private let meetingsDirectory: @Sendable () -> URL?
    private var downloadTask: Task<Void, Never>?
    private var downloadGeneration = 0
    /// The running download was asked for, so "Download now" needn't replace it.
    private var downloadWasAskedFor = false
    /// Meetings saved while the model was still coming down, oldest first.
    /// They go to the front of the queue once it's ready, with the title
    /// evidence their save carried.
    private var savedBeforeReady: [MeetingTitlesJob] = []
    private static let savedBeforeReadyLimit = 50
    /// A download that was cancelled but may still be writing its last bytes.
    private var unwindingDownload: Task<Void, Never>?
    private var modelRemoval: Task<ModelCacheCleanupResult, Error>?
    private let removeModelFiles: @Sendable () throws -> ModelCacheCleanupResult
    private var backfillTask: Task<Void, Never>?
    private let onMeetingChanged: @MainActor (URL) -> Void
    private var retranscribeRules: [String: MeetingTitlesJob.TitleRule] = [:]
    private var launched = false
    private let notificationCenter: NotificationCenter
    private var libraryObserver: NSObjectProtocol?
    var memoryPressureSource: DispatchSourceMemoryPressure?
    /// Memory-pressure hysteresis: `.warning` holds historical catch-up without
    /// thrashing a brand-new meeting on 16 GB Macs; `.critical` stops the
    /// helper and holds everything until `.normal`.
    var underWarningMemoryPressure = false
    var underCriticalMemoryPressure = false
    /// A reading of system memory; nil holds nothing.
    let memorySample: @MainActor () -> MeetingTitlesMemoryAdmission.Sample?
    /// The kernel's live pressure level; nil falls back to the events seen.
    let pressureLevel: @MainActor () -> MeetingTitlesMemoryAdmission.PressureLevel?

    /// False while the system reports memory pressure or free memory can't fit
    /// the helper plus a margin; a titles job then waits rather than starting
    /// it (`MeetingTitlesMemoryAdmission`).
    var hasMemoryRoomToStartHelper: Bool { hasMemoryRoom(adding: 0) }

    /// True after a start was held for memory, until one goes ahead; Settings
    /// says so instead of "waiting until you're done".
    var heldForMemory = false {
        didSet { if heldForMemory != oldValue { publishActivity(queueActivity) } }
    }
    private var queueActivity: MeetingTitlesQueue.Activity = .idle
    var lastHoldLoggedAt: TimeInterval?

    private func publishActivity(_ activity: MeetingTitlesQueue.Activity) {
        self.activity = activity == .waitingForBusy && heldForMemory ? .waitingForMemory : activity
    }

    private struct WrittenFileStamp: Equatable {
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        static func of(_ path: String) -> WrittenFileStamp? {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            return WrittenFileStamp(
                inode: UInt64(info.st_ino),
                size: Int64(info.st_size),
                modifiedSeconds: info.st_mtimespec.tv_sec,
                modifiedNanoseconds: info.st_mtimespec.tv_nsec
            )
        }
    }

    /// Tracks the exact on-disk stamp of files this controller just wrote so
    /// its own artifact-change broadcast doesn't re-enqueue them, while any
    /// real edit (such as a speaker rename moments later) still triggers a
    /// relabel immediately.
    private var recentlyWrittenStamps: [String: (stamp: WrittenFileStamp, recordedAt: Date)] = [:]

    static let shared: MeetingTitlesController = {
        let store = MeetingTitlesModelStore.sharedMeetingTitles
        let server = MeetingTitlesLlamaServer(configuration: .bundled, openModel: { try store.openVerifiedModel() })
        // The person's own local endpoint when set (off by default), else this helper.
        let host = MeetingTitlesEndpointRoutingHost(bundled: server)
        let memoryBytes = ProcessInfo.processInfo.physicalMemory
        return MeetingTitlesController(
            store: store,
            host: host,
            defaults: .standard,
            meetingsDirectory: { MeetingStoragePaths.transcriptsFolder },
            onMeetingChanged: { url in
                CaptureLibraryChangeBroadcaster.shared.noteArtifactsChanged(transcriptURLs: [url])
            },
            onByDefault: MeetingTitlesDefault.isOn(
                physicalMemoryBytes: memoryBytes,
                offerDismissed: UserDefaults.standard.bool(forKey: MeetingTitlesPreferences.offerDismissedKey),
                isAutomatedLaunch: MeetingTitlesDefault.isAutomatedLaunch()
            ),
            holdsCatchUp: { MeetingTitlesCatchUpPolicy.shouldHoldNow(physicalMemoryBytes: memoryBytes) },
            catchUpBurstLimit: MeetingTitlesCatchUpPolicy.burstLimit(physicalMemoryBytes: memoryBytes),
            catchUpBurstCooldown: MeetingTitlesCatchUpPolicy.burstCooldown(physicalMemoryBytes: memoryBytes),
            memorySample: { MeetingTitlesMemoryAdmission.sampleNow() },
            pressureLevel: { MeetingTitlesMemoryAdmission.pressureLevelNow() }
        )
    }()

    init(
        store: MeetingTitlesModelStore,
        host: any MeetingTitlesEngineHost,
        defaults: UserDefaults,
        meetingsDirectory: @escaping @Sendable () -> URL?,
        onMeetingChanged: @escaping @MainActor (URL) -> Void = { _ in },
        onByDefault: Bool = false,
        holdsCatchUp: @escaping @MainActor () -> Bool = { false },
        catchUpBurstLimit: Int? = nil,
        catchUpBurstCooldown: Duration = .seconds(120),
        memorySample: @escaping @MainActor () -> MeetingTitlesMemoryAdmission.Sample? = { nil },
        pressureLevel: @escaping @MainActor () -> MeetingTitlesMemoryAdmission.PressureLevel? = { nil },
        notificationCenter: NotificationCenter = .default,
        removeModelFiles: (@Sendable () throws -> ModelCacheCleanupResult)? = nil,
        queueEnvironment: ((MeetingTitlesController) -> MeetingTitlesQueue.Environment)? = nil
    ) {
        self.onMeetingChanged = onMeetingChanged
        self.memorySample = memorySample
        self.pressureLevel = pressureLevel
        self.notificationCenter = notificationCenter
        self.removeModelFiles = removeModelFiles ?? { try ModelCacheInventory.removeMeetingTitlesModels() }
        self.store = store
        self.host = host
        self.defaults = defaults
        self.meetingsDirectory = meetingsDirectory
        self.isEnabled = MeetingTitlesPreferences.isEnabled(userDefaults: defaults, onByDefault: onByDefault)
        self.modelStatus = store.isInstalled ? .ready : .notDownloaded
        var environment = queueEnvironment?(self) ?? MeetingTitlesQueue.Environment(
            isEnabled: { [weak self] in self?.canRunJobs ?? false },
            isBusy: { [weak self] in
                guard let self else { return true }
                return self.underCriticalMemoryPressure || self.busyProvider()
            },
            isAwaitingSpeakerReview: { [weak self] url, captureID in
                self?.speakerReviewProvider(url, captureID) ?? false
            },
            holdsCatchUp: { [weak self] in
                guard let self else { return true }
                return self.underWarningMemoryPressure || self.underCriticalMemoryPressure || holdsCatchUp()
            },
            catchUpBurstLimit: catchUpBurstLimit,
            catchUpBurstCooldown: catchUpBurstCooldown,
        )
        // Always the controller's own gate, also when a test supplies the rest.
        environment.beforeEngineStart = { [weak self] in
            await self?.prepareHelperStart() ?? false
        }
        environment.summaryOptions = { MeetingTitlesSummaryOptions.load(from: defaults) }
        queue = MeetingTitlesQueue(host: host, environment: environment)
        // The same check once more right before the spawn: the first start
        // verifies the 3.1 GB model, and memory can fill up meanwhile.
        Self.bundledServer(of: host)?.setSpawnAdmission { [weak self] in
            await self?.hasMemoryRoomToStartHelper ?? false
        }
        queue.onActivityChange = { [weak self] activity in
            guard let self else { return }
            self.queueActivity = activity
            if activity == .labeling || activity == .idle { self.heldForMemory = false }
            self.publishActivity(activity)
            // A model file that failed its check was deleted; say so.
            if activity == .engineUnavailable, !self.store.isInstalled {
                self.modelStatus = .failed(.checksumMismatch)
            }
        }
        queue.onJobFinished = { [weak self] job, result in
            guard let self else { return }
            switch result {
            case .written:
                MeetingTitlesFailureBackoff.clear(url: job.transcriptURL, defaults: self.defaults)
                if let stamp = WrittenFileStamp.of(job.key) {
                    self.recentlyWrittenStamps[job.key] = (stamp, Date())
                }
                // Home and Today re-read the row, so a new title shows while open.
                self.onMeetingChanged(job.transcriptURL)
            case .unusableReply, .tooShort:
                MeetingTitlesFailureBackoff.clear(url: job.transcriptURL, defaults: self.defaults)
            case .requestFailed:
                MeetingTitlesFailureBackoff.recordFailure(url: job.transcriptURL, defaults: self.defaults)
            default:
                break
            }
        }
    }

    /// The bundled helper, directly or behind the local-endpoint router.
    private static func bundledServer(of host: any MeetingTitlesEngineHost) -> MeetingTitlesLlamaServer? {
        (host as? MeetingTitlesLlamaServer)
            ?? ((host as? MeetingTitlesEndpointRoutingHost)?.bundled as? MeetingTitlesLlamaServer)
    }

    /// True when jobs go to the person's own local endpoint first. Its
    /// server already holds its memory, so the helper's memory hold doesn't
    /// apply; a fallback start still passes the spawn admission.
    var usesLocalEndpoint: Bool {
        (host as? MeetingTitlesEndpointRoutingHost)?.usesLocalEndpoint == true
    }

    /// Jobs run only with the feature on and the model on disk (and not
    /// while Free up space is removing it).
    var canRunJobs: Bool { isEnabled && modelStatus == .ready && modelRemoval == nil }

    /// On because the app turned it on, not the person.
    private var isOnWithoutAsking: Bool {
        isEnabled && MeetingTitlesPreferences.storedChoice(userDefaults: defaults) == nil
    }

    // MARK: - App lifecycle

    /// Called once at launch. Reaps a titles helper a crash left behind,
    /// then (feature on) resumes an interrupted download or rescans the
    /// meetings. Harness launches skip it.
    func launch() {
        guard !launched else { return }
        launched = true
        let host = self.host
        Task.detached(priority: .utility) { await host.reapOrphaned() }
        observeLibraryChanges()
        installMemoryPressureHandler()
        guard isEnabled else { return }
        if modelStatus == .ready {
            startBackfill()
        } else {
            startDownload(askedFor: !isOnWithoutAsking)
        }
    }

    /// Synchronous helper stop for app termination.
    func shutDownNow() {
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        downloadTask?.cancel()
        queue.cancelAll()
        Self.bundledServer(of: host)?.stopNow()
    }

    /// Cancels any running titles job and stops the titles helper so an
    /// external local LLM caller (such as dictation smart cleanup) can start
    /// without running two 3.5 GB helpers in RAM at once.
    func stopServerForExternalCaller() async {
        await queue.yieldEngineToExternalCaller()
    }

    // MARK: - Settings

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        MeetingTitlesPreferences.setEnabled(enabled, userDefaults: defaults)
        if enabled {
            // Free up space is removing the model: it starts the download
            // (or the rescan) itself once it's done.
            guard modelRemoval == nil else { return }
            if modelStatus == .ready {
                startBackfill()
            } else {
                startDownload(askedFor: true)
            }
        } else {
            if let downloadTask {
                downloadTask.cancel()
                unwindingDownload = downloadTask
            }
            downloadTask = nil
            backfillTask?.cancel()
            backfillTask = nil
            savedBeforeReady.removeAll()
            queue.cancelAll()
            switch modelStatus {
            case .downloading, .waiting: modelStatus = .notDownloaded
            case .failed: modelStatus = store.isInstalled ? .ready : .notDownloaded
            case .notDownloaded, .ready: break
            }
        }
    }

    /// "Try again" and "Download now": the download starts (keeping what
    /// arrived) on any network, whatever an automatic one was waiting for;
    /// a model that couldn't start gets another go. Asking for the download
    /// is a choice, so it is saved like the switch: a later launch finishes
    /// the download the same way instead of going back to waiting.
    func retry() {
        guard isEnabled else { return }
        if isOnWithoutAsking { MeetingTitlesPreferences.setEnabled(true, userDefaults: defaults) }
        if modelStatus == .ready {
            queue.wake()
        } else {
            startDownload(askedFor: true)
        }
    }

    /// Tries a held-back automatic download again. Called at a saved meeting
    /// and when Home or the Settings row comes on screen; nothing polls.
    func resumeWaitingDownload() {
        guard isEnabled, case .waiting = modelStatus, downloadTask == nil else { return }
        startDownload(askedFor: false)
    }

    /// True while something uses the shared model file: this feature, or
    /// dictation's Smarter cleanup, which runs on the same Gemma file. Storage
    /// offers the model as "can go" only while this is false.
    var sharedModelIsInUse: Bool {
        isEnabled || DictationCleanupPreferences.isSmartCleanupActive(userDefaults: defaults)
    }

    /// Storage > Free up space, only while nothing uses the model (the
    /// feature and Smarter cleanup both off): removes the model folder.
    /// Serialized with the download: it first waits for a cancelled download
    /// to finish unwinding, and turning the feature on meanwhile starts the
    /// new download only once the removal is done.
    func removeModelWhileOff() async throws -> ModelCacheCleanupResult {
        guard !sharedModelIsInUse, modelRemoval == nil, downloadTask == nil else { return .empty }
        let unwinding = unwindingDownload
        let beforeRemoval = beforeModelRemoval
        let remove = removeModelFiles
        let removal = Task { () throws -> ModelCacheCleanupResult in
            await unwinding?.value
            await beforeRemoval?()
            return try await Task.detached(priority: .utility) { try remove() }.value
        }
        modelRemoval = removal
        defer {
            modelRemoval = nil
            unwindingDownload = nil
            modelStatus = store.isInstalled ? .ready : .notDownloaded
            if isEnabled {
                if modelStatus == .ready {
                    enqueueSavedBeforeReady()
                    startBackfill()
                } else {
                    startDownload(askedFor: !isOnWithoutAsking)
                }
            }
        }
        return try await removal.value
    }

    var isRemovingModel: Bool { modelRemoval != nil }

    // MARK: - Busy

    /// A dictation, recording or transcription just started. Stops a running
    /// job at once and restarts the quiet period before the helper may load.
    func noteBusyStarted() {
        queue.noteBusyStarted()
    }

    /// One of the busy sources changed; `busyProvider` is read again.
    func noteBusyChanged() {
        queue.noteBusyChanged()
    }

    /// Observes state the app already publishes (true means that source just
    /// got busy). The subscriber only schedules work for the next main-actor
    /// turn, so it adds nothing to the dictation, capture or hotkey path that
    /// publishes the change; `@Published` also emits before the new value is
    /// stored, so `busyProvider` is read after the hop.
    func observeBusySignals(_ signals: [AnyPublisher<Bool, Never>]) {
        busySignalCancellables = signals.map { signal in
            signal.sink { [weak self] busy in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if busy { self.noteBusyStarted() }
                        self.noteBusyChanged()
                    }
                }
            }
        }
    }

    private var busySignalCancellables: [AnyCancellable] = []

    // MARK: - Meetings

    /// A meeting transcript was saved and restyled. `title` is the title the
    /// restyle settled on; `titleWasGenerated` is true only when the restyle
    /// made it from the app's rule in that pass.
    func noteSavedMeeting(
        at url: URL,
        title: String,
        titleWasGenerated: Bool = false,
        origin: SaveOrigin = .other
    ) {
        let retranscribed = retranscribeRules.removeValue(forKey: url.standardizedFileURL.path)
        guard isEnabled else { return }
        // A first meeting is what an automatic download was waiting for.
        resumeWaitingDownload()
        let rule: MeetingTitlesJob.TitleRule
        if titleWasGenerated {
            rule = .appMade(title)
        } else {
            switch origin {
            case .recording: rule = .unknown
            case .importedFile: rule = .importNamed(title)
            case .transcribedAgain: rule = retranscribed ?? .fromFile
            case .other: rule = .fromFile
            }
        }
        let job = MeetingTitlesJob(transcriptURL: url, titleRule: rule)
        guard canRunJobs else {
            savedBeforeReady.removeAll { $0.key == job.key }
            savedBeforeReady.append(job)
            if savedBeforeReady.count > Self.savedBeforeReadyLimit { savedBeforeReady.removeFirst() }
            return
        }
        queue.enqueue(job)
    }

    /// The model just became ready: meetings saved meanwhile go ahead of the
    /// rescan, newest at the front.
    private func enqueueSavedBeforeReady() {
        let jobs = savedBeforeReady
        savedBeforeReady.removeAll()
        guard canRunJobs else { return }
        for job in jobs { queue.enqueue(job) }
    }

    /// Before "Transcribe again" replaces a meeting's file (which drops its
    /// `ai_*` keys), remember whether the old file shows the app made the
    /// title. A rename doesn't depend on this: the replacement write itself
    /// carries `title_set_by_user`.
    func noteRetranscriptionRequested(transcriptURL: URL?) {
        guard let transcriptURL else { return }
        let key = transcriptURL.standardizedFileURL.path
        Task { @MainActor [weak self] in
            let rule = await Task.detached(priority: .utility) {
                Self.retranscriptionRule(at: transcriptURL)
            }.value
            self?.retranscribeRules[key] = rule
        }
    }

    /// `.appMade(title)` when the old file shows the app made the title,
    /// `.unknown` otherwise (keep the title).
    nonisolated static func retranscriptionRule(at url: URL) -> MeetingTitlesJob.TitleRule {
        guard let raw = try? String(contentsOf: url, encoding: .utf8),
              let values = TranscriptFrontmatter.values(in: raw) else { return .unknown }
        let decision = MeetingTitlesTitleOwnership.decide(values: values, rule: .fromFile) {
            MeetingTranscriptStyler.ruleTitle(forMeetingMarkdown: raw, fallbackURL: url)
        }
        if case .replaceable(let title) = decision { return .appMade(title) }
        return .unknown
    }

    /// Speaker names changing (a review answered, a rename or merge) makes a
    /// labeled meeting stale; its job notices and labels it once more.
    private func observeLibraryChanges() {
        guard libraryObserver == nil else { return }
        libraryObserver = notificationCenter.addObserver(
            forName: .meetingCaptureArtifactsDidChange, object: nil, queue: .main
        ) { [weak self] note in
            let ids = note.userInfo?[CaptureLibraryChange.affectedTranscriptIDsKey] as? [String] ?? []
            MainActor.assumeIsolated { self?.libraryChanged(ids: ids) }
        }
    }

    /// `ids` are transcript paths (`CaptureLibraryChange.id`); none means the
    /// whole library.
    func libraryChanged(ids: [String]) {
        // A meeting that arrived some other way than a save still counts as the first one.
        if modelStatus == .waiting(.firstMeeting) { resumeWaitingDownload() }
        guard canRunJobs else { return }
        guard !ids.isEmpty else {
            startBackfill()
            return
        }
        let now = Date()
        recentlyWrittenStamps = recentlyWrittenStamps.filter { now.timeIntervalSince($0.value.recordedAt) < 5 }
        let jobs = ids
            .filter { $0.hasSuffix(".md") && !$0.hasSuffix(".summary.md") }
            .compactMap { path -> MeetingTitlesJob? in
                let url = URL(fileURLWithPath: path)
                let key = url.standardizedFileURL.path
                if let recorded = recentlyWrittenStamps[key],
                   let current = WrittenFileStamp.of(key),
                   current == recorded.stamp {
                    recentlyWrittenStamps.removeValue(forKey: key)
                    return nil
                }
                recentlyWrittenStamps.removeValue(forKey: key)
                return MeetingTitlesJob(transcriptURL: url, titleRule: .fromFile)
            }
        guard !jobs.isEmpty else { return }
        queue.enqueueBackfill(jobs)
    }

    // MARK: - Download

    /// `askedFor` false is the automatic download: it shows as downloading
    /// only once bytes arrive (until then the status is `.waiting`: the
    /// reason it last held off for, or `.checking` on the first try), and it
    /// holds off where a requested one would start or fail. A requested
    /// download replaces an automatic one that is still trying.
    private func startDownload(askedFor: Bool) {
        // A removal in progress starts the download itself once it's done.
        guard modelRemoval == nil else { return }
        if let running = downloadTask {
            guard askedFor, !downloadWasAskedFor else { return }
            running.cancel()
            unwindingDownload = running
            downloadTask = nil
        }
        if askedFor {
            modelStatus = .downloading(received: store.partialBytes, total: store.asset.expectedBytes)
        } else if modelStatus == .notDownloaded {
            modelStatus = .waiting(.checking)
        }
        let store = self.store
        let meetingsDirectory = self.meetingsDirectory
        let throttle = ProgressThrottle()
        downloadGeneration += 1
        let generation = downloadGeneration
        let sink = ProgressSink(controller: self, generation: generation)
        downloadWasAskedFor = askedFor
        downloadTask = Task { [weak self] in
            let work = Task.detached(priority: .utility) { () -> ModelStatus in
                if !askedFor, !store.isInstalled, let wait = MeetingTitlesDefault.holdBeforeDownload(
                    hasMeeting: meetingsDirectory().map { Self.hasMeeting(in: $0) } ?? false,
                    freeBytes: store.freeDiskSpace,
                    remainingBytes: store.remainingBytes
                ) {
                    return .waiting(wait)
                }
                do {
                    try await store.download(network: askedFor ? .any : .avoidCostly) { received, total in
                        guard throttle.shouldPublish(received: received, total: total) else { return }
                        sink.publish(received: received, total: total)
                    }
                    return .ready
                } catch is PinnedModelWaitingForNetwork {
                    return .waiting(.costlyNetwork)
                } catch let failure as MeetingTitlesModelFailure {
                    if !askedFor, failure == .offline { return .waiting(.offline) }
                    if !askedFor, failure == .insufficientDiskSpace { return .waiting(.diskSpace) }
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
            if result == .ready {
                self.enqueueSavedBeforeReady()
                self.startBackfill()
            }
        }
    }

    private func downloadProgressed(received: Int64, total: Int64, generation: Int) {
        guard downloadTask != nil, generation == downloadGeneration else { return }
        switch modelStatus {
        case .downloading, .notDownloaded, .waiting:
            modelStatus = .downloading(received: received, total: total)
        case .ready, .failed:
            break
        }
    }

    /// Whether the library holds a meeting yet; stops at the first one.
    nonisolated static func hasMeeting(in directory: URL, fileManager: FileManager = .default) -> Bool {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return false }
        return urls.contains { url in
            url.pathExtension == "md"
                && !url.deletingPathExtension().lastPathComponent.hasSuffix(".summary")
                && (try? TranscriptFrontmatter.readDocument(from: url))?.values["capture_type"] == "meeting"
        }
    }

    private final class ProgressSink: @unchecked Sendable {
        private weak var controller: MeetingTitlesController?
        private let generation: Int

        init(controller: MeetingTitlesController, generation: Int) {
            self.controller = controller
            self.generation = generation
        }

        func publish(received: Int64, total: Int64) {
            let generation = self.generation
            Task { @MainActor [weak controller] in
                controller?.downloadProgressed(received: received, total: total, generation: generation)
            }
        }
    }

    /// Publishes about every 0.25% so a 3.1 GB download doesn't flood main.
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

    // MARK: - Backfill

    /// Rescans the meetings on every launch and every time the feature is
    /// turned on, so failed jobs, moved files and renamed speakers get
    /// another go. These jobs wait while the Mac is on battery.
    private func startBackfill() {
        guard canRunJobs, backfillTask == nil, let directory = meetingsDirectory() else { return }
        let failureBackoff = MeetingTitlesFailureBackoff.snapshot(defaults: defaults)
        backfillTask = Task { [weak self] in
            let jobs = await Task.detached(priority: .utility) {
                Self.backfillJobs(in: directory, failureBackoff: failureBackoff)
            }.value
            guard let self else { return }
            self.backfillTask = nil
            guard !Task.isCancelled, self.canRunJobs else { return }
            self.queue.enqueueBackfill(jobs, waitsForPower: true)
        }
    }

    /// Waits for a running download to settle (tests).
    func waitForDownload() async {
        while let task = downloadTask { await task.value }
    }

    /// Waits for a running rescan and the queue (tests).
    func waitUntilIdle() async {
        while let task = backfillTask { await task.value }
        await queue.waitUntilIdle()
    }

    /// Meetings in `directory` that need a label, newest first: no keys at
    /// this version, or (for a file changed since it was labeled) keys
    /// written from speaker names it no longer has. Only those changed files
    /// are read past the frontmatter, and only while the change is recent.
    nonisolated static func backfillJobs(
        in directory: URL,
        fileManager: FileManager = .default,
        failureBackoff: [String: MeetingTitlesFailureBackoff.Entry] = [:],
        now: Date = Date()
    ) -> [MeetingTitlesJob] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return [] }
        var dated: [(URL, Date)] = []
        for url in urls where url.pathExtension == "md"
            && !url.deletingPathExtension().lastPathComponent.hasSuffix(".summary") {
            guard let resources = try? url.resourceValues(forKeys: Set(keys)),
                  resources.isRegularFile == true,
                  let document = try? TranscriptFrontmatter.readDocument(from: url),
                  document.values["capture_type"] == "meeting" else { continue }
            if !failureBackoff.isEmpty,
               let size = resources.fileSize,
               let modified = resources.contentModificationDate,
               MeetingTitlesFailureBackoff.isBackedOff(
                url: url, fileSize: Int64(size), modifiedAt: modified.timeIntervalSince1970, entries: failureBackoff, now: now
               ) {
                continue
            }
            let values = document.values
            if MeetingTitlesFrontmatterWriter.isCurrentVersion(values: values) {
                let tooShort = MeetingTitlesFrontmatterWriter.NoSummaryStatus.tooShort.rawValue
                guard values[MeetingTitlesKeys.status] != tooShort,
                      changedSinceLabeled(values: values, modifiedAt: resources.contentModificationDate, now: now),
                      let raw = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let speakers = MeetingTitlesSpeakers.fingerprint(of: MeetingTitlesTranscript.turns(fromMeetingMarkdown: raw))
                guard !MeetingTitlesFrontmatterWriter.isCurrent(values: values, speakers: speakers) else { continue }
            }
            let date = TranscriptFrontmatter.importedAt(values: values)
                ?? TranscriptFrontmatter.recordedAt(values: values)
                ?? .distantPast
            dated.append((url, date))
        }
        return dated
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.path > $1.0.path }
            .map { MeetingTitlesJob(transcriptURL: $0.0, titleRule: .fromFile) }
    }

    /// How long after a file last changed the rescan still reads it in full
    /// to compare speaker names.
    nonisolated static let relabelCheckWindow: TimeInterval = 30 * 24 * 60 * 60

    /// The label's own write lands within moments of
    /// `ai_summary_generated_at`; anything later (a speaker rename, a merge,
    /// a review's answers) may have changed the names. Other writes (a star,
    /// a rename, the audio path) bump the modified time too, and a name
    /// change made while the app runs is relabeled then and there, so this
    /// is only the catch-up for one the app quit before handling. It stops
    /// looking once the change is `relabelCheckWindow` old, so a library of
    /// old starred meetings isn't read in full on every launch.
    nonisolated static func changedSinceLabeled(
        values: [String: String],
        modifiedAt: Date?,
        now: Date = Date()
    ) -> Bool {
        guard let modifiedAt,
              let raw = values[MeetingTitlesKeys.generatedAt],
              let stamp = ISO8601DateFormatter().date(from: raw) else { return true }
        guard modifiedAt.timeIntervalSince(stamp) > 5 else { return false }
        return now.timeIntervalSince(modifiedAt) <= relabelCheckWindow
    }
}
