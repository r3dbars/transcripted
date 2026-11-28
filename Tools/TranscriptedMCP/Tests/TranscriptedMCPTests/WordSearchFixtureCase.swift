import XCTest
@testable import transcripted_mcp

/// A temp capture library and index for word-search tests, with helpers to
/// write invented meetings, dictations and writing and to run a search.
class WordSearchFixtureCase: XCTestCase {
    var tempDir: URL!
    var captureDir: URL!
    var indexDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = makeTempDir()
        captureDir = tempDir.appendingPathComponent("captures", isDirectory: true)
        indexDir = tempDir.appendingPathComponent("index", isDirectory: true)
        try! FileManager.default.createDirectory(at: captureDir, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: indexDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        removeTempDir(tempDir)
        tempDir = nil
        captureDir = nil
        indexDir = nil
        super.tearDown()
    }

    func makeIndex(embeddingProvider: EmbeddingProvider? = nil) throws -> TranscriptIndex {
        let index = try TranscriptIndex(indexDir: indexDir, embeddingProvider: embeddingProvider)
        try index.reconcile(meetingDirs: [captureDir], dictationDirs: [captureDir], writingDirs: [captureDir])
        return index
    }

    func search(
        _ index: TranscriptIndex,
        _ query: String,
        speaker: String? = nil,
        kind: ContextKind = .all,
        mode: SearchMode = .lexical,
        maxItems: Int = 10
    ) throws -> ContextSearchResult {
        try index.searchContext(query: query, speaker: speaker, kind: kind, dateFrom: nil, dateTo: nil, maxItems: maxItems, mode: mode)
    }

    /// The entry id for day-file entries, the filename for meetings.
    func identities(_ result: ContextSearchResult) -> [String] {
        result.results.map { $0.entryId ?? $0.filename }
    }

    /// Entry `offset` of a `writeDictations` day: `offset` seconds after 09:15.
    func dictationID(_ offset: Int, date: String = "2026-04-07") -> String {
        "dictation-\(date.replacingOccurrences(of: "-", with: ""))-09\(clock(offset).replacingOccurrences(of: ":", with: ""))-000"
    }

    private func clock(_ offset: Int) -> String {
        String(format: "%02d:%02d", 15 + offset / 60, offset % 60)
    }

    /// One dictation day file; entry `i` is captured `i` seconds after 09:15.
    func writeDictations(_ texts: [String], date: String = "2026-04-07", app: String = "Notes") throws {
        var entries: [(id: String, createdAt: String, title: String, text: String, sourceAppName: String, delivery: String)] = []
        for (offset, text) in texts.enumerated() {
            entries.append((
                dictationID(offset, date: date),
                "\(date)T09:\(clock(offset))-0500",
                "Note \(offset)",
                text,
                app,
                "pasted"
            ))
        }
        try writeFixture(
            makeDictationDayJSON(date: date, markdownFilename: "Dictations_\(date).md", entries: entries),
            filename: "Dictations_\(date)",
            to: captureDir
        )
    }

    func writeMeeting(
        _ filename: String,
        date: String,
        speakers: [(id: String, name: String, persistentId: String?)] = [("mic_0", "You", nil), ("system_0", "Jenny Wen", nil)],
        utterances: [(speakerId: String, start: Double, end: Double, text: String)]
    ) throws {
        try writeFixture(
            makeFixtureJSON(date: date, speakers: speakers, utterances: utterances),
            filename: filename,
            to: captureDir
        )
    }
}
