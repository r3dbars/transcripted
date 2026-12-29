import Foundation
import XCTest
@testable import transcripted_mcp

private final class ProcessResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var response: [String: Any]?

    func set(_ response: [String: Any]) {
        lock.lock()
        self.response = response
        lock.unlock()
    }

    func get() -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        return response
    }
}

final class ProcessStartupTests: XCTestCase {
    private static let meetingMarkdown = """
    ---
    title: "Roadmap Sync"
    date: 2026-03-26
    time: "16:04:11"
    duration: "30:00"
    sources: [mic, system_audio]
    ---

    # Roadmap Sync

    ## Full Transcript

    [00:00] [System/Speaker 1] Backwards compatibility alias roadmap check
    """

    func testExecutableDispatchesHiddenSearchContextAliasOverStdio() throws {
        let executable = builtExecutable()
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path))

        let dataRoot = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dataRoot) }
        try Self.meetingMarkdown.write(
            to: dataRoot.appendingPathComponent("Call_2026-03-26_16-04-11.md"),
            atomically: true,
            encoding: .utf8
        )

        let process = Process()
        let standardInput = Pipe()
        let standardOutput = Pipe()
        process.executableURL = executable
        process.standardInput = standardInput
        process.standardOutput = standardOutput
        process.standardError = Pipe()

        var environment = ProcessInfo.processInfo.environment
        environment["TRANSCRIPTED_DATA_DIR"] = dataRoot.path
        environment["TRANSCRIPTED_INDEX_DIR"] = dataRoot.appendingPathComponent("index").path
        environment["TRANSCRIPTED_DISABLE_FILE_LOGGER"] = "1"
        environment["TRANSCRIPTED_MCP_DISABLE_ANALYTICS"] = "1"
        process.environment = environment

        let toolsReceived = expectation(description: "tools/list response")
        let callReceived = expectation(description: "search_context call response")
        let toolsBox = ProcessResponseBox()
        let callBox = ProcessResponseBox()
        let outputLock = NSLock()
        var outputBuffer = Data()
        standardOutput.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }

            outputLock.lock()
            outputBuffer.append(data)
            while let newline = outputBuffer.firstIndex(of: 0x0A) {
                let line = outputBuffer[..<newline]
                outputBuffer.removeSubrange(...newline)
                guard let object = try? JSONSerialization.jsonObject(with: Data(line)),
                      let response = object as? [String: Any],
                      let id = (response["id"] as? NSNumber)?.intValue else {
                    continue
                }
                if id == 2 {
                    toolsBox.set(response)
                    toolsReceived.fulfill()
                } else if id == 3 {
                    callBox.set(response)
                    callReceived.fulfill()
                }
            }
            outputLock.unlock()
        }

        try process.run()
        defer {
            standardOutput.fileHandleForReading.readabilityHandler = nil
            try? standardInput.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        let frames = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"synthetic-test-client","version":"1.0"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_context","arguments":{"query":"roadmap"}}}"#,
        ].joined(separator: "\n") + "\n"
        try standardInput.fileHandleForWriting.write(contentsOf: Data(frames.utf8))

        XCTAssertEqual(XCTWaiter.wait(for: [toolsReceived, callReceived], timeout: 5), .completed)

        let toolsResponse = try XCTUnwrap(toolsBox.get())
        let toolsResult = try XCTUnwrap(toolsResponse["result"] as? [String: Any])
        let tools = try XCTUnwrap(toolsResult["tools"] as? [[String: Any]])
        XCTAssertEqual(
            tools.compactMap { $0["name"] as? String },
            [
                "list_meetings", "read_meeting", "live_transcript", "list_dictations", "read_dictation",
                "list_writing", "read_writing", "search", "recent_context",
                "who_is", "add_dictionary_words", "status",
            ]
        )

        let callResponse = try XCTUnwrap(callBox.get())
        let callResult = try XCTUnwrap(callResponse["result"] as? [String: Any])
        XCTAssertNotEqual(callResult["isError"] as? Bool, true)
        let content = try XCTUnwrap(callResult["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        let decoded = try JSONDecoder().decode(ContextSearchResult.self, from: Data(text.utf8))
        XCTAssertEqual(decoded.results.map(\.filename), ["Call_2026-03-26_16-04-11"])
    }

    func testSelfTestFlagExitsCleanlyWithValidJSON() throws {
        let executable = builtExecutable()
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path))

        let dataRoot = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dataRoot) }

        let process = Process()
        let standardOutput = Pipe()
        process.executableURL = executable
        process.arguments = ["--self-test"]
        process.standardOutput = standardOutput
        process.standardError = Pipe()

        var environment = ProcessInfo.processInfo.environment
        environment["TRANSCRIPTED_DATA_DIR"] = dataRoot.path
        environment["TRANSCRIPTED_MEETINGS_DIR"] = dataRoot.appendingPathComponent("meetings").path
        environment["TRANSCRIPTED_DICTATIONS_DIR"] = dataRoot.appendingPathComponent("dictations").path
        environment["TRANSCRIPTED_WRITING_DIR"] = dataRoot.appendingPathComponent("writing").path
        environment["TRANSCRIPTED_INDEX_DIR"] = dataRoot.appendingPathComponent("index").path
        environment["TRANSCRIPTED_DISABLE_FILE_LOGGER"] = "1"
        process.environment = environment

        try process.run()
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 0)
        let output = standardOutput.fileHandleForReading.readDataToEndOfFile()
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: output) as? [String: Any])
        XCTAssertEqual(object["ok"] as? Bool, true)
        XCTAssertEqual(object["meeting_file_count"] as? Int, 0)
        XCTAssertEqual(object["dictation_file_count"] as? Int, 0)
        XCTAssertEqual(object["writing_file_count"] as? Int, 0)
    }

    private func makeScratchDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProcessStartupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func builtExecutable() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/debug/transcripted-mcp")
    }
}
