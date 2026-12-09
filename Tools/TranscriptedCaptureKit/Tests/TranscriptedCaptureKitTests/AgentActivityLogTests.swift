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
            summary: "note \(n)",
            resultCount: n,
            kinds: ["meeting": n]
        )
    }

    // MARK: - Round trip and parsing

    func testAppendThenReadRoundTripsNewestFirst() throws {
        for n in 1...3 { try AgentActivityLog.append(entry(n), to: fileURL) }
        let read = AgentActivityLog.read(from: fileURL)
        XCTAssertEqual(read.map(\.summary), ["note 3", "note 2", "note 1"])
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
        XCTAssertEqual(object["v"] as? Int, AgentActivityEntry.currentVersion)
        XCTAssertEqual(object["tool"] as? String, "search")
        XCTAssertEqual(object["client"] as? String, "claude-code")
        XCTAssertEqual(object["count"] as? Int, 1)
        XCTAssertNotNil(object["at"] as? String)
    }

    func testReaderSkipsBrokenOversizeAndNewerLinesButKeepsTheRest() throws {
        let good = String(decoding: try AgentActivityLog.encodeLine(entry(1)), as: UTF8.self)
        let newer = #"{"v":99,"at":"2027-01-01T00:00:00Z","tool":"search"}"#
        // Format 1 kept search words and titles; those lines are not shown.
        let older = #"{"v":1,"at":"2027-01-01T00:00:00Z","tool":"search","summary":"secret words"}"#
        let oversize = #"{"v":2,"at":"2027-01-01T00:00:00Z","tool":"search","summary":""#
            + String(repeating: "x", count: AgentActivityLog.maxLineBytes) + #""}"#
        let lines = ["not json", good, "", newer, older, oversize, #"{"v":2,"tool":"search"}"#, good]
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
            kinds: ["meeting": 2, "secret title": 5, "writing": 0]
        )
        XCTAssertEqual(made.client, "Claude Code")
        XCTAssertEqual(made.summary, "line one line two end")
        XCTAssertEqual(made.kinds, ["meeting": 2], "only known kinds with a count are kept")
        let summary = AgentActivityEntry(at: Date(), tool: "search", summary: long).summary ?? ""
        XCTAssertLessThanOrEqual(summary.count, AgentActivityEntry.maxSummaryLength)
        XCTAssertTrue(summary.hasSuffix("…"))
        XCTAssertNil(AgentActivityEntry(at: Date(), client: "  \n ", tool: "search").client)
    }

    /// One character with thousands of combining marks counts as one
    /// character but is many kilobytes. Caps are in bytes too.
    func testCapsAreInBytesSoOneHeavyCharacterCantGrowALine() throws {
        let heavy = "e" + String(repeating: "\u{0301}", count: 50_000)
        XCTAssertEqual(heavy.count, 1)
        let made = AgentActivityEntry(at: Date(), client: heavy + heavy, tool: heavy, summary: heavy)
        for field in [made.client, made.tool, made.summary] {
            let text = try XCTUnwrap(field)
            XCTAssertLessThanOrEqual(text.utf8.count, AgentActivityEntry.maxClientLength * 4)
        }
        XCTAssertLessThanOrEqual(try AgentActivityLog.encodeLine(made).count, AgentActivityLog.maxLineBytes)
    }

    func testOneHugeEntryNeverWipesTheHistory() throws {
        for n in 1...50 { try AgentActivityLog.append(entry(n), to: fileURL) }
        let heavy = String(repeating: "\u{0301}", count: 200_000)
        try? AgentActivityLog.append(
            AgentActivityEntry(at: Date(timeIntervalSince1970: 1_900_000_000), client: heavy, tool: heavy, summary: heavy),
            to: fileURL
        )
        let read = AgentActivityLog.read(from: fileURL)
        XCTAssertGreaterThanOrEqual(read.count, 50, "the older lines are still there")
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int)
        XCTAssertLessThanOrEqual(size, AgentActivityLog.maxFileBytes)
    }

    func testAnUnreadableLogIsLeftAloneNotWiped() throws {
        for n in 1...5 { try AgentActivityLog.append(entry(n), to: fileURL) }
        XCTAssertEqual(chmod(fileURL.path, 0o000), 0)
        defer { chmod(fileURL.path, 0o600) }
        guard open(fileURL.path, O_RDONLY) < 0 else {
            throw XCTSkip("running as a user who can read any file")
        }
        XCTAssertThrowsError(try AgentActivityLog.append(entry(6), to: fileURL)) {
            XCTAssertEqual($0 as? AgentActivityLogError, .io(EACCES))
        }
        chmod(fileURL.path, 0o600)
        XCTAssertEqual(AgentActivityLog.read(from: fileURL).count, 5)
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
        XCTAssertEqual(read.first?.summary, "note \(AgentActivityLog.maxEntries + 25)")
        XCTAssertEqual(read.last?.summary, "note 26", "the 25 oldest were dropped")
    }

    func testAByteCapAlsoDropsTheOldestWhenEntriesAreLarge() throws {
        let big = AgentActivityEntry(
            at: Date(),
            client: String(repeating: "\u{4E2D}", count: 200),
            tool: String(repeating: "\u{4E2D}", count: 200),
            summary: String(repeating: "\u{4E2D}", count: 200),
            kinds: ["meeting": 1, "dictation": 2, "writing": 3]
        )
        let cap = 8 * 1024
        for _ in 0..<40 {
            try AgentActivityLog.append(big, to: fileURL, maxFileBytes: cap)
        }
        let size = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int
        )
        XCTAssertLessThanOrEqual(size, cap)
        XCTAssertLessThan(AgentActivityLog.read(from: fileURL).count, 40, "the oldest were dropped to fit")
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
        XCTAssertEqual(AgentActivityLog.read(from: fileURL).map(\.summary), ["note 9"])
    }

    func testRemovingEntriesKeepsTheRest() throws {
        try AgentActivityLog.append(AgentActivityEntry(at: Date(), tool: "read_writing", resultCount: 1, kinds: ["writing": 1]), to: fileURL)
        try AgentActivityLog.append(AgentActivityEntry(at: Date(), tool: "search", resultCount: 2, kinds: ["meeting": 1, "writing": 1]), to: fileURL)
        try AgentActivityLog.append(AgentActivityEntry(at: Date(), tool: "read_meeting", resultCount: 1, kinds: ["meeting": 1]), to: fileURL)
        try AgentActivityLog.append(AgentActivityEntry(at: Date(), tool: "read_writing", blocked: true), to: fileURL)
        try AgentActivityLog.removeEntries(at: fileURL) { $0.touches(kind: "writing") }
        XCTAssertEqual(AgentActivityLog.read(from: fileURL).map(\.tool), ["read_writing", "read_meeting"])
        XCTAssertTrue(AgentActivityLog.read(from: fileURL)[0].blocked, "a blocked call read nothing, so it stays")
        try AgentActivityLog.removeEntries(at: AgentActivityLog.fileURL(supportRoot: root.appendingPathComponent("nope"))) { _ in true }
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

    func testClearRefusesASymlinkedLog() throws {
        let target = root.appendingPathComponent("elsewhere.txt")
        try "keep me".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: target)
        XCTAssertThrowsError(try AgentActivityLog.clear(at: fileURL)) {
            XCTAssertEqual($0 as? AgentActivityLogError, .unsafePath)
        }
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: fileURL.path), "the link is still there")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "keep me")
    }

    func testTempFilesLeftByAKilledWriterAreCleanedUp() throws {
        let orphan = root.appendingPathComponent(".agent-activity.ORPHAN.tmp")
        try Data("half".utf8).write(to: orphan)
        try AgentActivityLog.append(entry(1), to: fileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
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
