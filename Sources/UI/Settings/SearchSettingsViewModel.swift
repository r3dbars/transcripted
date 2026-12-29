import AppKit
import Combine
import Darwin
import Foundation

/// State and orchestration for the Agent page's Search & Context section (`AgentSearchSection`).
///
/// Performance contract:
/// - Does zero work in `init` — loads only on `appear()` and cancels/releases on `disappear()`.
/// - Never calls `writingCardModel.appear()` / `disappear()` when Writing capture is off
///   (avoids `/Applications` scans and Carbon keyboard probes unless the user opted in).
/// - Never boots `llama-server` on tab open (`--inspect-index` is read-only SQLite).
/// - Serializes source-toggle writes and caches derived file counts/filtered arrays so
///   toggles and progress updates never rescan or filter 5,000 rows per frame.
@MainActor
final class SearchSettingsViewModel: ObservableObject {
    enum SmarterSearchPhase: Equatable {
        case unavailable
        case off
        case downloading(fraction: Double, detail: String)
        case waitingForNetwork
        case indexing(fraction: Double?, detail: String)
        case ready(summary: String)
        case failed(String)
    }

    enum FileListTab: String, CaseIterable, Identifiable {
        case searchable
        case skipped
        case folders

        var id: String { rawValue }
    }

    @Published private(set) var sources: MCPSearchSourcesConfig = .allEnabled
    @Published private(set) var hasLoadedSources = false
    @Published private(set) var snapshot: SearchIndexSnapshot?
    @Published private(set) var isLoadingSnapshot = false
    @Published private(set) var snapshotLoadErrorMessage: String?
    @Published private(set) var isIndexing = false
    @Published private(set) var indexProgressFraction: Double?
    @Published private(set) var indexProgressText: String?
    @Published private(set) var indexingErrorMessage: String?
    @Published var confirmingTurnOff = false
    @Published var confirmingWritingOptIn = false

    @Published var detailsExpanded = false
    @Published var selectedFileTab: FileListTab = .searchable
    @Published var fileSearchQuery = "" {
        didSet {
            guard fileSearchQuery != oldValue else { return }
            visibleFileLimit = Self.pageSize
            recomputeDerivedFileState()
        }
    }
    @Published private(set) var visibleFileLimit: Int = 50

    // Cached derived counts & filtered lists (recomputed only when snapshot/sources/filter change).
    @Published private(set) var meetingFileCount = 0
    @Published private(set) var dictationDayCount = 0
    @Published private(set) var writingDayCount = 0
    /// Per-source counts and date ranges for the "What agents can see" cards,
    /// folded from the same snapshot pass as the counts above (no extra scan).
    @Published private(set) var meetingFacts = AgentSourcePresentation.Facts()
    @Published private(set) var dictationFacts = AgentSourcePresentation.Facts()
    @Published private(set) var writingFacts = AgentSourcePresentation.Facts()
    @Published private(set) var embeddedFileCount = 0
    @Published private(set) var totalSearchableFileCount = 0
    @Published private(set) var filteredSearchableFiles: [SearchIndexFile] = []
    @Published private(set) var filteredSkippedFiles: [SearchIndexSkippedFile] = []
    @Published private(set) var writingCaptureEnabled = false
    @Published private(set) var isDeletingWriting = false
    @Published private(set) var writingDeleteFailed = false

    static let pageSize = 50

    let modelController: AgentSearchModelController
    let writingCardModel: WritingCaptureCardModel
    private let bridge: SearchIndexBridge
    private let supportRoot: URL
    private let userDefaults: UserDefaults

    private var cancellables: Set<AnyCancellable> = []
    private var sourcesLoadTask: Task<Void, Never>?
    private var inspectTask: Task<Void, Never>?
    private var fallbackFolders: [SearchIndexFolder] = []
    private var indexTask: Task<Void, Never>?
    private var indexGeneration = 0
    private var sourcesGeneration = 0
    private var pendingDisableWritingSource = false
    private var lastIndexPublishTime: CFAbsoluteTime = 0
    private var isActive = false

    private static let sourcesSaveQueue = DispatchQueue(
        label: "com.transcripted.search-sources.save",
        qos: .userInitiated
    )

    init(
        writingController: WritingController,
        modelController: AgentSearchModelController? = nil,
        bridge: SearchIndexBridge? = nil,
        supportRoot: URL = FileManager.default.transcriptedAppSupportRootURL,
        userDefaults: UserDefaults = .standard
    ) {
        self.modelController = modelController ?? .shared
        self.writingCardModel = WritingCaptureCardModel.shared(for: writingController)
        self.bridge = bridge ?? SearchIndexBridge.forSupportRoot(supportRoot)
        self.supportRoot = supportRoot
        self.userDefaults = userDefaults
        self.writingCaptureEnabled = writingCardModel.isEnabled
    }

    // MARK: - Derived UI state

    var isSmarterSearchReady: Bool {
        guard modelController.isEnabled,
              modelController.modelStatus == .ready else { return false }
        if let snapshot, snapshot.meaningState == "unavailable" {
            return false
        }
        return true
    }

    var writingAvailableForSearch: Bool {
        writingCaptureEnabled || writingDayCount > 0
    }

    /// Only shown when the user has turned off one or more available sources,
    /// avoiding a redundant "All 3 sources" badge at rest.
    var filteredSourcesBadge: String? {
        let allAvailableEnabled = sources.meetings
            && sources.dictations
            && (!writingAvailableForSearch || sources.writing)
        return allAvailableEnabled
            ? nil
            : SearchSettingsCopy.sourcesSummary(for: sources, writingAvailable: writingAvailableForSearch)
    }

    var visibleSearchableFiles: [SearchIndexFile] {
        Array(filteredSearchableFiles.prefix(visibleFileLimit))
    }

    var visibleSkippedFiles: [SearchIndexSkippedFile] {
        Array(filteredSkippedFiles.prefix(visibleFileLimit))
    }

    var hasMoreSearchableFiles: Bool {
        filteredSearchableFiles.count > visibleFileLimit
    }

    var hasMoreSkippedFiles: Bool {
        filteredSkippedFiles.count > visibleFileLimit
    }

    var folders: [SearchIndexFolder] {
        if let folders = snapshot?.folders, !folders.isEmpty {
            return folders
        }
        return fallbackFolders
    }

    var smarterSearchPhase: SmarterSearchPhase {
        guard modelController.isEnabled else { return .off }

        switch modelController.modelStatus {
        case .downloading(let received, let total):
            let fraction = total > 0 ? min(1, max(0, Double(received) / Double(total))) : 0
            let detail = "\(AgentSearchSettingsCopy.wholeMegabytes(received)) of \(AgentSearchSettingsCopy.wholeMegabytes(total))"
            return .downloading(fraction: fraction, detail: detail)
        case .waitingForNetwork:
            return .waitingForNetwork
        case .failed(let failure):
            return .failed(AgentSearchSettingsCopy.message(for: failure))
        case .notDownloaded:
            return .off
        case .ready:
            if let indexingErrorMessage {
                return .failed(indexingErrorMessage)
            }
            if isIndexing {
                return .indexing(
                    fraction: indexProgressFraction,
                    detail: indexProgressText ?? SearchSettingsCopy.indexingSubtitle(done: nil, total: nil)
                )
            }
            if let snapshot, snapshot.meaningState == "unavailable" {
                return .failed("Smart search helper isn't ready yet. Try again or reopen Transcripted.")
            }
            let summary = SearchSettingsCopy.readySummary(
                searchableCount: totalSearchableFileCount,
                embeddedFiles: embeddedFileCount
            )
            return .ready(summary: summary)
        }
    }

    var allSourcesDisabled: Bool {
        !sources.meetings && !sources.dictations && !(sources.writing && writingAvailableForSearch)
    }

    // MARK: - Lifecycle

    func appear() {
        guard !isActive else { return }
        isActive = true
        writingCaptureEnabled = writingCardModel.isEnabled
        isDeletingWriting = writingCardModel.isDeleting
        writingDeleteFailed = writingCardModel.deleteFailed
        bindObservers()
        loadPersistedSources()
        reloadSnapshot()
    }

    func disappear() {
        isActive = false
        confirmingTurnOff = false
        confirmingWritingOptIn = false
        sourcesLoadTask?.cancel()
        sourcesLoadTask = nil
        hasLoadedSources = false
        inspectTask?.cancel()
        inspectTask = nil
        indexGeneration += 1
        indexTask?.cancel()
        indexTask = nil
        isLoadingSnapshot = false
        isIndexing = false
        indexProgressFraction = nil
        indexProgressText = nil
        // Release potentially large file arrays while the tab/window is closed.
        snapshot = nil
        snapshotLoadErrorMessage = nil
        fallbackFolders = []
        recomputeDerivedFileState()
        cancellables.removeAll()
    }

    func handleWindowOpenChange(_ isOpen: Bool) {
        if isOpen {
            appear()
        } else {
            disappear()
        }
    }

    // MARK: - Smart search actions

    func turnOnSmarterSearch() {
        confirmingTurnOff = false
        indexingErrorMessage = nil
        modelController.enable()
        if modelController.modelStatus == .ready {
            runIndexingNow()
        }
    }

    func retrySmarterSearch() {
        indexingErrorMessage = nil
        if modelController.modelStatus == .ready {
            runIndexingNow()
        } else {
            modelController.retry()
        }
    }

    func requestTurnOffConfirmation() {
        confirmingTurnOff = true
    }

    func cancelTurnOffConfirmation() {
        confirmingTurnOff = false
    }

    /// Stops an in-progress indexing pass WITHOUT removing the 310 MB model
    /// or turning Smart search off.
    func cancelIndexing() {
        indexGeneration += 1
        indexTask?.cancel()
        indexTask = nil
        isIndexing = false
        indexProgressFraction = nil
        indexProgressText = nil
        reloadSnapshot()
    }

    func confirmTurnOffAndRemoveModel() {
        confirmingTurnOff = false
        indexingErrorMessage = nil
        indexGeneration += 1
        indexTask?.cancel()
        indexTask = nil
        isIndexing = false
        indexProgressFraction = nil
        indexProgressText = nil
        modelController.disableAndRemoveModel()
        Task { [weak self] in
            guard let self else { return }
            await self.modelController.waitUntilIdle()
            guard self.isActive else { return }
            self.reloadSnapshot()
        }
    }

    func refreshAll() {
        indexingErrorMessage = nil
        if isSmarterSearchReady {
            runIndexingNow()
        } else {
            reloadSnapshot()
        }
    }

    // MARK: - Source toggles

    func setMeetingsEnabled(_ enabled: Bool) {
        guard hasLoadedSources else { return }
        guard sources.meetings != enabled else { return }
        // Withdraw live access before the background save. Turning the source
        // back on only restores saved meetings until the person opts in again.
        if !enabled { NotchIslandPreferences.setSharesLiveTranscript(false, userDefaults: userDefaults) }
        sources.meetings = enabled
        persistSourcesAndUpdateUI(turnedOnKind: enabled ? "meeting" : nil)
    }

    func setDictationsEnabled(_ enabled: Bool) {
        guard hasLoadedSources else { return }
        guard sources.dictations != enabled else { return }
        sources.dictations = enabled
        persistSourcesAndUpdateUI(turnedOnKind: enabled ? "dictation" : nil)
    }

    func setWritingEnabled(_ enabled: Bool) {
        guard hasLoadedSources else { return }
        if enabled {
            if !writingCaptureEnabled && writingDayCount == 0 {
                confirmingWritingOptIn = true
                return
            }
            guard !sources.writing else { return }
            sources.writing = true
            persistSourcesAndUpdateUI(turnedOnKind: "writing")
        } else {
            confirmingWritingOptIn = false
            guard sources.writing else { return }
            sources.writing = false
            persistSourcesAndUpdateUI(turnedOnKind: nil)
        }
    }

    func confirmTurnOnWritingCapture() {
        guard hasLoadedSources else { return }
        confirmingWritingOptIn = false
        writingCardModel.setEnabled(true)
        writingCaptureEnabled = writingCardModel.isEnabled
        sources.writing = true
        persistSourcesAndUpdateUI(turnedOnKind: "writing")
    }

    func cancelTurnOnWritingCapture() {
        confirmingWritingOptIn = false
    }

    func stopWritingCaptureKeepFiles() {
        writingCardModel.setEnabled(false)
        writingCaptureEnabled = writingCardModel.isEnabled
        recomputeDerivedFileState()
    }

    func stopWritingCaptureAndDeleteFiles() {
        writingCardModel.deleteAllSavedWriting()
        AgentActivityLogQueue.forget(kinds: ["writing"], supportRoot: supportRoot)
        writingCaptureEnabled = writingCardModel.isEnabled
        isDeletingWriting = writingCardModel.isDeleting
        writingDeleteFailed = writingCardModel.deleteFailed
        if hasLoadedSources {
            if sources.writing {
                sources.writing = false
                persistSourcesAndUpdateUI(turnedOnKind: nil)
            }
        } else {
            pendingDisableWritingSource = true
            let root = supportRoot
            Self.sourcesSaveQueue.async {
                var persisted = MCPSearchSourcesConfig.load(supportRoot: root)
                if persisted.writing {
                    persisted.writing = false
                    try? MCPSearchSourcesConfig.save(persisted, supportRoot: root)
                }
            }
        }
    }

    // MARK: - File list actions

    func loadMoreFiles() {
        visibleFileLimit += Self.pageSize
    }

    func selectFileTab(_ tab: FileListTab) {
        guard selectedFileTab != tab else { return }
        selectedFileTab = tab
        visibleFileLimit = Self.pageSize
    }

    /// Opens only verified regular `.md` files (never follows symlinks).
    func openFile(at path: String) {
        var info = stat()
        guard lstat(path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            revealInFinder(at: path)
            return
        }
        let url = URL(fileURLWithPath: path)
        guard url.pathExtension.lowercased() == "md" else {
            revealInFinder(at: path)
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// The folder a source's files live in, for "Show files". Prefers a
    /// current folder that exists over a legacy one.
    func folderPath(for kind: AgentSourcePresentation.Kind) -> String? {
        let key: String
        switch kind {
        case .meetings: key = "meeting"
        case .dictations: key = "dictation"
        case .writing: key = "writing"
        }
        let matching = folders.filter { $0.kind == key }
        return (matching.first { $0.exists && !$0.isLegacy } ?? matching.first { $0.exists } ?? matching.first)?.path
    }

    /// Opens the source's folder in Finder; if it hasn't been created yet,
    /// the folder above it.
    func showFiles(for kind: AgentSourcePresentation.Kind) {
        guard let path = folderPath(for: kind) else { return }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let target = FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()
        NSWorkspace.shared.open(target)
    }

    func revealInFinder(at path: String) {
        let url = URL(fileURLWithPath: path)
        let target = FileManager.default.fileExists(atPath: url.path)
            ? url
            : url.deletingLastPathComponent()
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    // MARK: - Private orchestration

    private func bindObservers() {
        cancellables.removeAll()

        modelController.$modelStatus
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] status in
                guard let self, self.isActive else { return }
                if status == .ready && self.modelController.isEnabled {
                    self.indexingErrorMessage = nil
                    self.runIndexingNow()
                }
            }
            .store(in: &cancellables)

        modelController.$isEnabled
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] enabled in
                guard let self, self.isActive else { return }
                if !enabled {
                    self.indexingErrorMessage = nil
                    self.reloadSnapshot()
                }
            }
            .store(in: &cancellables)

        writingCardModel.$isEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self, self.isActive else { return }
                self.writingCaptureEnabled = enabled
                self.recomputeDerivedFileState()
            }
            .store(in: &cancellables)

        writingCardModel.$isDeleting
            .removeDuplicates()
            .sink { [weak self] deleting in
                guard let self, self.isActive else { return }
                let wasDeleting = self.isDeletingWriting
                self.isDeletingWriting = deleting
                if wasDeleting && !deleting {
                    self.reloadSnapshot()
                }
            }
            .store(in: &cancellables)

        writingCardModel.$deleteFailed
            .removeDuplicates()
            .sink { [weak self] failed in
                guard let self, self.isActive else { return }
                self.writingDeleteFailed = failed
            }
            .store(in: &cancellables)
    }

    /// The live switch in Advanced uses the same stricter check as the reader,
    /// serialized behind any earlier edits in Agent.
    static func liveMeetingsAllowed() async -> Bool {
        await withCheckedContinuation { continuation in
            sourcesSaveQueue.async {
                let root = FileManager.default.transcriptedAppSupportRootURL
                continuation.resume(returning: LiveTranscriptAccess.meetingsAllowed(root))
            }
        }
    }

    private func loadPersistedSources() {
        guard isActive else { return }
        let root = supportRoot
        let capturedGeneration = sourcesGeneration
        sourcesLoadTask?.cancel()
        hasLoadedSources = false

        sourcesLoadTask = Task { [weak self] in
            // Serialize loads on `sourcesSaveQueue` so reopening Agent always
            // sees any queued save from an earlier edit rather than stale disk state.
            let loadedSources = await withCheckedContinuation { (continuation: CheckedContinuation<MCPSearchSourcesConfig, Never>) in
                Self.sourcesSaveQueue.async {
                    continuation.resume(returning: MCPSearchSourcesConfig.load(supportRoot: root))
                }
            }
            guard !Task.isCancelled, let self, self.isActive else { return }
            if self.sourcesGeneration == capturedGeneration {
                var resolved = loadedSources
                let shouldDisableWriting = self.pendingDisableWritingSource
                self.pendingDisableWritingSource = false
                if shouldDisableWriting {
                    resolved.writing = false
                }
                self.sources = resolved
                self.recomputeDerivedFileState()
                if shouldDisableWriting {
                    self.persistSourcesAndUpdateUI(turnedOnKind: nil)
                }
            } else {
                self.pendingDisableWritingSource = false
            }
            self.hasLoadedSources = true
        }
    }

    func reloadSnapshot() {
        guard isActive else { return }
        let root = supportRoot
        let dataDirectory = bridge.environmentOverrides["TRANSCRIPTED_DATA_DIR"]
        inspectTask?.cancel()
        isLoadingSnapshot = true

        inspectTask = Task { [weak self] in
            guard let self else { return }

            let loadErrorMessage: String?
            do {
                let result = try await self.bridge.inspectIndex()
                guard !Task.isCancelled else { return }
                self.snapshot = result
                self.recomputeDerivedFileState()
                loadErrorMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                loadErrorMessage = "Couldn't load the search index."
            }

            if self.snapshot?.folders.isEmpty ?? true {
                // The paths still matter for manual setup when the helper can't inspect them.
                let folders = await Task.detached(priority: .userInitiated) {
                    Self.resolveFallbackFolders(dataDirectory: dataDirectory, supportRoot: root)
                }.value
                guard !Task.isCancelled else { return }
                self.fallbackFolders = folders
            }
            self.snapshotLoadErrorMessage = loadErrorMessage
            self.isLoadingSnapshot = false
        }
    }

    private nonisolated static func resolveFallbackFolders(
        dataDirectory: String?,
        supportRoot: URL
    ) -> [SearchIndexFolder] {
        let root = dataDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? TranscriptedStoragePreferences.customCaptureLibraryURL()
            ?? supportRoot.appendingPathComponent("captures", isDirectory: true)
        let folders = [
            ("meeting", "Meetings", FileManager.meetingsDirectory(in: root)),
            ("dictation", "Dictations", FileManager.dictationsDirectory(in: root)),
            ("writing", "Writing", FileManager.writingDirectory(in: root)),
        ]
        return folders.map { kind, label, folder in
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory)
            return SearchIndexFolder(
                kind: kind, label: label, path: folder.path,
                exists: exists && isDirectory.boolValue, isLegacy: false, searchableCount: 0, skippedCount: 0
            )
        }
    }

    private func persistSourcesAndUpdateUI(turnedOnKind: String?) {
        sourcesGeneration += 1
        let toSave = sources
        let root = supportRoot
        recomputeDerivedFileState()

        Self.sourcesSaveQueue.async {
            try? MCPSearchSourcesConfig.save(toSave, supportRoot: root)
        }
        // A source turned off takes its lines in the agent activity log with it.
        let off = [("meeting", toSave.meetings), ("dictation", toSave.dictations), ("writing", toSave.writing)]
        AgentActivityLogQueue.forget(kinds: Set(off.filter { !$0.1 }.map(\.0)), supportRoot: root)

        if let turnedOnKind, isSmarterSearchReady, !isIndexing {
            let needsEmbedding = (snapshot?.searchableFiles ?? []).contains {
                $0.kind == turnedOnKind && $0.indexState != "meaning"
            }
            if needsEmbedding {
                Task { [weak self] in
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        Self.sourcesSaveQueue.async { continuation.resume() }
                    }
                    guard let self, self.isActive, self.isSmarterSearchReady else { return }
                    self.runIndexingNow()
                }
            }
        }
    }

    private func runIndexingNow() {
        indexGeneration += 1
        let generation = indexGeneration
        indexTask?.cancel()
        isIndexing = true
        indexingErrorMessage = nil
        indexProgressFraction = nil
        indexProgressText = SearchSettingsCopy.indexingSubtitle(done: nil, total: nil)
        lastIndexPublishTime = 0

        indexTask = Task { [weak self] in
            guard let self else { return }
            do {
                let finalEvent = try await self.bridge.runIndexing { [weak self] event in
                    Task { @MainActor [weak self] in
                        guard let self, self.indexGeneration == generation, self.isIndexing else { return }
                        let now = CFAbsoluteTimeGetCurrent()
                        let isTerminal = event.event == "done"
                        guard isTerminal || (now - self.lastIndexPublishTime) >= 0.1 else { return }
                        self.lastIndexPublishTime = now
                        if let done = event.done, let total = event.total, total > 0 {
                            self.indexProgressFraction = min(1, max(0, Double(done) / Double(total)))
                            self.indexProgressText = SearchSettingsCopy.indexingSubtitle(done: done, total: total)
                        }
                    }
                }
                guard !Task.isCancelled, self.indexGeneration == generation else { return }
                self.isIndexing = false
                self.indexProgressFraction = nil
                self.indexProgressText = nil
                self.indexTask = nil
                if let state = finalEvent?.state, state == "failed" || state == "unavailable" {
                    self.indexingErrorMessage = "Couldn't finish getting your notes ready. Try again."
                }
                self.reloadSnapshot()
            } catch is CancellationError {
                guard self.indexGeneration == generation else { return }
                self.isIndexing = false
                self.indexProgressFraction = nil
                self.indexProgressText = nil
                self.indexTask = nil
            } catch {
                guard self.indexGeneration == generation else { return }
                self.isIndexing = false
                self.indexProgressFraction = nil
                self.indexProgressText = nil
                self.indexTask = nil
                self.indexingErrorMessage = "Couldn't finish getting your notes ready. Try again."
                self.reloadSnapshot()
            }
        }
    }

    /// Running totals for one source while the snapshot is walked once.
    private struct SourceTally {
        var files = 0
        var entries = 0
        var allFilesReportedEntries = true
        var firstDay: String?
        var lastDay: String?

        mutating func add(_ file: SearchIndexFile) {
            files += 1
            if let count = file.entryCount {
                entries += count
            } else {
                allFilesReportedEntries = false
            }
            guard AgentSourcePresentation.isDay(file.date) else { return }
            if firstDay.map({ file.date < $0 }) ?? true { firstDay = file.date }
            if lastDay.map({ file.date > $0 }) ?? true { lastDay = file.date }
        }

        func facts(countsEntries: Bool) -> AgentSourcePresentation.Facts {
            AgentSourcePresentation.Facts(
                fileCount: files,
                entryCount: countsEntries && files > 0 && allFilesReportedEntries ? entries : nil,
                firstDay: firstDay,
                lastDay: lastDay
            )
        }
    }

    private func recomputeDerivedFileState() {
        let allFiles = snapshot?.searchableFiles ?? []
        var meetings = 0
        var dictations = 0
        var writing = 0
        var meetingTally = SourceTally()
        var dictationTally = SourceTally()
        var writingTally = SourceTally()
        var enabledTotal = 0
        var embeddedTotal = 0
        var enabledFiles: [SearchIndexFile] = []
        enabledFiles.reserveCapacity(allFiles.count)

        let filterNeedle = fileSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasFilter = !filterNeedle.isEmpty

        for file in allFiles {
            let isEnabled: Bool
            switch file.kind {
            case "meeting":
                meetings += 1
                meetingTally.add(file)
                isEnabled = sources.meetings
            case "dictation":
                dictations += 1
                dictationTally.add(file)
                isEnabled = sources.dictations
            case "writing":
                writing += 1
                writingTally.add(file)
                isEnabled = sources.writing
            default:
                isEnabled = false
            }
            guard isEnabled else { continue }
            enabledTotal += 1
            if file.indexState == "meaning" {
                embeddedTotal += 1
            }
            if !hasFilter
                || file.title.localizedCaseInsensitiveContains(filterNeedle)
                || file.filename.localizedCaseInsensitiveContains(filterNeedle)
                || file.detail.localizedCaseInsensitiveContains(filterNeedle) {
                enabledFiles.append(file)
            }
        }

        let allSkipped = snapshot?.skippedFiles ?? []
        let filteredSkipped: [SearchIndexSkippedFile] = allSkipped.filter { item in
            let kindEnabled: Bool
            switch item.kind {
            case "meeting": kindEnabled = sources.meetings
            case "dictation": kindEnabled = sources.dictations
            case "writing": kindEnabled = sources.writing
            default: kindEnabled = true
            }
            guard kindEnabled else { return false }
            guard hasFilter else { return true }
            return item.displayName.localizedCaseInsensitiveContains(filterNeedle)
                || item.reason.localizedCaseInsensitiveContains(filterNeedle)
        }

        meetingFileCount = meetings
        dictationDayCount = dictations
        writingDayCount = writing
        meetingFacts = meetingTally.facts(countsEntries: false)
        dictationFacts = dictationTally.facts(countsEntries: true)
        writingFacts = writingTally.facts(countsEntries: true)
        totalSearchableFileCount = enabledTotal
        embeddedFileCount = embeddedTotal
        filteredSearchableFiles = enabledFiles
        filteredSkippedFiles = filteredSkipped
    }
}
