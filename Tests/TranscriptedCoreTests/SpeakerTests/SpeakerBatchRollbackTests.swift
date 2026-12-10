import Foundation
import SQLite3
import XCTest
@testable import TranscriptedCore

/// Promise: a mutation batch lands whole or not at all. If a statement in the
/// middle makes SQLite roll the batch back, the batch reports failure and none
/// of its later writes reach disk on their own. And a speaker write that fails
/// hands back what is stored, never a profile that was not saved.
final class SpeakerBatchRollbackTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeakerBatchRollbackTests-\(UUID().uuidString)", isDirectory: true)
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

    private func exec(_ database: SpeakerDatabase, _ sql: String) {
        database.queue.sync { _ = sqlite3_exec(database.db, sql, nil, nil, nil) }
    }

    private func isAutocommit(_ database: SpeakerDatabase) -> Bool {
        database.queue.sync { database.db.map { sqlite3_get_autocommit($0) != 0 } ?? false }
    }

    /// Read through a fresh connection, so only committed rows count.
    private func storedOnDisk(_ id: UUID) -> SpeakerProfile? {
        SpeakerDatabase(path: path).getSpeaker(id: id)
    }

    private func profileWithTwoDisputes(_ database: SpeakerDatabase) -> SpeakerProfile {
        let created = database.addOrUpdateSpeaker(embedding: vector(0.1))
        database.incrementDisputeCount(id: created.id)
        database.incrementDisputeCount(id: created.id)
        return created
    }

    func testACleanBatchCommitsEveryWrite() throws {
        let database = SpeakerDatabase(path: path)
        let created = profileWithTwoDisputes(database)

        try database.performMutationBatch {
            _ = database.addOrUpdateSpeaker(embedding: self.vector(-0.5), existingId: created.id)
            database.resetDisputeCount(id: created.id)
        }

        XCTAssertEqual(storedOnDisk(created.id)?.callCount, 2)
        XCTAssertEqual(storedOnDisk(created.id)?.disputeCount, 0)
    }

    func testABatchRolledBackMidwayCommitsNothing() {
        let database = SpeakerDatabase(path: path)
        let created = profileWithTwoDisputes(database)
        XCTAssertEqual(storedOnDisk(created.id)?.disputeCount, 2)

        // The provenance insert inside the speaker write rolls the batch's
        // transaction back, as disk-full or an I/O error on it would.
        exec(database, """
        CREATE TRIGGER fail_provenance BEFORE INSERT ON speaker_provenance
        BEGIN SELECT RAISE(ROLLBACK, 'forced'); END;
        """)
        XCTAssertThrowsError(try database.performMutationBatch {
            _ = database.addOrUpdateSpeaker(embedding: self.vector(-0.5), existingId: created.id)
            database.resetDisputeCount(id: created.id)
            database.setDisplayName(id: created.id, name: "Avery Example")
        })
        exec(database, "DROP TRIGGER fail_provenance")

        XCTAssertTrue(isAutocommit(database))
        let stored = storedOnDisk(created.id)
        XCTAssertEqual(stored?.callCount, 1)
        XCTAssertEqual(stored?.disputeCount, 2)
        XCTAssertNil(stored?.displayName)

        // The database keeps working after the failed batch.
        database.resetDisputeCount(id: created.id)
        XCTAssertEqual(storedOnDisk(created.id)?.disputeCount, 0)
    }

    func testAMergeAfterTheBatchRolledBackDoesNotCommitOnItsOwn() {
        let database = SpeakerDatabase(path: path)
        let kept = database.addOrUpdateSpeaker(embedding: vector(0.1))
        let absorbed = database.addOrUpdateSpeaker(embedding: vector(0.3))
        let failing = database.addOrUpdateSpeaker(embedding: vector(0.7))

        // Updating `failing` rolls the batch back. The merge that follows then
        // finds the connection in autocommit and opens its own transaction,
        // which must not commit while the batch it belongs to has failed.
        exec(database, """
        CREATE TRIGGER fail_one BEFORE UPDATE ON speakers
        WHEN OLD.id = '\(failing.id.uuidString)'
        BEGIN SELECT RAISE(ROLLBACK, 'forced'); END;
        """)
        var mergeError: Error?
        XCTAssertThrowsError(try database.performMutationBatch {
            database.incrementDisputeCount(id: failing.id)
            do {
                try database.mergeProfiles(sourceId: absorbed.id, into: kept.id)
            } catch {
                mergeError = error
            }
            database.setDisplayName(id: kept.id, name: "Avery Example")
        })
        exec(database, "DROP TRIGGER fail_one")

        XCTAssertNotNil(mergeError)
        XCTAssertTrue(isAutocommit(database))
        XCTAssertNotNil(storedOnDisk(absorbed.id))
        XCTAssertNil(storedOnDisk(kept.id)?.displayName)
        XCTAssertEqual(storedOnDisk(failing.id)?.disputeCount, 0)

        // The commit guard is gone once the batch ends.
        database.setDisplayName(id: kept.id, name: "Avery Example")
        XCTAssertEqual(storedOnDisk(kept.id)?.displayName, "Avery Example")
    }

    func testASpeakerUpdateThatFailsReturnsTheStoredProfile() {
        let database = SpeakerDatabase(path: path)
        let created = database.addOrUpdateSpeaker(embedding: vector(0.1))
        let before = storedOnDisk(created.id)

        // ABORT fails the UPDATE but leaves the surrounding transaction open,
        // so the write group still commits (with nothing in it).
        exec(database, """
        CREATE TRIGGER fail_update BEFORE UPDATE ON speakers
        BEGIN SELECT RAISE(ABORT, 'forced'); END;
        """)
        let returned = database.addOrUpdateSpeaker(embedding: vector(-0.5), existingId: created.id)
        exec(database, "DROP TRIGGER fail_update")

        XCTAssertTrue(isAutocommit(database))
        let after = storedOnDisk(created.id)
        XCTAssertEqual(after?.callCount, before?.callCount)
        XCTAssertEqual(after?.embedding, before?.embedding)
        XCTAssertEqual(returned.id, created.id)
        XCTAssertEqual(returned.callCount, after?.callCount)
        XCTAssertEqual(returned.embedding, after?.embedding)
        XCTAssertEqual(returned.confidence, after?.confidence)
        XCTAssertEqual(returned.exemplars, after?.exemplars)
    }
}
