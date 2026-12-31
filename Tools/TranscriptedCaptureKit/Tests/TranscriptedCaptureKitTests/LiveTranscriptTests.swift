import Darwin
import XCTest
@testable import TranscriptedCaptureKit

final class LiveTranscriptTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID())")
    private let grant = UUID()
    private let a = UUID()
    private let b = UUID()
    private var folder: URL { root.appendingPathComponent("LiveMeetings.noindex") }
    private var meetings: URL { root.appendingPathComponent("captures/meetings") }
    private var writer: LiveTranscriptWriter!
    private var reader: LiveTranscriptReader!

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
        writer = LiveTranscriptWriter(supportRoot: root)
        reader = LiveTranscriptReader(supportRoot: root) { [grant] in grant }
    }

    override func tearDownWithError() throws {
        writer = nil
        if root.deletingLastPathComponent().standardizedFileURL.path == FileManager.default.temporaryDirectory.standardizedFileURL.path {
            try FileManager.default.removeItem(at: root)
        }
    }

    private func file(_ id: UUID, _ suffix: String) -> URL {
        folder.appendingPathComponent(id.uuidString + suffix)
    }

    func testPrivateAppendOnlyTurnsAndReplaceableDrafts() throws {
        try writer.begin(sessionID: a, consent: grant)
        try writer.append(sessionID: a, text: "You: First.\n", tentative: "Others: Draft")
        let first = try reader.read(meetingsFolder: meetings)
        XCTAssertEqual(first.tentative, "Others: Draft")
        XCTAssertEqual(first.status, "recording")
        let log = file(a, ".txt")
        let original = try FileHandle(forReadingFrom: log)
        defer { try? original.close() }
        XCTAssertEqual(try original.readToEnd(), Data(first.text.utf8))
        try writer.append(sessionID: a, text: "", tentative: "Others: Revision")
        let revised = try reader.read(meetingsFolder: meetings, cursor: first.cursor)
        XCTAssertEqual(revised.cursor, first.cursor)
        XCTAssertEqual(revised.text, "")
        XCTAssertEqual(revised.tentative, "Others: Revision")
        try writer.append(sessionID: a, text: "Others: Committed.\n", tentative: "")
        let next = try reader.read(meetingsFolder: meetings, cursor: first.cursor)
        XCTAssertEqual(next.text, "Others: Committed.\n")
        XCTAssertTrue(next.tentative.isEmpty)
        // The original open descriptor still follows appends, with the same prefix.
        XCTAssertEqual(try original.readToEnd(), Data(next.text.utf8))
        XCTAssertEqual(try Data(contentsOf: log), Data((first.text + next.text).utf8))
        let manager = FileManager.default
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: meetings.path).isEmpty)
        for url in [folder] + (try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, url == folder ? 0o700 : 0o600)
            XCTAssertEqual(attributes[.ownerAccountID] as? Int, Int(geteuid()))
            if url != folder { XCTAssertFalse(CaptureMarkdown.looksLikeCaptureMarkdown(url)) }
        }
    }

    func testBoundedPagesAdvanceAcrossUnicodeAndNeverChangeSessions() throws {
        try writer.begin(sessionID: a, consent: grant)
        let text = String(repeating: "Others: 👋 Salut!\n", count: 4_000)
        try writer.append(sessionID: a, text: text, tentative: "You: End")
        var page = try reader.read(meetingsFolder: meetings)
        XCTAssertTrue(page.hasMore)
        XCTAssertTrue(page.tentative.isEmpty)
        try writer.finish(sessionID: a)
        try writer.begin(sessionID: b, consent: grant)
        var collected = page.text
        for _ in 0..<10 where page.hasMore {
            let next = try reader.read(meetingsFolder: meetings, cursor: page.cursor)
            XCTAssertLessThanOrEqual(next.text.utf8.count, LiveTranscriptReader.pageBytes)
            XCTAssertEqual(next.sessionID, a.uuidString)
            XCTAssertNotEqual(next.cursor, page.cursor)
            collected += next.text
            page = next
        }
        XCTAssertEqual(collected, text)
        XCTAssertEqual(page.tentative, "You: End")
        XCTAssertFalse(page.hasMore)
        XCTAssertThrowsError(try reader.read(meetingsFolder: meetings, sessionID: b.uuidString, cursor: page.cursor))
        for bad in ["", "1", "../", "\(a):-1", "\(a):1", "\(a):999999999999999999999999"] {
            XCTAssertThrowsError(try reader.read(meetingsFolder: meetings, cursor: bad))
        }
        XCTAssertThrowsError(try reader.read(meetingsFolder: meetings, sessionID: "../"))
        let oversized = String(repeating: "界", count: 10_000)
        try writer.append(sessionID: b, text: oversized, tentative: "")
        let head = try reader.read(meetingsFolder: meetings)
        XCTAssertTrue(head.hasMore)
        let tail = try reader.read(meetingsFolder: meetings, cursor: head.cursor)
        XCTAssertEqual((head.text + tail.text).filter { $0 != "\n" }, oversized)
    }

    func testStoppedSessionHandsOffOnlyToItsOwnVerifiedSaveWhileAnotherRecords() throws {
        try writer.begin(sessionID: a, consent: grant)
        try writer.append(sessionID: a, text: "You: A\n", tentative: "Others: Last")
        let cursor = try reader.read(meetingsFolder: meetings).cursor
        try writer.finish(sessionID: a)
        try writer.begin(sessionID: b, consent: grant)
        try writer.append(sessionID: b, text: "You: B\n", tentative: "")
        let stopped = try reader.read(meetingsFolder: meetings, sessionID: a.uuidString)
        XCTAssertEqual(stopped.status, "transcribing")
        XCTAssertEqual(stopped.text, "You: A\n")
        let saved = meetings.appendingPathComponent("Actual.md")
        let captureID = UUID()
        func save(_ url: URL, id: UUID) throws {
            try "---\ncapture_type: meeting\ncapture_id: \"\(id)\"\n---\nSaved".write(to: url, atomically: true, encoding: .utf8)
        }
        try save(saved, id: captureID)
        try save(meetings.appendingPathComponent("Unrelated.md"), id: UUID())
        try writer.complete(sessionID: a, filename: saved.lastPathComponent, captureID: captureID)
        let config = root.appendingPathComponent("mcp-search-config.json")
        try #"{"meetings":false}"#.write(to: config, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try reader.read(meetingsFolder: meetings, cursor: cursor)) {
            XCTAssertEqual($0 as? LiveTranscriptError, .meetingsDisabled)
        }
        XCTAssertEqual(try reader.read(meetingsFolder: meetings).text, "You: B\n")
        try #"{"meetings":true}"#.write(to: config, atomically: true, encoding: .utf8)
        let final = try reader.read(meetingsFolder: meetings, cursor: cursor)
        XCTAssertEqual(final.status, "final")
        XCTAssertEqual(final.finalFilename, "Actual.md")
        XCTAssertTrue(final.text.isEmpty && final.tentative.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(a, ".txt").path))
        XCTAssertEqual(try reader.read(meetingsFolder: meetings).text, "You: B\n")
        try save(saved, id: UUID())
        XCTAssertThrowsError(try reader.read(meetingsFolder: meetings, cursor: cursor)) {
            XCTAssertEqual($0 as? LiveTranscriptError, .finalUnavailable)
        }
        writer.discard(sessionID: b)
        XCTAssertThrowsError(try reader.read(meetingsFolder: meetings))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(b, ".txt").path))
    }

    func testOnlyLiveOwnersSurviveSweepAndSleepDoesNotExpireAQuietSession() throws {
        try writer.begin(sessionID: a, consent: grant)
        try writer.append(sessionID: a, text: "You: Quiet\n", tentative: "")
        let directory = try LiveTranscriptDirectory(root, create: false)
        var snapshot = try directory.load(LiveTranscriptSnapshot.self, a.uuidString + ".json")
        snapshot.updatedAt = Date(timeIntervalSince1970: 1)
        try directory.replace(snapshot, name: a.uuidString + ".json", stem: a.uuidString)
        let relaunched = LiveTranscriptWriter(supportRoot: root)
        relaunched.sweepAbandoned()
        XCTAssertEqual(try reader.read(meetingsFolder: meetings).text, "You: Quiet\n")
        writer = nil // Simulate process death without orderly cleanup.
        XCTAssertThrowsError(try reader.read(meetingsFolder: meetings))
        let sweeping = try directory.file(a.uuidString + ".lease")
        defer { try? sweeping.close() }
        XCTAssertEqual(flock(sweeping.fileDescriptor, LOCK_SH | LOCK_NB), 0)
        XCTAssertThrowsError(try reader.read(meetingsFolder: meetings))
        relaunched.sweepAbandoned()
        for suffix in [".txt", ".lease", ".json"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file(a, suffix).path))
        }
    }

    func testSourceAndConsentAreCheckedOnEveryReadAndRegrantDoesNotResurrectSpeech() throws {
        try writer.begin(sessionID: a, consent: grant)
        try writer.append(sessionID: a, text: "You: Private\n", tentative: "")
        let denied = LiveTranscriptReader(supportRoot: root) { nil }
        let changed = LiveTranscriptReader(supportRoot: root) { UUID() }
        XCTAssertThrowsError(try denied.read(meetingsFolder: meetings))
        XCTAssertThrowsError(try changed.read(meetingsFolder: meetings))
        let config = root.appendingPathComponent("mcp-search-config.json")
        for source in ["{}", #"{"meetings":false}"#, "invalid"] {
            try source.write(to: config, atomically: true, encoding: .utf8)
            if source != "invalid" {
                XCTAssertEqual(try reader.read(meetingsFolder: meetings).text, "You: Private\n")
            } else {
                XCTAssertThrowsError(try reader.read(meetingsFolder: meetings)) {
                    XCTAssertEqual($0 as? LiveTranscriptError, .meetingsDisabled)
                }
            }
        }
        writer.revoke()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(a, ".txt").path))
        XCTAssertNil(LiveTranscriptReader.resolve(environment: ["TRANSCRIPTED_DATA_DIR": root.path]))
    }

    func testSymlinksAreNeitherReadNorWrittenThrough() throws {
        let fm = FileManager.default
        let alias = root.appendingPathComponent("redirect")
        try fm.createSymbolicLink(at: alias, withDestinationURL: meetings)
        let redirected = LiveTranscriptWriter(supportRoot: alias)
        XCTAssertThrowsError(try redirected.begin(sessionID: a, consent: grant))
        try fm.createSymbolicLink(at: folder, withDestinationURL: meetings)
        XCTAssertThrowsError(try writer.begin(sessionID: a, consent: grant))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: meetings.path).isEmpty)
        try fm.removeItem(at: folder)
        try writer.begin(sessionID: a, consent: grant)
        try writer.append(sessionID: a, text: "You: Hello\n", tentative: "")
        let outside = meetings.appendingPathComponent("untouched")
        try Data("safe".utf8).write(to: outside)
        try fm.removeItem(at: file(a, ".txt"))
        try fm.createSymbolicLink(at: file(a, ".txt"), withDestinationURL: outside)
        XCTAssertThrowsError(try reader.read(meetingsFolder: meetings))
        XCTAssertThrowsError(try writer.append(sessionID: a, text: "No", tentative: ""))
        XCTAssertEqual(try Data(contentsOf: outside), Data("safe".utf8))
    }
}
