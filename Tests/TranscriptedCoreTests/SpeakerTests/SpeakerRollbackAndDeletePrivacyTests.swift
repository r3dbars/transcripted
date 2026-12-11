import XCTest
import SQLite3
@testable import TranscriptedCore

/// Deleting a person erases their name and voiceprint from every history table, including
/// people merged into them; undo merge can't bring them back, and other people's undo still works.
@available(macOS 14.0, *)
final class SpeakerRollbackAndDeletePrivacyTests: XCTestCase {

    private var tempDirectory: URL!
    private var database: SpeakerDatabase!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeakerRollbackAndDeletePrivacyTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        database = SpeakerDatabase(path: tempDirectory.appendingPathComponent("speakers.sqlite").path)
    }

    override func tearDownWithError() throws {
        database = nil
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
    }

    private func axisEmbedding(_ axis: Int, dim: Int = 256) -> [Float] {
        var vector = [Float](repeating: 0.0, count: dim)
        vector[axis] = 1.0
        return vector
    }

    private func rowCount(sql: String, bindings: [String] = []) throws -> Int {
        try database.queue.sync {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database.db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw NSError(domain: "SQLiteTest", code: 1)
            }
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (index, value) in bindings.enumerated() {
                sqlite3_bind_text(statement, Int32(index + 1), (value as NSString).utf8String, -1, transient)
            }
            guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
            return Int(sqlite3_column_int(statement, 0))
        }
    }

    func testDeleteSpeakerErasesProvenanceMergeHistoryAndBlocksResurrection() throws {
        let a = database.addOrUpdateSpeaker(embedding: axisEmbedding(30), existingId: nil)
        let b = database.addOrUpdateSpeaker(embedding: axisEmbedding(31), existingId: nil)
        let c = database.addOrUpdateSpeaker(embedding: axisEmbedding(32), existingId: nil)
        let survivor = database.addOrUpdateSpeaker(embedding: axisEmbedding(33), existingId: nil)
        let survivorSource = database.addOrUpdateSpeaker(embedding: axisEmbedding(34), existingId: nil)

        database.setDisplayName(id: a.id, name: "Private Alpha", source: NameSource.userManual)
        database.setDisplayName(id: b.id, name: "Private Beta", source: NameSource.userManual)
        database.setDisplayName(id: c.id, name: "Private Gamma", source: NameSource.userManual)
        database.setDisplayName(id: survivor.id, name: "Kept Person", source: NameSource.userManual)
        database.setDisplayName(id: survivorSource.id, name: "Kept Source", source: NameSource.userManual)

        // Transitive merge chain: a -> b -> c, plus an unrelated merge into survivor.
        try database.recordUserConfirmations([
            SpeakerUserConfirmation(profileId: a.id, transcriptId: UUID(), kind: .named),
            SpeakerUserConfirmation(profileId: survivorSource.id, transcriptId: UUID(), kind: .named),
        ])
        try database.mergeProfiles(sourceId: a.id, into: b.id)
        try database.mergeProfiles(sourceId: b.id, into: c.id)
        let cMergeRecord = try XCTUnwrap(database.undoableMerge(forTargetId: c.id))
        try database.mergeProfiles(sourceId: survivorSource.id, into: survivor.id)

        // Explicitly delete c: c, b, and a must vanish from every history table.
        database.deleteSpeaker(id: c.id)

        for deletedId in [a.id, b.id, c.id] {
            XCTAssertNil(database.getSpeaker(id: deletedId))
            XCTAssertEqual(
                try rowCount(
                    sql: "SELECT COUNT(*) FROM speaker_provenance WHERE profile_id = ? OR source_profile_id = ?;",
                    bindings: [deletedId.uuidString, deletedId.uuidString]
                ),
                0,
                "speaker_provenance must have no rows for deleted profile or its absorbed aliases"
            )
            XCTAssertEqual(
                try rowCount(
                    sql: """
                    SELECT COUNT(*) FROM speaker_merge_events
                    WHERE (target_id = ? OR source_id = ?)
                      AND (source_snapshot != '' OR target_snapshot != '' OR moved_provenance_ids != '[]' OR undone_at IS NULL);
                    """,
                    bindings: [deletedId.uuidString, deletedId.uuidString]
                ),
                0,
                "speaker_merge_events must scrub snapshots (names + embeddings) and mark rows non-undoable"
            )
            XCTAssertEqual(
                try rowCount(
                    sql: "SELECT COUNT(*) FROM speaker_confirmation_moves WHERE source_profile_id = ? OR target_profile_id = ?;",
                    bindings: [deletedId.uuidString, deletedId.uuidString]
                ),
                0
            )
        }
        for privateName in ["Private Alpha", "Private Beta", "Private Gamma"] {
            XCTAssertEqual(
                try rowCount(
                    sql: "SELECT COUNT(*) FROM speaker_merge_events WHERE source_snapshot LIKE ? OR target_snapshot LIKE ?;",
                    bindings: ["%\(privateName)%", "%\(privateName)%"]
                ),
                0,
                "deleted speaker display name must not remain in speaker_merge_events"
            )
        }

        // Unmerge cannot resurrect the deleted target.
        XCTAssertFalse(database.unmerge(mergeId: cMergeRecord.id))
        XCTAssertNil(database.getSpeaker(id: c.id))
        XCTAssertNil(database.getSpeaker(id: b.id))

        // Surviving unrelated merge -> unmerge still works 100%.
        XCTAssertTrue(database.unmergeMostRecent(forTargetId: survivor.id))
        XCTAssertEqual(database.getSpeaker(id: survivor.id)?.displayName, "Kept Person")
        XCTAssertEqual(database.getSpeaker(id: survivorSource.id)?.displayName, "Kept Source")
    }
}
