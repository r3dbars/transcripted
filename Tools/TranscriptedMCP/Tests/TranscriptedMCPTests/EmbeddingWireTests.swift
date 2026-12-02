import Foundation
import XCTest
@testable import transcripted_mcp

final class EmbeddingWireTests: XCTestCase {
    // MARK: - Prompts

    func testQueryGetsTheSearchQueryPrompt() {
        XCTAssertEqual(
            EmbeddingPrompts.query("when is the bake sale").full,
            "task: search result | query: when is the bake sale"
        )
    }

    func testDocumentPromptCarriesTheTitleOrNone() {
        XCTAssertEqual(
            EmbeddingPrompts.document(EmbeddingDocument(title: "Garden planning", text: "Ada: soil first.")).full,
            "title: Garden planning | text: Ada: soil first."
        )
        XCTAssertEqual(
            EmbeddingPrompts.document(EmbeddingDocument(title: nil, text: "Soil first.")).full,
            "title: none | text: Soil first."
        )
        XCTAssertEqual(
            EmbeddingPrompts.document(EmbeddingDocument(title: "  \n", text: "Soil first.")).full,
            "title: none | text: Soil first."
        )
    }

    func testDocumentTextIsCutToTheCharacterLimitAndTheTitleIsNotCounted() {
        let text = String(repeating: "é", count: EmbeddingLimits.documentCharacters + 500)
        let input = EmbeddingPrompts.document(EmbeddingDocument(title: "Long one", text: text))
        XCTAssertEqual(input.text.count, EmbeddingLimits.documentCharacters)
        XCTAssertEqual(input.prefix, "title: Long one | text: ")

        let short = EmbeddingPrompts.document(EmbeddingDocument(title: nil, text: "short"))
        XCTAssertEqual(short.text, "short")
    }

    // MARK: - Replies

    private func reply(_ items: [(index: Int?, values: [Any])]) -> Data {
        let data = items.map { item -> [String: Any] in
            var object: [String: Any] = ["object": "embedding", "embedding": item.values]
            if let index = item.index { object["index"] = index }
            return object
        }
        return try! JSONSerialization.data(withJSONObject: ["object": "list", "data": data])
    }

    func testVectorsComeBackUnitLength() throws {
        let data = reply([(0, [3.0, 4.0, 0.0])])
        let vectors = try EmbeddingWire.decodeEmbeddings(data, expectedCount: 1, dimensions: 3)
        XCTAssertEqual(vectors.count, 1)
        XCTAssertEqual(vectors[0][0], 0.6, accuracy: 1e-6)
        XCTAssertEqual(vectors[0][1], 0.8, accuracy: 1e-6)
        let length = vectors[0].reduce(0) { $0 + $1 * $1 }.squareRoot()
        XCTAssertEqual(length, 1, accuracy: 1e-6)
    }

    func testVectorsFollowTheReplyIndexNotItsOrder() throws {
        let data = reply([(1, [0.0, 2.0]), (0, [5.0, 0.0])])
        let vectors = try EmbeddingWire.decodeEmbeddings(data, expectedCount: 2, dimensions: 2)
        XCTAssertEqual(vectors[0], [1, 0])
        XCTAssertEqual(vectors[1], [0, 1])
    }

    func testAReplyWithTheWrongCountIsRejected() {
        let data = reply([(0, [1.0, 0.0])])
        XCTAssertThrowsError(try EmbeddingWire.decodeEmbeddings(data, expectedCount: 2, dimensions: 2))
    }

    func testAVectorOfTheWrongLengthIsRejected() {
        let data = reply([(0, [1.0, 0.0, 0.0])])
        XCTAssertThrowsError(try EmbeddingWire.decodeEmbeddings(data, expectedCount: 1, dimensions: 2))
    }

    func testRepeatedOrMissingIndexesAreRejected() {
        XCTAssertThrowsError(try EmbeddingWire.decodeEmbeddings(
            reply([(0, [1.0, 0.0]), (0, [0.0, 1.0])]), expectedCount: 2, dimensions: 2))
        XCTAssertThrowsError(try EmbeddingWire.decodeEmbeddings(
            reply([(nil, [1.0, 0.0]), (nil, [0.0, 1.0])]), expectedCount: 2, dimensions: 2))
        XCTAssertThrowsError(try EmbeddingWire.decodeEmbeddings(
            reply([(5, [1.0, 0.0])]), expectedCount: 1, dimensions: 2))
    }

    func testZeroNonFiniteAndNonNumericVectorsAreRejected() {
        XCTAssertThrowsError(try EmbeddingWire.decodeEmbeddings(reply([(0, [0.0, 0.0])]), expectedCount: 1, dimensions: 2))
        XCTAssertThrowsError(try EmbeddingWire.decodeEmbeddings(reply([(0, ["a", 1.0])]), expectedCount: 1, dimensions: 2))
        XCTAssertThrowsError(try EmbeddingWire.decodeEmbeddings(reply([(0, [true, 1.0])]), expectedCount: 1, dimensions: 2))
        XCTAssertNil(EmbeddingWire.normalized([Float.nan, 1]))
        XCTAssertNil(EmbeddingWire.normalized([Float.infinity, 1]))
        // Too large for a Float: becomes infinity, which is rejected.
        let huge = Data(#"{"data":[{"index":0,"embedding":[1e39,1]}]}"#.utf8)
        XCTAssertThrowsError(try EmbeddingWire.decodeEmbeddings(huge, expectedCount: 1, dimensions: 2))
    }

    func testMalformedRepliesAreRejected() {
        for body in ["not json", "{}", #"{"error":{"message":"boom"}}"#, #"{"data":"x"}"#, "[]"] {
            XCTAssertThrowsError(
                try EmbeddingWire.decodeEmbeddings(Data(body.utf8), expectedCount: 1, dimensions: 2), body)
        }
    }

    func testRequestBodyListsEveryInputInOrder() throws {
        let body = try EmbeddingWire.requestBody(["first", "second"])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["input"] as? [String], ["first", "second"])
    }

    // MARK: - Fitting

    func testShortInputsNeedNoTokenCount() {
        let input = EmbeddingPrompts.query("short question")
        XCTAssertTrue(EmbeddingWire.surelyFits(input, budget: EmbeddingServerFlags.inputTokenBudget))
        let long = EmbeddingPrompts.document(EmbeddingDocument(text: String(repeating: "word ", count: 600)))
        XCTAssertFalse(EmbeddingWire.surelyFits(long, budget: EmbeddingServerFlags.inputTokenBudget))
    }

    func testAnOverBudgetInputIsShortenedButKeepsItsPrompt() {
        let input = EmbeddingPromptInput(prefix: "title: none | text: ", text: String(repeating: "a", count: 4_000))
        let shorter = EmbeddingWire.shortened(input, tokens: 4_000, budget: 2_000)
        XCTAssertEqual(shorter.prefix, input.prefix)
        XCTAssertLessThan(shorter.text.count, 2_000)
        XCTAssertGreaterThan(shorter.text.count, 1_000)
        // Never grows, and a tiny overrun still drops something.
        XCTAssertLessThan(EmbeddingWire.shortened(input, tokens: 2_001, budget: 2_000).text.count, 4_000)
        XCTAssertEqual(EmbeddingWire.shortened(input, tokens: 1_000, budget: 2_000), input)
    }

    func testTheLastResortCutAlwaysFitsByBytes() {
        let input = EmbeddingPromptInput(prefix: "title: none | text: ", text: String(repeating: "日本語", count: 2_000))
        let cut = EmbeddingWire.cutToSurelyFit(input, budget: 2_000)
        XCTAssertTrue(EmbeddingWire.surelyFits(cut, budget: 2_000))
        XCTAssertFalse(cut.text.isEmpty)
    }

    func testALongTitleIsCutAndTheTextKeepsItsPlace() {
        let input = EmbeddingPrompts.document(EmbeddingDocument(title: String(repeating: "t", count: 600), text: "body"))
        XCTAssertEqual(input.prefix, "title: \(String(repeating: "t", count: EmbeddingPrompts.titleCharacters)) | text: ")
        XCTAssertEqual(input.text, "body")
    }

    func testThePromptIsDroppedToNoTitleWhenItCannotFitOnItsOwn() {
        let input = EmbeddingPrompts.document(EmbeddingDocument(title: String(repeating: "日", count: 200),
                                                                text: String(repeating: "x", count: 900)))
        let cut = EmbeddingWire.cutToSurelyFit(input, budget: 500)
        XCTAssertEqual(cut.prefix, EmbeddingPrompts.untitledPrefix)
        XCTAssertTrue(EmbeddingWire.surelyFits(cut, budget: 500))
        XCTAssertFalse(cut.text.isEmpty)

        let fitting = EmbeddingPrompts.document(EmbeddingDocument(title: "Garden", text: String(repeating: "x", count: 900)))
        XCTAssertEqual(EmbeddingWire.cutToSurelyFit(fitting, budget: 500).prefix, "title: Garden | text: ",
                       "a title that fits is kept")
    }

    func testTheServerOutputScannerFindsThePhraseAcrossChunks() {
        var scanner = EmbeddingOutputScanner(marker: EmbeddingServerFlags.unknownArchitectureMarker)
        scanner.feed(Array("E llama_model_load: error loading model: unknown model arch".utf8))
        XCTAssertFalse(scanner.found)
        scanner.feed(Array("itecture: 'x'\n".utf8))
        XCTAssertTrue(scanner.found)

        var quiet = EmbeddingOutputScanner(marker: EmbeddingServerFlags.unknownArchitectureMarker)
        quiet.feed(Array("E srv  load_model: failed to bind port\n".utf8))
        XCTAssertFalse(quiet.found)
    }

    // MARK: - Settings

    func testIdleSettingCanOnlyShortenTheStop() {
        let sixteenGB: UInt64 = 16 * 1_073_741_824
        let thirtyTwoGB: UInt64 = 32 * 1_073_741_824

        XCTAssertEqual(EmbeddingEnvironment.idle(from: [:]), EmbeddingTimings.defaultIdle)
        XCTAssertEqual(EmbeddingEnvironment.idle(from: [:], physicalMemoryBytes: sixteenGB), 180)
        XCTAssertEqual(EmbeddingEnvironment.idle(from: [:], physicalMemoryBytes: thirtyTwoGB), 600)
        XCTAssertEqual(EmbeddingEnvironment.idle(from: [EmbeddingEnvironment.idleSeconds: "3"]), 3)
        XCTAssertEqual(EmbeddingEnvironment.idle(from: [EmbeddingEnvironment.idleSeconds: "86400"]), 600)
        XCTAssertEqual(EmbeddingEnvironment.idle(from: [EmbeddingEnvironment.idleSeconds: "0"]), 1)
        XCTAssertEqual(EmbeddingEnvironment.idle(from: [EmbeddingEnvironment.idleSeconds: "soon"]), EmbeddingTimings.defaultIdle)
        XCTAssertEqual(EmbeddingEnvironment.idle(from: [EmbeddingEnvironment.idleSeconds: "soon"], physicalMemoryBytes: sixteenGB), 180)
        XCTAssertEqual(EmbeddingEnvironment.idle(from: [EmbeddingEnvironment.idleSeconds: "soon"], physicalMemoryBytes: thirtyTwoGB), 600)
    }

    func testServerArgumentsKeepTheServerPrivate() {
        let arguments = EmbeddingServerFlags.arguments(port: 50_123)
        func value(after flag: String) -> String? {
            arguments.firstIndex(of: flag).map { arguments[$0 + 1] }
        }
        XCTAssertEqual(value(after: "--host"), "127.0.0.1")
        XCTAssertEqual(value(after: "--port"), "50123")
        XCTAssertEqual(value(after: "-m"), "/dev/fd/0")
        XCTAssertTrue(arguments.contains("--embedding"))
        XCTAssertTrue(arguments.contains("--no-webui"))
        XCTAssertFalse(arguments.contains("--api-key"), "the key goes in the environment, never argv")
    }
}
