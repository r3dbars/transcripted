import Foundation
import MCP
import SQLite3
import XCTest
@testable import transcripted_mcp

/// A deterministic stand-in for the embedding process. Each concept is a
/// list of words; a text's vector counts the words of each concept it holds,
/// plus a small constant on one extra axis so every text has a vector. Texts
/// that share a concept are close (cosine near 1), texts that share none are
/// far (near 0), and a query holding two concepts is about 0.7 from a passage
/// holding one of them.
///
/// For thresholds, where the real model lives (0.6 to 0.9): `pinQueries()`
/// sends every query to one axis, and `pin(_:similarity:)` gives each
/// document holding a marker word exactly that cosine with it.
final class ConceptEmbedder: PassageEmbedding, @unchecked Sendable {
    static let pricing = ["cost", "costs", "pricing", "price", "expensive", "budget", "balked", "pushback", "afford"]
    static let travel = ["flight", "flights", "airport", "boarding", "layover", "itinerary"]
    static let garden = ["tomatoes", "seedlings", "compost", "watering", "greenhouse"]
    static let hiring = ["hire", "hiring", "candidate", "recruiter", "interview", "offer"]

    private let lock = NSLock()
    private let concepts: [[String]]
    private var _identity: EmbeddingIdentity
    private var _availability: EmbeddingAvailability = .ready
    private var _failDocuments = false
    private var _failQueries = false
    private var _startingQueries = false
    private var _documentCalls: [[EmbeddingDocument]] = []
    private var _queries: [String] = []
    private var _wanted = 0
    /// After this many successful document calls, later ones throw.
    private var _documentCallsBeforeFailure: Int?
    /// A call holding a document with this word throws, like a process that
    /// cannot take one input of a batch.
    private var _refusedWord: String?
    /// A call holding a document over this many characters throws, like the
    /// real process refusing inputs over its token limit.
    private var _maxCharacters: Int?
    private var _pinnedQueries = false
    private var _pins: [(marker: String, similarity: Double)] = []
    private var _hang: Hang?
    private var _activeQueries = 0
    private var _onDocumentCall: ((Int) -> Void)?

    /// How a query hangs: until cancelled, or until `releaseHang()` even if
    /// cancelled (a process that ignores the caller); either way it then
    /// fails. `thenAnswer` waits for `releaseHang()` and then answers as usual
    /// (a slow process that is working).
    enum Hang { case untilCancelled, ignoringCancel, thenAnswer }
    private var hangWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        concepts: [[String]] = [ConceptEmbedder.pricing, ConceptEmbedder.travel, ConceptEmbedder.garden, ConceptEmbedder.hiring],
        model: String = "concept-test"
    ) {
        self.concepts = concepts
        self._identity = EmbeddingIdentity(model: model, promptVersion: 1, dimensions: concepts.count + 3)
    }

    struct Failure: Error {}

    private var pinAxis: Int { concepts.count + 1 }
    private var restAxis: Int { concepts.count + 2 }

    var identity: EmbeddingIdentity { lock.withLock { _identity } }
    var documentCalls: [[EmbeddingDocument]] { lock.withLock { _documentCalls } }
    var embeddedDocuments: [EmbeddingDocument] { documentCalls.flatMap { $0 } }
    var queries: [String] { lock.withLock { _queries } }
    var wantedNotes: Int { lock.withLock { _wanted } }
    /// Query calls that started and have not returned.
    var activeQueries: Int { lock.withLock { _activeQueries } }

    func setAvailability(_ value: EmbeddingAvailability) { lock.withLock { _availability = value } }
    func setFailDocuments(_ value: Bool) { lock.withLock { _failDocuments = value } }
    func setFailQueries(_ value: Bool) { lock.withLock { _failQueries = value } }
    /// Queries throw the embedder's "still starting" error, as a real one
    /// does while its process comes up.
    func setStartingQueries(_ value: Bool) { lock.withLock { _startingQueries = value } }
    func failDocuments(afterCalls calls: Int) { lock.withLock { _documentCallsBeforeFailure = calls } }
    func refuseDocuments(containing word: String?) { lock.withLock { _refusedWord = word } }
    func refuseDocuments(longerThan characters: Int) { lock.withLock { _maxCharacters = characters } }
    func pinQueries() { lock.withLock { _pinnedQueries = true } }
    func pin(_ marker: String, similarity: Double) { lock.withLock { _pins.append((marker.lowercased(), similarity)) } }
    func hangQueries(_ hang: Hang?) { lock.withLock { _hang = hang } }
    /// Called with the call number before each successful document call.
    func onDocumentCall(_ body: ((Int) -> Void)?) { lock.withLock { _onDocumentCall = body } }
    func setModel(_ model: String) {
        lock.withLock { _identity = EmbeddingIdentity(model: model, promptVersion: 1, dimensions: concepts.count + 3) }
    }

    /// Lets every hung query return.
    func releaseHang() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { hangWaiters = [] }
            _hang = nil
            return hangWaiters
        }
        waiters.forEach { $0.resume() }
    }

    func availability() -> EmbeddingAvailability { lock.withLock { _availability } }

    func embedQuery(_ text: String) async throws -> [Float] {
        let (fail, hang) = lock.withLock { () -> (Bool, Hang?) in
            _queries.append(text)
            _activeQueries += 1
            return (_failQueries, _hang)
        }
        defer { lock.withLock { _activeQueries -= 1 } }
        if let hang {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let released = lock.withLock { () -> Bool in
                        guard _hang != nil else { return true }
                        hangWaiters.append(continuation)
                        return false
                    }
                    if released { continuation.resume() }
                }
            } onCancel: {
                guard hang == .untilCancelled else { return }
                self.releaseHang()
            }
            if hang != .thenAnswer { throw Failure() }
        }
        if lock.withLock({ _startingQueries }) { throw EmbeddingClientError.stillStarting }
        if fail { throw Failure() }
        if lock.withLock({ _pinnedQueries }) {
            var vector = [Float](repeating: 0, count: concepts.count + 3)
            vector[pinAxis] = 1
            return vector
        }
        return vector(text)
    }

    func embedDocuments(_ documents: [EmbeddingDocument]) async throws -> [[Float]] {
        let (fail, hook, call) = lock.withLock { () -> (Bool, ((Int) -> Void)?, Int) in
            if _failDocuments { return (true, nil, 0) }
            if let limit = _documentCallsBeforeFailure, _documentCalls.count >= limit { return (true, nil, 0) }
            if let word = _refusedWord, documents.contains(where: { $0.text.contains(word) }) { return (true, nil, 0) }
            if let most = _maxCharacters, documents.contains(where: { $0.text.count > most }) { return (true, nil, 0) }
            _documentCalls.append(documents)
            return (false, _onDocumentCall, _documentCalls.count)
        }
        if fail { throw Failure() }
        hook?(call)
        return documents.map { vector($0.text) }
    }

    func noteModelWanted() { lock.withLock { _wanted += 1 } }

    func vector(_ text: String) -> [Float] {
        var vector = [Float](repeating: 0, count: concepts.count + 3)
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
        if let pin = lock.withLock({ _pins.first { words.contains($0.marker) } }) {
            vector[pinAxis] = Float(pin.similarity)
            vector[restAxis] = Float((1 - pin.similarity * pin.similarity).squareRoot())
            return vector
        }
        vector[concepts.count] = 0.05
        for word in words {
            for (axis, concept) in concepts.enumerated() where concept.contains(word) {
                vector[axis] += 1
            }
        }
        return VectorMath.normalized(vector)
    }
}

/// A word-search fixture library whose index also has a meaning layer.
class MeaningFixtureCase: WordSearchFixtureCase {
    var embedder: ConceptEmbedder!
    var telemetry: SurfaceTelemetryRecorder!

    override func setUp() {
        super.setUp()
        embedder = ConceptEmbedder()
        telemetry = SurfaceTelemetryRecorder()
        AgentCaptureQueryTelemetryRuntime.recorder = telemetry
        let root = tempDir!
        AgentCaptureQueryTelemetryRuntime.buildIdentity = {
            .resolve(environment: [:], bundleInfo: nil, appSupportDirectory: root)
        }
    }

    override func tearDown() {
        AgentCaptureQueryTelemetryRuntime.recorder = AgentCaptureQueryTelemetry.shared
        AgentCaptureQueryTelemetryRuntime.buildIdentity = { .resolve() }
        embedder = nil
        telemetry = nil
        super.tearDown()
    }

    /// One tool call through the server's dispatcher.
    func call(_ index: TranscriptIndex, _ tool: String, _ arguments: [String: Value] = [:]) -> [String: Any] {
        let directories = TranscriptedDataDirectories(meetingsDir: captureDir, dictationsDir: captureDir, writingDir: captureDir, indexDir: indexDir)
        let result = dispatchToolCall(params: CallTool.Parameters(name: tool, arguments: arguments), index: index, directories: directories, time: .live())
        return (surfaceJSON(result) as? [String: Any]) ?? [:]
    }

    /// An index over the fixture library with the meaning layer; nothing is
    /// embedded until `indexMeaning` (or a tool call) runs.
    func makeMeaningIndex(
        embedder custom: ConceptEmbedder? = nil,
        settings: MeaningSearch.Settings = MeaningSearch.Settings(),
        clock: TestClock? = nil,
        meetingTitle: @escaping @Sendable (String) -> String? = { _ in nil }
    ) throws -> TranscriptIndex {
        let now: @Sendable () -> Date = clock.map { clock in { clock.now } } ?? { Date() }
        let index = try TranscriptIndex(
            indexDir: indexDir, embedder: custom ?? embedder, meetingTitle: meetingTitle, meaningSettings: settings, now: now
        )
        try reconcile(index)
        return index
    }

    func reconcile(_ index: TranscriptIndex) throws {
        try index.reconcile(meetingDirs: [captureDir], dictationDirs: [captureDir], writingDirs: [captureDir])
    }

    /// Lets any background pass finish, then runs one pass inline, so the
    /// index is caught up with the library when it returns.
    @discardableResult
    func indexMeaning(_ index: TranscriptIndex, file: StaticString = #filePath, line: UInt = #line) async -> MeaningSearch.PassResult {
        guard let meaning = index.meaning else {
            XCTFail("index has no meaning layer", file: file, line: line)
            return .notReady
        }
        await meaning.waitUntilIdle()
        return await meaning.indexNow()
    }

    func hybrid(_ index: TranscriptIndex, _ query: String, kind: ContextKind = .all, speaker: String? = nil,
                dateFrom: String? = nil, dateTo: String? = nil, maxItems: Int = 10) throws -> ContextSearchResult {
        try index.searchContext(query: query, speaker: speaker, kind: kind, dateFrom: dateFrom, dateTo: dateTo, maxItems: maxItems, mode: .hybrid)
    }

    /// A meeting of alternating turns between the user and Priya Raman.
    func writeTalk(_ filename: String, date: String = "2026-05-04T10:00:00-0500", title: String? = nil, _ lines: [String]) throws {
        var utterances: [(speakerId: String, start: Double, end: Double, text: String)] = []
        for (offset, text) in lines.enumerated() {
            utterances.append((offset % 2 == 0 ? "mic_0" : "system_0", Double(offset * 10), Double(offset * 10 + 8), text))
        }
        try writeFixture(
            makeFixtureJSON(
                title: title, date: date,
                speakers: [("mic_0", "You", nil), ("system_0", "Priya Raman", nil)],
                utterances: utterances
            ),
            filename: filename,
            to: captureDir
        )
    }

    /// A meeting between the user ("You") and Priya Raman with the turns in
    /// the order given; `true` marks the user's turns.
    func writeTurns(_ filename: String, date: String = "2026-05-04T10:00:00-0500", _ turns: [(user: Bool, text: String)]) throws {
        let utterances = turns.enumerated().map { offset, turn in
            (speakerId: turn.user ? "mic_0" : "system_0", start: Double(offset * 10), end: Double(offset * 10 + 8), text: turn.text)
        }
        try writeFixture(
            makeFixtureJSON(
                date: date,
                speakers: [("mic_0", "You", nil), ("system_0", "Priya Raman", nil)],
                utterances: utterances
            ),
            filename: filename,
            to: captureDir
        )
    }

    /// Rows of a meaning table (or any SQL count) read straight from disk.
    func count(_ sql: String) throws -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(indexDir.appendingPathComponent("mcp_index.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw ConceptEmbedder.Failure()
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW else {
            sqlite3_finalize(stmt)
            throw ConceptEmbedder.Failure()
        }
        defer { sqlite3_finalize(stmt) }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Runs SQL against the index file, as another process would.
    func execute(_ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(indexDir.appendingPathComponent("mcp_index.sqlite").path, &db) == SQLITE_OK else {
            sqlite3_close(db)
            throw ConceptEmbedder.Failure()
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw ConceptEmbedder.Failure() }
    }

    /// Waits (briefly, without asserting on time) until `condition` holds.
    func eventually(_ condition: @escaping () -> Bool) async {
        var tries = 0
        while !condition(), tries < 500 {
            tries += 1
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Meaning passages whose stored text contains `fragment`.
    func storedPassages(containing fragment: String) throws -> Int {
        try count("SELECT COUNT(*) FROM meaning_texts WHERE instr(text, '\(fragment.replacingOccurrences(of: "'", with: "''"))') > 0")
    }

    func status(_ index: TranscriptIndex) throws -> StatusResult {
        let result = try handleStatus(
            index: index,
            directories: TranscriptedDataDirectories(meetingsDir: captureDir, dictationsDir: captureDir, writingDir: captureDir, indexDir: indexDir)
        )
        return try JSONDecoder().decode(StatusResult.self, from: Data(surfaceText(result).utf8))
    }

    /// The reply as the agent gets it, for byte-for-byte comparisons.
    func encoded(_ reply: ContextSearchResult) throws -> String {
        String(decoding: try JSONEncoder.pretty.encode(reply), as: UTF8.self)
    }
}

/// Holds `mcp_index.embed.lock` the way another helper process would.
final class EmbedLockHolder {
    private var descriptor: Int32

    init?(indexDir: URL) {
        let path = indexDir.appendingPathComponent("mcp_index.embed.lock").path
        descriptor = open(path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return nil }
    }

    func release() {
        guard descriptor >= 0 else { return }
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}

/// A clock tests move by hand.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }

    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}
