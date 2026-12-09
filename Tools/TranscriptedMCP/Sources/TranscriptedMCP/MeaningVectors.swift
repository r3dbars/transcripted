import Accelerate
import Foundation
import SQLite3

/// Small float-vector helpers for the meaning index. Vectors are stored and
/// compared as unit length, so a dot product is the cosine similarity.
enum VectorMath {
    /// L2-normalized copy. A zero vector is returned unchanged.
    static func normalized(_ v: [Float]) -> [Float] {
        var sum: Float = 0
        for x in v { sum += x * x }
        let norm = sum.squareRoot()
        guard norm > 0 else { return v }
        return v.map { $0 / norm }
    }

    /// Dot product of the common prefix. Equals cosine for unit vectors.
    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        var sum: Float = 0
        var i = 0
        while i < n {
            sum += a[i] * b[i]
            i += 1
        }
        return sum
    }

    /// A vector of exactly `dimensions` finite values with a nonzero length,
    /// normalized; nil for anything else (wrong size, NaN, infinity, zero).
    static func checked(_ v: [Float], dimensions: Int) -> [Float]? {
        guard dimensions > 0, v.count == dimensions, v.allSatisfy(\.isFinite) else { return nil }
        let unit = normalized(v)
        guard unit.contains(where: { $0 != 0 }) else { return nil }
        return unit
    }

    /// Packs a vector as little-endian Float32 for SQLite.
    static func blob(from v: [Float]) -> Data {
        v.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// Unpacks a Float32 blob.
    static func vector(from data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.stride
        guard count > 0 else { return [] }
        return data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self).prefix(count))
        }
    }

    /// `rows` x `dimensions` row-major matrix times `query`: one dot product
    /// per row.
    static func dots(matrix: [Float], rows: Int, dimensions: Int, query: [Float]) -> [Float] {
        guard rows > 0, dimensions > 0, query.count == dimensions, matrix.count >= rows * dimensions else { return [] }
        var out = [Float](repeating: 0, count: rows)
        matrix.withUnsafeBufferPointer { m in
            query.withUnsafeBufferPointer { q in
                out.withUnsafeMutableBufferPointer { o in
                    vDSP_mmul(m.baseAddress!, 1, q.baseAddress!, 1, o.baseAddress!, 1, vDSP_Length(rows), 1, vDSP_Length(dimensions))
                }
            }
        }
        return out
    }
}

// MARK: - The meaning index in memory

/// The meaning index in memory: what ranking needs for every passage, and
/// the vectors of one embedder identity packed into one matrix for scanning.
/// Passage text is not kept here; the few results a search returns read
/// theirs by id (`MeaningStore.passageDetails`).
///
/// It is refreshed in place (`MeaningStore.refresh`): new vectors
/// are appended as they are written, and the passage list is reread only
/// when passages were added or removed, keeping the vectors already loaded.
struct MeaningSnapshot {
    struct Item {
        let kind: ContextKind
        let filename: String
        let entryId: String?
        /// Local day used by date filters.
        let date: String
        /// Stored meeting wall clock, or the entry's UTC capture time.
        let datetime: String
        /// Index into `files`.
        let file: Int32
        /// Same as `RankedSearchItem.key`.
        let key: String
    }

    /// One row of `meaning_passages`, as read for memory.
    struct PassageRow {
        let id: Int64
        let kind: ContextKind
        let filename: String
        let entryId: String?
        let date: String
        let datetime: String
        let isSummary: Bool
        let characters: Int
        let speakers: [(speaker: String, words: Int)]
        let hash: Data
    }

    /// Names the copy of the tables this was loaded from.
    let epoch: String
    let identityKey: String
    let dimensions: Int
    var generation: Int64 = 0
    var passagesGeneration: Int64 = -1
    /// Highest vector write number loaded.
    var vectorSeq: Int64 = 0
    /// True once a pass has built passages for every file.
    var synced = false

    /// Capture files, with the word index stamp their passages were cut from.
    private(set) var files: [String] = []
    private(set) var fileStamps: [Double] = []
    private(set) var items: [Item] = []
    private(set) var speakerLabels: [String] = []

    private(set) var ids: [Int64] = []
    private(set) var hashes: [Data] = []
    private(set) var itemOf: [Int32] = []
    private(set) var isSummary: [Bool] = []
    private(set) var penalties: [Double] = []
    /// Per meeting window, each speaker (an index into `speakerLabels`)
    /// with their word count; empty otherwise.
    private(set) var speakers: [[(label: Int32, words: Int32)]] = []
    /// Row of each passage's vector in `matrix`, or -1 when it has none.
    private(set) var vectorRow: [Int32] = []
    private(set) var positionByID: [Int64: Int32] = [:]

    /// Vectors in blocks of `blockRows` rows, so adding vectors never moves
    /// the ones already loaded (one growing array would be copied, and its
    /// old buffer kept by the allocator, at every doubling).
    private(set) var blocks: [[Float]] = []
    private(set) var matrixRows = 0
    /// 512 rows × 768 dims × 4 B = 1.5 MiB per block (down from 12 MiB at 4,096)
    /// so small/medium libraries don't over-reserve 10+ MiB per MCP helper.
    static let blockRows = 512
    private var rowByHash: [Data: Int32] = [:]
    /// Hashes the embedding process refused for good.
    private(set) var refused: Set<Data> = []

    /// Passages with a vector.
    private(set) var vectorCount = 0
    /// Passages with a vector or refused for good: nothing more to do.
    private(set) var doneCount = 0
    private var referencedRows = 0

    init(epoch: String, identityKey: String, dimensions: Int) {
        self.epoch = epoch
        self.identityKey = identityKey
        self.dimensions = dimensions
    }

    var passageCount: Int { ids.count }

    /// Vectors no passage uses any more (a passage changed or left) take
    /// more than half the matrix: load it again from scratch.
    var needsCompaction: Bool { matrixRows > 2 * referencedRows + 256 }

    /// Replaces the passage list; vectors already loaded are kept and
    /// matched by hash.
    mutating func setPassages(_ rows: [PassageRow], stamps: [String: Double]) {
        var fileIndex: [String: Int32] = [:]
        var itemIndex: [String: Int32] = [:]
        var labelIndex: [String: Int32] = [:]
        files = []
        fileStamps = []
        items = []
        speakerLabels = []
        ids = []
        hashes = []
        itemOf = []
        isSummary = []
        penalties = []
        speakers = []
        positionByID = [:]
        ids.reserveCapacity(rows.count)
        hashes.reserveCapacity(rows.count)
        itemOf.reserveCapacity(rows.count)
        isSummary.reserveCapacity(rows.count)
        penalties.reserveCapacity(rows.count)
        speakers.reserveCapacity(rows.count)
        positionByID.reserveCapacity(rows.count)
        for row in rows {
            let file: Int32
            if let known = fileIndex[row.filename] {
                file = known
            } else {
                file = Int32(files.count)
                fileIndex[row.filename] = file
                files.append(row.filename)
                fileStamps.append(stamps[row.filename] ?? -1)
            }
            let key = MeaningRanking.itemKey(kind: row.kind, filename: row.filename, entryId: row.entryId)
            let item: Int32
            if let known = itemIndex[key] {
                item = known
            } else {
                item = Int32(items.count)
                itemIndex[key] = item
                items.append(Item(
                    kind: row.kind, filename: row.filename, entryId: row.entryId, date: row.date,
                    datetime: row.datetime, file: file, key: key
                ))
            }
            positionByID[row.id] = Int32(ids.count)
            ids.append(row.id)
            hashes.append(row.hash)
            itemOf.append(item)
            isSummary.append(row.isSummary)
            penalties.append(MeaningPassageRules.shortPenalty(characters: row.characters))
            speakers.append(row.speakers.map { entry in
                if let known = labelIndex[entry.speaker] { return (known, Int32(entry.words)) }
                let index = Int32(speakerLabels.count)
                labelIndex[entry.speaker] = index
                speakerLabels.append(entry.speaker)
                return (index, Int32(entry.words))
            })
        }
    }

    /// Adds (or replaces) one vector by hash, copied straight from its
    /// stored Float32 bytes. A vector of the wrong size is ignored.
    mutating func addVector(hash: Data, bytes: UnsafeRawPointer?, count: Int, seq: Int64) {
        vectorSeq = max(vectorSeq, seq)
        let size = dimensions * MemoryLayout<Float>.stride
        guard dimensions > 0, let bytes, count == size else { return }
        let row: Int
        if let existing = rowByHash[hash] {
            row = Int(existing)
        } else {
            row = matrixRows
            rowByHash[hash] = Int32(row)
            if row % Self.blockRows == 0 {
                var block: [Float] = []
                block.reserveCapacity(Self.blockRows * dimensions)
                blocks.append(block)
            }
            blocks[blocks.count - 1].append(contentsOf: repeatElement(0, count: dimensions))
            matrixRows += 1
        }
        blocks[row / Self.blockRows].withUnsafeMutableBytes { raw in
            _ = memcpy(raw.baseAddress! + (row % Self.blockRows) * size, bytes, size)
        }
    }

    /// One dot product per stored vector row. Writes directly into one
    /// pre-allocated buffer instead of allocating and copying per block.
    func dots(_ query: [Float]) -> [Float] {
        guard matrixRows > 0, dimensions > 0, query.count == dimensions else { return [] }
        var out = [Float](repeating: 0, count: matrixRows)
        var offset = 0
        query.withUnsafeBufferPointer { q in
            out.withUnsafeMutableBufferPointer { o in
                for block in blocks {
                    let rows = block.count / dimensions
                    guard rows > 0 else { continue }
                    block.withUnsafeBufferPointer { m in
                        vDSP_mmul(
                            m.baseAddress!, 1,
                            q.baseAddress!, 1,
                            o.baseAddress! + offset, 1,
                            vDSP_Length(rows), 1, vDSP_Length(dimensions)
                        )
                    }
                    offset += rows
                }
            }
        }
        return out
    }

    mutating func setRefused(_ hashes: Set<Data>) {
        refused = hashes
    }

    /// Matches every passage to its vector row and recounts.
    mutating func resolve() {
        vectorRow = hashes.map { rowByHash[$0] ?? -1 }
        vectorCount = vectorRow.reduce(0) { $1 >= 0 ? $0 + 1 : $0 }
        doneCount = zip(vectorRow, hashes).reduce(0) { $1.0 >= 0 || refused.contains($1.1) ? $0 + 1 : $0 }
        referencedRows = Set(vectorRow.filter { $0 >= 0 }).count
    }

    /// Passage, done, and vector counts restricted to the currently enabled sources.
    func counts(for enabledKinds: Set<ContextKind>) -> (passages: Int, done: Int, vectors: Int) {
        if enabledKinds.contains(.meeting) && enabledKinds.contains(.dictation) && enabledKinds.contains(.writing) {
            return (passageCount, doneCount, vectorCount)
        }
        if enabledKinds.isEmpty {
            return (0, 0, 0)
        }
        var passages = 0
        var done = 0
        var vectors = 0
        for index in ids.indices {
            let itemIndex = Int(itemOf[index])
            guard itemIndex >= 0, itemIndex < items.count, enabledKinds.contains(items[itemIndex].kind) else { continue }
            passages += 1
            if vectorRow[index] >= 0 {
                vectors += 1
                done += 1
            } else if refused.contains(hashes[index]) {
                done += 1
            }
        }
        return (passages, done, vectors)
    }
}

// MARK: - MeaningStore Reads (any process)

// Reads of the meaning tables, by any helper process. Missing tables read as
// empty (or nil), never as an error. Kept alongside `MeaningSnapshot` so
// `MeaningStore.swift` stays within the file-size budget.

extension MeaningStore {
    /// Changes whenever any process writes the meaning tables; nil before
    /// the first pass created them.
    func generation() -> Int64? {
        queue.sync { metaValueLocked("generation").flatMap(Int64.init) }
    }

    /// Brings `snapshot` up to date with the tables in place, or loads it
    /// fresh when it is nil or from another copy of the tables. Only what
    /// changed is read: new vectors by write number, and the passage list
    /// (without text) only when passages were added or removed. Sets it to
    /// nil when the tables do not exist yet. `maxAttempts` refusals make a
    /// passage done for good. The caller must hold the only copy, so the
    /// vectors are never copied.
    func refresh(_ snapshot: inout MeaningSnapshot?, identity: String, dimensions: Int, maxAttempts: Int) {
        var working = snapshot
        snapshot = nil
        queue.sync {
            guard let db = connection() else { working = nil; return }
            // One read transaction, so the generation matches the rows.
            guard sqlite3_exec(db, "BEGIN DEFERRED", nil, nil, nil) == SQLITE_OK else { working = nil; return }
            defer { sqlite3_exec(db, "COMMIT", nil, nil, nil) }
            guard let generation = metaValueLocked("generation").flatMap(Int64.init),
                  let epoch = metaValueLocked("epoch") else { working = nil; return }
            if let current = working, current.epoch == epoch, current.identityKey == identity, current.generation == generation {
                return
            }
            let passagesGeneration = metaValueLocked("passages_generation").flatMap(Int64.init) ?? 0
            if let current = working,
               current.epoch != epoch || current.identityKey != identity || current.dimensions != dimensions || current.needsCompaction {
                working = nil
            }
            var next = working ?? MeaningSnapshot(epoch: epoch, identityKey: identity, dimensions: dimensions)
            working = nil
            do {
                if next.passagesGeneration != passagesGeneration {
                    next.setPassages(try passageRowsLocked(), stamps: try fileStampsLocked())
                    next.passagesGeneration = passagesGeneration
                }
                try rowsLocked(
                    "SELECT hash, vec, seq FROM meaning_vectors WHERE identity = ? AND seq > ? ORDER BY seq",
                    [.text(identity), .int(Int(next.vectorSeq))]
                ) { stmt in
                    next.addVector(
                        hash: Self.blob(stmt, 0), bytes: sqlite3_column_blob(stmt, 1),
                        count: Int(sqlite3_column_bytes(stmt, 1)), seq: sqlite3_column_int64(stmt, 2)
                    )
                }
                var refused: Set<Data> = []
                try rowsLocked(
                    "SELECT hash FROM meaning_refused WHERE identity = ? AND attempts >= ?",
                    [.text(identity), .int(maxAttempts)]
                ) { stmt in
                    refused.insert(Self.blob(stmt, 0))
                }
                next.setRefused(refused)
            } catch {
                return
            }
            next.resolve()
            next.synced = metaValueLocked("synced_at") != nil
            next.generation = generation
            working = next
        }
        snapshot = working
    }

    private func passageRowsLocked() throws -> [MeaningSnapshot.PassageRow] {
        var rows: [MeaningSnapshot.PassageRow] = []
        try rowsLocked(
            "SELECT id, kind, filename, entry_id, date, datetime, is_summary, chars, speakers, hash FROM meaning_passages ORDER BY id",
            []
        ) { stmt in
            rows.append(MeaningSnapshot.PassageRow(
                id: sqlite3_column_int64(stmt, 0),
                kind: ContextKind(rawValue: sqlColText(stmt, 1)) ?? .meeting,
                filename: sqlColText(stmt, 2),
                entryId: sqlColTextOptional(stmt, 3),
                date: sqlColText(stmt, 4),
                datetime: sqlColText(stmt, 5),
                isSummary: sqlite3_column_int64(stmt, 6) != 0,
                characters: Int(sqlite3_column_int64(stmt, 7)),
                speakers: sqlColTextOptional(stmt, 8).map(Self.decodeSpeakers) ?? [],
                hash: Self.blob(stmt, 9)
            ))
        }
        return rows
    }

    private func fileStampsLocked() throws -> [String: Double] {
        var stamps: [String: Double] = [:]
        try rowsLocked("SELECT filename, source_modified FROM meaning_files", []) { stmt in
            stamps[sqlColText(stmt, 0)] = sqlite3_column_double(stmt, 1)
        }
        return stamps
    }

    /// Ids of the passages whose text holds an FTS5 match expression.
    func passageIDs(matching expression: String) -> Set<Int64> {
        queue.sync {
            var ids: Set<Int64> = []
            try? rowsLocked("SELECT rowid FROM meaning_texts_fts WHERE meaning_texts_fts MATCH ?", [.text(expression)]) { stmt in
                ids.insert(sqlite3_column_int64(stmt, 0))
            }
            return ids
        }
    }

    /// Populates a flat `[UInt16]` term-bitmask array of length `ids.count` for
    /// `expressions` directly inside the SQLite step loop under one queue sync.
    func passageCoverageMasks(
        expressions: [String],
        ids: [Int64],
        positionByID: [Int64: Int32]
    ) -> [UInt16] {
        let count = ids.count
        guard count > 0, !expressions.isEmpty else { return [] }
        let firstID = ids[0]
        var contiguous = (ids[count - 1] &- firstID) == Int64(count - 1)
        if contiguous {
            for idx in 1..<count where ids[idx] != firstID &+ Int64(idx) {
                contiguous = false
                break
            }
        }
        return queue.sync {
            var masks = [UInt16](repeating: 0, count: count)
            for (index, expression) in expressions.prefix(SearchQuery.maxTerms).enumerated() {
                let bit: UInt16 = 1 << UInt16(index)
                try? rowsLocked("SELECT rowid FROM meaning_texts_fts WHERE meaning_texts_fts MATCH ?", [.text(expression)]) { stmt in
                    let rowID = sqlite3_column_int64(stmt, 0)
                    if contiguous {
                        let offset = rowID &- firstID
                        if offset >= 0, offset < Int64(count) { masks[Int(offset)] |= bit }
                    } else if let pos = positionByID[rowID] {
                        masks[Int(pos)] |= bit
                    }
                }
            }
            return masks
        }
    }

    /// What a result shows of a passage.
    struct PassageDetail: Equatable {
        let text: String
        let turns: [MeaningPassage.Turn]
        let label: String?
        let sourceAppName: String?
        let delivery: String?
    }

    /// The shown text of a few passages, by id. Ids no longer in the table
    /// are left out.
    func passageDetails(ids: [Int64]) -> [Int64: PassageDetail] {
        guard !ids.isEmpty else { return [:] }
        return queue.sync {
            var details: [Int64: PassageDetail] = [:]
            let placeholders = ids.map { _ in "?" }.joined(separator: ",")
            try? rowsLocked(
                "SELECT id, text, turns, label, app, delivery FROM meaning_texts WHERE id IN (\(placeholders))",
                ids.map { .int(Int($0)) }
            ) { stmt in
                details[sqlite3_column_int64(stmt, 0)] = PassageDetail(
                    text: sqlColText(stmt, 1),
                    turns: sqlColTextOptional(stmt, 2).map(Self.decodeTurns) ?? [],
                    label: sqlColTextOptional(stmt, 3),
                    sourceAppName: sqlColTextOptional(stmt, 4),
                    delivery: sqlColTextOptional(stmt, 5)
                )
            }
            return details
        }
    }
}
