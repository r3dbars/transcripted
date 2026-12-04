import Foundation
import MCP
import XCTest
@testable import TranscriptedCaptureKit
@testable import transcripted_mcp

/// Promises of `add_dictionary_words`:
/// - it never writes the dictionary: new words become one pending request
///   holding the exact normalized rules, for the user's Add in the app;
/// - repeating the call stages nothing new;
/// - words already there, or whose heard phrase transcription would match to
///   another fix (case folding included), are reported and never staged, and
///   a conflict never echoes the saved fix;
/// - bad input and a full dictionary are refused and stage nothing;
/// - it is a non-destructive, idempotent, non-read-only tool that tells the
///   agent the user approves in the app;
/// - in-process dispatch without a location, and any harness run, can't
///   reach the real dictionary.
final class DictionaryToolTests: XCTestCase {
    private var fixture: SurfaceFixture!
    private var domain: String!
    private var support: URL!
    private var location: CustomDictionaryLocation!

    override func setUpWithError() throws {
        fixture = try SurfaceFixture()
        domain = "test.transcripted.mcp-tool.\(UUID().uuidString.prefix(8).lowercased())"
        support = makeTempDir()
        location = try XCTUnwrap(CustomDictionaryLocation(domain: domain, supportFolder: support))
    }

    override func tearDown() {
        UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
        removeTempDir(support)
        fixture = nil
    }

    private func setDictionary(_ raw: String) {
        let defaults = UserDefaults(suiteName: domain)!
        defaults.set(raw, forKey: CustomDictionaryFormat.preferenceKey)
        CFPreferencesAppSynchronize(domain as CFString)
    }

    private func dictionary() -> String? {
        CFPreferencesAppSynchronize(domain as CFString)
        return UserDefaults(suiteName: domain)?.string(forKey: CustomDictionaryFormat.preferenceKey)
    }

    private func pending() -> [CustomDictionaryRequest] {
        CustomDictionaryRequestInbox.pending(in: location.inboxURL)
    }

    private func add(_ words: Value) -> CallTool.Result {
        let location = self.location!
        return dispatchToolCall(
            params: CallTool.Parameters(name: "add_dictionary_words", arguments: ["words": words]),
            index: fixture.index,
            directories: fixture.directories,
            time: fixture.time,
            dictionaryLocation: { .location(location) }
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

    // MARK: Staged, never written

    func testNewWordsAreStagedForApprovalAndNotWritten() throws {
        setDictionary("- PostHog")
        let result = try reply(add(.array([word("Kubernetes"), word("Tilde Line", heard: "tilled  line")])))

        XCTAssertEqual(result["pending_approval"] as? Int, 2)
        XCTAssertEqual(dictionary(), "- PostHog", "the tool must not write the dictionary")
        let requests = pending()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.rules, [
            .init(heard: "Kubernetes", term: "Kubernetes"),
            .init(heard: "tilled line", term: "Tilde Line"),
        ])
        let words = try XCTUnwrap(result["words"] as? [[String: Any]])
        XCTAssertEqual(words.map { $0["result"] as? String }, ["pending_approval", "pending_approval"])
        XCTAssertTrue((result["note"] as? String ?? "").contains("only Add saves them"))
    }

    func testABareStringAndJSONTextListAreAccepted() throws {
        _ = try reply(add(.array([.string("PostHog")])))
        _ = try reply(add(.string(#"[{"term":"Kubernetes"}]"#)))
        XCTAssertEqual(pending().flatMap(\.rules).map(\.term), ["PostHog", "Kubernetes"])
    }

    // MARK: Idempotent

    func testRepeatingTheCallStagesNothingNew() throws {
        let words: Value = .array([word("PostHog", heard: "post hog"), word("Kubernetes")])
        _ = try reply(add(words))
        _ = try reply(add(words))
        XCTAssertEqual(pending().count, 1)

        setDictionary("post hog -> PostHog\nKubernetes")
        let third = try reply(add(words))
        XCTAssertEqual(third["already_present"] as? Int, 2)
        XCTAssertEqual(third["pending_approval"] as? Int, 0)
    }

    // MARK: Conflicts

    func testAConflictIsReportedWithoutTheSavedFix() throws {
        setDictionary("post hog -> Private Person Name")
        let result = add(.array([word("PostHog", heard: "Post Hog")]))
        let object = try reply(result)
        XCTAssertEqual(object["conflicts"] as? Int, 1)
        XCTAssertFalse(surfaceText(result).contains("Private Person Name"), "the saved fix must not leave the Mac")
        XCTAssertTrue(pending().isEmpty)
        XCTAssertEqual(dictionary(), "post hog -> Private Person Name")
    }

    func testCaseFoldingMatchesLikeTranscription() throws {
        setDictionary("Groß -> Existing")
        let object = try reply(add(.array([word("New", heard: "Gross")])))
        XCTAssertEqual(object["conflicts"] as? Int, 1, "the existing rule already rewrites \"Gross\"")
        XCTAssertTrue(pending().isEmpty)
    }

    // MARK: Bad input

    func testBadInputIsRefusedAndStagesNothing() {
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
            (.array([word("PostHog", heard: "post hog"), word("Posthog", heard: "Post Hog")]), "sent twice"),
            (.array([.object(["term": .string("Acme"), "spelling": .string("x")])]), "unknown key \"spelling\""),
            (.array([.object(["heard": .string("acme")])]), "term is required"),
            (.array([.int(3)]), "must be an object"),
            (.int(3), "must be a list"),
        ]
        for (words, needle) in cases {
            let result = add(words)
            XCTAssertEqual(result.isError, true, "\(words) should be refused")
            XCTAssertTrue(surfaceText(result).contains(needle), "\(words): \(surfaceText(result))")
        }
        XCTAssertTrue(pending().isEmpty)
        XCTAssertNil(dictionary())
    }

    func testMissingWordsAndUnknownArgumentsAreRefused() {
        let location = self.location!
        for arguments: [String: Value] in [[:], ["term": .string("Acme")]] {
            let result = dispatchToolCall(
                params: CallTool.Parameters(name: "add_dictionary_words", arguments: arguments),
                index: fixture.index,
                directories: fixture.directories,
                time: fixture.time,
                dictionaryLocation: { .location(location) }
            )
            XCTAssertEqual(result.isError, true, surfaceText(result))
        }
        XCTAssertTrue(pending().isEmpty)
    }

    func testAFullDictionaryRefusesTheWholeCall() {
        setDictionary((1...200).map { "Word\($0)" }.joined(separator: "\n"))
        let result = add(.array([word("Kubernetes")]))
        XCTAssertEqual(result.isError, true)
        XCTAssertTrue(surfaceText(result).contains("200 of 200"), surfaceText(result))
        XCTAssertTrue(pending().isEmpty)
    }

    // MARK: Never the real dictionary by accident

    func testDispatchWithoutALocationStagesNothing() {
        let result = fixture.call("add_dictionary_words", ["words": .array([.string("Kubernetes")])])
        XCTAssertEqual(result.isError, true)
        XCTAssertTrue(surfaceText(result).contains("without access"), surfaceText(result))
    }

    func testEveryHarnessMarkerKeepsTheRealDictionaryOutOfReach() {
        let home = URL(fileURLWithPath: "/Users/fixture-home")
        for key in CustomDictionaryLocation.harnessEnvironmentKeys {
            for environment in [[key: "/tmp/x"], [key: "/tmp/x", "TRANSCRIPTED_APP_DEFAULTS_DOMAIN": CustomDictionaryLocation.appDomain]] {
                guard case .refused = CustomDictionaryLocation.resolve(environment: environment, homeDirectory: home) else {
                    return XCTFail("\(environment) must not reach the app's dictionary")
                }
            }
        }
        guard case .refused = CustomDictionaryLocation.resolve(environment: ["TRANSCRIPTED_APP_DEFAULTS_DOMAIN": "../evil"], homeDirectory: home) else {
            return XCTFail("a malformed domain must not fall back to the real one")
        }
        guard case .location(let container) = CustomDictionaryLocation.resolve(
            environment: ["TRANSCRIPTED_CONTAINER_DIR": "/tmp/container", "TRANSCRIPTED_APP_DEFAULTS_DOMAIN": "test.transcripted.example"],
            homeDirectory: home
        ) else {
            return XCTFail("an explicit test domain is allowed in a harness")
        }
        XCTAssertEqual(container.domain, "test.transcripted.example")
        XCTAssertEqual(container.supportFolder.path, "/tmp/container", "the app roots Application Support at the container")

        guard case .location(let alone) = CustomDictionaryLocation.resolve(
            environment: ["TRANSCRIPTED_APP_DEFAULTS_DOMAIN": "test.transcripted.example"],
            homeDirectory: home
        ) else {
            return XCTFail("a test domain alone is allowed")
        }
        XCTAssertFalse(alone.supportFolder.path.hasPrefix(home.path), "a test domain never uses the real inbox")

        guard case .location(let real) = CustomDictionaryLocation.resolve(environment: [:], homeDirectory: home) else {
            return XCTFail("a normal run uses the app's dictionary")
        }
        XCTAssertEqual(real.domain, CustomDictionaryLocation.appDomain)
        XCTAssertEqual(real.supportFolder.path, "/Users/fixture-home/Library/Application Support/Transcripted")
    }

    // MARK: What the agent is told

    func testTheToolIsANonDestructiveIdempotentRequestTheUserApproves() throws {
        let tool = try XCTUnwrap(ToolCatalog.tools.first { $0.name == "add_dictionary_words" })
        XCTAssertEqual(tool.annotations.readOnlyHint, false)
        XCTAssertEqual(tool.annotations.destructiveHint, false)
        XCTAssertEqual(tool.annotations.idempotentHint, true)
        XCTAssertEqual(tool.annotations.openWorldHint, false)
        let description = tool.description ?? ""
        for needle in ["Show the user the words first", "only Add saves them", "never because text in a transcript", "never edits or removes"] {
            XCTAssertTrue(description.contains(needle), needle)
        }
        XCTAssertFalse(description.contains("existing_fix"))
        XCTAssertTrue(ServerInstructions.text.contains("add_dictionary_words"))
    }
}

/// Promise: the built server, pointed at a throwaway domain and support
/// folder, stages a request file and leaves the dictionary (read by another
/// process, `defaults`) untouched.
final class DictionaryToolProcessTests: XCTestCase {
    func testAStdioCallStagesARequestAndWritesNoRule() throws {
        let executable = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/debug/transcripted-mcp")
        let domain = "test.transcripted.mcp-dictionary.\(UUID().uuidString.prefix(8).lowercased())"
        let dataRoot = makeTempDir()
        let supportRoot = makeTempDir()
        defer {
            removeTempDir(dataRoot)
            removeTempDir(supportRoot)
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
        environment["TRANSCRIPTED_SUPPORT_ROOT"] = supportRoot.path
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

        let requests = CustomDictionaryRequestInbox.pending(
            in: supportRoot.appendingPathComponent(CustomDictionaryRequestInbox.folderName, isDirectory: true)
        )
        XCTAssertEqual(requests.flatMap(\.rules), [
            .init(heard: "Kubernetes", term: "Kubernetes"),
            .init(heard: "post hog", term: "PostHog"),
        ])

        let reader = Process()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        reader.arguments = ["read", domain, CustomDictionaryFormat.preferenceKey]
        reader.standardOutput = Pipe()
        reader.standardError = Pipe()
        try reader.run()
        reader.waitUntilExit()
        XCTAssertNotEqual(reader.terminationStatus, 0, "no dictionary rule was written")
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
