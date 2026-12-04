import Foundation
import MCP
import XCTest
@testable import transcripted_mcp

/// Promise: what an agent is told matches what the tools do. The person
/// guidance leads to the right call, search is described the way it ranks,
/// nothing mentions a field that never appears, transcript times are
/// described in the shape the files really use, and the bundle's public
/// privacy sentence is the approved one.
final class AgentGuidanceTextTests: XCTestCase {
    private func description(_ tool: String) -> String {
        ToolCatalog.tools.first { $0.name == tool }?.description ?? ""
    }

    /// Every piece of text a model sees: instructions, descriptions and the
    /// description of every argument.
    private var everyText: [String] {
        var texts = [ServerInstructions.text]
        for tool in ToolCatalog.tools {
            texts.append(tool.description ?? "")
            guard case .object(let schema) = tool.inputSchema,
                  case .object(let properties)? = schema["properties"] else { continue }
            for case .object(let property) in properties.values {
                if case .string(let text)? = property["description"] { texts.append(text) }
            }
        }
        return texts
    }

    func testThePersonGuidanceSaysWhatSpeakerFilters() {
        let text = ServerInstructions.text
        let person = text.components(separatedBy: "\n").first { $0.hasPrefix("- Person:") } ?? ""
        XCTAssertTrue(person.contains("who_is"), person)
        XCTAssertTrue(person.contains("read_meeting"), person)
        XCTAssertTrue(person.contains("name in the query"), person)
        XCTAssertTrue(person.contains("own words"), person)
        XCTAssertTrue(person.contains("\"You\" is the user"), person)
        XCTAssertLessThanOrEqual(text.count, ServerInstructions.maxCharacters)
    }

    func testNoTextMentionsAFieldThatNeverAppears() {
        for text in everyText {
            XCTAssertFalse(text.contains("loose_matches"), text)
            XCTAssertFalse(text.contains("entrys"), text)
        }
    }

    func testSearchIsDescribedTheWayItRanks() {
        let search = description("search")
        for needle in [
            "rank by meaning plus a small bonus for the query's words", "search model installed", "reworded questions",
            "any of the query's content words", "rarer ones, rank higher", "missing_terms", "does not sink the rest",
            "strong = a clear match", "weak = partial or loosely related", "none = nothing close", "similarity",
            "mode \"lexical\" ranks by words only", "mode \"semantic\" by meaning alone", "mode_used", "semantic_ready",
            "\"1.1.78\"", "\"follow-up\"", "apostrophes",
        ] {
            XCTAssertTrue(search.contains(needle), "search description should say \(needle)")
        }
        XCTAssertLessThan(search.count, 1_400)
    }

    func testTheModeIsNotCalledExact() throws {
        let params = CallTool.Parameters(name: "search", arguments: ["query": .string("pricing"), "mode": .string("exact")])
        XCTAssertThrowsError(try ToolArguments(params).searchMode()) { error in
            XCTAssertTrue((error as? ToolInputError)?.message.contains("mode must be one of") == true)
        }
        let keyword = CallTool.Parameters(name: "search", arguments: ["query": .string("pricing"), "mode": .string("keywords")])
        XCTAssertEqual(try ToolArguments(keyword).searchMode(), .lexical)
        let meaning = CallTool.Parameters(name: "search", arguments: ["query": .string("pricing"), "mode": .string("meaning")])
        XCTAssertEqual(try ToolArguments(meaning).searchMode(), .semantic)
    }

    func testTranscriptTimesAreDescribedInTheShapeTheFilesUse() {
        let read = description("read_meeting")
        XCTAssertTrue(read.contains("**00:04**  [Mic/You]"), read)
        XCTAssertTrue(read.contains("**00:10**  [System/Name]"), read)
        XCTAssertTrue(read.contains("words on the next line"), read)
        XCTAssertTrue(read.contains("minutes and seconds from the start of the recording"), read)
        XCTAssertTrue(ServerInstructions.text.contains("**MM:SS**"))
        for text in everyText {
            XCTAssertFalse(text.contains("[MM:SS]"), text)
            XCTAssertFalse(text.contains("one line per turn"), text)
        }
    }

    func testTimeWindowDescriptionsOfferOnlyFormsTheResolverTakes() {
        XCTAssertTrue(description("recent_context").contains("since Monday"))
        XCTAssertTrue(description("recent_context").contains("{\"date_from\":\"monday\"}"))
        let time = MCPTimeContext(now: SurfaceFixture.saturdayMorning, timeZone: SurfaceFixture.chicago)
        for form in ["monday", "today", "yesterday", "this week", "last week", "this month", "last month", "3 days ago", "last 7 days"] {
            XCTAssertNotNil(DateExpression.resolve(form, time: time), form)
        }
    }

    // MARK: Bundle manifest

    private func manifest() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("mcpb/manifest.json")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testTheBundleListsTheToolsThisServerShips() throws {
        let tools = try XCTUnwrap(try manifest()["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ToolCatalog.toolNames)
    }

    func testTheBundlePrivacySentenceIsTheApprovedOne() throws {
        let long = try XCTUnwrap(try manifest()["long_description"] as? String)
        XCTAssertTrue(long.contains(
            "It runs on your Mac and only reads, except that it can ask to add words to your Transcripted custom dictionary; nothing is added until you press Add in the Transcripted app. It uploads nothing on its own: Claude sees only the search results and transcript text it asks for, the same way it sees anything else in your conversation. Audio never leaves your Mac."
        ), long)
        XCTAssertFalse(long.contains("never uploads recordings or files"), long)
    }
}
