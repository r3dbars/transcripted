import Foundation
import MCP
import XCTest
@testable import transcripted_mcp

/// A deterministic stand-in for the embedding process. Each concept is a
/// list of words; a text's vector counts the words of each concept it holds,
/// plus a small constant on one extra axis so every text has a vector. Texts
/// that share a concept are close (cosine near 1), texts that share none are
/// far (near 0), and a query holding two concepts is about 0.7 from a passage
/// holding one of them.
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
    private var _documentCalls: [[EmbeddingDocument]] = []
    private var _queries: [String] = []
    private var _wanted = 0
    /// After this many successful document calls, later ones throw.
    private var _documentCallsBeforeFailure: Int?
    /// A call holding a document with this word throws, like a process that
    /// cannot take one input of a batch.
    private var _refusedWord: String?

    init(
        concepts: [[String]] = [ConceptEmbedder.pricing, ConceptEmbedder.travel, ConceptEmbedder.garden, ConceptEmbedder.hiring],
        model: String = "concept-test"
    ) {
        self.concepts = concepts
        self._identity = EmbeddingIdentity(model: model, promptVersion: 1, dimensions: concepts.count + 1)
    }

    struct Failure: Error {}

    var identity: EmbeddingIdentity { lock.withLock { _identity } }
    var documentCalls: [[EmbeddingDocument]] { lock.withLock { _documentCalls } }
    var embeddedDocuments: [EmbeddingDocument] { documentCalls.flatMap { $0 } }
    var queries: [String] { lock.withLock { _queries } }
    var wantedNotes: Int { lock.withLock { _wanted } }

    func setAvailability(_ value: EmbeddingAvailability) { lock.withLock { _availability = value } }
    func setFailDocuments(_ value: Bool) { lock.withLock { _failDocuments = value } }
    func setFailQueries(_ value: Bool) { lock.withLock { _failQueries = value } }
    func failDocuments(afterCalls calls: Int) { lock.withLock { _documentCallsBeforeFailure = calls } }
    func refuseDocuments(containing word: String) { lock.withLock { _refusedWord = word } }
    func setModel(_ model: String) {
        lock.withLock { _identity = EmbeddingIdentity(model: model, promptVersion: 1, dimensions: concepts.count + 1) }
    }

    func availability() -> EmbeddingAvailability { lock.withLock { _availability } }

    func embedQuery(_ text: String) async throws -> [Float] {
        let fail = lock.withLock { () -> Bool in
            _queries.append(text)
            return _failQueries
        }
        if fail { throw Failure() }
        return vector(text)
    }

    func embedDocuments(_ documents: [EmbeddingDocument]) async throws -> [[Float]] {
        let fail = lock.withLock { () -> Bool in
            if _failDocuments { return true }
            if let limit = _documentCallsBeforeFailure, _documentCalls.count >= limit { return true }
            if let word = _refusedWord, documents.contains(where: { $0.text.contains(word) }) { return true }
            _documentCalls.append(documents)
            return false
        }
        if fail { throw Failure() }
        return documents.map { vector($0.text) }
    }

    func noteModelWanted() { lock.withLock { _wanted += 1 } }

    func vector(_ text: String) -> [Float] {
        var vector = [Float](repeating: 0, count: concepts.count + 1)
        vector[concepts.count] = 0.05
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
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
