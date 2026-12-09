import Darwin
import Foundation

/// What `status` and `search` say about meaning search. Both read it from
/// `MeaningSearch.plan()`, so they cannot disagree: search uses vectors
/// exactly when this is `ready` or `indexing`.
enum MeaningState: Equatable {
    /// Every passage has a vector (or was refused for good).
    case ready
    /// Passages are being embedded; `total` is nil until they are all cut.
    /// `stalled` when the last pass failed and waits to be retried; search
    /// still uses the vectors there are.
    case indexing(done: Int, total: Int?, stalled: Bool = false)
    /// The user has not downloaded the search model.
    case modelMissing
    /// Meaning search cannot run here or right now; `reason` is a plain
    /// sentence.
    case unavailable(reason: String)

    /// Search uses vectors only in these states.
    var allowsMeaning: Bool {
        switch self {
        case .ready, .indexing: return true
        case .modelMissing, .unavailable: return false
        }
    }

    /// `status.semantic_search`.
    var statusValue: String {
        switch self {
        case .ready: return "ready"
        case .indexing: return "indexing"
        case .modelMissing: return "model_not_installed"
        case .unavailable: return "unavailable"
        }
    }

    /// `semantic_progress`, while indexing.
    var progress: String? {
        guard case .indexing(let done, let total, _) = self else { return nil }
        return total.map { "\(done)/\($0)" } ?? "\(done)/?"
    }

    /// One plain sentence for `status`.
    var detail: String {
        switch self {
        case .ready:
            return "Meaning search is on: search ranks by meaning as well as by words."
        case .indexing(_, _, let stalled):
            if stalled {
                return "The meaning index is being built (\(progress ?? "")), but the embedding process stopped answering; it will be retried. Until then, captures not yet indexed are found by their words."
            }
            return "The meaning index is being built (\(progress ?? "")); until it is done, captures not yet indexed are found by their words."
        case .modelMissing:
            return "Meaning search is off: turn on Smart search in Transcripted › Agent to search by meaning; until then search matches exact words only."
        case .unavailable(let reason):
            var sentence = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            while sentence.hasSuffix(".") { sentence.removeLast() }
            return "Meaning search is unavailable: \(sentence). Search matches words only."
        }
    }
}

/// The meaning index for one helper process: builds passages from the word
/// index, embeds them through the shared embedder, keeps what ranking needs
/// in memory, and answers what state meaning search is in.
///
/// Indexing starts on the first semantic search (`mode != .lexical` calls
/// `noteActivity`), never at process start or on non-search tools: clients
/// launch helpers that are never asked to search by meaning. It runs in
/// the background, embeds only while the embedder is `.ready`, in batches of
/// at most `EmbeddingLimits.documentsPerCall` (the pass is in
/// the end of this file). A cross-process lock
/// (`mcp_index.embed.lock`) keeps two helpers from embedding the same
/// passages; the one that loses waits and reuses the winner's vectors. A
/// failed pass backs off and search keeps the vectors it has; a search is
/// never failed because of this.
///
/// A query that the embedder does not answer within `queryTimeout` pauses
/// meaning search for `queryCooldown`: searches are word searches and
/// `status` says unavailable until then, so a hung process costs one wait,
/// not one per search.
final class MeaningSearch: @unchecked Sendable {
    struct Settings {
        var batchSize = EmbeddingLimits.documentsPerCall
        /// Longest wait for a query vector. The embedder itself gives up on
        /// a warm query in about 3 s and on a cold start in about 5 s.
        var queryTimeout: TimeInterval = 5
        /// After a query fails or times out, searches skip meaning this long.
        var queryCooldown: TimeInterval = 30
        /// After a query found the embedding process still starting, searches
        /// skip meaning only this long: it is coming up, not broken.
        var startingCooldown: TimeInterval = 3
        /// First retry delay after a failed pass; doubles up to `retryCap`.
        /// Also the least time between two tries of a refused passage.
        var retryBase: TimeInterval = 30
        var retryCap: TimeInterval = 600
        /// How long to wait before trying the lock again while another
        /// helper indexes.
        var lockRetryDelay: TimeInterval = 15
        /// Vectors of another embedder identity are kept this long after
        /// their last write, for an older helper that may still use them.
        var staleIdentitySeconds: Int64 = 24 * 60 * 60
        /// A passage refused this many times, on passes where the process
        /// embedded other text, is unembeddable: counted as done, not tried
        /// again.
        var refusalAttempts = 3
        /// Drop the in-memory vector matrix after this long without a semantic
        /// search; the next search reloads it from SQLite.
        var idleEvictSeconds: TimeInterval = 300
    }

    enum PassResult: Equatable {
        case complete
        case notReady
        case lockBusy
        case failed
    }

    /// What one search may use, read once.
    struct Plan {
        let state: MeaningState
        /// The passages in memory, when the state allows meaning and some
        /// have a vector.
        let snapshot: MeaningSnapshot?
        /// Meaning is skipped for a moment because a query was not answered.
        let paused: Bool
    }

    static let cooldownReason = "the embedding process did not answer a search; meaning search is paused for a moment and then tried again"
    /// The app has not put the embedding program next to this helper: an
    /// app version without meaning search, or one that has not been opened
    /// since the agent was connected by hand.
    static let notSetUpReason = "this copy of Transcripted has not set it up (a version that includes it does so by itself when the app is opened)"
    static let startingReason = "the embedding process is starting; meaning search is paused for a moment until it is up"

    let embedder: any PassageEmbedding
    let store: MeaningStore
    let lockPath: URL
    let meetingTitle: @Sendable (String) -> String?
    let now: @Sendable () -> Date
    let settings: Settings
    let enabledKinds: @Sendable () -> Set<ContextKind>

    let lock = NSLock()
    private var started = false
    var dirty = true
    private var running: Task<Void, Never>?
    private var failures = 0
    private var retryAt: Date?
    /// The last pass found the model or program missing.
    private var waitingForModel = false
    /// The last pass left refused passages to try again later.
    var refusalsWaiting = false
    private var cached: MeaningSnapshot?
    private var lastSnapshotUseAt: Date?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    /// One refresh of `cached` at a time.
    private let refreshLock = NSLock()
    var announcedReady = false
    private var queryCooldownUntil: Date?
    /// The current cool-down began because the process was still starting.
    private var queryCooldownIsStart = false
    private var queryInFlight = false
    /// Enabled sources observed during the last pass, so live config changes
    /// mark the index dirty and kick off embedding for newly re-enabled kinds.
    private var lastSyncedEnabledKinds: Set<ContextKind>?

    init(
        indexPath: URL,
        embedder: any PassageEmbedding,
        meetingTitle: @escaping @Sendable (String) -> String? = { _ in nil },
        now: @escaping @Sendable () -> Date = { Date() },
        settings: Settings = Settings(),
        enabledKinds: @escaping @Sendable () -> Set<ContextKind> = { [.meeting, .dictation, .writing] }
    ) {
        self.embedder = embedder
        self.store = MeaningStore(dbPath: indexPath)
        self.lockPath = indexPath.deletingLastPathComponent().appendingPathComponent("mcp_index.embed.lock", isDirectory: false)
        self.meetingTitle = meetingTitle
        self.now = now
        self.settings = settings
        self.enabledKinds = enabledKinds
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        pressure.setEventHandler { [weak self] in self?.evictCachedSnapshot() }
        pressure.resume()
        self.memoryPressureSource = pressure
    }

    deinit { memoryPressureSource?.cancel() }

    func evictCachedSnapshot() {
        let evicted = lock.withLock { () -> Bool in
            guard cached != nil else { return false }
            cached = nil; lastSnapshotUseAt = nil; return true
        }
        if evicted { store.releaseMemory() }
    }

    var identity: EmbeddingIdentity { embedder.identity }

    // MARK: - When to index

    /// A tool call arrived: start indexing the first time, and again when the
    /// library changed, a retry is due, enabled sources changed, or the model came back.
    func noteActivity() {
        let modelBack = lock.withLock { waitingForModel } && embedder.availability() == .ready
        let currentKinds = enabledKinds()
        lock.lock()
        started = true
        if modelBack {
            waitingForModel = false
            dirty = true
        }
        if lastSyncedEnabledKinds != currentKinds {
            dirty = true
        }
        scheduleLocked()
        lock.unlock()
    }

    /// The word index changed. Indexing catches up only once a semantic search
    /// has started it; before that, deleted captures still leave the meaning
    /// tables right away, without starting the embedder.
    func noteLibraryChanged() {
        lock.lock()
        dirty = true
        let isStarted = started
        if isStarted { scheduleLocked() }
        lock.unlock()
        if !isStarted { dropDeletedCaptures() }
    }

    /// Five-minute watcher tick: retries a backed-off pass / waiting refusals
    /// and evicts an idle vector snapshot.
    func notePeriodicTick() {
        let currentNow = now()
        var releaseStore = false
        lock.lock()
        if cached != nil, let lastUse = lastSnapshotUseAt, currentNow.timeIntervalSince(lastUse) >= settings.idleEvictSeconds {
            cached = nil; lastSnapshotUseAt = nil; releaseStore = true
        }
        if started {
            if failures > 0 || refusalsWaiting { dirty = true }
            scheduleLocked()
        }
        lock.unlock()
        if releaseStore { store.releaseMemory() }
    }

    private func scheduleLocked() {
        guard dirty, running == nil else { return }
        if let retryAt, now() < retryAt { return }
        running = Task.detached(priority: .utility) { [self] in
            await self.backgroundLoop()
        }
    }

    /// Waits for the background pass, if one is running. For tests and
    /// harnesses.
    func waitUntilIdle() async {
        while let task = lock.withLock({ running }) {
            await task.value
        }
    }

    private func backgroundLoop() async {
        while true {
            let result = await indexNow(yieldToAppLLM: true)
            switch afterPass(result) {
            case .again:
                continue
            case .waitForLock:
                // Another helper is indexing; its vectors show up here as it
                // writes them. Try again later to pick up anything left.
                try? await Task.sleep(nanoseconds: UInt64(max(0, settings.lockRetryDelay) * 1_000_000_000))
            case .stop:
                store.releaseMemory()
                return
            }
        }
    }

    private enum NextStep { case again, waitForLock, stop }

    /// Says what the loop does next after a pass (`record` already noted
    /// its result).
    private func afterPass(_ result: PassResult) -> NextStep {
        lock.withLock {
            if result == .lockBusy { return .waitForLock }
            if result == .complete, dirty, !refusalsWaiting { return .again }
            running = nil
            return .stop
        }
    }

    /// Notes a pass's result, whoever ran it, so `plan()` reads the same
    /// state after a background pass and after a direct `indexNow()`.
    func record(_ result: PassResult) {
        lock.withLock {
            switch result {
            case .complete:
                failures = 0
                retryAt = nil
                if refusalsWaiting {
                    // Refused passages are tried again, but not right away.
                    retryAt = now().addingTimeInterval(settings.retryBase)
                    dirty = true
                }
            case .notReady:
                // Deletions and edits were mirrored; embedding waits for the
                // model (`noteActivity` notices when it is back).
                waitingForModel = true
            case .failed:
                failures += 1
                let delay = min(settings.retryCap, settings.retryBase * pow(2, Double(max(0, failures - 1))))
                retryAt = now().addingTimeInterval(delay)
                dirty = true
            case .lockBusy:
                dirty = true
            }
        }
    }

    func seconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970) }

    // MARK: - Reading

    /// Where meaning search stands, for `status`. When no snapshot is cached
    /// yet, reads counts directly from SQLite without loading vector blobs.
    func state() -> MeaningState {
        if hasLoadedSnapshot {
            return plan().state
        }
        switch embedder.availability() {
        case .modelMissing:
            return .modelMissing
        case .programMissing:
            return .unavailable(reason: Self.notSetUpReason)
        case .unusable(let reason):
            return .unavailable(reason: reason)
        case .ready:
            break
        }
        let (failed, cooling, starting) = lock.withLock {
            (failures > 0, queryCooldownUntil.map { now() < $0 } ?? false, queryCooldownIsStart)
        }
        if cooling {
            return .unavailable(reason: starting ? Self.startingReason : Self.cooldownReason)
        }
        let notAnswering = MeaningState.unavailable(reason: "the embedding process did not answer; it will be retried")
        guard let counts = store.stateCounts(
            identity: identity.key, maxAttempts: settings.refusalAttempts, enabledKinds: enabledKinds()
        ) else {
            return failed ? notAnswering : .indexing(done: 0, total: nil)
        }
        if failed, counts.vectors == 0 {
            return notAnswering
        }
        if !counts.synced {
            return .indexing(done: counts.done, total: nil, stalled: failed)
        } else if counts.done >= counts.passages {
            return .ready
        } else {
            return .indexing(done: counts.done, total: counts.passages, stalled: failed)
        }
    }

    /// The state and, when it allows meaning, the passages to scan: one
    /// answer for `status` and `search`. With the model or program missing
    /// it reads nothing from the meaning tables.
    func plan() -> Plan {
        switch embedder.availability() {
        case .modelMissing:
            return Plan(state: .modelMissing, snapshot: nil, paused: false)
        case .programMissing:
            return Plan(state: .unavailable(reason: Self.notSetUpReason), snapshot: nil, paused: false)
        case .unusable(let reason):
            return Plan(state: .unavailable(reason: reason), snapshot: nil, paused: false)
        case .ready:
            break
        }
        let (failed, cooling, starting) = lock.withLock {
            (failures > 0, queryCooldownUntil.map { now() < $0 } ?? false, queryCooldownIsStart)
        }
        if cooling {
            return Plan(state: .unavailable(reason: starting ? Self.startingReason : Self.cooldownReason), snapshot: nil, paused: true)
        }
        let notAnswering = MeaningState.unavailable(reason: "the embedding process did not answer; it will be retried")
        guard let snapshot = loadedSnapshot() else {
            return Plan(state: failed ? notAnswering : .indexing(done: 0, total: nil), snapshot: nil, paused: false)
        }
        let counts = snapshot.counts(for: enabledKinds())
        if failed, counts.vectors == 0 {
            return Plan(state: notAnswering, snapshot: nil, paused: false)
        }
        let usable = counts.vectors > 0 ? snapshot : nil
        let state: MeaningState
        if !snapshot.synced {
            state = .indexing(done: counts.done, total: nil, stalled: failed)
        } else if counts.done >= counts.passages {
            state = .ready
        } else {
            state = .indexing(done: counts.done, total: counts.passages, stalled: failed)
        }
        return Plan(state: state, snapshot: usable, paused: false)
    }

    /// The passages in memory, when any have a vector to scan.
    func snapshot() -> MeaningSnapshot? {
        guard let loaded = loadedSnapshot(), loaded.vectorCount > 0 else { return nil }
        return loaded
    }

    /// The in-memory index, brought up to date only when some process
    /// changed the meaning tables. Nil before the first pass made them. The
    /// cached copy is taken out while it is refreshed, so the refresh holds
    /// the only reference and updates the vectors in place.
    private func loadedSnapshot() -> MeaningSnapshot? {
        refreshLock.lock()
        defer { refreshLock.unlock() }
        let key = identity.key
        var working = lock.withLock { () -> MeaningSnapshot? in
            defer { cached = nil }
            return cached
        }
        if working?.identityKey != key { working = nil }
        store.refresh(&working, identity: key, dimensions: identity.dimensions, maxAttempts: settings.refusalAttempts)
        let currentNow = now()
        lock.withLock {
            cached = working
            lastSnapshotUseAt = working == nil ? nil : currentNow
        }
        return working
    }

    /// Whether this helper has read the meaning tables into memory.
    var hasLoadedSnapshot: Bool { lock.withLock { cached != nil } }

    /// The query's vector, or nil when the embedder fails, answers with a bad
    /// vector, or takes longer than `queryTimeout`. Each of those pauses
    /// meaning search for `queryCooldown`. At most one query runs at a time:
    /// while one that was given up on is still running, no other starts.
    func queryVector(_ text: String) -> [Float]? {
        enum Start { case go, cooling, busy }
        let start: Start = lock.withLock {
            if let until = queryCooldownUntil, now() < until { return .cooling }
            guard !queryInFlight else { return .busy }
            queryInFlight = true
            return .go
        }
        switch start {
        case .go: break
        case .cooling: return nil
        case .busy:
            // The query given up on is still running past the embedder's own
            // limit: keep pausing rather than stack another behind it.
            startCooldown()
            return nil
        }
        let box = VectorBox()
        let done = DispatchSemaphore(value: 0)
        let embedder = self.embedder
        let query = String(text.prefix(SearchQuery.maxQueryCharacters))
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                box.set(try await embedder.embedQuery(query))
            } catch {
                if (error as? any EmbeddingStartupSignaling)?.isStillStarting == true {
                    box.markStillStarting()
                }
            }
            done.signal()
            self?.queryFinished()
        }
        guard done.wait(timeout: .now() + max(0, settings.queryTimeout)) == .success else {
            task.cancel()
            startCooldown()
            return nil
        }
        guard let vector = box.value, let checked = VectorMath.checked(vector, dimensions: identity.dimensions) else {
            startCooldown(stillStarting: box.stillStarting)
            return nil
        }
        lock.withLock { queryCooldownUntil = nil }
        return checked
    }

    private func queryFinished() {
        lock.withLock { queryInFlight = false }
    }

    private func startCooldown(stillStarting: Bool = false) {
        lock.withLock {
            queryCooldownIsStart = stillStarting
            queryCooldownUntil = now().addingTimeInterval(stillStarting ? settings.startingCooldown : settings.queryCooldown)
        }
        log(stillStarting
            ? "Meaning search is starting; searches use words for a moment"
            : "Meaning search query was not answered; searches use words for a moment")
    }

    /// Which query terms each passage holds, as a flat `UInt16` bitmask array
    /// indexed by snapshot position (`0..<snapshot.passageCount`).
    func coverage(for query: SearchQuery, snapshot: MeaningSnapshot) -> [UInt16] {
        guard !query.terms.isEmpty, snapshot.passageCount > 0 else { return [] }
        let expressions = query.terms.indices.map { query.matchExpression(forTermAt: $0) }
        return store.passageCoverageMasks(
            expressions: expressions,
            ids: snapshot.ids,
            positionByID: snapshot.positionByID
        )
    }

    /// Which query terms each passage holds, through the passages' own
    /// full-text table (same stemming and word rules as word search).
    func coverage(for query: SearchQuery) -> [Int64: Set<Int>] {
        var found: [Int64: Set<Int>] = [:]
        for index in query.terms.indices {
            for id in store.passageIDs(matching: query.matchExpression(forTermAt: index)) {
                found[id, default: []].insert(index)
            }
        }
        return found
    }

    // MARK: - Cross-process lock

    /// Non-blocking: nil when another helper holds it (or it cannot be
    /// opened). A holder that exits releases it.
    static func tryLock(at path: URL) -> Int32? {
        let descriptor = open(path.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return nil }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            close(descriptor)
            return nil
        }
        _ = fchmod(descriptor, 0o600)
        return descriptor
    }

    static func unlock(_ descriptor: Int32) {
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

enum MeaningIndexError: Error {
    case wrongVectorCount
}

private final class VectorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Float]?

    private var starting = false

    func set(_ value: [Float]?) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    func markStillStarting() {
        lock.lock()
        starting = true
        lock.unlock()
    }

    var stillStarting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return starting
    }

    var value: [Float]? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

// MARK: - One indexing pass

extension MeaningSearch {
    /// A short text any working embedding process takes; embedded only to
    /// tell a refused passage from a process that is down.
    static let probe = EmbeddingDocument(text: "A short note about the plan for next week.")

    /// One indexing pass, run inline. With the model and program in place:
    /// cut passages for new and changed files, drop those of files the word
    /// index no longer has, then embed every passage without a vector,
    /// cutting again between batches whenever the word index changed. Without
    /// them: only drop the passages of deleted and changed files, so the
    /// meaning tables never keep text the word index no longer has. The
    /// background loop calls it; tests call it directly.
    @discardableResult
    func indexNow(yieldToAppLLM: Bool = false, onProgress: (@Sendable (Int, Int) -> Void)? = nil) async -> PassResult {
        // Changes noted from here on need another pass.
        lock.withLock {
            dirty = false
            refusalsWaiting = false
        }
        let result = await pass(yieldToAppLLM: yieldToAppLLM, onProgress: onProgress)
        record(result)
        return result
    }

    private func pass(yieldToAppLLM: Bool = false, onProgress: (@Sendable (Int, Int) -> Void)? = nil) async -> PassResult {
        guard embedder.availability() == .ready else { return mirrorRemovals() }
        // Yield background indexing before touching SQLite or starting the
        // embedding server while the app runs its 3.5 GB LLM helper.
        if yieldToAppLLM, embedder.isYieldingToAppLLM() { return .lockBusy }
        guard let descriptor = Self.tryLock(at: lockPath) else { return .lockBusy }
        defer { Self.unlock(descriptor) }
        let identity = embedder.identity
        do {
            // A newer helper owns these tables; read them, never write.
            guard try store.prepareSchema() else { return .complete }
            var signature = try syncPassages()
            var activeKinds = enabledKinds()
            try store.pruneVectors(identity: identity.key, now: seconds(now()), staleAfter: settings.staleIdentitySeconds)
            var pending = try pendingHashes(identity, enabledKinds: activeKinds)
            let initialTotal = pending.count
            var tried: Set<Data> = []
            var cursor = 0
            var embedded = 0
            if let onProgress, initialTotal > 0 {
                onProgress(0, initialTotal)
            }
            while !Task.isCancelled {
                let current = try store.lexicalSignature()
                let currentKinds = enabledKinds()
                if current != signature || currentKinds != activeKinds {
                    if current != signature {
                        signature = try syncPassages()
                    }
                    activeKinds = currentKinds
                    pending = try pendingHashes(identity, enabledKinds: activeKinds).filter { !tried.contains($0) }
                    cursor = 0
                }
                guard cursor < pending.count else { break }
                let hashes = Array(pending[cursor..<min(cursor + max(1, settings.batchSize), pending.count)])
                cursor += hashes.count
                tried.formUnion(hashes)
                let batch = try store.documents(for: hashes)
                guard !batch.isEmpty else { continue }
                if yieldToAppLLM, embedder.isYieldingToAppLLM() { return .lockBusy }
                let vectors = try await embed(batch)
                var good: [(hash: Data, vector: [Float])] = []
                var bad: [Data] = []
                for (pending, vector) in zip(batch, vectors) {
                    if let vector, let checked = VectorMath.checked(vector, dimensions: identity.dimensions) {
                        good.append((pending.hash, checked))
                    } else {
                        bad.append(pending.hash)
                    }
                }
                try store.writeVectors(good, identity: identity.key, at: seconds(now()))
                try store.recordRefusals(bad, identity: identity.key, at: seconds(now()))
                embedded += good.count
                onProgress?(min(tried.count, max(initialTotal, tried.count)), max(initialTotal, tried.count))
            }
            if embedded > 0 {
                log("Meaning index embedded passages (count_bucket=\(MCPLogPrivacy.countBucket(embedded)))")
            }
            let waiting = try store.refusalsWaiting(
                identity: identity.key,
                maxAttempts: settings.refusalAttempts,
                enabledKinds: activeKinds
            )
            lock.withLock {
                refusalsWaiting = waiting
                lastSyncedEnabledKinds = activeKinds
            }
            announceReadyIfComplete()
            return .complete
        } catch {
            // The error can carry server output; log only that it happened.
            log("Meaning index pass failed; search keeps the vectors it has and retries later")
            return .failed
        }
    }

    /// Hashes to embed this pass: no vector, not refused for good, and not
    /// refused within the last `retryBase` seconds, restricted to `enabledKinds`.
    private func pendingHashes(_ identity: EmbeddingIdentity, enabledKinds: Set<ContextKind>) throws -> [Data] {
        try store.pendingHashes(
            identity: identity.key, maxAttempts: settings.refusalAttempts,
            refusedBefore: seconds(now()) - Int64(settings.retryBase),
            enabledKinds: enabledKinds
        )
    }

    /// One vector per document, nil for a document the embedder refused.
    /// A refused batch is retried one document at a time, so one passage the
    /// process cannot take is set aside instead of stopping the whole index.
    /// When every document fails alone, a short probe text tells a refusal
    /// from a process that is down; when the probe fails too, the error goes
    /// up and the pass backs off.
    private func embed(_ batch: [MeaningStore.PendingDocument]) async throws -> [[Float]?] {
        do {
            let vectors = try await embedder.embedDocuments(batch.map(\.document))
            guard vectors.count == batch.count else { throw MeaningIndexError.wrongVectorCount }
            return vectors
        } catch {
            var vectors: [[Float]?] = Array(repeating: nil, count: batch.count)
            if batch.count > 1 {
                for (offset, pending) in batch.enumerated() {
                    vectors[offset] = try? await embedder.embedDocuments([pending.document]).first
                }
                if vectors.contains(where: { $0 != nil }) { return vectors }
            }
            guard let probe = try? await embedder.embedDocuments([Self.probe]), probe.count == 1 else { throw error }
            return vectors
        }
    }

    /// Brings the passages in line with the word index: removes those of
    /// files it no longer has (read from the passages themselves, so nothing
    /// is missed) and cuts new and changed files again, newest first.
    /// Keeps passages for temporarily disabled sources so toggling a source
    /// off and back on does not discard its existing vectors (`pendingHashes`
    /// and query ranking gate by `enabledKinds`).
    /// Returns the word index signature it worked from.
    private static let passageSyncBatchSize = 50

    private func syncPassages() throws -> String {
        let signature = try store.lexicalSignature()
        let lexical = try store.lexicalFiles()
        let built = try store.builtFiles()
        let passageFiles = try store.passageFiles()
        let present = passageFiles.union(built.keys)
        try store.removePassages(filenames: present.filter { lexical[$0] == nil }.sorted())
        // Newest first by name (captures are named by date), so recent
        // captures are searchable soonest.
        var toRebuild: [(filename: String, kind: ContextKind, meetingTitle: String?, needsDelete: Bool)] = []
        for filename in lexical.keys.sorted(by: >) {
            guard let stamp = lexical[filename] else { continue }
            if let builtStamp = built[filename], abs(builtStamp - stamp.modified) < 0.0005 { continue }
            let title = stamp.kind == .meeting ? meetingTitle(filename) : nil
            let needsDelete = built[filename] != nil || passageFiles.contains(filename)
            toRebuild.append((filename: filename, kind: stamp.kind, meetingTitle: title, needsDelete: needsDelete))
        }
        var offset = 0
        while offset < toRebuild.count {
            let end = min(offset + Self.passageSyncBatchSize, toRebuild.count)
            try store.rebuildPassagesBatch(Array(toRebuild[offset..<end]))
            offset = end
        }
        try store.markSynced(at: seconds(now()))
        return signature
    }

    /// Without the model: drops the passages of files the word index no
    /// longer has or has changed since they were cut (they are cut again
    /// when the model is back), and the vectors no passage uses. Never
    /// creates the tables and never cuts new text.
    private func mirrorRemovals() -> PassResult {
        guard store.generation() != nil else { return .notReady }
        guard let descriptor = Self.tryLock(at: lockPath) else { return .lockBusy }
        defer { Self.unlock(descriptor) }
        do {
            guard try store.prepareSchema() else { return .notReady }
            let lexical = try store.lexicalFiles()
            let built = try store.builtFiles()
            let present = try store.passageFiles().union(built.keys)
            let stale = present.filter { filename in
                guard let stamp = lexical[filename], let builtStamp = built[filename] else { return true }
                return abs(builtStamp - stamp.modified) >= 0.0005
            }
            try store.removePassages(filenames: stale.sorted())
            try store.pruneVectors(identity: identity.key, now: seconds(now()), staleAfter: settings.staleIdentitySeconds)
        } catch {
            log("Meaning index could not drop removed captures; it retries on the next change")
            lock.withLock { dirty = true }
        }
        return .notReady
    }

    /// Before indexing has started: drops the passages (and their text) of
    /// files the word index no longer has. Never creates the tables, cuts
    /// text or touches the embedder. When another pass holds the lock it
    /// does this itself, so a busy lock is skipped.
    private func dropDeletedCaptures() {
        guard store.generation() != nil else { return }
        guard let descriptor = Self.tryLock(at: lockPath) else { return }
        defer { Self.unlock(descriptor) }
        do {
            guard try store.prepareSchema() else { return }
            let lexical = try store.lexicalFiles()
            let present = try store.passageFiles().union(store.builtFiles().keys)
            try store.removePassages(filenames: present.filter { lexical[$0] == nil }.sorted())
        } catch {
            log("Meaning index could not drop removed captures; it retries on the next change")
        }
    }

    private func announceReadyIfComplete() {
        guard state() == .ready else { return }
        let first = lock.withLock {
            defer { announcedReady = true }
            return !announcedReady
        }
        if first {
            log(MCPStartupDiagnostics.message(phase: .semanticIndexReady, elapsedSeconds: 0))
        }
    }
}
