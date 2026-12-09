// SpeakerExemplarStore.swift
// Persistence for multi-exemplar voiceprints (see SpeakerExemplarPolicy).
//
// The `speakers` table keeps ONE blended-average embedding per person. This table stores a small,
// bounded set of additional representative embeddings ("exemplars") per person — the K most
// distinct-yet-confirmed session means — so the matcher can score a returning voice against its
// best-fitting capture condition (clean in-person vs compressed remote) instead of a single average
// that fits neither.
//
// Additive and backward-compatible: profiles built before this shipped simply have no exemplar rows,
// so `SpeakerProfile.exemplars` loads empty and matching falls back to the single average exactly.
// Exemplars are a rebuildable cache of gated centroids, never the source of truth for identity, so
// any structural edit that re-derives the average (merge / un-merge / reassign) safely clears them
// and lets them re-accumulate.

import Foundation
import SQLite3

@available(macOS 14.0, *)
extension SpeakerDatabase {

    // MARK: - Schema

    /// Create the exemplar table. Idempotent; called from createTables().
    func createExemplarTablesImpl() {
        let sql = """
        CREATE TABLE IF NOT EXISTS speaker_exemplars (
            id TEXT PRIMARY KEY,
            profile_id TEXT NOT NULL,
            embedding BLOB NOT NULL,
            segment_count INTEGER NOT NULL DEFAULT 1,
            updated_at TEXT NOT NULL,
            created_at TEXT DEFAULT CURRENT_TIMESTAMP
        );
        """
        executeSQL(sql)
        executeSQL("CREATE INDEX IF NOT EXISTS idx_exemplars_profile ON speaker_exemplars(profile_id);")
    }

    // MARK: - Reads (called on the serialized queue)

    /// A single profile's exemplar embeddings, ordered oldest-first for determinism.
    func exemplarEmbeddingsImpl(forProfileId profileId: UUID) -> [[Float]] {
        exemplarsImpl(forProfileId: profileId).map { $0.embedding }
    }

    /// Batch-load every profile's exemplar embeddings in one query — used by `allSpeakers` so the
    /// hot pipeline snapshot doesn't issue one query per profile.
    func exemplarsByProfileImpl() -> [UUID: [[Float]]] {
        guard isDatabaseOpen else { return [:] }
        var result: [UUID: [[Float]]] = [:]
        let sql = "SELECT profile_id, embedding FROM speaker_exemplars ORDER BY profile_id, rowid;"
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let idStr = sqlite3_column_text(statement, 0).map(String.init(cString:)),
                      let profileId = UUID(uuidString: idStr) else { continue }
                if let vector = readEmbeddingColumn(statement, index: 1) {
                    result[profileId, default: []].append(vector)
                }
            }
        } else {
            AppLogger.speakers.error("Failed to prepare exemplarsByProfile query", ["sqlite_error": dbErrorMessage()])
        }
        sqlite3_finalize(statement)
        return result
    }

    /// Full exemplars (with segment counts) for the write-path policy. Ordered oldest-first.
    func exemplarsImpl(forProfileId profileId: UUID) -> [SpeakerExemplarPolicy.Exemplar] {
        guard isDatabaseOpen else { return [] }
        var rows: [SpeakerExemplarPolicy.Exemplar] = []
        let sql = "SELECT embedding, segment_count FROM speaker_exemplars WHERE profile_id = ? ORDER BY rowid;"
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_text(statement, 1, (profileId.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let vector = readEmbeddingColumn(statement, index: 0) else { continue }
                let count = Int(sqlite3_column_int(statement, 1))
                rows.append(SpeakerExemplarPolicy.Exemplar(embedding: vector, segmentCount: max(1, count)))
            }
        }
        sqlite3_finalize(statement)
        return rows
    }

    private func readEmbeddingColumn(_ statement: OpaquePointer?, index: Int32) -> [Float]? {
        guard let statement, let blobPtr = sqlite3_column_blob(statement, index) else { return nil }
        let blobSize = sqlite3_column_bytes(statement, index)
        guard blobSize > 0 else { return nil }
        let floatCount = Int(blobSize) / MemoryLayout<Float>.size
        return Array(UnsafeBufferPointer(start: blobPtr.assumingMemoryBound(to: Float.self), count: floatCount))
    }

    // MARK: - Writes (called on the serialized queue)

    /// Fold a new confirmed session mean into the profile's exemplar set per `SpeakerExemplarPolicy`,
    /// persist the result, and return the resulting exemplar embeddings for the caller's in-memory
    /// profile. Best-effort: a failure here never fails the parent speaker write. Must be called on
    /// `queue`.
    ///
    /// `average` is the profile's post-blend `embedding` (an implicit always-present representative,
    /// so a mean already covered by the average is dropped rather than duplicated). The caller gates
    /// this on a positive write-back alpha, so ambiguous/frozen matches never touch exemplars.
    @discardableResult
    func updateExemplarsImpl(profileId: UUID, newMean: [Float], average: [Float]) -> [[Float]] {
        guard isDatabaseOpen, !newMean.isEmpty else {
            return exemplarEmbeddingsImpl(forProfileId: profileId)
        }
        let current = exemplarsImpl(forProfileId: profileId)
        let updated = SpeakerExemplarPolicy.updated(
            current: current, newMean: newMean, average: average, thresholds: thresholds)
        if updated == current { return current.map { $0.embedding } }

        persistExemplarsImpl(profileId: profileId, exemplars: updated)
        return updated.map { $0.embedding }
    }

    /// Replace all of a profile's exemplar rows with `exemplars`. Simple delete-then-insert keeps the
    /// stored set an exact image of the policy output without diff bookkeeping. Records mutation
    /// failures so callers running inside a transaction roll back instead of committing a partial set.
    /// If a statement error ends the caller's transaction partway, the rest is
    /// skipped: those writes would otherwise commit alone in autocommit.
    func persistExemplarsImpl(profileId: UUID, exemplars: [SpeakerExemplarPolicy.Exemplar]) {
        let inTransaction = isInTransaction
        deleteExemplarsImpl(profileId: profileId)
        guard !exemplars.isEmpty, !leftTransaction(since: inTransaction) else { return }
        let now = Self.isoFormatter.string(from: Date())
        let sql = """
        INSERT INTO speaker_exemplars (id, profile_id, embedding, segment_count, updated_at)
        VALUES (?, ?, ?, ?, ?);
        """
        for exemplar in exemplars {
            if leftTransaction(since: inTransaction) { return }
            var statement: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
                let embeddingData = exemplar.embedding.withUnsafeBufferPointer { Data(buffer: $0) }
                sqlite3_bind_text(statement, 1, (UUID().uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 2, (profileId.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_blob(statement, 3, (embeddingData as NSData).bytes, Int32(embeddingData.count), SQLITE_TRANSIENT)
                sqlite3_bind_int(statement, 4, Int32(exemplar.segmentCount))
                sqlite3_bind_text(statement, 5, (now as NSString).utf8String, -1, SQLITE_TRANSIENT)
                if sqlite3_step(statement) != SQLITE_DONE {
                    AppLogger.speakers.error("Failed to insert exemplar", ["sqlite_error": dbErrorMessage(), "profileId": profileId.uuidString])
                    recordMutationFailure(operation: "insert speaker exemplar", code: sqlite3_errcode(db))
                }
            } else {
                AppLogger.speakers.error("Failed to prepare exemplar insert", ["sqlite_error": dbErrorMessage()])
                recordMutationFailure(operation: "prepare insert speaker exemplar", code: sqlite3_errcode(db))
            }
            sqlite3_finalize(statement)
        }
    }

    /// Replace a profile's stored exemplars with a snapshot's exact exemplar embeddings,
    /// preserving existing `segmentCount` values for matching exemplars where available.
    /// Used when rolling back a rejected match or restoring a profile snapshot.
    func replaceExemplarsImpl(profileId: UUID, embeddings: [[Float]]) {
        guard isDatabaseOpen else { return }
        let existing = exemplarsImpl(forProfileId: profileId)
        var usedExistingIndices: Set<Int> = []
        let exemplars: [SpeakerExemplarPolicy.Exemplar] = embeddings
            .filter { !$0.isEmpty }
            .map { embedding in
                var exactMatchIndex: Int?
                var similarMatchIndex: Int?
                var bestSimilarity = -Double.infinity
                for (index, candidate) in existing.enumerated() where !usedExistingIndices.contains(index) {
                    guard candidate.embedding.count == embedding.count else { continue }
                    if candidate.embedding == embedding {
                        exactMatchIndex = index
                        break
                    }
                    let sim = SpeakerVectorMath.cosineSimilarity(candidate.embedding, embedding)
                    if sim >= thresholds.exemplarSameCondition && sim > bestSimilarity {
                        bestSimilarity = sim
                        similarMatchIndex = index
                    }
                }
                let segmentCount: Int
                if let exactMatchIndex {
                    usedExistingIndices.insert(exactMatchIndex)
                    segmentCount = existing[exactMatchIndex].segmentCount
                } else if let similarMatchIndex {
                    usedExistingIndices.insert(similarMatchIndex)
                    segmentCount = max(1, existing[similarMatchIndex].segmentCount - 1)
                } else {
                    segmentCount = 1
                }
                return SpeakerExemplarPolicy.Exemplar(embedding: embedding, segmentCount: segmentCount)
            }
        persistExemplarsImpl(profileId: profileId, exemplars: exemplars)
    }

    /// Take one rejected session back out of a profile's exemplars when reverting an earlier
    /// overlapping meeting (`SpeakerExemplarPolicy.revertingContribution`): the exemplar it folded
    /// into loses one segment, and is removed only when this session was its sole contribution.
    /// Other meetings' sessions blended into the same exemplar, and distinct exemplars, survive.
    func revertExemplarContributionImpl(profileId: UUID, rejectedEmbedding: [Float]) {
        guard isDatabaseOpen, !rejectedEmbedding.isEmpty else { return }
        let existing = exemplarsImpl(forProfileId: profileId)
        guard !existing.isEmpty else { return }
        let average = getSpeakerImpl(id: profileId)?.embedding ?? []
        let remaining = SpeakerExemplarPolicy.revertingContribution(
            current: existing,
            rejectedMean: rejectedEmbedding,
            average: average,
            thresholds: thresholds
        )
        if remaining != existing {
            persistExemplarsImpl(profileId: profileId, exemplars: remaining)
        }
    }

    /// Drop all exemplar rows for a profile. Called when a profile is deleted or its average is
    /// structurally re-derived (merge / un-merge / reassign), so exemplars never outlive the identity
    /// they represented. Must be called on `queue`.
    func deleteExemplarsImpl(profileId: UUID) {
        guard isDatabaseOpen else { return }
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM speaker_exemplars WHERE profile_id = ?;", -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_text(statement, 1, (profileId.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
            if sqlite3_step(statement) != SQLITE_DONE {
                AppLogger.speakers.error("Failed to delete exemplars", ["sqlite_error": dbErrorMessage(), "profileId": profileId.uuidString])
                recordMutationFailure(operation: "delete speaker exemplars", code: sqlite3_errcode(db))
            }
        } else {
            recordMutationFailure(operation: "prepare delete speaker exemplars", code: sqlite3_errcode(db))
        }
        sqlite3_finalize(statement)
    }
}
