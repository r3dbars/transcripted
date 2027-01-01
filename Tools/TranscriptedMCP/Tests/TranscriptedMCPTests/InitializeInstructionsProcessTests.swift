import Foundation
import TranscriptedCaptureKit
import XCTest
@testable import transcripted_mcp

/// Promise: the built server sends its instructions and a title on
/// `initialize`, and `tools/list` carries titles and closed-world hints.
final class InitializeInstructionsProcessTests: XCTestCase {
    private final class Replies: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private var byId: [Int: [String: Any]] = [:]
        let expectations: [Int: XCTestExpectation]

        init(expectations: [Int: XCTestExpectation]) {
            self.expectations = expectations
        }

        func consume(_ data: Data) {
            lock.lock()
            defer { lock.unlock() }
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[..<newline]
                buffer.removeSubrange(...newline)
                guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      let id = (object["id"] as? NSNumber)?.intValue,
                      byId[id] == nil else { continue }
                byId[id] = object
                expectations[id]?.fulfill()
            }
        }

        func reply(_ id: Int) -> [String: Any]? {
            lock.lock()
            defer { lock.unlock() }
            return byId[id]
        }
    }

    private func withServer(
        dataRoot: URL, domain: String? = nil, replies: Replies,
        body: (FileHandle) throws -> Void
    ) throws {
        let executable = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/debug/transcripted-mcp")
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        process.standardInput = input
        process.standardOutput = output
        process.standardError = Pipe()
        var environment = ProcessInfo.processInfo.environment
        environment["TRANSCRIPTED_DATA_DIR"] = dataRoot.path
        environment["TRANSCRIPTED_SUPPORT_ROOT"] = dataRoot.path
        environment["TRANSCRIPTED_APP_DEFAULTS_DOMAIN"] = domain
        environment["TRANSCRIPTED_INDEX_DIR"] = dataRoot.appendingPathComponent("index").path
        environment["TRANSCRIPTED_DISABLE_FILE_LOGGER"] = "1"
        environment["TRANSCRIPTED_MCP_DISABLE_ANALYTICS"] = "1"
        process.environment = environment

        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { replies.consume(data) }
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

        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"synthetic-test-client","version":"1.0"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        ]
        try input.fileHandleForWriting.write(contentsOf: Data((requests.joined(separator: "\n") + "\n").utf8))
        try body(input.fileHandleForWriting)
    }

    func testRunningServerStopsServingLiveWordsWhenConsentIsRevoked() throws {
        let root = makeTempDir()
        defer { removeTempDir(root) }
        let session = UUID(), consent = UUID()
        // Live access works even with saved meetings excluded from MCP.
        try #"{"meetings":false}"#.write(
            to: root.appendingPathComponent("mcp-search-config.json"), atomically: true, encoding: .utf8
        )
        let writer = LiveTranscriptWriter(supportRoot: root)
        defer { withExtendedLifetime(writer) {} }
        try writer.begin(sessionID: session, consent: consent)
        try writer.append(sessionID: session, text: "You: Synthetic turn.\n", tentative: "")
        let domain = "test.live.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: LiveTranscriptAccess.captionsKey)
        defaults.set(consent.uuidString, forKey: LiveTranscriptAccess.sharingKey)
        XCTAssertTrue(defaults.synchronize())

        let replies = Replies(expectations: [
            2: expectation(description: "live words"),
            3: expectation(description: "sharing off"),
        ])
        try withServer(dataRoot: root, domain: domain, replies: replies) { input in
            func live(_ id: Int) throws -> String {
                let request = #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"live_transcript","arguments":{}}}"#
                try input.write(contentsOf: Data((request + "\n").utf8))
                let reply = try XCTUnwrap(replies.expectations[id])
                XCTAssertEqual(XCTWaiter.wait(for: [reply], timeout: 10), .completed)
                let result = try XCTUnwrap(replies.reply(id)?["result"] as? [String: Any])
                let content = try XCTUnwrap(result["content"] as? [[String: Any]])
                return try XCTUnwrap(content.first?["text"] as? String)
            }
            let page = try JSONDecoder().decode(LiveTranscriptPage.self, from: Data(live(2).utf8))
            XCTAssertTrue(page.text.contains("Synthetic turn"))
            defaults.removeObject(forKey: LiveTranscriptAccess.sharingKey)
            XCTAssertTrue(defaults.synchronize())
            XCTAssertEqual(try live(3), LiveTranscriptError.disabled.localizedDescription)
        }
    }

    func testInitializeCarriesInstructionsAndToolsCarryTitles() throws {
        let dataRoot = makeTempDir()
        defer { removeTempDir(dataRoot) }
        let replies = Replies(expectations: [
            1: expectation(description: "initialize"),
            2: expectation(description: "tools/list"),
        ])
        try withServer(dataRoot: dataRoot, replies: replies) { input in
            let list = #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#
            try input.write(contentsOf: Data((list + "\n").utf8))
            XCTAssertEqual(XCTWaiter.wait(for: Array(replies.expectations.values), timeout: 10), .completed)
        }

        let initialize = try XCTUnwrap(replies.reply(1)?["result"] as? [String: Any])
        XCTAssertEqual(initialize["instructions"] as? String, ServerInstructions.text)
        let serverInfo = try XCTUnwrap(initialize["serverInfo"] as? [String: Any])
        XCTAssertEqual(serverInfo["title"] as? String, "Transcripted")

        let list = try XCTUnwrap(replies.reply(2)?["result"] as? [String: Any])
        let tools = try XCTUnwrap(list["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, 12)
        for tool in tools {
            let name = tool["name"] as? String ?? "?"
            XCTAssertNotNil(tool["title"] as? String, name)
            let annotations = try XCTUnwrap(tool["annotations"] as? [String: Any], name)
            XCTAssertEqual(annotations["readOnlyHint"] as? Bool, name != "add_dictionary_words", name)
            XCTAssertEqual(annotations["destructiveHint"] as? Bool, false, name)
            XCTAssertEqual(annotations["idempotentHint"] as? Bool, true, name)
            XCTAssertEqual(annotations["openWorldHint"] as? Bool, false, name)
        }
    }
}
