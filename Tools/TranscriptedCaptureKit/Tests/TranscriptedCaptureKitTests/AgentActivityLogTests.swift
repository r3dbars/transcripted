import Foundation
import XCTest
@testable import TranscriptedCaptureKit

final class AgentActivityLogTests: XCTestCase {
    private var root: URL!
    private var fileURL: URL { AgentActivityLog.fileURL(supportRoot: root) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-activity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func entry(_ n: Int, tool: String = "search", client: String? = "claude-code") -> AgentActivityEntry {
        AgentActivityEntry(
            at: Date(timeIntervalSince1970: 1_800_000_000 + TimeInterval(n)),
            client: client,
            tool: tool,
            summary: "query \(n)",
            resultCount: n,
            captures: [.init(kind: "meeting", name: "Meeting \(n)")]
        )
    }

    // MARK: - Round trip and parsing

    func testAppendThenReadRoundTripsNewestFirst() throws {
        for n in 1...3 { try AgentActivityLog.append(entry(n), to: fileURL) }
        let read = AgentActivityLog.read(from: fileURL)
        XCTAssertEqual(read.map(\.summary), ["query 3", "query 2", "query 1"])
        XCTAssertEqual(read.first, entry(3))
        XCTAssertEqual(AgentActivityLog.read(from: fileURL, limit: 2).count, 2)
    }

    func testLinesAreJSONWithShortKeysOneEntryPerLine() throws {
        try AgentActivityLog.append(entry(1), to: fileURL)
        try AgentActivityLog.append(entry(2), to: fileURL)
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        )
        XCTAssertEqual(object["v"] as? Int, 1)
        XCTAssertEqual(object["tool"] as? String, "search")
        XCTAssertEqual(object["client"] as? String, "claude-code")
        XCTAssertEqual(object["count"] as? Int, 1)
        XCTAssertNotNil(object["at"] as? String)
    }

    func testReaderSkipsBrokenOversizeAndNewerLinesButKeepsTheRest() throws {
        let good = String(decoding: try AgentActivityLog.encodeLine(entry(1)), as: UTF8.self)
        let newer = #"{"v":99,"at":"2027-01-01T00:00:00Z","tool":"search"}"#
        let oversize = #"{"v":1,"at":"2027-01-01T00:00:00Z","tool":"search","summary":""#
            + String(repeating: "x", count: AgentActivityLog.maxLineBytes) + #""}"#
        let lines = ["not json", good, "", newer, oversize, #"{"v":1,"tool":"search"}"#, good]
        try lines.joined(separator: "\n").write(to: fileURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(AgentActivityLog.read(from: fileURL).count, 2)
    }

    func testEntryCleansAndCapsEveryTextField() {
        let long = String(repeating: "word ", count: 100)
        let made = AgentActivityEntry(
            at: Date(),
            client: "  Claude\nCode  ",
            tool: "search",
            summary: "line one\nline two\t\tend",
            captures: (0..<30).map { .init(kind: "meeting", name: "\($0) " + long) }
        )
        XCTAssertEqual(made.client, "Claude Code")
        XCTAssertEqual(made.summary, "line one line two end")
        XCTAssertEqual(made.captures.count, AgentActivityEntry.maxCaptures)
        XCTAssertLessThanOrEqual(made.captures[0].name.count, AgentActivityEntry.maxNameLength)
        XCTAssertTrue(made.captures[0].name.hasSuffix("…"))
        let summary = AgentActivityEntry(at: Date(), tool: "search", summary: long).summary ?? ""
        XCTAssertLessThanOrEqual(summary.count, AgentActivityEntry.maxSummaryLength)
        XCTAssertNil(AgentActivityEntry(at: Date(), client: "  \n ", tool: "search").client)
    }

    func testMissingFileReadsAsEmpty() {
        XCTAssertEqual(AgentActivityLog.read(from: fileURL), [])
    }

    // MARK: - Bounding

    func testLogKeepsOnlyTheNewestTwoHundredEntries() throws {
        for n in 1...(AgentActivityLog.maxEntries + 25) {
            try AgentActivityLog.append(entry(n), to: fileURL)
        }
        let read = AgentActivityLog.read(from: fileURL)
        XCTAssertEqual(read.count, AgentActivityLog.maxEntries)
        XCTAssertEqual(read.first?.summary, "query \(AgentActivityLog.maxEntries + 25)")
        XCTAssertEqual(read.last?.summary, "query 26", "the 25 oldest were dropped")
    }

    func testAByteCapAlsoDropsTheOldestWhenEntriesAreLarge() throws {
        let big = AgentActivityEntry(
            at: Date(),
            tool: "search",
            captures: (0..<AgentActivityEntry.maxCaptures).map {
                .init(kind: "meeting", name: String(repeating: "n", count: 200) + "\($0)")
            }
        )
        for _ in 0..<(AgentActivityLog.maxEntries) {
            try AgentActivityLog.append(big, to: fileURL, maxEntries: AgentActivityLog.maxEntries)
        }
        let size = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int
        )
        XCTAssertLessThanOrEqual(size, AgentActivityLog.maxFileBytes)
        XCTAssertGreaterThan(AgentActivityLog.read(from: fileURL).count, 0)
    }

    func testReaderIgnoresAnOversizeFile() throws {
        let junk = Data(repeating: UInt8(ascii: "a"), count: AgentActivityLog.maxReadBytes + 1)
        try junk.write(to: fileURL)
        XCTAssertEqual(AgentActivityLog.read(from: fileURL), [])
    }

    // MARK: - Clearing

    func testClearDeletesTheFileAndIsSafeToRepeat() throws {
        try AgentActivityLog.append(entry(1), to: fileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        try AgentActivityLog.clear(at: fileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertEqual(AgentActivityLog.read(from: fileURL), [])
        try AgentActivityLog.clear(at: fileURL)
        let missingFolder = root.appendingPathComponent("nope", isDirectory: true)
        try AgentActivityLog.clear(at: AgentActivityLog.fileURL(supportRoot: missingFolder))
    }

    func testAppendAfterClearStartsAFreshLog() throws {
        for n in 1...5 { try AgentActivityLog.append(entry(n), to: fileURL) }
        try AgentActivityLog.clear(at: fileURL)
        try AgentActivityLog.append(entry(9), to: fileURL)
        XCTAssertEqual(AgentActivityLog.read(from: fileURL).map(\.summary), ["query 9"])
    }

    // MARK: - Safety

    func testFileAndTempFilesAreOwnerOnlyAndNoTempFilesRemain() throws {
        try AgentActivityLog.append(entry(1), to: fileURL)
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [])
    }

    func testASymlinkedLogIsNeverFollowedOrReplaced() throws {
        let target = root.appendingPathComponent("elsewhere.txt")
        try "keep me".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: target)
        XCTAssertThrowsError(try AgentActivityLog.append(entry(1), to: fileURL)) {
            XCTAssertEqual($0 as? AgentActivityLogError, .unsafePath)
        }
        XCTAssertEqual(AgentActivityLog.read(from: fileURL), [])
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "keep me")
    }

    func testTwoWritersNeverLoseEachOthersLines() throws {
        let url = fileURL
        let group = DispatchGroup()
        for writer in 0..<4 {
            DispatchQueue.global().async(group: group) {
                for n in 0..<10 {
                    try? AgentActivityLog.append(
                        AgentActivityEntry(at: Date(), client: "w\(writer)", tool: "search", summary: "\(n)"),
                        to: url,
                        lockTimeout: 5
                    )
                }
            }
        }
        group.wait()
        XCTAssertEqual(AgentActivityLog.read(from: url).count, 40)
    }

    func testAHeldLockMakesAppendGiveUpInsteadOfWaiting() throws {
        let lockPath = root.appendingPathComponent(AgentActivityLog.lockFileName).path
        let fd = open(lockPath, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        defer { flock(fd, LOCK_UN); close(fd) }
        XCTAssertThrowsError(try AgentActivityLog.append(entry(1), to: fileURL, lockTimeout: 0.05)) {
            XCTAssertEqual($0 as? AgentActivityLogError, .busy)
        }
    }
}
