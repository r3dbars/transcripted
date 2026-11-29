import MCP
import XCTest
@testable import transcripted_mcp

/// Promise: `status` says where meaning search stands in one of four plain
/// states (ready, indexing with progress, model not installed with where to
/// turn it on, unavailable with the reason) and agrees with what `search`
/// reports.
final class MeaningStatusTests: MeaningFixtureCase {
    private func writeLibrary() throws {
        try writeTalk("Call_2026-05-04_10-00-00", [
            "Honestly the client balked at the cost of the annual plan",
            "Then we should look at a cheaper tier before they walk",
        ])
        try writeDictations([
            "Remember to book the flight to the offsite next week",
            "Water the tomato seedlings before the greenhouse closes",
        ])
    }

    func testReadyOnceEveryPassageHasAVector() async throws {
        try writeLibrary()
        let index = try makeMeaningIndex()
        await indexMeaning(index)

        let payload = try status(index)
        XCTAssertEqual(payload.semanticSearch, "ready")
        XCTAssertNil(payload.semanticProgress)
        XCTAssertTrue(payload.semanticSearchDetail?.contains("meaning") == true)
    }

    func testIndexingWithProgressWhileAnotherHelperBuildsIt() async throws {
        try writeLibrary()
        var settings = MeaningSearch.Settings()
        settings.batchSize = 1
        let first = ConceptEmbedder()
        first.failDocuments(afterCalls: 1)
        let builder = try makeMeaningIndex(embedder: first, settings: settings)
        await indexMeaning(builder)

        let reader = try makeMeaningIndex(embedder: ConceptEmbedder())
        let lock = try XCTUnwrap(EmbedLockHolder(indexDir: indexDir))
        defer { lock.release() }
        let payload = try status(reader)
        XCTAssertEqual(payload.semanticSearch, "indexing")
        XCTAssertEqual(payload.semanticProgress, "1/3")
        XCTAssertTrue(payload.semanticSearchDetail?.contains("1/3") == true, payload.semanticSearchDetail ?? "")
        XCTAssertEqual(try hybrid(reader, "flight").semanticProgress, payload.semanticProgress, "search and status agree")
    }

    func testModelNotInstalledSaysItDownloadsByItself() throws {
        try writeLibrary()
        embedder.setAvailability(.modelMissing)
        let index = try makeMeaningIndex()

        let payload = try status(index)
        XCTAssertEqual(payload.semanticSearch, "model_not_installed")
        let detail = try XCTUnwrap(payload.semanticSearchDetail)
        XCTAssertTrue(detail.contains("downloads it by itself"), detail)
        XCTAssertFalse(detail.contains("Settings"), "there is no switch to point at")
        XCTAssertTrue(detail.contains("words only"), detail)
    }

    func testTheDetailIsOneCleanSentenceWhateverTheReasonEndsWith() {
        let detail = MeaningState.unavailable(reason: "the embedding program could not be run.").detail
        XCTAssertFalse(detail.contains(".."), detail)
        XCTAssertTrue(detail.hasSuffix("could not be run. Search matches words only."), detail)
    }

    func testUnavailableGivesTheReason() throws {
        try writeLibrary()
        embedder.setAvailability(.unusable(reason: "the search model failed its checksum"))
        let index = try makeMeaningIndex()

        let payload = try status(index)
        XCTAssertEqual(payload.semanticSearch, "unavailable")
        XCTAssertTrue(payload.semanticSearchDetail?.contains("the search model failed its checksum") == true)

        let otherIndexDir = tempDir.appendingPathComponent("other-index", isDirectory: true)
        try FileManager.default.createDirectory(at: otherIndexDir, withIntermediateDirectories: true)
        let noBackend = try status(try TranscriptIndex(indexDir: otherIndexDir))
        XCTAssertEqual(noBackend.semanticSearch, "unavailable")
        XCTAssertTrue(noBackend.semanticSearchDetail?.contains("no embedding backend") == true)
    }
}
