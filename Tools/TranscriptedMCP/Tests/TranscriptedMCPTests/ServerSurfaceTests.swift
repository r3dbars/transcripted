import MCP
import XCTest
@testable import transcripted_mcp

/// Promise: an agent that has never seen this server is told what it is (the
/// instructions), and every tool says it is a safe, local lookup (read-only,
/// except the one non-destructive dictionary write) with a human title and
/// checked argument shapes.
final class ServerSurfaceTests: XCTestCase {
    func testInstructionsStartWithWhatThisIsAndStayUnderTheCap() {
        let text = ServerInstructions.text
        XCTAssertLessThanOrEqual(text.count, ServerInstructions.maxCharacters)
        XCTAssertGreaterThan(text.count, 400)

        let opening = String(text.prefix(200))
        for words in ["Transcripted", "meetings", "dictation", "writing", "on this Mac", "Read-only"] {
            XCTAssertTrue(opening.contains(words), "opening should name \(words): \(opening)")
        }
    }

    func testInstructionsCoverToolChoiceSpeakersAndTime() {
        let text = ServerInstructions.text
        for needle in [
            "search", "recent_context", "who_is", "speaker", "read_meeting", "status",
            "live_transcript", "session_id", "cursor", "final_filename",
            "\"You\" is the user", "Speaker 2", "Quick notes", "match_quality", "missing_terms",
            "does not prove", "offset", "paraphrase",
        ] {
            XCTAssertTrue(text.contains(needle), "instructions should mention \(needle)")
        }
    }

    func testAdvertisedToolNames() {
        XCTAssertEqual(ToolCatalog.tools.map(\.name), [
            "list_meetings", "read_meeting", "live_transcript", "list_dictations", "read_dictation", "list_writing",
            "read_writing", "search", "recent_context", "who_is", "add_dictionary_words", "status",
        ])
    }

    func testEveryToolHasATitleAndSafeAnnotations() {
        for tool in ToolCatalog.tools {
            XCTAssertFalse(tool.title?.isEmpty ?? true, "\(tool.name) needs a title")
            XCTAssertEqual(tool.annotations.title, tool.title, tool.name)
            // add_dictionary_words is the one write: it only appends words.
            XCTAssertEqual(tool.annotations.readOnlyHint, tool.name != "add_dictionary_words", tool.name)
            XCTAssertEqual(tool.annotations.idempotentHint, true, tool.name)
            XCTAssertEqual(tool.annotations.openWorldHint, false, tool.name)
            XCTAssertEqual(tool.annotations.destructiveHint, false, tool.name)
            XCTAssertFalse((tool.description ?? "").isEmpty, tool.name)
        }
    }

    func testDescriptionsSayWhatComesBackWithAnExample() {
        for tool in ToolCatalog.tools where tool.name != "status" {
            let description = tool.description ?? ""
            XCTAssertTrue(description.contains("Example"), "\(tool.name) should show an example call")
            XCTAssertLessThan(description.count, 1_400, "\(tool.name) description should stay compact")
        }
        let whoIs = ToolCatalog.tools.first { $0.name == "who_is" }?.description ?? ""
        XCTAssertFalse(whoIs.lowercased().contains("everything known"))
        XCTAssertTrue(whoIs.contains("meeting speakers only"))
    }

    private func property(_ tool: String, _ name: String) -> [String: Value]? {
        guard let tool = ToolCatalog.tools.first(where: { $0.name == tool }),
              case .object(let schema) = tool.inputSchema,
              case .object(let properties)? = schema["properties"],
              case .object(let property)? = properties[name] else { return nil }
        return property
    }

    func testEnumsCoverKindModeAndSection() {
        XCTAssertEqual(property("search", "kind")?["enum"], .array(["all", "meeting", "dictation", "writing"].map { .string($0) }))
        XCTAssertEqual(property("recent_context", "kind")?["enum"], .array(["all", "meeting", "dictation", "writing"].map { .string($0) }))
        XCTAssertEqual(property("search", "mode")?["enum"], .array(["hybrid", "lexical", "semantic"].map { .string($0) }))
        XCTAssertEqual(property("read_meeting", "section")?["enum"], .array(["full", "transcript", "speakers"].map { .string($0) }))
    }

    func testNumbersCarryTheirBounds() {
        for tool in ["list_meetings", "list_dictations", "list_writing", "search", "recent_context"] {
            XCTAssertEqual(property(tool, "count")?["minimum"], .int(1), tool)
            XCTAssertEqual(property(tool, "count")?["maximum"], .int(50), tool)
        }
        for tool in ["read_meeting", "read_dictation", "read_writing"] {
            XCTAssertEqual(property(tool, "offset")?["minimum"], .int(0), tool)
            XCTAssertEqual(property(tool, "limit")?["minimum"], .int(1), tool)
            XCTAssertEqual(property(tool, "limit")?["maximum"], .int(ToolCatalog.maxReadLimit), tool)
        }
    }

    func testSchemasRejectUnknownProperties() {
        for tool in ToolCatalog.tools {
            guard case .object(let schema) = tool.inputSchema else { return XCTFail(tool.name) }
            XCTAssertEqual(schema["additionalProperties"], .bool(false), tool.name)
        }
    }
}
