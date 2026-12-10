import Darwin
import Foundation
import SQLite3
import TranscriptedCaptureKit

// MARK: - Read-only index inspection (`transcripted-mcp --inspect-index`)
//
// Gives the Transcripted app a complete, honest snapshot of what MCP watches,
// what is searchable (by exact words or by meaning), and what was skipped and
// why — without opening a write lock or starting the embedding server.

struct SearchIndexInspectSnapshot: Codable {
    let sources: MCPSearchSourcesConfig
    let smarterSearchModelInstalled: Bool
    let embeddingProgramInstalled: Bool
    let meaningState: String
    let embeddedPassages: Int
    let totalPassages: Int
    let embeddedFiles: Int
    let totalSearchableFiles: Int
    let indexDatabaseBytes: Int64
    let indexDatabasePath: String
    let lastIndexedAt: Double?
    let folders: [SearchInspectFolder]
    let searchableFiles: [SearchInspectFile]
    let skippedFiles: [SearchInspectSkippedFile]
}

struct SearchInspectFolder: Codable {
    let kind: String
    let label: String
    let path: String
    let exists: Bool
    let isLegacy: Bool
    let searchableCount: Int
    let skippedCount: Int
}

struct SearchInspectFile: Codable {
    let id: String
    let filename: String
    let title: String
    let kind: String
    let date: String
    let detail: String
    let path: String
    let folderPath: String
    let sizeBytes: Int64
    let enabled: Bool
    let indexState: String // "meaning" | "indexing" | "words" | "pending" | "excluded"
    /// Entries a dictation or writing day file holds now (from a fresh index
    /// row, or read from the file when the index is behind); nil for meetings
    /// and unreadable files. Additive: the app treats a missing key as unknown.
    var entryCount: Int? = nil
}

struct SearchInspectSkippedFile: Codable {
    let id: String
    let displayName: String
    let kind: String
    let path: String
    let folderPath: String
    let reason: String
    let actionable: Bool
}

enum SearchIndexInspector {
    /// Maximum nested `.md` files reported per folder when peeking one level
    /// into subdirectories, so inspecting a folder never crawls huge trees.
    private static let maxNestedSkippedPerFolder = 40

    static func inspect(
        directories: TranscriptedDataDirectories,
        supportRoot: URL,
        fileManager: FileManager = .default
    ) -> SearchIndexInspectSnapshot {
        let sources = MCPSearchSourcesConfig.load(supportRoot: supportRoot)
        let layout = EmbeddingLayout(supportRoot: supportRoot)
        let stateStore = EmbeddingStateStore(layout: layout)
        let availability = EmbeddingAvailabilityCheck.evaluate(layout: layout, store: stateStore)
        let modelInstalled = fileExistsWithExpectedSize(layout.modelURL, expectedBytes: layout.pin.bytes)
        let programInstalled = fileManager.isExecutableFile(atPath: layout.programURL.path)
        let meaningAvailable = modelInstalled && availability == .ready
        let identityKey = EmbeddingBackend.shared(supportRoot: supportRoot).identity.key

        let dbURL = directories.indexDir.appendingPathComponent("mcp_index.sqlite", isDirectory: false)
        let dbBytes = regularFileSize(at: dbURL) ?? 0
        let dbState = readDatabaseSnapshot(at: dbURL, identity: identityKey, enabledKinds: sources.enabledKinds)

        var seenSearchableStems: Set<String> = []
        var searchableFiles: [SearchInspectFile] = []
        var skippedFiles: [SearchInspectSkippedFile] = []
        var folders: [SearchInspectFolder] = []

        let groups: [(kind: String, label: String, dirs: [URL])] = [
            ("meeting", "Meetings", directories.meetingDirs),
            ("dictation", "Dictations", directories.dictationDirs),
            ("writing", "Writing", directories.writingDirs),
        ]

        var seenFolderPaths: Set<String> = []
        for group in groups {
            for (dirIndex, dirURL) in group.dirs.enumerated() {
                let normalizedDir = dirURL.standardizedFileURL.path
                guard seenFolderPaths.insert(normalizedDir).inserted else { continue }
                var isDir: ObjCBool = false
                let exists = fileManager.fileExists(atPath: normalizedDir, isDirectory: &isDir) && isDir.boolValue
                let isLegacy = dirIndex > 0

                guard exists else {
                    folders.append(SearchInspectFolder(
                        kind: group.kind,
                        label: isLegacy ? "\(group.label) (older location)" : group.label,
                        path: normalizedDir,
                        exists: false,
                        isLegacy: isLegacy,
                        searchableCount: 0,
                        skippedCount: 0
                    ))
                    continue
                }

                let scan = scanFolder(
                    dirURL,
                    expectedKind: group.kind,
                    sources: sources,
                    dbState: dbState,
                    meaningAvailable: meaningAvailable,
                    seenSearchableStems: &seenSearchableStems,
                    fileManager: fileManager
                )
                searchableFiles.append(contentsOf: scan.searchable)
                skippedFiles.append(contentsOf: scan.skipped)
                folders.append(SearchInspectFolder(
                    kind: group.kind,
                    label: isLegacy ? "\(group.label) (older location)" : group.label,
                    path: normalizedDir,
                    exists: true,
                    isLegacy: isLegacy,
                    searchableCount: scan.searchable.count,
                    skippedCount: scan.skipped.count
                ))
            }
        }

        searchableFiles.sort { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.filename > rhs.filename
        }
        skippedFiles.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

        let enabledFiles = searchableFiles.filter(\.enabled)
        let embeddedFiles = enabledFiles.filter { $0.indexState == "meaning" }.count

        let meaningState: String
        if !modelInstalled {
            meaningState = "model_not_installed"
        } else {
            switch availability {
            case .modelMissing:
                meaningState = "model_not_installed"
            case .programMissing, .unusable:
                meaningState = "unavailable"
            case .ready:
                if enabledFiles.isEmpty {
                    meaningState = "ready"
                } else if dbState.syncedAt != nil && dbState.totalPassages > 0 && dbState.donePassages >= dbState.totalPassages && embeddedFiles >= enabledFiles.count {
                    meaningState = "ready"
                } else if dbState.syncedAt != nil && dbState.totalPassages == 0 && embeddedFiles == 0 && dbState.indexedFileCount > 0 {
                    meaningState = "ready"
                } else {
                    meaningState = "indexing"
                }
            }
        }

        return SearchIndexInspectSnapshot(
            sources: sources,
            smarterSearchModelInstalled: modelInstalled,
            embeddingProgramInstalled: programInstalled,
            meaningState: meaningState,
            embeddedPassages: dbState.donePassages,
            totalPassages: dbState.totalPassages,
            embeddedFiles: embeddedFiles,
            totalSearchableFiles: enabledFiles.count,
            indexDatabaseBytes: dbBytes,
            indexDatabasePath: dbURL.path,
            lastIndexedAt: dbState.syncedAt ?? fileModDate(at: dbURL),
            folders: folders,
            searchableFiles: searchableFiles,
            skippedFiles: skippedFiles
        )
    }

    // MARK: - Folder scanning

    private static func scanFolder(
        _ directory: URL,
        expectedKind: String,
        sources: MCPSearchSourcesConfig,
        dbState: DatabaseSnapshot,
        meaningAvailable: Bool,
        seenSearchableStems: inout Set<String>,
        fileManager: FileManager
    ) -> (searchable: [SearchInspectFile], skipped: [SearchInspectSkippedFile]) {
        let root = directory.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let folderPath = directory.standardizedFileURL.path
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], [])
        }

        var searchable: [SearchInspectFile] = []
        var skipped: [SearchInspectSkippedFile] = []
        var nestedSkippedCount = 0

        for url in entries {
            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])

            if values?.isSymbolicLink == true {
                if url.pathExtension.lowercased() == "md" {
                    skipped.append(SearchInspectSkippedFile(
                        id: url.standardizedFileURL.path,
                        displayName: name,
                        kind: expectedKind,
                        path: url.standardizedFileURL.path,
                        folderPath: folderPath,
                        reason: "Shortcut to a file elsewhere",
                        actionable: false
                    ))
                }
                continue
            }

            if values?.isDirectory == true {
                // Skip known audio asset folders; peek one level for stray `.md` notes
                // so users understand why nested Markdown isn't searchable.
                guard !name.hasSuffix("_audio"), name != "audio", nestedSkippedCount < maxNestedSkippedPerFolder else { continue }
                if let subEntries = try? fileManager.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for sub in subEntries where nestedSkippedCount < maxNestedSkippedPerFolder {
                        guard sub.pathExtension.lowercased() == "md" else { continue }
                        let subValues = try? sub.resourceValues(forKeys: [.isRegularFileKey])
                        guard subValues?.isRegularFile == true else { continue }
                        nestedSkippedCount += 1
                        skipped.append(SearchInspectSkippedFile(
                            id: sub.standardizedFileURL.path,
                            displayName: "\(name)/\(sub.lastPathComponent)",
                            kind: expectedKind,
                            path: sub.standardizedFileURL.path,
                            folderPath: folderPath,
                            reason: "In a subfolder — move up a level",
                            actionable: true
                        ))
                    }
                }
                continue
            }

            guard values?.isRegularFile == true else { continue }

            // Only Markdown files are candidates; ignore audio/json/system files.
            guard url.pathExtension.lowercased() == "md" else { continue }
            if url.pathExtension != "md" {
                skipped.append(SearchInspectSkippedFile(
                    id: url.standardizedFileURL.path,
                    displayName: name,
                    kind: expectedKind,
                    path: url.standardizedFileURL.path,
                    folderPath: folderPath,
                    reason: "Ends in .MD — rename to .md",
                    actionable: true
                ))
                continue
            }

            let sizeBytes = Int64(values?.fileSize ?? 0)
            if sizeBytes > CaptureFileLimits.maxTranscriptBytes {
                skipped.append(SearchInspectSkippedFile(
                    id: url.standardizedFileURL.path,
                    displayName: name,
                    kind: expectedKind,
                    path: url.standardizedFileURL.path,
                    folderPath: folderPath,
                    reason: "Over 16 MB limit",
                    actionable: true
                ))
                continue
            }

            let stem = url.deletingPathExtension().lastPathComponent
            if stem.hasSuffix(".summary") {
                skipped.append(SearchInspectSkippedFile(
                    id: url.standardizedFileURL.path,
                    displayName: name,
                    kind: expectedKind,
                    path: url.standardizedFileURL.path,
                    folderPath: folderPath,
                    reason: "Old summary (already in the meeting)",
                    actionable: false
                ))
                continue
            }

            // Containment check against the already-resolved folder root
            // (avoids re-resolving the folder path for every file).
            let safeURL = url.resolvingSymlinksInPath().standardizedFileURL
            guard safeURL.path.hasPrefix(rootPrefix) else {
                skipped.append(SearchInspectSkippedFile(
                    id: url.standardizedFileURL.path,
                    displayName: name,
                    kind: expectedKind,
                    path: url.standardizedFileURL.path,
                    folderPath: folderPath,
                    reason: "Points outside this folder",
                    actionable: true
                ))
                continue
            }

            let modDate = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let dbEntry = dbState.files[stem]
            let lexicalFresh = dbEntry.map { abs($0.modified - modDate) <= 1.0 } ?? false

            let classified = classifyAndExtractTitle(
                url: safeURL,
                stem: stem,
                dbEntry: lexicalFresh ? dbEntry : nil
            )
            guard let artifactKind = classified.kind else {
                skipped.append(SearchInspectSkippedFile(
                    id: safeURL.path,
                    displayName: name,
                    kind: expectedKind,
                    path: safeURL.path,
                    folderPath: folderPath,
                    reason: "Not a Transcripted file",
                    actionable: false
                ))
                continue
            }

            let kindKey: String
            let contextKind: ContextKind
            switch artifactKind {
            case .meeting:
                kindKey = "meeting"
                contextKind = .meeting
            case .dictationDay:
                kindKey = "dictation"
                contextKind = .dictation
            case .writingDay:
                kindKey = "writing"
                contextKind = .writing
            }
            if folderPath == root.path, expectedKind != kindKey {
                if seenSearchableStems.contains(stem) { continue }
            }

            guard seenSearchableStems.insert(stem).inserted else {
                skipped.append(SearchInspectSkippedFile(
                    id: safeURL.path,
                    displayName: name,
                    kind: kindKey,
                    path: safeURL.path,
                    folderPath: folderPath,
                    reason: "Duplicate file name",
                    actionable: false
                ))
                continue
            }

            let enabled = sources.includes(contextKind)
            let meaningEntry = dbState.meaningByFile[stem]

            let indexState: String
            if !enabled {
                indexState = "excluded"
            } else if let dbEntry {
                if meaningAvailable,
                   lexicalFresh,
                   let meaningEntry,
                   abs(meaningEntry.sourceModified - dbEntry.modified) < 0.001,
                   meaningEntry.totalPassages == 0 || meaningEntry.donePassages >= meaningEntry.totalPassages {
                    indexState = "meaning"
                } else if meaningAvailable {
                    indexState = "indexing"
                } else {
                    indexState = lexicalFresh ? "words" : "pending"
                }
            } else {
                indexState = "pending"
            }

            // Counts trust the row only under the indexer's own change test
            // (TranscriptIndex re-reads past 1 ms), so an entry appended within
            // a second of indexing is still counted.
            let countFresh = dbEntry.map { abs($0.modified - modDate) <= 0.001 } ?? false
            let entryCount = currentEntryCount(
                url: safeURL,
                kind: artifactKind,
                freshEntry: countFresh ? dbEntry : nil
            )
            let display = displayTitleAndDetail(
                stem: stem,
                kind: artifactKind,
                dbEntry: dbEntry,
                entryCount: entryCount,
                parsedTitle: classified.title
            )

            searchable.append(SearchInspectFile(
                id: safeURL.path,
                filename: stem,
                title: display.title,
                kind: kindKey,
                date: display.date,
                detail: display.detail,
                path: safeURL.path,
                folderPath: folderPath,
                sizeBytes: sizeBytes,
                enabled: enabled,
                indexState: indexState,
                entryCount: entryCount
            ))
        }

        return (searchable, skipped)
    }

    /// Classifies a file and (for meetings without a cached SQLite title) reads
    /// its YAML frontmatter title in at most one bounded 8 KiB file read
    /// (falling back to 512 KiB only for unusually large speaker frontmatter).
    private static func classifyAndExtractTitle(
        url: URL,
        stem: String,
        dbEntry: DatabaseSnapshot.FileInfo?
    ) -> (kind: ContextArtifactKind?, title: String?) {
        if let dbEntry {
            if dbEntry.kind != .meeting || (dbEntry.title != nil && !(dbEntry.title?.isEmpty ?? true)) {
                return (dbEntry.kind, dbEntry.title)
            }
            // Fresh meeting in SQLite without a summary title: read 8 KiB once for frontmatter title.
            let title = readFrontmatterPrefix(of: url, maxBytes: 8_192).flatMap {
                CaptureMarkdown.displayTitle(from: $0)
            }
            return (.meeting, title)
        }

        if stem.hasPrefix(CaptureMarkdown.writingDayFilenamePrefix) {
            return (.writingDay, nil)
        }
        if stem.hasPrefix(CaptureMarkdown.dictationDayFilenamePrefix) {
            return (.dictationDay, nil)
        }

        guard let head = readFrontmatterHead(of: url) else {
            return (nil, nil)
        }
        guard head.hasPrefix("---\n") && head.contains("\n---\n") else {
            return (nil, nil)
        }
        let values = CaptureMarkdownParser.parseFrontmatter(from: head)?.values
        switch values?["capture_type"] {
        case CaptureMarkdownKind.writingDay.rawValue:
            return (.writingDay, nil)
        case CaptureMarkdownKind.dictationDay.rawValue:
            return (.dictationDay, nil)
        default:
            return (.meeting, CaptureMarkdown.displayTitle(from: head))
        }
    }

    /// Entries a dictation or writing day file holds right now. A fresh index
    /// row already knows; a day file that changed since it was indexed, or was
    /// never indexed, is parsed the same way the indexer reads it, so the
    /// Agents page never shows an old count or falls back to counting days.
    private static func currentEntryCount(
        url: URL,
        kind: ContextArtifactKind,
        freshEntry: DatabaseSnapshot.FileInfo?
    ) -> Int? {
        guard kind != .meeting else { return nil }
        if let count = freshEntry?.entryCount { return count }
        guard let content = CaptureMarkdown.readBoundedContents(of: url) else { return nil }
        switch kind {
        case .dictationDay:
            return CaptureMarkdownParser.parseDictationDay(from: content, markdownURL: url)?.entryCount
        case .writingDay:
            return CaptureMarkdownParser.parseWritingDay(from: content, markdownURL: url)?.entryCount
        case .meeting:
            return nil
        }
    }

    // MARK: - Human display formatting

    private static func displayTitleAndDetail(
        stem: String,
        kind: ContextArtifactKind,
        dbEntry: DatabaseSnapshot.FileInfo?,
        entryCount: Int?,
        parsedTitle: String?
    ) -> (title: String, date: String, detail: String) {
        switch kind {
        case .meeting:
            let date = dbEntry?.date ?? extractLeadingDate(from: stem) ?? ""
            let title: String
            if let dbTitle = dbEntry?.title, !dbTitle.isEmpty {
                title = dbTitle
            } else if let parsedTitle, !parsedTitle.isEmpty {
                title = parsedTitle
            } else {
                title = TranscriptLoader.fallbackMeetingTitle(forFilename: stem)
            }
            let detail = formatShortDate(date) ?? date
            return (title, date, detail)

        case .dictationDay:
            let date = dbEntry?.date ?? stem.replacingOccurrences(of: "Dictations_", with: "")
            let short = formatShortDate(date) ?? date
            let count = entryCount
            let detail = count.map { $0 == 1 ? "1 note" : "\($0) notes" } ?? short
            return ("\(short) Dictations", date, detail)

        case .writingDay:
            let date = dbEntry?.date ?? stem.replacingOccurrences(of: "Writing_", with: "")
            let short = formatShortDate(date) ?? date
            let count = entryCount
            let detail = count.map { $0 == 1 ? "1 note" : "\($0) notes" } ?? short
            return ("\(short) Writing", date, detail)
        }
    }

    /// Reads 8 KiB first (covering 99%+ of files); only expands up to the
    /// 512 KiB classification window when frontmatter started with `---\n`
    /// without a closing fence yet.
    private static func readFrontmatterHead(of url: URL) -> String? {
        guard let initial = readFrontmatterPrefix(of: url, maxBytes: 8_192) else { return nil }
        guard initial.hasPrefix("---\n") else { return initial }
        if initial.contains("\n---\n") { return initial }
        return readFrontmatterPrefix(of: url, maxBytes: CaptureFileLimits.classificationPrefixBytes)
    }

    private static func readFrontmatterPrefix(of url: URL, maxBytes: Int) -> String? {
        autoreleasepool {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: maxBytes), !data.isEmpty else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private static func extractLeadingDate(from stem: String) -> String? {
        let candidates = [stem, stem.replacingOccurrences(of: "Call_", with: "")]
        for candidate in candidates {
            guard candidate.count >= 10 else { continue }
            let prefix = String(candidate.prefix(10))
            let parts = prefix.split(separator: "-")
            if parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
               parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
                return prefix
            }
        }
        return nil
    }

    private static func formatShortDate(_ isoDate: String) -> String? {
        let parts = isoDate.split(separator: "-")
        guard parts.count == 3,
              let month = Int(parts[1]), (1...12).contains(month),
              let day = Int(parts[2]), (1...31).contains(day) else {
            return nil
        }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        return "\(months[month - 1]) \(day)"
    }

    // MARK: - Read-only SQLite snapshot

    private struct DatabaseSnapshot {
        struct FileInfo {
            let kind: ContextArtifactKind
            let date: String
            let modified: Double
            let entryCount: Int?
            let title: String?
        }

        struct MeaningFileInfo {
            let sourceModified: Double
            let totalPassages: Int
            let donePassages: Int
        }

        var files: [String: FileInfo] = [:]
        var meaningByFile: [String: MeaningFileInfo] = [:]
        var totalPassages: Int = 0
        var donePassages: Int = 0
        var syncedAt: Double?
        var indexedFileCount: Int { files.count }
    }

    private static func readDatabaseSnapshot(
        at dbURL: URL,
        identity: String,
        enabledKinds: Set<ContextKind>
    ) -> DatabaseSnapshot {
        var snapshot = DatabaseSnapshot()
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return snapshot }

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return snapshot
        }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "PRAGMA busy_timeout=1000", nil, nil, nil)

        // Meetings + cached title from meeting_summary_documents if present
        queryRows(db, sql: """
            SELECT m.filename, m.date, m.json_modified_at, s.title
            FROM meetings m
            LEFT JOIN meeting_summary_documents s ON s.filename = m.filename
            """) { stmt in
            let filename = sqlColText(stmt, 0)
            let date = sqlColText(stmt, 1)
            let modified = sqlite3_column_double(stmt, 2)
            let rawTitle = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
            let title = rawTitle?.split(separator: "\n", maxSplits: 1).first.map(String.init)
            snapshot.files[filename] = .init(kind: .meeting, date: date, modified: modified, entryCount: nil, title: title)
        }

        queryRows(db, sql: "SELECT filename, date, json_modified_at, entry_count FROM dictation_days") { stmt in
            snapshot.files[sqlColText(stmt, 0)] = .init(
                kind: .dictationDay,
                date: sqlColText(stmt, 1),
                modified: sqlite3_column_double(stmt, 2),
                entryCount: Int(sqlite3_column_int64(stmt, 3)),
                title: nil
            )
        }

        queryRows(db, sql: "SELECT filename, date, json_modified_at, entry_count FROM writing_days") { stmt in
            snapshot.files[sqlColText(stmt, 0)] = .init(
                kind: .writingDay,
                date: sqlColText(stmt, 1),
                modified: sqlite3_column_double(stmt, 2),
                entryCount: Int(sqlite3_column_int64(stmt, 3)),
                title: nil
            )
        }

        // Meaning index tables are optional (absent before first meaning pass).
        queryRows(db, sql: "SELECT value FROM meaning_meta WHERE key = 'synced_at'") { stmt in
            snapshot.syncedAt = Double(sqlColText(stmt, 0))
        }

        var sourceModifiedByFile: [String: Double] = [:]
        queryRows(db, sql: "SELECT filename, source_modified FROM meaning_files") { stmt in
            sourceModifiedByFile[sqlColText(stmt, 0)] = sqlite3_column_double(stmt, 1)
        }

        // Per-file passage + embedded count for the active model identity,
        // totaling only enabled sources for overall progress.
        let allowedKindStrings = Set(enabledKinds.filter { $0 != .all }.map(\.rawValue))
        queryRows(
            db,
            sql: """
                SELECT p.filename,
                       p.kind,
                       COUNT(*) AS total,
                       SUM(CASE
                           WHEN v.hash IS NOT NULL OR COALESCE(r.attempts, 0) >= 3 THEN 1
                           ELSE 0
                       END) AS done
                FROM meaning_passages p
                LEFT JOIN meaning_vectors v ON v.hash = p.hash AND v.identity = ?
                LEFT JOIN meaning_refused r ON r.hash = p.hash AND r.identity = ?
                GROUP BY p.filename, p.kind
                """,
            bindings: [.text(identity), .text(identity)]
        ) { stmt in
            let filename = sqlColText(stmt, 0)
            let kind = sqlColText(stmt, 1)
            let total = Int(sqlite3_column_int64(stmt, 2))
            let done = Int(sqlite3_column_int64(stmt, 3))
            if allowedKindStrings.contains(kind) {
                snapshot.totalPassages += total
                snapshot.donePassages += done
            }
            snapshot.meaningByFile[filename] = .init(
                sourceModified: sourceModifiedByFile[filename] ?? 0,
                totalPassages: total,
                donePassages: done
            )
        }

        // Files in meaning_files with 0 passages (e.g. very short captures) count as synced.
        for (filename, stamp) in sourceModifiedByFile where snapshot.meaningByFile[filename] == nil {
            snapshot.meaningByFile[filename] = .init(sourceModified: stamp, totalPassages: 0, donePassages: 0)
        }

        return snapshot
    }

    private static func queryRows(
        _ db: OpaquePointer,
        sql: String,
        bindings: [SQLBinding] = [],
        row: (OpaquePointer) -> Void
    ) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            return
        }
        defer { sqlite3_finalize(stmt) }
        for (i, binding) in bindings.enumerated() {
            sqlBind(stmt: stmt, index: Int32(i + 1), value: binding)
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            row(stmt)
        }
    }

    private static func fileExistsWithExpectedSize(_ url: URL, expectedBytes: Int64) -> Bool {
        regularFileSize(at: url) == expectedBytes
    }

    private static func regularFileSize(at url: URL) -> Int64? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int64(info.st_size)
    }

    private static func fileModDate(at url: URL) -> Double? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return Double(info.st_mtimespec.tv_sec)
    }
}
