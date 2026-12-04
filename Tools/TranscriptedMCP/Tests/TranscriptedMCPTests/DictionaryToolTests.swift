import Foundation
import MCP
import XCTest
import TranscriptedCaptureKit
@testable import transcripted_mcp

/// Promises of `add_dictionary_words`, the server's one write:
/// - words it reports as added are in the app's dictionary preference, in the
///   line format the app parses;
/// - running it again changes nothing;
/// - bad input, a full dictionary, or no storage is refused and writes nothing;
/// - an existing rule is never changed;
/// - it is annotated as a non-destructive, idempotent write and tells the
///   agent to ask the user first;
/// - in-process dispatch without explicit storage, and a process pointed at a
///   test library, can't reach the real preference.
final class DictionaryToolTests: XCTestCase {
    final class MemoryStorage: CustomDictionaryStorage {
        var raw: String
        private(set) var writes = 0
        init(_ raw: String = "") { self.raw = raw }
        var lockName: String { "test.memory" }
        var lockDirectory: URL? { nil }
        func readRawText() -> String { raw }
        func writeRawText(_ rawText: String) {
            writes += 1
            raw = rawText
        }
    }

    private var fixture: SurfaceFixture!

    override func setUpWithError() throws {
        fixture = try SurfaceFixture()
    }

    override func tearDown() {
        fixture = nil
    }

    private func add(_ words: Value, into storage: MemoryStorage) -> CallTool.Result {
        dispatchToolCall(
            params: CallTool.Parameters(name: "add_dictionary_words", arguments: ["words": words]),
            index: fixture.index,
            directories: fixture.directories,
            time: fixture.time,
            dictionaryStorage: { .storage(storage) }
        )
    }

    private func reply(_ result: CallTool.Result, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        XCTAssertNotEqual(result.isError, true, surfaceText(result), file: file, line: line)
        return try XCTUnwrap(surfaceJSON(result) as? [String: Any], surfaceText(result), file: file, line: line)
    }

    private func word(_ term: String, heard: String? = nil) -> Value {
        var fields: [String: Value] = ["term": .string(term)]
        if let heard { fields["heard"] = .string(heard) }
        return .object(fields)
    }

    // MARK: Added words become active

    func testAddedWordsLandInTheAppPreferenceFormat() throws {
        let storage = MemoryStorage("- PostHog\nokay ours -> OKRs")
        let result = try reply(add(.array([word("Kubernetes"), word("Tilde Line", heard: "tilled  line")]), into: storage))

        XCTAssertEqual(result["added"] as? Int, 2)
        XCTAssertEqual(result["dictionary_rules"] as? Int, 4)
        XCTAssertEqual(storage.raw, "- PostHog\nokay ours -> OKRs\nKubernetes\ntilled line -> Tilde Line")
        let words = try XCTUnwrap(result["words"] as? [[String: Any]])
        XCTAssertEqual(words.map { $0["result"] as? String }, ["added", "added"])
        XCTAssertEqual(words[1]["heard"] as? String, "tilled line", "whitespace is collapsed the way the app does")
        XCTAssertTrue((result["note"] as? String ?? "").contains("next dictation"))
    }

    func testABareStringAndJSONTextListAreAccepted() throws {
        let storage = MemoryStorage()
        _ = try reply(add(.array([.string("PostHog")]), into: storage))
        _ = try reply(add(.string(#"[{"term":"Kubernetes"}]"#), into: storage))
        XCTAssertEqual(storage.raw, "PostHog\nKubernetes")
    }

    // MARK: Idempotent

    func testRepeatingTheCallWritesNothing() throws {
        let storage = MemoryStorage()
        let words: Value = .array([word("PostHog", heard: "post hog"), word("Kubernetes")])
        _ = try reply(add(words, into: storage))
        let afterFirst = storage.raw
        let writes = storage.writes

        let second = try reply(add(words, into: storage))
        XCTAssertEqual(second["added"] as? Int, 0)
        XCTAssertEqual(second["already_present"] as? Int, 2)
        XCTAssertEqual(storage.raw, afterFirst)
        XCTAssertEqual(storage.writes, writes, "nothing new means no write at all")
    }

    func testAnExistingRuleIsNeverChanged() throws {
        let storage = MemoryStorage("post hog -> Posthog")
        let result = try reply(add(.array([word("PostHog", heard: "Post Hog")]), into: storage))

        XCTAssertEqual(result["conflicts"] as? Int, 1)
        let words = try XCTUnwrap(result["words"] as? [[String: Any]])
        XCTAssertEqual(words.first?["result"] as? String, "conflict")
        XCTAssertEqual(words.first?["existing_fix"] as? String, "Posthog")
        XCTAssertEqual(storage.raw, "post hog -> Posthog")
        XCTAssertEqual(storage.writes, 0)
    }

    // MARK: Bad input

    func testBadInputIsRefusedAndWritesNothing() {
        let tooMany: Value = .array((1...21).map { .string("Word\($0)") })
        let cases: [(Value, String)] = [
            (.array([]), "at least one word"),
            (tooMany, "at most 20"),
            (.array([word(String(repeating: "x", count: 61))]), "limit is 60"),
            (.array([word("PostHog", heard: "post -> hog")]), "can't contain"),
            (.array([word("Post=Hog")]), "can't contain"),
            (.array([word("Post\nHog")]), "one line"),
            (.array([word("The", heard: "the")]), "common words"),
            (.array([word("Acme", heard: "and the")]), "common words"),
            (.array([word("- Acme")]), "list marker"),
            (.array([word("!!!")]), "letter or digit"),
            (.array([word("PostHog", heard: "post hog"), word("Posthog", heard: "Post Hog")]), "appears twice"),
            (.array([.object(["term": .string("Acme"), "spelling": .string("x")])]), "unknown key \"spelling\""),
            (.array([.object(["heard": .string("acme")])]), "term is required"),
            (.array([.int(3)]), "must be an object"),
            (.int(3), "must be a list"),
        ]
        for (words, needle) in cases {
            let storage = MemoryStorage("PostHog")
            let result = add(words, into: storage)
            XCTAssertEqual(result.isError, true, "\(words) should be refused")
            XCTAssertTrue(surfaceText(result).contains(needle), "\(words): \(surfaceText(result))")
            XCTAssertEqual(storage.writes, 0, "\(words) must not write")
            XCTAssertEqual(storage.raw, "PostHog")
        }
    }

    func testMissingWordsAndUnknownArgumentsAreRefused() {
        let storage = MemoryStorage()
        for arguments: [String: Value] in [[:], ["term": .string("Acme")]] {
            let result = dispatchToolCall(
                params: CallTool.Parameters(name: "add_dictionary_words", arguments: arguments),
                index: fixture.index,
                directories: fixture.directories,
                time: fixture.time,
                dictionaryStorage: { .storage(storage) }
            )
            XCTAssertEqual(result.isError, true, surfaceText(result))
        }
        XCTAssertEqual(storage.writes, 0)
    }

    func testAFullDictionaryRefusesTheWholeCall() {
        let full = (1...200).map { "Word\($0)" }.joined(separator: "\n")
        let storage = MemoryStorage(full)
        let result = add(.array([word("Kubernetes")]), into: storage)
        XCTAssertEqual(result.isError, true)
        XCTAssertTrue(surfaceText(result).contains("200 of 200"), surfaceText(result))
        XCTAssertEqual(storage.writes, 0)
    }

    // MARK: Never the real preference by accident

    func testDispatchWithoutStorageWritesNothing() {
        let result = fixture.call("add_dictionary_words", ["words": .array([.string("Kubernetes")])])
        XCTAssertEqual(result.isError, true)
        XCTAssertTrue(surfaceText(result).contains("without access"), surfaceText(result))
    }

    func testATestLibraryWithoutItsOwnDomainIsRefused() {
        guard case .refused(let reason) = AppDefaultsDictionaryStorage.resolve(environment: ["TRANSCRIPTED_DATA_DIR": "/tmp/x"]) else {
            return XCTFail("a test library must not reach the app's dictionary")
        }
        XCTAssertTrue(reason.contains("TRANSCRIPTED_APP_DEFAULTS_DOMAIN"))

        guard case .refused = AppDefaultsDictionaryStorage.resolve(environment: ["TRANSCRIPTED_APP_DEFAULTS_DOMAIN": "../evil"]) else {
            return XCTFail("a malformed domain must not fall back to the real one")
        }
        guard case .storage(let storage) = AppDefaultsDictionaryStorage.resolve(environment: [
            "TRANSCRIPTED_DATA_DIR": "/tmp/x", "TRANSCRIPTED_APP_DEFAULTS_DOMAIN": "test.transcripted.example",
        ]) else {
            return XCTFail("an explicit test domain is allowed")
        }
        XCTAssertEqual((storage as? AppDefaultsDictionaryStorage)?.domain, "test.transcripted.example")
    }

    // MARK: What the agent is told

    func testTheToolIsANonDestructiveIdempotentWriteThatAsksFirst() throws {
        let tool = try XCTUnwrap(ToolCatalog.tools.first { $0.name == "add_dictionary_words" })
        XCTAssertEqual(tool.annotations.readOnlyHint, false)
        XCTAssertEqual(tool.annotations.destructiveHint, false)
        XCTAssertEqual(tool.annotations.idempotentHint, true)
        XCTAssertEqual(tool.annotations.openWorldHint, false)
        let description = tool.description ?? ""
        XCTAssertTrue(description.contains("show the user the exact words"), description)
        XCTAssertTrue(description.contains("get a clear yes"), description)
        XCTAssertTrue(description.contains("never edits or removes"), description)
        XCTAssertTrue(ServerInstructions.text.contains("add_dictionary_words"))
    }
}

/// Promise: the built server, pointed at a throwaway defaults domain, saves
/// words where another process (here `defaults`, standing in for the app)
/// reads them.
final class DictionaryToolProcessTests: XCTestCase {
    func testWordsAddedOverStdioAreVisibleToAnotherProcess() throws {
        let executable = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/debug/transcripted-mcp")
        let domain = "test.transcripted.mcp-dictionary.\(UUID().uuidString.prefix(8).lowercased())"
        let dataRoot = makeTempDir()
        defer {
            removeTempDir(dataRoot)
            UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
        }

        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        process.standardInput = input
        process.standardOutput = output
        process.standardError = Pipe()
        var environment = ProcessInfo.processInfo.environment
        environment["TRANSCRIPTED_DATA_DIR"] = dataRoot.path
        environment["TRANSCRIPTED_INDEX_DIR"] = dataRoot.appendingPathComponent("index").path
        environment["TRANSCRIPTED_DISABLE_FILE_LOGGER"] = "1"
        environment["TRANSCRIPTED_MCP_DISABLE_ANALYTICS"] = "1"
        environment["TRANSCRIPTED_APP_DEFAULTS_DOMAIN"] = domain
        process.environment = environment

        let done = expectation(description: "tools/call")
        let box = ReplyBox()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty, box.consume(data, wantedID: 2) { done.fulfill() }
        }
        try process.run()
        defer {
            output.fileHandleForReading.readabilityHandler = nil
            try? input.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        let frames = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"synthetic-test-client","version":"1.0"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"add_dictionary_words","arguments":{"words":[{"term":"Kubernetes"},{"term":"PostHog","heard":"post hog"}]}}}"#,
        ].joined(separator: "\n") + "\n"
        try input.fileHandleForWriting.write(contentsOf: Data(frames.utf8))
        XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 10), .completed)

        let result = try XCTUnwrap(box.reply?["result"] as? [String: Any])
        XCTAssertNotEqual(result["isError"] as? Bool, true, "\(result)")

        let reader = Process()
        let readerOutput = Pipe()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        reader.arguments = ["read", domain, "customDictionaryRawText"]
        reader.standardOutput = readerOutput
        reader.standardError = Pipe()
        try reader.run()
        reader.waitUntilExit()
        let stored = String(decoding: readerOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(stored.trimmingCharacters(in: .whitespacesAndNewlines), "Kubernetes\npost hog -> PostHog")
    }

    private final class ReplyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private(set) var reply: [String: Any]?

        /// True once the reply with `wantedID` has arrived.
        func consume(_ data: Data, wantedID: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard reply == nil else { return false }
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[..<newline]
                buffer.removeSubrange(...newline)
                if let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                   (object["id"] as? NSNumber)?.intValue == wantedID {
                    reply = object
                    return true
                }
            }
            return false
        }
    }
}
