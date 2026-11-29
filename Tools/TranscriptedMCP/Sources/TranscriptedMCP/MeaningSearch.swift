import Darwin
import Foundation

/// What `status` and `search` say about meaning search.
enum MeaningState: Equatable {
    /// Every passage has a vector.
    case ready
    /// Passages are being embedded; `total` is nil until they are all cut.
    case indexing(done: Int, total: Int?)
    /// The user has not downloaded the search model.
    case modelMissing
    /// Meaning search cannot run here; `reason` is a plain sentence.
    case unavailable(reason: String)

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
        guard case .indexing(let done, let total) = self else { return nil }
        return total.map { "\(done)/\($0)" } ?? "\(done)/?"
    }

    /// One plain sentence for `status`.
    var detail: String {
        switch self {
        case .ready:
            return "Meaning search is on: search ranks by meaning as well as by words."
        case .indexing:
            return "The meaning index is being built (\(progress ?? "")); until it is done, captures not yet indexed are found by their words."
        case .modelMissing:
            return "Meaning search is off because the search model is not installed. The user can turn on better search for agents in Transcripted's Settings; until then search matches words only."
        case .unavailable(let reason):
            return "Meaning search is unavailable: \(reason). Search matches words only."
        }
    }
}

/// The meaning index for one helper process: builds passages from the word
/// index, embeds them through the shared embedder, keeps them in memory for
/// scanning, and answers what state meaning search is in.
///
/// Indexing starts on the first tool call (`noteActivity`), never at process
/// start: clients launch helpers that are never asked anything. It runs in
/// the background, only while the embedder is `.ready`, in batches of at most
/// `EmbeddingLimits.documentsPerCall`. A cross-process lock
/// (`mcp_index.embed.lock`) keeps two helpers from embedding the same
/// passages; the one that loses waits and reuses the winner's vectors. A
/// failed batch backs off and search stays on word matching; a search is
/// never failed because of this.
final class MeaningSearch: @unchecked Sendable {
    struct Settings {
        var batchSize = EmbeddingLimits.documentsPerCall
        /// Longest wait for a query vector (the first call may start the
        /// embedding process).
        var queryTimeout: TimeInterval = 15
        /// First retry delay after a failed pass; doubles up to `retryCap`.
        var retryBase: TimeInterval = 30
        var retryCap: TimeInterval = 600
        /// How long to wait before trying the lock again while another
        /// helper indexes.
        var lockRetryDelay: TimeInterval = 15
        /// Vectors of another embedder identity are kept this long after
        /// their last write, for an older helper that may still use them.
        var staleIdentitySeconds: Int64 = 24 * 60 * 60
    }

    enum PassResult: Equatable {
        case complete
        case notReady
        case lockBusy
        case failed
    }

    let embedder: any PassageEmbedding
    let store: MeaningStore
    private let lockPath: URL
    private let meetingTitle: @Sendable (String) -> String?
    private let now: @Sendable () -> Date
    private let settings: Settings

    private let lock = NSLock()
    private var started = false
    private var dirty = true
    private var running: Task<Void, Never>?
    private var failures = 0
    private var retryAt: Date?
    /// Passages whose vectors came back unusable; skipped by this process.
    private var skipped: Set<Data> = []
    private var cached: MeaningSnapshot?
    private var announcedReady = false

    init(
        indexPath: URL,
        embedder: any PassageEmbedding,
        meetingTitle: @escaping @Sendable (String) -> String? = { _ in nil },
        now: @escaping @Sendable () -> Date = { Date() },
        settings: Settings = Settings()
    ) {
        self.embedder = embedder
        self.store = MeaningStore(dbPath: indexPath)
        self.lockPath = indexPath.deletingLastPathComponent().appendingPathComponent("mcp_index.embed.lock", isDirectory: false)
        self.meetingTitle = meetingTitle
        self.now = now
        self.settings = settings
    }

    var identity: EmbeddingIdentity { embedder.identity }

    // MARK: - When to index

    /// A tool call arrived: start indexing the first time, and again when the
    /// library changed or a retry is due.
    func noteActivity() {
        lock.lock()
        started = true
        scheduleLocked()
        lock.unlock()
    }

    /// The word index changed. Indexing catches up only once a tool call
    /// has started it.
    func noteLibraryChanged() {
        lock.lock()
        dirty = true
        if started { scheduleLocked() }
        lock.unlock()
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
            let result = await indexNow()
            switch afterPass(result) {
            case .again:
                continue
            case .waitForLock:
                // Another helper is indexing; its vectors show up here as it
                // writes them. Try again later to pick up anything left.
                try? await Task.sleep(nanoseconds: UInt64(max(0, settings.lockRetryDelay) * 1_000_000_000))
            case .stop:
                return
            }
        }
    }

    private enum NextStep { case again, waitForLock, stop }

    /// Records a pass's result and says what the loop does next.
    private func afterPass(_ result: PassResult) -> NextStep {
        lock.withLock {
            switch result {
            case .complete:
                failures = 0
                retryAt = nil
                if dirty { return .again }
            case .notReady:
                dirty = true
            case .failed:
                failures += 1
                let delay = min(settings.retryCap, settings.retryBase * pow(2, Double(max(0, failures - 1))))
                retryAt = now().addingTimeInterval(delay)
                dirty = true
            case .lockBusy:
                dirty = true
                return .waitForLock
            }
            running = nil
            return .stop
        }
    }

    // MARK: - One pass

    /// One indexing pass, run inline: cut passages for new and changed
    /// files, drop those of deleted files, then embed every passage without a
    /// vector. The background loop calls it; tests call it directly.
    @discardableResult
    func indexNow() async -> PassResult {
        // Changes noted from here on need another pass.
        lock.withLock { dirty = false }
        guard embedder.availability() == .ready else { return .notReady }
        guard let descriptor = Self.tryLock(at: lockPath) else { return .lockBusy }
        defer { Self.unlock(descriptor) }
        let identity = embedder.identity
        do {
            try store.prepareSchema()
            try syncPassages()
            try store.pruneVectors(identity: identity.key, now: seconds(now()), staleAfter: settings.staleIdentitySeconds)
            var embedded = 0
            while !Task.isCancelled {
                let skip = lock.withLock { skipped }
                let batch = try store.passagesWithoutVectors(identity: identity.key, limit: max(1, settings.batchSize), excluding: skip)
                guard !batch.isEmpty else { break }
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
                if !bad.isEmpty {
                    lock.withLock { skipped.formUnion(bad) }
                }
                try store.writeVectors(good, identity: identity.key, at: seconds(now()))
                embedded += good.count
            }
            if embedded > 0 {
                log("Meaning index embedded passages (count_bucket=\(MCPLogPrivacy.countBucket(embedded)))")
            }
            announceReadyIfComplete()
            return .complete
        } catch {
            // The error can carry server output; log only that it happened.
            log("Meaning index pass failed; search stays on word matching and retries later")
            return .failed
        }
    }

    /// One vector per document, nil for a document the embedder refused.
    /// A refused batch is retried one document at a time, so one passage the
    /// process cannot take (too long for its batch size, say) is skipped
    /// instead of stopping the whole index; when every single document fails
    /// too, the process itself is down and the error goes up.
    private func embed(_ batch: [MeaningStore.PendingDocument]) async throws -> [[Float]?] {
        do {
            let vectors = try await embedder.embedDocuments(batch.map(\.document))
            guard vectors.count == batch.count else { throw MeaningIndexError.wrongVectorCount }
            return vectors
        } catch {
            guard batch.count > 1 else { throw error }
            var vectors: [[Float]?] = []
            for pending in batch {
                vectors.append(try? await embedder.embedDocuments([pending.document]).first)
            }
            guard vectors.contains(where: { $0 != nil }) else { throw error }
            return vectors
        }
    }

    private func syncPassages() throws {
        let lexical = try store.lexicalFiles()
        let built = try store.builtFiles()
        try store.removePassages(filenames: built.keys.filter { lexical[$0] == nil }.sorted())
        // Newest first by name (captures are named by date), so recent
        // captures are searchable soonest.
        for filename in lexical.keys.sorted(by: >) {
            guard let stamp = lexical[filename] else { continue }
            if let builtStamp = built[filename], abs(builtStamp - stamp.modified) < 0.0005 { continue }
            let title = stamp.kind == .meeting ? meetingTitle(filename) : nil
            try store.rebuildPassages(filename: filename, kind: stamp.kind, meetingTitle: title)
        }
        try store.markSynced(at: seconds(now()))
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

    private func seconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970) }

    // MARK: - Reading

    /// Where meaning search stands. Reads the shared tables (through the
    /// cached snapshot), so it is right while another helper indexes.
    func state() -> MeaningState {
        switch embedder.availability() {
        case .modelMissing:
            return .modelMissing
        case .programMissing:
            return .unavailable(reason: "the embedding program is not installed next to this helper")
        case .unusable(let reason):
            return .unavailable(reason: reason)
        case .ready:
            break
        }
        let (failed, skippedCount) = lock.withLock { (failures > 0, skipped.count) }
        guard let snapshot = loadedSnapshot(), snapshot.synced else {
            if failed { return .unavailable(reason: "the embedding process did not answer; it will be retried") }
            return .indexing(done: loadedSnapshot()?.vectorCount ?? 0, total: nil)
        }
        if snapshot.vectorCount + skippedCount >= snapshot.passageCount { return .ready }
        if failed { return .unavailable(reason: "the embedding process stopped answering; it will be retried") }
        return .indexing(done: snapshot.vectorCount, total: snapshot.passageCount)
    }

    /// The passages in memory, when any have a vector to scan.
    func snapshot() -> MeaningSnapshot? {
        guard let loaded = loadedSnapshot(), loaded.vectorCount > 0 else { return nil }
        return loaded
    }

    /// Every passage in memory, reloaded only when some process changed the
    /// meaning tables. Nil before the first pass made them.
    private func loadedSnapshot() -> MeaningSnapshot? {
        guard let generation = store.generation() else { return nil }
        let key = identity.key
        if let cached = lock.withLock({ cached }), cached.generation == generation, cached.identityKey == key {
            return cached
        }
        guard let loaded = store.loadSnapshot(identity: key, dimensions: identity.dimensions) else { return nil }
        lock.withLock { cached = loaded }
        return loaded
    }

    /// The query's vector, or nil when the embedder fails, answers with a
    /// bad vector, or takes longer than `queryTimeout`.
    func queryVector(_ text: String) -> [Float]? {
        let box = VectorBox()
        let done = DispatchSemaphore(value: 0)
        let embedder = self.embedder
        let query = String(text.prefix(SearchQuery.maxQueryCharacters))
        Task.detached(priority: .userInitiated) {
            box.set(try? await embedder.embedQuery(query))
            done.signal()
        }
        guard done.wait(timeout: .now() + max(0, settings.queryTimeout)) == .success,
              let vector = box.value else { return nil }
        return VectorMath.checked(vector, dimensions: identity.dimensions)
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
    private static func tryLock(at path: URL) -> Int32? {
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

    private static func unlock(_ descriptor: Int32) {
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

    func set(_ value: [Float]?) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    var value: [Float]? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
