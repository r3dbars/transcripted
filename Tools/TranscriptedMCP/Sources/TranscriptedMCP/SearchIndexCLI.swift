import Darwin
import Foundation
import TranscriptedCaptureKit

// MARK: - Non-stdio CLI commands for the Transcripted app's Search tab
//
// - `--inspect-index`    Read-only JSON snapshot (no write locks, no llama-server).
// - `--index-now`        One-shot lexical reconcile + EmbeddingGemma 2 indexing pass
//                        streaming compact NDJSON progress lines, then exiting.
// - `--compare-search`   Runs exact-word search and hybrid meaning search side by
//                        side against the user's real library and prints JSON.
//                        Reads the query from stdin (or optional argv fallback) so
//                        raw search text stays out of process arguments.
//
// All three suppress stderr chatter so stdout carries clean machine-readable JSON,
// and never log queries, transcript text, titles, or file paths.

struct SearchCompareHit: Codable, Equatable {
    let kind: String
    let title: String
    let filename: String
    let entryId: String?
    let date: String
    let quote: String
}

struct SearchCompareResponse: Codable, Equatable {
    let query: String
    let smarterSearchAvailable: Bool
    let meaningState: String
    let wordsOnly: [SearchCompareHit]
    let withSmarterSearch: [SearchCompareHit]?
}

private struct IndexNowEvent: Encodable {
    let event: String
    let state: String?
    let done: Int?
    let total: Int?
}

enum SearchIndexCLI {
    private static let maxStdinQueryBytes = 4_096

    static func readQueryFromStdin() -> String {
        guard let data = try? FileHandle.standardInput.read(upToCount: maxStdinQueryBytes), !data.isEmpty else {
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func runInspectIndex(supportRoot: URL) throws {
        let directories = TranscriptedDataDirectories.resolve()
        let snapshot = withLogsSuppressed {
            SearchIndexInspector.inspect(directories: directories, supportRoot: supportRoot)
        }
        try writeCompactJSONLine(snapshot)
    }

    static func runIndexNow(supportRoot: URL) async throws {
        let directories = TranscriptedDataDirectories.resolve()
        for directory in directories.directoriesToCreate {
            if !FileManager.default.fileExists(atPath: directory.path) {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }

        let sourcesLoader = MCPSearchSourcesLoader(supportRoot: supportRoot)
        let meetingDirs = directories.meetingDirs

        let index = try withLogsSuppressed {
            try TranscriptIndex(
                indexDir: directories.indexDir,
                embedder: EmbeddingBackend.shared(supportRoot: supportRoot),
                meetingTitle: { frontmatterMeetingTitle(for: $0, meetingDirs: meetingDirs) },
                enabledKinds: { sourcesLoader.current().enabledKinds }
            )
        }

        withLogsSuppressed {
            do {
                try index.reconcile(
                    meetingDirs: directories.meetingDirs,
                    dictationDirs: directories.dictationDirs,
                    writingDirs: directories.writingDirs
                )
            } catch is MCPReconcileFileFailures {
                // One unparseable capture must not stop indexing the rest.
            } catch {
                // Best-effort reconcile; meaning state below will reflect what's ready.
            }
        }

        emitLine(IndexNowEvent(event: "reconciled", state: nil, done: nil, total: nil))

        guard let meaning = index.meaning else {
            emitLine(IndexNowEvent(event: "done", state: "unavailable", done: nil, total: nil))
            Darwin.exit(1)
        }

        var passResult: MeaningSearch.PassResult = .lockBusy
        for attempt in 0..<6 {
            passResult = await meaning.indexNow(onProgress: { done, total in
                emitLine(IndexNowEvent(event: "progress", state: "indexing", done: done, total: total))
            })
            if passResult != .lockBusy || Task.isCancelled {
                break
            }
            if attempt < 5 {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }

        let finalState = meaning.state()
        let enabledKinds = sourcesLoader.current().enabledKinds
        let counts: (done: Int?, total: Int?) = {
            switch finalState {
            case .indexing(let done, let total, _):
                return (done, total)
            case .ready:
                if let progress = try? meaning.store.passageProgress(
                    identity: meaning.identity.key,
                    maxAttempts: meaning.settings.refusalAttempts,
                    enabledKinds: enabledKinds
                ) {
                    return (progress.embedded, progress.total)
                }
                return (nil, nil)
            case .modelMissing, .unavailable:
                return (nil, nil)
            }
        }()

        let terminalState: String
        switch passResult {
        case .complete:
            terminalState = finalState.statusValue
        case .lockBusy:
            terminalState = "busy"
        case .failed:
            terminalState = "failed"
        case .notReady:
            terminalState = finalState.statusValue
        }

        emitLine(IndexNowEvent(event: "done", state: terminalState, done: counts.done, total: counts.total))
        if passResult == .failed || passResult == .notReady {
            Darwin.exit(1)
        }
    }

    static func runCompareSearch(query: String, supportRoot: URL) throws {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let directories = TranscriptedDataDirectories.resolve()
        let sources = MCPSearchSourcesConfig.load(supportRoot: supportRoot)

        let response = try withLogsSuppressed { () -> SearchCompareResponse in
            guard !trimmed.isEmpty, !sources.enabledKinds.isEmpty else {
                return SearchCompareResponse(
                    query: trimmed,
                    smarterSearchAvailable: false,
                    meaningState: "unavailable",
                    wordsOnly: [],
                    withSmarterSearch: nil
                )
            }

            let meetingDirs = directories.meetingDirs
            let embedder = EmbeddingBackend.shared(supportRoot: supportRoot)
            let index = try openIndexForCompare(
                directories: directories,
                embedder: embedder,
                meetingDirs: meetingDirs,
                enabledKinds: sources.enabledKinds
            )

            let comparison = try index.compareSearchContext(
                query: trimmed,
                maxItems: 5,
                snippetsPerItem: 1,
                enabledKinds: sources.enabledKinds
            )

            var lexicalResults = comparison.lexical.results
            hydrateTitles(&lexicalResults, meetingDirs: meetingDirs)

            var hybridHits: [SearchCompareHit]?
            if var hybrid = comparison.hybrid {
                hydrateTitles(&hybrid.results, meetingDirs: meetingDirs)
                hybridHits = hybrid.results.map(makeHit)
            }

            let stateValue = comparison.meaningState?.statusValue ?? "unavailable"
            return SearchCompareResponse(
                query: trimmed,
                smarterSearchAvailable: comparison.semanticReady,
                meaningState: stateValue,
                wordsOnly: lexicalResults.map(makeHit),
                withSmarterSearch: hybridHits
            )
        }

        try writeCompactJSONLine(response)
    }

    /// Opens the SQLite index read-only (no `setup.lock`, no `PRAGMA quick_check`,
    /// no DDL) whenever an already-populated database exists. Falls back to the
    /// standard read-write setup + incremental reconcile only when the database is
    /// missing or empty while capture files exist on disk.
    private static func openIndexForCompare(
        directories: TranscriptedDataDirectories,
        embedder: any PassageEmbedding,
        meetingDirs: [URL],
        enabledKinds: Set<ContextKind>
    ) throws -> TranscriptIndex {
        if let readOnly = TranscriptIndex(
            readOnlyIndexDir: directories.indexDir,
            embedder: embedder,
            meetingTitle: { frontmatterMeetingTitle(for: $0, meetingDirs: meetingDirs) },
            enabledKinds: { enabledKinds }
        ) {
            if let counts = try? readOnly.counts(),
               (counts.meetings + counts.dictationDays + counts.writingDays) > 0 || !hasAnyMarkdown(in: directories) {
                return readOnly
            }
        }

        for directory in directories.directoriesToCreate {
            if !FileManager.default.fileExists(atPath: directory.path) {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }

        let writable = try TranscriptIndex(
            indexDir: directories.indexDir,
            embedder: embedder,
            meetingTitle: { frontmatterMeetingTitle(for: $0, meetingDirs: meetingDirs) },
            enabledKinds: { enabledKinds }
        )
        do {
            try writable.reconcile(
                meetingDirs: directories.meetingDirs,
                dictationDirs: directories.dictationDirs,
                writingDirs: directories.writingDirs
            )
        } catch is MCPReconcileFileFailures {
            // Continue with whatever indexed cleanly.
        }
        return writable
    }

    private static func hasAnyMarkdown(in directories: TranscriptedDataDirectories) -> Bool {
        let fm = FileManager.default
        for directory in directories.watchedDirectories {
            guard let items = try? fm.contentsOfDirectory(atPath: directory.path) else { continue }
            if items.contains(where: { $0.hasSuffix(".md") && !$0.hasSuffix(".summary.md") }) {
                return true
            }
        }
        return false
    }

    private static func hydrateTitles(_ groups: inout [ContextSearchGroup], meetingDirs: [URL]) {
        let meetingNames = groups.filter { $0.kind == .meeting }.map(\.filename)
        let titles = frontmatterMeetingTitles(for: meetingNames, meetingDirs: meetingDirs)
        for i in groups.indices where groups[i].kind == .meeting {
            groups[i].title = titles[groups[i].filename] ?? TranscriptLoader.fallbackMeetingTitle(forFilename: groups[i].filename)
        }
    }

    private static func makeHit(_ group: ContextSearchGroup) -> SearchCompareHit {
        let rawQuote = group.snippets.first?.text ?? ""
        let trimmed = rawQuote.trimmingCharacters(in: .whitespacesAndNewlines)
        let quote = trimmed.count > 180 ? String(trimmed.prefix(179)) + "…" : trimmed
        return SearchCompareHit(
            kind: group.kind.rawValue,
            title: group.title,
            filename: group.filename,
            entryId: group.entryId,
            date: group.date,
            quote: quote
        )
    }

    private static func writeCompactJSONLine<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    private static func emitLine<T: Encodable>(_ value: T) {
        try? writeCompactJSONLine(value)
    }
}
