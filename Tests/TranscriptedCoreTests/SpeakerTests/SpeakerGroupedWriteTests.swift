import Foundation
import SQLite3
import XCTest
@testable import TranscriptedCore

/// Promise: a speaker write commits as one unit and is on disk when the call
/// returns, the same inside a caller's transaction as outside one, and the
/// database leaves no transaction open behind it. Profile lookups on the
/// merge-history tables are indexed.
final class SpeakerGroupedWriteTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeakerGroupedWriteTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root, root.path.hasPrefix(FileManager.default.temporaryDirectory.path) {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private var path: String { root.appendingPathComponent("speakers.sqlite").path }

    private func vector(_ seed: Float) -> [Float] {
        SpeakerVectorMath.l2Normalize((0..<16).map { Float($0) * seed + 1 })
    }

    private func isAutocommit(_ database: SpeakerDatabase) -> Bool {
        database.queue.sync { database.db.map { sqlite3_get_autocommit($0) != 0 } ?? false }
    }

    func testWritesAreDurableAndLeaveNoTransactionOpen() {
        let database = SpeakerDatabase(path: path)
        let created = database.addOrUpdateSpeaker(embedding: vector(0.1))
        _ = database.addOrUpdateSpeaker(embedding: vector(0.2), existingId: created.id)
        _ = database.addOrUpdateSpeaker(embedding: vector(0.3), existingId: created.id, blendAlpha: 0)
        XCTAssertTrue(isAutocommit(database))

        // A second connection sees all three writes without the first closing.
        let reader = SpeakerDatabase(path: path)
        let stored = reader.allSpeakers().first { $0.id == created.id }
        XCTAssertEqual(stored?.callCount, 3)
    }

    func testAWriteInsideACallersTransactionJoinsIt() {
        let database = SpeakerDatabase(path: path)
        var ids: [UUID] = []
        database.queue.sync {
            database.transaction {
                ids.append(database.addOrUpdateSpeaker(embedding: vector(0.4)).id)
                ids.append(database.addOrUpdateSpeaker(embedding: vector(-0.4)).id)
            }
        }
        XCTAssertTrue(isAutocommit(database))
        let stored = Set(SpeakerDatabase(path: path).allSpeakers().map(\.id))
        XCTAssertTrue(Set(ids).isSubset(of: stored))
    }

    /// Points away from both the ramp vectors, so folding it in always adds an exemplar.
    private var alternating: [Float] {
        SpeakerVectorMath.l2Normalize((0..<16).map { $0 % 2 == 0 ? 1 : -1 })
    }

    private func refuseCommits(_ database: SpeakerDatabase, _ refuse: Bool) {
        // A commit hook that refuses turns COMMIT into a failure and rollback,
        // the way disk-full or an I/O error at commit time would.
        database.queue.sync {
            _ = refuse ? sqlite3_commit_hook(database.db, { _ in 1 }, nil) : sqlite3_commit_hook(database.db, nil, nil)
        }
    }

    private func storedOnDisk(_ id: UUID) -> SpeakerProfile? {
        SpeakerDatabase(path: path).getSpeaker(id: id)
    }

    func testAWriteWhoseCommitFailsReturnsTheStoredProfile() {
        let database = SpeakerDatabase(path: path)
        let created = database.addOrUpdateSpeaker(embedding: vector(0.1))
        let stored = database.getSpeaker(id: created.id)

        refuseCommits(database, true)
        // Far enough from the average that a saved write would add an exemplar.
        let returned = database.addOrUpdateSpeaker(embedding: vector(-0.5), existingId: created.id)
        refuseCommits(database, false)

        XCTAssertTrue(isAutocommit(database))
        XCTAssertEqual(returned.id, created.id)
        XCTAssertEqual(returned.callCount, stored?.callCount)
        XCTAssertEqual(returned.embedding, stored?.embedding)
        XCTAssertEqual(returned.exemplars, stored?.exemplars)
        XCTAssertEqual(storedOnDisk(created.id)?.callCount, 1)
        XCTAssertEqual(storedOnDisk(created.id)?.exemplars, [])
    }

    func testANewSpeakerWhoseCommitFailsIsNotStored() {
        let database = SpeakerDatabase(path: path)
        refuseCommits(database, true)
        let returned = database.addOrUpdateSpeaker(embedding: vector(0.3))
        refuseCommits(database, false)

        XCTAssertTrue(isAutocommit(database))
        XCTAssertEqual(returned.callCount, 1)
        XCTAssertNil(storedOnDisk(returned.id))
    }

    func testAStatementThatEndsTheGroupStopsTheRestOfTheWrite() {
        let database = SpeakerDatabase(path: path)
        let created = database.addOrUpdateSpeaker(embedding: vector(0.1))
        _ = database.addOrUpdateSpeaker(embedding: vector(-0.5), existingId: created.id)
        let before = storedOnDisk(created.id)
        XCTAssertEqual(before?.exemplars.count, 1)

        // The provenance insert in the middle of the group rolls the whole
        // transaction back, as disk-full on that statement would.
        database.queue.sync {
            _ = sqlite3_exec(database.db, """
            CREATE TRIGGER fail_provenance BEFORE INSERT ON speaker_provenance
            BEGIN SELECT RAISE(ROLLBACK, 'forced'); END;
            """, nil, nil, nil)
        }
        let returned = database.addOrUpdateSpeaker(embedding: alternating, existingId: created.id)
        database.queue.sync { _ = sqlite3_exec(database.db, "DROP TRIGGER fail_provenance", nil, nil, nil) }

        XCTAssertTrue(isAutocommit(database))
        let after = storedOnDisk(created.id)
        XCTAssertEqual(after?.callCount, before?.callCount)
        XCTAssertEqual(after?.embedding, before?.embedding)
        XCTAssertEqual(after?.exemplars, before?.exemplars)
        XCTAssertEqual(returned.callCount, before?.callCount)
        XCTAssertEqual(returned.exemplars, before?.exemplars)
    }

    func testMergeHistoryProfileLookupsAreIndexed() {
        _ = SpeakerDatabase(path: path).allSpeakers()
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, "SELECT name FROM sqlite_master WHERE type = 'index'", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var names = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            names.insert(String(cString: sqlite3_column_text(statement, 0)))
        }
        for expected in ["idx_speaker_confirmation_moves_target", "idx_reassign_from_profile", "idx_reassign_to_profile"] {
            XCTAssertTrue(names.contains(expected), expected)
        }
    }
}
