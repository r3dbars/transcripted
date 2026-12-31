import Foundation
import MCP
import XCTest
@testable import transcripted_mcp

final class SearchSourcesAndInspectTests: XCTestCase {
    private var root: URL!
    private var meetingsDir: URL!
    private var dictationsDir: URL!
    private var writingDir: URL!
    private var indexDir: URL!
    private var supportRoot: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-search-sources-test-\(UUID().uuidString)", isDirectory: true)
        meetingsDir = root.appendingPathComponent("meetings", isDirectory: true)
        dictationsDir = root.appendingPathComponent("dictations", isDirectory: true)
        writingDir = root.appendingPathComponent("writing", isDirectory: true)
        indexDir = root.appendingPathComponent("index", isDirectory: true)
        supportRoot = root.appendingPathComponent("support", isDirectory: true)
        for dir in [meetingsDir!, dictationsDir!, writingDir!, indexDir!, supportRoot!] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func writeSampleLibrary() throws {
        let meeting = """
        ---
        title: "Q4 Pricing Sync"
        date: 2026-11-30
        time: 10:00:00
        duration: "10m 0s"
        speakers:
          - id: spk_0
            name: "Sarah"
        ---

        ## Full Transcript

        [00:05] [System/Sarah] Two prospects balked at the annual seat pricing tier.
        """
        try meeting.write(to: meetingsDir.appendingPathComponent("2026-11-30_Q4-Pricing-Sync.md"), atomically: true, encoding: .utf8)

        let dictation = """
        ---
        capture_type: dictation_day
        date: 2026-11-30
        ---

        ## 10:30 AM — Pricing note
        <!-- dictation_id: d1 | created_at: 2026-11-30T16:30:00Z | app: Notes | delivery: pasted -->

        Follow up on annual pricing tier before Friday.
        """
        try dictation.write(to: dictationsDir.appendingPathComponent("Dictations_2026-11-30.md"), atomically: true, encoding: .utf8)

        let writing = """
        ---
        capture_type: writing_day
        date: 2026-11-30
        format_version: 1
        ---

        ## 11:00 AM — Slack
        <!-- writing_id: w1 | created_at: 2026-11-30T17:00:00Z | app: Slack | accepted_words: 4 -->

        Drafting the annual pricing FAQ for enterprise accounts.
        """
        try writing.write(to: writingDir.appendingPathComponent("Writing_2026-11-30.md"), atomically: true, encoding: .utf8)
    }

    private var directories: TranscriptedDataDirectories {
        TranscriptedDataDirectories(
            meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir], indexDir: indexDir
        )
    }

    private func reconciledIndex() throws -> TranscriptIndex {
        let index = try TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])
        return index
    }

    private func call(
        _ name: String,
        _ arguments: [String: Value],
        index: TranscriptIndex,
        sources: MCPSearchSourcesConfig
    ) -> String {
        let result = dispatchToolCall(
            params: CallTool.Parameters(name: name, arguments: arguments),
            index: index,
            directories: directories,
            time: .live(),
            sources: sources
        )
        guard case .text(let text, _, _) = result.content.first else { return "" }
        return text
    }

    func testDisabledSourcesNeverReachAnAgent() throws {
        try writeSampleLibrary()
        let index = try reconciledIndex()

        // Meetings only: search, list, read and status hide dictations and writing.
        let meetingsOnly = MCPSearchSourcesConfig(meetings: true, dictations: false, writing: false)

        let searchText = call("search", ["query": .string("pricing")], index: index, sources: meetingsOnly)
        XCTAssertTrue(searchText.contains("2026-11-30_Q4-Pricing-Sync"))
        XCTAssertFalse(searchText.contains("Dictations_2026-11-30"))
        XCTAssertFalse(searchText.contains("Writing_2026-11-30"))

        XCTAssertTrue(call("list_dictations", [:], index: index, sources: meetingsOnly).contains("turned off"))
        XCTAssertTrue(
            call("read_writing", ["filename": .string("Writing_2026-11-30")], index: index, sources: meetingsOnly)
                .contains("turned off")
        )

        let statusText = call("status", [:], index: index, sources: meetingsOnly)
        XCTAssertTrue(statusText.contains("\"enabled_sources\""))
        XCTAssertTrue(statusText.contains("\"indexed_meetings\" : 1"))
        XCTAssertTrue(statusText.contains("\"indexed_dictation_days\" : 0"))
        XCTAssertTrue(statusText.contains("\"indexed_writing_days\" : 0"))

        // Dictations only: meetings don't leak through who_is, read_meeting,
        // a read_dictation probe, or an empty mixed search.
        let dictationsOnly = MCPSearchSourcesConfig(meetings: false, dictations: true, writing: false)
        let meetingsOff = "Recorded Meetings are turned off in Transcripted › Agents → What agents can see."

        XCTAssertTrue(
            call("who_is", ["speaker": .string("Alice")], index: index, sources: dictationsOnly).contains(meetingsOff)
        )
        XCTAssertTrue(
            call("read_meeting", ["filename": .string("2026-11-30_Q4-Pricing-Sync")], index: index, sources: dictationsOnly)
                .contains(meetingsOff)
        )
        XCTAssertFalse(
            call("read_dictation", ["filename": .string("2026-11-30_Q4-Pricing-Sync")], index: index, sources: dictationsOnly)
                .contains("read_meeting"),
            "disabled meeting dir must not be probed by read_dictation"
        )

        let emptyText = call("search", ["query": .string("zzznonexistentwordzzz")], index: index, sources: dictationsOnly)
        XCTAssertFalse(emptyText.contains(meetingsDir.path), "disabled meetingsDir must not appear in searched_directories")
        XCTAssertFalse(emptyText.contains("\"indexed_meetings\""), "disabled meetings count must not appear in empty mixed payload")
    }

    func testInspectorReportsSearchableAndSkippedFilesWithPlainReasons() throws {
        try writeSampleLibrary()
        try "Just a scratch note without frontmatter.".write(
            to: meetingsDir.appendingPathComponent("scratch.md"), atomically: true, encoding: .utf8
        )
        try "---\ntitle: Summary\n---\nSummary text".write(
            to: meetingsDir.appendingPathComponent("2026-11-30_Q4-Pricing-Sync.summary.md"), atomically: true, encoding: .utf8
        )
        let subfolder = meetingsDir.appendingPathComponent("archive", isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        try "---\ntitle: Old\n---\nBody".write(
            to: subfolder.appendingPathComponent("old.md"), atomically: true, encoding: .utf8
        )
        _ = try reconciledIndex()

        let snapshot = SearchIndexInspector.inspect(directories: directories, supportRoot: supportRoot)
        XCTAssertEqual(snapshot.searchableFiles.count, 3)
        XCTAssertEqual(snapshot.meaningState, "model_not_installed")
        XCTAssertTrue(snapshot.searchableFiles.allSatisfy { $0.indexState == "words" })

        let reasonsByName = Dictionary(uniqueKeysWithValues: snapshot.skippedFiles.map { ($0.displayName, $0.reason) })
        XCTAssertEqual(reasonsByName["scratch.md"], "Not a Transcripted file")
        XCTAssertEqual(reasonsByName["2026-11-30_Q4-Pricing-Sync.summary.md"], "Old summary (already in the meeting)")
        XCTAssertEqual(reasonsByName["archive/old.md"], "In a subfolder — move up a level")
    }
}
