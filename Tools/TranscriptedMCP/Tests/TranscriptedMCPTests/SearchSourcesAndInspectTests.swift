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

    func testSourcesLoaderPicksUpLiveConfigChangesWithoutRestart() throws {
        let loader = MCPSearchSourcesLoader(supportRoot: supportRoot)
        XCTAssertEqual(loader.current(), .allEnabled)

        let configURL = MCPSearchSourcesConfig.configURL(supportRoot: supportRoot)
        try Data(#"{"meetings":true,"dictations":false,"writing":false}"#.utf8).write(to: configURL, options: .atomic)
        XCTAssertEqual(loader.current(), MCPSearchSourcesConfig(meetings: true, dictations: false, writing: false))

        try Data(#"{"meetings":false,"dictations":true,"writing":true}"#.utf8).write(to: configURL, options: .atomic)
        XCTAssertEqual(loader.current(), MCPSearchSourcesConfig(meetings: false, dictations: true, writing: true))
    }

    func testDisabledSourcesAreHiddenAcrossSearchListReadAndStatus() throws {
        try writeSampleLibrary()
        let directories = TranscriptedDataDirectories(
            meetingDirs: [meetingsDir],
            dictationDirs: [dictationsDir],
            writingDirs: [writingDir],
            indexDir: indexDir
        )
        let index = try TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])

        let meetingsOnly = MCPSearchSourcesConfig(meetings: true, dictations: false, writing: false)

        // search(kind: "all") returns only meetings when dictations & writing are off.
        let searchResult = dispatchToolCall(
            params: CallTool.Parameters(name: "search", arguments: ["query": .string("pricing")]),
            index: index,
            directories: directories,
            time: .live(),
            sources: meetingsOnly
        )
        let searchText = extractText(searchResult)
        XCTAssertTrue(searchText.contains("2026-11-30_Q4-Pricing-Sync"))
        XCTAssertFalse(searchText.contains("Dictations_2026-11-30"))
        XCTAssertFalse(searchText.contains("Writing_2026-11-30"))

        // Explicit list/read on disabled sources explain why they're hidden.
        let listDict = dispatchToolCall(
            params: CallTool.Parameters(name: "list_dictations", arguments: [:]),
            index: index,
            directories: directories,
            time: .live(),
            sources: meetingsOnly
        )
        XCTAssertTrue(extractText(listDict).contains("turned off"))

        let readWriting = dispatchToolCall(
            params: CallTool.Parameters(name: "read_writing", arguments: ["filename": .string("Writing_2026-11-30")]),
            index: index,
            directories: directories,
            time: .live(),
            sources: meetingsOnly
        )
        XCTAssertTrue(extractText(readWriting).contains("turned off"))

        // status reports enabled_sources and zeroes disabled counts.
        let statusResult = dispatchToolCall(
            params: CallTool.Parameters(name: "status", arguments: [:]),
            index: index,
            directories: directories,
            time: .live(),
            sources: meetingsOnly
        )
        let statusText = extractText(statusResult)
        XCTAssertTrue(statusText.contains("\"enabled_sources\""))
        XCTAssertTrue(statusText.contains("\"indexed_meetings\" : 1"))
        XCTAssertTrue(statusText.contains("\"indexed_dictation_days\" : 0"))
        XCTAssertTrue(statusText.contains("\"indexed_writing_days\" : 0"))
    }

    func testInspectorReportsSearchableAndSkippedFilesWithPlainReasons() throws {
        try writeSampleLibrary()

        // Add skipped files: plain markdown without frontmatter, summary sidecar, and nested subfolder file.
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

        let directories = TranscriptedDataDirectories(
            meetingDirs: [meetingsDir],
            dictationDirs: [dictationsDir],
            writingDirs: [writingDir],
            indexDir: indexDir
        )
        let index = try TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])

        let snapshot = SearchIndexInspector.inspect(directories: directories, supportRoot: supportRoot)
        XCTAssertEqual(snapshot.searchableFiles.count, 3)
        XCTAssertEqual(snapshot.meaningState, "model_not_installed")
        XCTAssertTrue(snapshot.searchableFiles.allSatisfy { $0.indexState == "words" })

        let reasonsByName = Dictionary(uniqueKeysWithValues: snapshot.skippedFiles.map { ($0.displayName, $0.reason) })
        XCTAssertEqual(reasonsByName["scratch.md"], "Not a Transcripted file")
        XCTAssertEqual(reasonsByName["2026-11-30_Q4-Pricing-Sync.summary.md"], "Old summary (already in the meeting)")
        XCTAssertEqual(reasonsByName["archive/old.md"], "In a subfolder — move up a level")

        let actionableByName = Dictionary(uniqueKeysWithValues: snapshot.skippedFiles.map { ($0.displayName, $0.actionable) })
        XCTAssertEqual(actionableByName["2026-11-30_Q4-Pricing-Sync.summary.md"], false)
        XCTAssertEqual(actionableByName["archive/old.md"], true)
    }

    /// The Agents page counts dictations by entry (not by day file), so the
    /// inspector reports how many entries each day file holds.
    func testInspectorReportsEntryCountsForDictationDays() throws {
        try makeDictationDayJSON().write(
            to: dictationsDir.appendingPathComponent("Dictations_2026-04-07.md"), atomically: true, encoding: .utf8
        )
        try "---\ntitle: \"Standup\"\ndate: 2026-04-07\n---\n\n## Full Transcript\n\n[00:05] [System/Sam] Hello.".write(
            to: meetingsDir.appendingPathComponent("2026-04-07_Standup.md"), atomically: true, encoding: .utf8
        )
        let directories = TranscriptedDataDirectories(
            meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir], indexDir: indexDir
        )
        let index = try TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])

        let snapshot = SearchIndexInspector.inspect(directories: directories, supportRoot: supportRoot)
        let counts = Dictionary(uniqueKeysWithValues: snapshot.searchableFiles.map { ($0.kind, $0.entryCount) })
        XCTAssertEqual(counts["dictation"], .some(2))
        XCTAssertEqual(counts["meeting"], .some(nil), "a meeting has no entry count")
        XCTAssertEqual(snapshot.searchableFiles.first { $0.kind == "dictation" }?.date, "2026-04-07")
    }

    /// A day file that changed after it was indexed (or was never indexed)
    /// still reports the entries it holds now, so the Agents page cards don't
    /// show the index's old count or switch to counting days.
    func testInspectorCountsCurrentEntriesForDayFilesTheIndexHasNotCaughtUpWith() throws {
        let dictationURL = dictationsDir.appendingPathComponent("Dictations_2026-04-07.md")
        let oneEntry = [("dictation-20260407-091500-000", "2026-04-07T09:15:00-0500", "Morning note",
                         "Ship the follow-up note to product today", "Slack", "copied")]
        try makeDictationDayJSON(entries: oneEntry).write(to: dictationURL, atomically: true, encoding: .utf8)
        let directories = TranscriptedDataDirectories(
            meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir], indexDir: indexDir
        )
        let index = try TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])

        // A second entry lands after indexing; nothing reconciles the index.
        try makeDictationDayJSON().write(to: dictationURL, atomically: true, encoding: .utf8)
        let indexedAt = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: dictationURL.path)[.modificationDate] as? Date
        )
        try FileManager.default.setAttributes(
            [.modificationDate: indexedAt.addingTimeInterval(60)], ofItemAtPath: dictationURL.path
        )
        // A writing day the index has never read.
        try makeWritingDayMarkdown().write(
            to: writingDir.appendingPathComponent("Writing_2026-09-25.md"), atomically: true, encoding: .utf8
        )

        let snapshot = SearchIndexInspector.inspect(directories: directories, supportRoot: supportRoot)
        let dictation = try XCTUnwrap(snapshot.searchableFiles.first { $0.kind == "dictation" })
        XCTAssertEqual(dictation.indexState, "pending")
        XCTAssertEqual(dictation.entryCount, 2, "counts the day file's entries, not the stale index row")
        XCTAssertEqual(dictation.detail, "2 notes")

        let writing = try XCTUnwrap(snapshot.searchableFiles.first { $0.kind == "writing" })
        XCTAssertEqual(writing.indexState, "pending")
        XCTAssertEqual(writing.entryCount, 2, "an unindexed writing day still reports its entries")
    }

    /// An entry appended within a second of indexing changes the file the
    /// way the indexer sees it (past 1 ms), so the count is the file's own.
    func testInspectorCountsAnEntryAppendedWithinASecondOfIndexing() throws {
        let dictationURL = dictationsDir.appendingPathComponent("Dictations_2026-04-07.md")
        let oneEntry = [("dictation-20260407-091500-000", "2026-04-07T09:15:00-0500", "Morning note",
                         "Ship the follow-up note to product today", "Slack", "copied")]
        try makeDictationDayJSON(entries: oneEntry).write(to: dictationURL, atomically: true, encoding: .utf8)
        let indexedAt = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: dictationURL.path)[.modificationDate] as? Date
        )
        let directories = TranscriptedDataDirectories(
            meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir], indexDir: indexDir
        )
        let index = try TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])

        try makeDictationDayJSON().write(to: dictationURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: indexedAt.addingTimeInterval(0.5)], ofItemAtPath: dictationURL.path
        )

        let snapshot = SearchIndexInspector.inspect(directories: directories, supportRoot: supportRoot)
        let dictation = try XCTUnwrap(snapshot.searchableFiles.first { $0.kind == "dictation" })
        XCTAssertEqual(dictation.entryCount, 2, "a sub-second append is counted, not the index's old row")
    }

    func testDisabledMeetingsDoNotLeakInReadDictationWhoIsOrEmptyMixedResults() throws {
        try writeSampleLibrary()

        let directories = TranscriptedDataDirectories(
            meetingDirs: [meetingsDir],
            dictationDirs: [dictationsDir],
            writingDirs: [writingDir],
            indexDir: indexDir
        )
        let index = try TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])

        let dictationsOnly = MCPSearchSourcesConfig(meetings: false, dictations: true, writing: false)

        // who_is is gated when meetings are off
        let whoIsResult = dispatchToolCall(
            params: CallTool.Parameters(name: "who_is", arguments: ["speaker": .string("Alice")]),
            index: index,
            directories: directories,
            time: .live(),
            sources: dictationsOnly
        )
        XCTAssertTrue(extractText(whoIsResult).contains("Meetings are turned off in Transcripted › Agent."))

        // read_meeting is gated when meetings are off
        let readMeetingResult = dispatchToolCall(
            params: CallTool.Parameters(name: "read_meeting", arguments: ["filename": .string("2026-11-30_Q4-Pricing-Sync")]),
            index: index,
            directories: directories,
            time: .live(),
            sources: dictationsOnly
        )
        XCTAssertTrue(extractText(readMeetingResult).contains("Meetings are turned off in Transcripted › Agent."))

        // Probing a meeting filename via read_dictation must not leak its existence
        let probeResult = dispatchToolCall(
            params: CallTool.Parameters(name: "read_dictation", arguments: ["filename": .string("2026-11-30_Q4-Pricing-Sync")]),
            index: index,
            directories: directories,
            time: .live(),
            sources: dictationsOnly
        )
        XCTAssertFalse(extractText(probeResult).contains("read_meeting"), "disabled meeting dir must not be probed by read_dictation")

        // Mixed empty search result must not leak disabled meeting directories or counts
        let emptyMixed = dispatchToolCall(
            params: CallTool.Parameters(name: "search", arguments: ["query": .string("zzznonexistentwordzzz")]),
            index: index,
            directories: directories,
            time: .live(),
            sources: dictationsOnly
        )
        let emptyText = extractText(emptyMixed)
        XCTAssertFalse(emptyText.contains(meetingsDir.path), "disabled meetingsDir must not appear in searched_directories")
        XCTAssertFalse(emptyText.contains("\"indexed_meetings\""), "disabled meetings count must not appear in empty mixed payload")
    }

    func testTogglingSourceOffPreservesExistingVectorsAndGatesRankingAndPending() async throws {
        try writeSampleLibrary()

        let sourcesBox = LockedSourcesBox(.allEnabled)
        let embedder = StubPassageEmbedder()
        let index = try TranscriptIndex(
            indexDir: indexDir,
            embedder: embedder,
            enabledKinds: { sourcesBox.get().enabledKinds }
        )
        try index.reconcile(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])

        let firstResult = await index.meaning?.indexNow()
        XCTAssertEqual(firstResult, .complete)
        let embeddedCountAll = embedder.embeddedCount
        XCTAssertGreaterThan(embeddedCountAll, 0)

        // Toggle Meetings OFF and run another pass: existing vectors must NOT be wiped,
        // and compareSearchContext must not return meetings.
        sourcesBox.set(MCPSearchSourcesConfig(meetings: false, dictations: true, writing: true))
        let secondResult = await index.meaning?.indexNow()
        XCTAssertEqual(secondResult, .complete)
        XCTAssertEqual(embedder.embeddedCount, embeddedCountAll, "toggling off must not embed extra work")

        let offCompare = try index.compareSearchContext(
            query: "pricing",
            enabledKinds: sourcesBox.get().enabledKinds
        )
        XCTAssertFalse(offCompare.lexical.results.contains { $0.kind == .meeting })
        XCTAssertFalse((offCompare.hybrid?.results ?? []).contains { $0.kind == .meeting })

        // Toggle Meetings BACK ON: vectors were preserved, so 0 re-embedding is needed!
        sourcesBox.set(.allEnabled)
        let thirdResult = await index.meaning?.indexNow()
        XCTAssertEqual(thirdResult, .complete)
        XCTAssertEqual(embedder.embeddedCount, embeddedCountAll, "re-enabling Meetings must reuse preserved vectors without re-embedding")

        let onCompare = try index.compareSearchContext(
            query: "pricing",
            enabledKinds: sourcesBox.get().enabledKinds
        )
        XCTAssertTrue(onCompare.lexical.results.contains { $0.kind == .meeting })
        XCTAssertTrue(onCompare.semanticReady)
    }

    func testReadOnlyIndexOpensPopulatedDatabaseWithoutWriteSetup() throws {
        try writeSampleLibrary()
        let index = try TranscriptIndex(indexDir: indexDir)
        try index.reconcile(meetingDirs: [meetingsDir], dictationDirs: [dictationsDir], writingDirs: [writingDir])

        let readOnly = TranscriptIndex(readOnlyIndexDir: indexDir)
        XCTAssertNotNil(readOnly)
        let counts = try readOnly?.counts()
        XCTAssertEqual(counts?.meetings, 1)
        XCTAssertEqual(counts?.dictationDays, 1)
        XCTAssertEqual(counts?.writingDays, 1)
    }

    private func extractText(_ result: CallTool.Result) -> String {
        guard case .text(let text, _, _) = result.content.first else { return "" }
        return text
    }
}

private final class LockedSourcesBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: MCPSearchSourcesConfig
    init(_ value: MCPSearchSourcesConfig) { self.value = value }
    func get() -> MCPSearchSourcesConfig { lock.withLock { value } }
    func set(_ next: MCPSearchSourcesConfig) { lock.withLock { value = next } }
}

private final class StubPassageEmbedder: PassageEmbedding, @unchecked Sendable {
    let identity = EmbeddingIdentity(model: "stub", promptVersion: 1, dimensions: 4)
    private let lock = NSLock()
    private var _embeddedCount = 0
    var embeddedCount: Int { lock.withLock { _embeddedCount } }

    func availability() -> EmbeddingAvailability { .ready }
    func noteModelWanted() {}
    func embedQuery(_ text: String) throws -> [Float] { [1, 0, 0, 0] }
    func embedDocuments(_ documents: [EmbeddingDocument]) async throws -> [[Float]] {
        lock.withLock { _embeddedCount += documents.count }
        return documents.map { _ in [1, 0, 0, 0] }
    }
}
