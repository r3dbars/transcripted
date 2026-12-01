import Foundation
import SQLite3

// MARK: - Profile Management & Merging

@available(macOS 14.0, *)
extension SpeakerDatabase {

    enum ProfileMergeError: Error, LocalizedError {
        case profileNotFound(sourceId: UUID, targetId: UUID)
        case invalidEmbeddingState(sourceId: UUID, targetId: UUID)

        var errorDescription: String? {
            switch self {
            case .profileNotFound:
                return "Speaker merge could not find both profiles"
            case .invalidEmbeddingState:
                return "Speaker merge found incompatible profile embeddings"
            }
        }
    }

    /// Set the display name for a speaker with provenance tracking
    /// - Parameters:
    ///   - id: Speaker profile UUID
    ///   - name: Display name to set
    ///   - source: Where the name came from (NameSource.userManual)
    public func setDisplayName(id: UUID, name: String, source: String = NameSource.userManual) {
        if isExecutingOnQueue {
            setDisplayNameImpl(id: id, name: name, source: source)
            return
        }
        queue.sync {
            setDisplayNameImpl(id: id, name: name, source: source)
        }
    }

    /// Strict rename used when a transcript rewrite and identity update must
    /// succeed or roll back together. Unlike the legacy best-effort setter,
    /// this throws when the profile disappeared before persistence.
    public func requireDisplayNameUpdate(
        id: UUID,
        name: String,
        source: String = NameSource.userManual
    ) throws {
        if isExecutingOnQueue {
            try requireDisplayNameUpdateImpl(id: id, name: name, source: source)
            return
        }
        try queue.sync {
            try throwingTransaction {
                try requireDisplayNameUpdateImpl(id: id, name: name, source: source)
            }
        }
    }

    public func restoreProfile(_ profile: SpeakerProfile) {
        if isExecutingOnQueue {
            restoreProfileImpl(profile)
            return
        }
        queue.sync {
            pendingMutationError = nil
            defer { pendingMutationError = nil }
            do {
                try throwingTransaction {
                    restoreProfileImpl(profile)
                    if let pendingMutationError { throw pendingMutationError }
                }
            } catch {
                AppLogger.speakers.error("restoreProfile rolled back", ["error": error.localizedDescription, "id": profile.id.uuidString])
            }
        }
    }

    /// Takes back one meeting's match from a profile when its review row is corrected or
    /// discarded. Unlike `restoreProfile`, it never writes the name or dispute count, so a
    /// rename made while the review was open survives. The voiceprint goes back to the
    /// snapshot only when this meeting was the profile's one match since; otherwise newer
    /// matches keep their voiceprint and only this meeting's call is taken off.
    public func revertMatchContribution(snapshot: SpeakerProfile) {
        revertMatchContribution(snapshot: snapshot, rejectedEmbedding: nil)
    }

    public func revertMatchContribution(snapshot: SpeakerProfile, rejectedEmbedding: [Float]?) {
        if isExecutingOnQueue {
            revertMatchContributionImpl(snapshot, rejectedEmbedding: rejectedEmbedding)
            return
        }
        queue.sync {
            pendingMutationError = nil
            defer { pendingMutationError = nil }
            do {
                try throwingTransaction {
                    revertMatchContributionImpl(snapshot, rejectedEmbedding: rejectedEmbedding)
                    if let pendingMutationError { throw pendingMutationError }
                }
            } catch {
                AppLogger.speakers.error("revertMatchContribution rolled back", ["error": error.localizedDescription, "id": snapshot.id.uuidString])
            }
        }
    }

    private func revertMatchContributionImpl(_ snapshot: SpeakerProfile, rejectedEmbedding: [Float]?) {
        guard isDatabaseOpen else {
            AppLogger.speakers.error("revertMatchContribution failed — database not open", ["speakerId": snapshot.id.uuidString])
            recordMutationFailure(operation: "revert match contribution", code: SQLITE_MISUSE)
            return
        }

        let existingCallCount = getSpeakerImpl(id: snapshot.id)?.callCount

        // SET expressions all read the row as it was, so every CASE sees the same call_count.
        let sql = """
        UPDATE speakers
        SET embedding = CASE WHEN call_count = ?1 + 1 THEN ?2 ELSE embedding END,
            last_seen = CASE WHEN call_count = ?1 + 1 THEN ?3 ELSE last_seen END,
            confidence = CASE WHEN call_count = ?1 + 1 THEN ?4 ELSE confidence END,
            call_count = CASE WHEN call_count > ?1 THEN call_count - 1 ELSE call_count END
        WHERE id = ?5;
        """

        var sqlSucceeded = false
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            let embeddingData = snapshot.embedding.withUnsafeBufferPointer { Data(buffer: $0) }
            let lastSeen = ISO8601DateFormatter().string(from: snapshot.lastSeen) as NSString
            sqlite3_bind_int(statement, 1, Int32(snapshot.callCount))
            sqlite3_bind_blob(statement, 2, (embeddingData as NSData).bytes, Int32(embeddingData.count), SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 3, lastSeen.utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(statement, 4, snapshot.confidence)
            sqlite3_bind_text(statement, 5, (snapshot.id.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)

            if sqlite3_step(statement) != SQLITE_DONE {
                AppLogger.speakers.error("Failed to revert match contribution", ["sqlite_error": dbErrorMessage(), "id": snapshot.id.uuidString])
                recordMutationFailure(operation: "revert match contribution", code: sqlite3_errcode(db))
            } else {
                sqlSucceeded = true
            }
        } else {
            AppLogger.speakers.error("Failed to prepare revertMatchContribution", ["sqlite_error": dbErrorMessage()])
            recordMutationFailure(operation: "prepare revert match contribution", code: sqlite3_errcode(db))
        }
        sqlite3_finalize(statement)

        guard sqlSucceeded, let existingCallCount, existingCallCount > snapshot.callCount else {
            return
        }

        if existingCallCount == snapshot.callCount + 1 {
            // Single match since snapshot: restore the exact pre-meeting exemplar set and
            // drop this meeting's provenance row so it cannot poison matching or un-merge.
            replaceExemplarsImpl(profileId: snapshot.id, embeddings: snapshot.exemplars)
            deleteRejectedContributionImpl(
                profileId: snapshot.id,
                embedding: rejectedEmbedding,
                fallbackToLatest: true
            )
        } else {
            // Another meeting landed while the review stayed open: take only this session
            // back out of the exemplar it folded into (one segment off; removed only when
            // it was that exemplar's sole session), so the person's accumulated
            // same-condition exemplar and valid later meetings' exemplars survive. Only
            // wipe all exemplars when no rejected embedding is available. Never fall back
            // to deleting the newest provenance row here, because that row belongs to the
            // newer valid meeting.
            if let rejectedEmbedding, !rejectedEmbedding.isEmpty {
                revertExemplarContributionImpl(profileId: snapshot.id, rejectedEmbedding: rejectedEmbedding)
            } else {
                deleteExemplarsImpl(profileId: snapshot.id)
            }
            deleteRejectedContributionImpl(
                profileId: snapshot.id,
                embedding: rejectedEmbedding,
                fallbackToLatest: false
            )
        }
    }

    func setDisplayNameImpl(id: UUID, name: String, source: String) {
        guard isDatabaseOpen else {
            AppLogger.speakers.error("setDisplayName failed — database not open", ["speakerId": id.uuidString, "name": name])
            recordMutationFailure(operation: "set display name", code: SQLITE_MISUSE)
            return
        }
        let sql = "UPDATE speakers SET display_name = ?, name_source = ? WHERE id = ?;"
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_text(statement, 1, (name as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 2, (source as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 3, (id.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
            if sqlite3_step(statement) != SQLITE_DONE {
                AppLogger.speakers.error("Failed to set display name", ["sqlite_error": dbErrorMessage(), "id": id.uuidString])
                recordMutationFailure(operation: "set display name", code: sqlite3_errcode(db))
            }
        } else {
            AppLogger.speakers.error("Failed to prepare setDisplayName", ["sqlite_error": dbErrorMessage()])
            recordMutationFailure(operation: "prepare set display name", code: sqlite3_errcode(db))
        }
        sqlite3_finalize(statement)
    }

    private func requireDisplayNameUpdateImpl(id: UUID, name: String, source: String) throws {
        guard isDatabaseOpen else {
            throw SQLiteOperationError(
                operation: "set display name",
                code: SQLITE_MISUSE,
                detail: "database not open"
            )
        }
        let statement = try prepareStatement(
            "UPDATE speakers SET display_name = ?, name_source = ? WHERE id = ?;",
            operation: "prepare required display-name update"
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (name as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 2, (source as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 3, (id.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
        try requireDone(
            statement,
            operation: "step required display-name update",
            expectedChanges: 1
        )
    }

    func restoreProfileImpl(_ profile: SpeakerProfile) {
        guard isDatabaseOpen else {
            AppLogger.speakers.error("restoreProfile failed — database not open", ["speakerId": profile.id.uuidString])
            recordMutationFailure(operation: "restore profile snapshot", code: SQLITE_MISUSE)
            return
        }

        let previousCallCount = getSpeakerImpl(id: profile.id)?.callCount
        let isoFormatter = ISO8601DateFormatter()
        let sql = """
        UPDATE speakers
        SET display_name = ?, name_source = ?, embedding = ?, first_seen = ?, last_seen = ?, call_count = ?, confidence = ?, dispute_count = ?
        WHERE id = ?;
        """

        var sqlSucceeded = false
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            let embeddingData = profile.embedding.withUnsafeBufferPointer { Data(buffer: $0) }
            let displayName = profile.displayName as NSString?
            let nameSource = profile.nameSource as NSString?
            let firstSeen = isoFormatter.string(from: profile.firstSeen) as NSString
            let lastSeen = isoFormatter.string(from: profile.lastSeen) as NSString

            if let displayName {
                sqlite3_bind_text(statement, 1, displayName.utf8String, -1, SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(statement, 1)
            }

            if let nameSource {
                sqlite3_bind_text(statement, 2, nameSource.utf8String, -1, SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(statement, 2)
            }

            sqlite3_bind_blob(statement, 3, (embeddingData as NSData).bytes, Int32(embeddingData.count), SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 4, firstSeen.utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 5, lastSeen.utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(statement, 6, Int32(profile.callCount))
            sqlite3_bind_double(statement, 7, profile.confidence)
            sqlite3_bind_int(statement, 8, Int32(profile.disputeCount))
            sqlite3_bind_text(statement, 9, (profile.id.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)

            if sqlite3_step(statement) != SQLITE_DONE {
                AppLogger.speakers.error("Failed to restore profile snapshot", ["sqlite_error": dbErrorMessage(), "id": profile.id.uuidString])
                recordMutationFailure(operation: "restore profile snapshot", code: sqlite3_errcode(db))
            } else {
                sqlSucceeded = true
            }
        } else {
            AppLogger.speakers.error("Failed to prepare restoreProfile", ["sqlite_error": dbErrorMessage()])
            recordMutationFailure(operation: "prepare restore profile", code: sqlite3_errcode(db))
        }
        sqlite3_finalize(statement)

        guard sqlSucceeded else { return }
        replaceExemplarsImpl(profileId: profile.id, embeddings: profile.exemplars)
        if let previousCallCount, previousCallCount > profile.callCount {
            deleteLatestContributionsImpl(profileId: profile.id, limit: previousCallCount - profile.callCount)
        }
    }

    /// Increment the dispute count for a speaker (inference disagreed with DB name)
    public func incrementDisputeCount(id: UUID) {
        let increment = { [self] in
            guard isDatabaseOpen else {
                recordMutationFailure(operation: "increment dispute count", code: SQLITE_MISUSE)
                return
            }
            let sql = "UPDATE speakers SET dispute_count = dispute_count + 1 WHERE id = ?;"
            var statement: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
                sqlite3_bind_text(statement, 1, (id.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
                if sqlite3_step(statement) != SQLITE_DONE {
                    AppLogger.speakers.error("Failed to increment dispute count", ["sqlite_error": dbErrorMessage()])
                    recordMutationFailure(operation: "increment dispute count", code: sqlite3_errcode(db))
                }
            } else {
                AppLogger.speakers.error("Failed to prepare incrementDisputeCount", ["sqlite_error": dbErrorMessage()])
                recordMutationFailure(operation: "prepare increment dispute count", code: sqlite3_errcode(db))
            }
            sqlite3_finalize(statement)
        }
        if isExecutingOnQueue { increment() } else { queue.sync(execute: increment) }
    }

    /// Reset dispute count (after user manual rename or name confirmed)
    public func resetDisputeCount(id: UUID) {
        let reset = { [self] in
            guard isDatabaseOpen else {
                recordMutationFailure(operation: "reset dispute count", code: SQLITE_MISUSE)
                return
            }
            let sql = "UPDATE speakers SET dispute_count = 0 WHERE id = ?;"
            var statement: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
                sqlite3_bind_text(statement, 1, (id.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
                if sqlite3_step(statement) != SQLITE_DONE {
                    AppLogger.speakers.error("Failed to reset dispute count", ["sqlite_error": dbErrorMessage()])
                    recordMutationFailure(operation: "reset dispute count", code: sqlite3_errcode(db))
                }
            } else {
                AppLogger.speakers.error("Failed to prepare resetDisputeCount", ["sqlite_error": dbErrorMessage()])
                recordMutationFailure(operation: "prepare reset dispute count", code: sqlite3_errcode(db))
            }
            sqlite3_finalize(statement)
        }
        if isExecutingOnQueue { reset() } else { queue.sync(execute: reset) }
    }

    // MARK: - Explicit Profile Merge

    /// Merge source profile into target profile.
    /// Blends embeddings weighted by call count, sums call counts, bumps confidence.
    /// Transfers name from source if target has none. Deletes source profile.
    public func mergeProfiles(sourceId: UUID, into targetId: UUID) throws {
        if isExecutingOnQueue {
            try mergeProfilesImpl(
                sourceId: sourceId,
                into: targetId,
                transactionAlreadyOpen: sqlite3_get_autocommit(db) == 0
            )
            return
        }
        try queue.sync {
            try mergeProfilesImpl(sourceId: sourceId, into: targetId)
        }
    }

    func mergeProfilesImpl(
        sourceId: UUID,
        into targetId: UUID,
        kind: String = SpeakerMergeKind.explicit,
        transactionAlreadyOpen: Bool = false
    ) throws {
        guard let source = getSpeakerImpl(id: sourceId),
              let target = getSpeakerImpl(id: targetId) else {
            AppLogger.speakers.warning("Merge failed — profile not found", [
                "sourceId": "\(sourceId)", "targetId": "\(targetId)"
            ])
            throw ProfileMergeError.profileNotFound(sourceId: sourceId, targetId: targetId)
        }

        // Blend embeddings weighted by call count (stronger profile dominates)
        let totalCalls = Float(source.callCount + target.callCount)
        guard totalCalls > 0, source.embedding.count == target.embedding.count else {
            AppLogger.speakers.warning("Merge aborted — embedding dimension mismatch or zero calls", [
                "sourceId": "\(sourceId)",
                "targetId": "\(targetId)",
                "sourceDim": "\(source.embedding.count)",
                "targetDim": "\(target.embedding.count)",
                "totalCalls": "\(Int(totalCalls))"
            ])
            throw ProfileMergeError.invalidEmbeddingState(sourceId: sourceId, targetId: targetId)
        }

        let sourceWeight = Float(source.callCount) / totalCalls
        let targetWeight = Float(target.callCount) / totalCalls
        let blended = zip(source.embedding, target.embedding).map { s, t in
            s * sourceWeight + t * targetWeight
        }
        let normalized = SpeakerVectorMath.l2Normalize(blended)

        // Update target: blended embedding, summed call count, bumped confidence
        let isoFormatter = ISO8601DateFormatter()
        let now = isoFormatter.string(from: Date())
        let newCallCount = target.callCount + source.callCount
        let newConfidence = min(1.0, target.confidence + 0.15)

        let mergedDisplayName = target.displayName ?? source.displayName
        let mergedNameSource = target.displayName == nil && source.displayName != nil
            ? (source.nameSource ?? NameSource.userManual)
            : target.nameSource

        let performMerge = { [self] in
            // Safety net: snapshot both profiles + re-point provenance BEFORE the blend
            // overwrites the target and the source row is deleted, so a wrong merge can
            // be reconstructed into two distinct profiles later. Same transaction → atomic.
            let mergeEventId = try recordMergeEventImpl(source: source, target: target, kind: kind)
            try moveConfirmationsForMergeImpl(
                mergeEventId: mergeEventId,
                sourceProfileId: sourceId,
                targetProfileId: targetId
            )

            let sql = """
            UPDATE speakers
            SET display_name = ?, name_source = ?, embedding = ?, last_seen = ?, call_count = ?, confidence = ?
            WHERE id = ?;
            """
            let statement = try prepareStatement(sql, operation: "prepare merge target update")
            defer { sqlite3_finalize(statement) }
            if let mergedDisplayName {
                sqlite3_bind_text(statement, 1, (mergedDisplayName as NSString).utf8String, -1, SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(statement, 1)
            }
            if let mergedNameSource {
                sqlite3_bind_text(statement, 2, (mergedNameSource as NSString).utf8String, -1, SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(statement, 2)
            }
            let embeddingData = normalized.withUnsafeBufferPointer { Data(buffer: $0) }
            sqlite3_bind_blob(statement, 3, (embeddingData as NSData).bytes, Int32(embeddingData.count), SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 4, (now as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(statement, 5, Int32(newCallCount))
            sqlite3_bind_double(statement, 6, newConfidence)
            sqlite3_bind_text(statement, 7, (targetId.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
            try requireDone(statement, operation: "step merge target update", expectedChanges: 1)

            // Exemplars are a rebuildable cache of gated centroids tied to a specific identity/average.
            // The merge blends a second voice into the target and deletes the source, so drop both
            // sets: the source's would orphan, and the target's no longer match its changed average.
            // They re-accumulate from future confident matches. Un-merge restores neither (both start
            // empty), which degrades to single-average matching — never wrong, just less enriched.
            try deleteIdentityRowsForMerge(
                table: "speaker_exemplars",
                profileId: sourceId,
                operation: "delete source exemplars"
            )
            try deleteIdentityRowsForMerge(
                table: "speaker_exemplars",
                profileId: targetId,
                operation: "delete target exemplars"
            )
            // Negative exemplars are also identity-bound. The source profile is deleted, so its
            // rejected samples must not remain as orphaned voice embeddings in the database.
            try deleteIdentityRowsForMerge(
                table: "speaker_negative_exemplars",
                profileId: sourceId,
                operation: "delete source negative exemplars"
            )

            // Delete source profile
            let deleteSql = "DELETE FROM speakers WHERE id = ?;"
            let deleteStmt = try prepareStatement(deleteSql, operation: "prepare merge source delete")
            defer { sqlite3_finalize(deleteStmt) }
            sqlite3_bind_text(deleteStmt, 1, (sourceId.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
            try requireDone(deleteStmt, operation: "step merge source delete", expectedChanges: 1)
        }

        if transactionAlreadyOpen {
            try performMerge()
        } else {
            // Every persistent identity mutation belongs to this one throwing transaction.
            try throwingTransaction(performMerge)
        }

        if !transactionAlreadyOpen {
            AppLogger.speakers.info("Merged profiles", SpeakerMergeLogMetadata.explicit(newCallCount: newCallCount))
        }
    }

    private func deleteIdentityRowsForMerge(table: String, profileId: UUID, operation: String) throws {
        let statement = try prepareStatement(
            "DELETE FROM \(table) WHERE profile_id = ?;",
            operation: "prepare \(operation)"
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (profileId.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
        try requireDone(statement, operation: "step \(operation)")
    }

    /// Every profile id that was merged into `profileId`, directly or through a chain, by a
    /// merge that was not undone. Saved transcripts can still carry these ids (duplicate
    /// cleanup doesn't rewrite files), so a rename or merge of `profileId` must reach them.
    public func mergedAliasIds(of profileId: UUID) -> Set<UUID> {
        if isExecutingOnQueue { return mergedAliasIdsImpl(of: profileId) }
        return queue.sync { mergedAliasIdsImpl(of: profileId) }
    }

    func mergedAliasIdsImpl(of profileId: UUID) -> Set<UUID> {
        guard isDatabaseOpen else { return [] }
        let sql = "SELECT source_id FROM speaker_merge_events WHERE target_id = ? AND undone_at IS NULL;"
        var visited: Set<UUID> = [profileId]
        var frontier: [UUID] = [profileId]
        // Same guard as mergeSurvivorIdImpl: the hop cap and visited set only stop a
        // corrupt event log that loops.
        for _ in 0..<16 where !frontier.isEmpty {
            var next: [UUID] = []
            for current in frontier {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                    AppLogger.speakers.error("Failed to prepare merged alias lookup", ["sqlite_error": dbErrorMessage()])
                    sqlite3_finalize(statement)
                    return visited.subtracting([profileId])
                }
                sqlite3_bind_text(statement, 1, (current.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
                while sqlite3_step(statement) == SQLITE_ROW {
                    // A source that exists again (restored outside unmerge) is its own person.
                    if let source = sqlite3_column_text(statement, 0).map(String.init(cString:)).flatMap(UUID.init(uuidString:)),
                       getSpeakerImpl(id: source) == nil,
                       visited.insert(source).inserted {
                        next.append(source)
                    }
                }
                sqlite3_finalize(statement)
            }
            frontier = next
        }
        return visited.subtracting([profileId])
    }

    // MARK: - Duplicate Merging

    /// Scan all profiles for likely duplicates and merge them.
    /// Keeps the profile with more calls (better embedding). Transfers display name if the
    /// weaker profile has one and the stronger doesn't. Call after each recording.
    /// Without a `threshold` the bar is this database's `thresholds.duplicateProfileMerge`.
    public func mergeDuplicates(threshold: Double) {
        mergeDuplicates(threshold: threshold, protecting: [])
    }

    public func mergeDuplicates(threshold: Double, protecting protectedIds: Set<UUID>) {
        queue.sync {
            mergeDuplicatesImpl(threshold: threshold, protectedIds: protectedIds)
        }
    }

    /// Parameterless overload satisfying the `SpeakerStore.mergeDuplicates()` protocol witness.
    /// Swift's witness matching does not accept default-argumented methods, so the store
    /// protocol sees this zero-arg variant which forwards to the threshold-parameterized impl.
    public func mergeDuplicates() {
        mergeDuplicates(threshold: thresholds.duplicateProfileMerge)
    }

    public func mergeDuplicates(protecting protectedIds: Set<UUID>) {
        mergeDuplicates(threshold: thresholds.duplicateProfileMerge, protecting: protectedIds)
    }

    private func mergeDuplicatesImpl(threshold: Double, protectedIds: Set<UUID>) {
        let speakers = allSpeakersImpl()
        guard speakers.count > 1 else { return }

        var mergedIds: Set<UUID> = []
        var mergeCount = 0

        // Each mergeProfilesImpl call is individually transactional (UPDATE + DELETE).
        // No outer transaction — SQLite doesn't support nested BEGIN EXCLUSIVE.
        for i in 0..<speakers.count {
            guard !mergedIds.contains(speakers[i].id) else { continue }
            guard !protectedIds.contains(speakers[i].id) else { continue }

            for j in (i + 1)..<speakers.count {
                guard !mergedIds.contains(speakers[j].id) else { continue }
                guard !protectedIds.contains(speakers[j].id) else { continue }
                guard !shouldSkipDuplicateMerge(speakers[i], speakers[j]) else { continue }

                let similarity = SpeakerVectorMath.cosineSimilarity(speakers[i].embedding, speakers[j].embedding)
                guard similarity >= threshold else { continue }

                // Determine which profile to keep (more calls = better data)
                let keeper: SpeakerProfile
                let absorbed: SpeakerProfile
                if speakers[i].callCount >= speakers[j].callCount {
                    keeper = speakers[i]
                    absorbed = speakers[j]
                } else {
                    keeper = speakers[j]
                    absorbed = speakers[i]
                }

                // Merge via mergeProfilesImpl (blends embeddings, transfers name, deletes source)
                do {
                    try mergeProfilesImpl(sourceId: absorbed.id, into: keeper.id, kind: SpeakerMergeKind.duplicate)
                } catch {
                    AppLogger.speakers.error("Duplicate speaker merge failed", ["error": error.localizedDescription])
                    continue
                }

                mergedIds.insert(absorbed.id)
                mergeCount += 1
                AppLogger.speakers.info("Merged duplicate speaker", SpeakerMergeLogMetadata.duplicate(similarity: similarity))
                if absorbed.id == speakers[i].id { break }
            }
        }

        if mergeCount > 0 {
            AppLogger.speakers.info("Duplicate merge complete", ["merged": "\(mergeCount)", "remaining": "\(speakers.count - mergeCount)"])
        }
    }

    private func shouldSkipDuplicateMerge(_ lhs: SpeakerProfile, _ rhs: SpeakerProfile) -> Bool {
        if lhs.disputeCount > 0 || rhs.disputeCount > 0 {
            return true
        }

        let lhsName = normalizedProfileName(lhs)
        let rhsName = normalizedProfileName(rhs)
        if let lhsName, let rhsName, lhsName != rhsName {
            return true
        }

        return false
    }

    private func normalizedProfileName(_ profile: SpeakerProfile) -> String? {
        guard let name = profile.displayName?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return nil
        }

        return name.lowercased()
    }

    // MARK: - Weak Profile Pruning

    /// Remove unnamed, low-confidence, single-call profiles older than 1 hour.
    /// These are typically noise from AHC over-splitting one speaker into multiple clusters.
    /// Safe to call after each transcription — only prunes stale orphans, never recent profiles.
    public func pruneWeakProfiles() {
        pruneWeakProfiles(protecting: [])
    }

    /// Same as `pruneWeakProfiles()`, but also keeps `protectedIds`: profiles an open
    /// speaker review still points at. A review can stay open longer than the one hour
    /// age cutoff, and pruning its profile made the eventual Save fail.
    public func pruneWeakProfiles(protecting protectedIds: Set<UUID>) {
        if isExecutingOnQueue {
            pruneWeakProfilesImpl(protecting: protectedIds)
            return
        }
        queue.sync {
            pendingMutationError = nil
            defer { pendingMutationError = nil }
            do {
                try throwingTransaction {
                    pruneWeakProfilesImpl(protecting: protectedIds)
                    if let pendingMutationError { throw pendingMutationError }
                }
            } catch {
                AppLogger.speakers.error("pruneWeakProfiles rolled back", ["error": error.localizedDescription])
            }
        }
    }

    private func pruneWeakProfilesImpl(protecting reviewProtectedIds: Set<UUID>) {
        guard isDatabaseOpen else {
            recordMutationFailure(operation: "prune weak profiles", code: SQLITE_MISUSE)
            return
        }
        // Only prune profiles created more than 1 hour ago — don't prune profiles from
        // the current recording that are about to be named in the speaker naming flow.
        let cutoff = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        let protectedIds = persistedReviewClipSpeakerIds()
            .union(reviewProtectedIds)
            .sorted { $0.uuidString < $1.uuidString }
        let protectedClause = protectedIds.isEmpty
            ? ""
            : "AND id NOT IN (\(Array(repeating: "?", count: protectedIds.count).joined(separator: ",")))"

        let selectSQL = """
        SELECT id FROM speakers
        WHERE display_name IS NULL
          AND call_count <= 1
          AND confidence <= 0.5
          AND first_seen < ?
          \(protectedClause);
        """
        var prunedIds: [UUID] = []
        var selectStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, selectSQL, -1, &selectStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(selectStmt, 1, (cutoff as NSString).utf8String, -1, SQLITE_TRANSIENT)
            for (offset, id) in protectedIds.enumerated() {
                sqlite3_bind_text(selectStmt, Int32(offset + 2), (id.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
            }
            while true {
                let step = sqlite3_step(selectStmt)
                if step == SQLITE_ROW {
                    if let text = sqlite3_column_text(selectStmt, 0),
                       let id = UUID(uuidString: String(cString: text)) {
                        prunedIds.append(id)
                    }
                } else if step == SQLITE_DONE {
                    break
                } else {
                    AppLogger.speakers.error("Failed to scan weak profiles", ["sqlite_error": dbErrorMessage()])
                    recordMutationFailure(operation: "scan prune weak profiles", code: step)
                    sqlite3_finalize(selectStmt)
                    return
                }
            }
        } else {
            AppLogger.speakers.error("Failed to prepare pruneWeakProfiles lookup", ["sqlite_error": dbErrorMessage()])
            recordMutationFailure(operation: "prepare prune weak profiles lookup", code: sqlite3_errcode(db))
            sqlite3_finalize(selectStmt)
            return
        }
        sqlite3_finalize(selectStmt)
        guard !prunedIds.isEmpty else { return }

        // Clean identity-bound caches, confirmations, provenance, and any merge history
        // (including transitive merged-in aliases) before deleting the matching profiles
        // so no voice embeddings linger on disk.
        var affectedIdSet = Set(prunedIds)
        for id in prunedIds {
            affectedIdSet.formUnion(mergedAliasIdsImpl(of: id))
            deleteExemplarsImpl(profileId: id)
            deleteNegativeExemplarsImpl(profileId: id)
            deleteConfirmationsImpl(profileId: id)
        }
        deleteProvenanceAndMergeHistoryImpl(forProfileIds: Array(affectedIdSet))

        let placeholders = Array(repeating: "?", count: prunedIds.count).joined(separator: ",")
        let deleteSQL = "DELETE FROM speakers WHERE id IN (\(placeholders));"
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, deleteSQL, -1, &statement, nil) == SQLITE_OK {
            for (offset, id) in prunedIds.enumerated() {
                sqlite3_bind_text(statement, Int32(offset + 1), (id.uuidString as NSString).utf8String, -1, SQLITE_TRANSIENT)
            }
            if sqlite3_step(statement) != SQLITE_DONE {
                AppLogger.speakers.error("Failed to prune weak profiles", ["sqlite_error": dbErrorMessage()])
                recordMutationFailure(operation: "prune weak profiles", code: sqlite3_errcode(db))
            } else {
                let pruned = Int(sqlite3_changes(db))
                if pruned > 0 {
                    AppLogger.speakers.info("Pruned weak profiles", ["count": "\(pruned)"])
                }
            }
        } else {
            AppLogger.speakers.error("Failed to prepare pruneWeakProfiles", ["sqlite_error": dbErrorMessage()])
            recordMutationFailure(operation: "prepare prune weak profiles", code: sqlite3_errcode(db))
        }
        sqlite3_finalize(statement)
    }

    private func persistedReviewClipSpeakerIds() -> Set<UUID> {
        var ids = Set<UUID>()
        let fileManager = FileManager.default
        for directory in reviewClipDirectories() {
            guard let files = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for file in files where file.pathExtension.lowercased() == "wav" {
                let stem = file.deletingPathExtension().lastPathComponent
                if let id = UUID(uuidString: stem) {
                    ids.insert(id)
                }
            }
        }
        return ids
    }

    private func reviewClipDirectories() -> [URL] {
        let stateDirectory = dbPath.deletingLastPathComponent()
        let appSupportDirectory = stateDirectory.deletingLastPathComponent()
        let candidates = [
            SpeakerClipExtractor.defaultClipsDirectory,
            stateDirectory.appendingPathComponent("speaker_clips", isDirectory: true),
            appSupportDirectory
                .appendingPathComponent("tmp", isDirectory: true)
                .appendingPathComponent("recordings", isDirectory: true)
                .appendingPathComponent("speaker_clips", isDirectory: true),
        ]

        var seen = Set<String>()
        return candidates.filter { directory in
            let path = directory.standardizedFileURL.path
            guard !seen.contains(path) else { return false }
            seen.insert(path)
            return true
        }
    }

}
