import Foundation
import MCP

@main
struct TranscriptedMCP {
    static let serverVersion = MCPBuildVersion.value

    static func main() async throws {
        let startupStartedAt = ProcessInfo.processInfo.systemUptime

        if CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("-h") {
            print(Self.helpText)
            return
        }

        if CommandLine.arguments.contains("--version") {
            print("transcripted-mcp \(serverVersion)")
            return
        }

        if CommandLine.arguments.contains("--self-test") {
            try runSelfTest()
            return
        }

        let directories = TranscriptedDataDirectories.resolve()

        log("Starting transcripted-mcp v\(serverVersion)")

        var createdDirectoryCount = 0
        for directory in directories.directoriesToCreate {
            if !FileManager.default.fileExists(atPath: directory.path) {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                createdDirectoryCount += 1
            }
        }
        if createdDirectoryCount > 0 {
            log("Created missing MCP data directories (count_bucket=\(MCPLogPrivacy.countBucket(createdDirectoryCount)))")
        }

        // Create and populate index
        let index: TranscriptIndex
        do {
            // On-device semantic search. NLEmbedding ships with macOS (no bundled
            // model, no download); when its language assets are missing the
            // provider reports unavailable and search stays lexical-only.
            let embeddingProvider = NLEmbeddingProvider()
            if embeddingProvider.isAvailable {
                log("Semantic search enabled (\(embeddingProvider.modelID), dim \(embeddingProvider.dimension))")
            } else {
                log("Semantic search unavailable on this host; using lexical search only")
            }
            index = try TranscriptIndex(indexDir: directories.indexDir, embeddingProvider: embeddingProvider)
        } catch {
            log("MCP startup failed during lexical index preparation")
            throw error
        }

        // Snapshot each directory before initial indexing. Changes during that
        // pass remain visible to the watcher's first catch-up scan.
        let watchers = directories.watchedDirectories.enumerated().map { offset, directory in
            // One watcher retries a deferred semantic pass on its timer, so a
            // quiet library still leaves lexical-only mode once the lock frees.
            FileWatcher(
                directory: directory,
                onPeriodicTick: offset == 0 ? { index.reconcileEmbeddingsIfModelPending() } : nil
            ) {
                do {
                    try index.reconcile(
                        meetingDirs: directories.meetingDirs,
                        dictationDirs: directories.dictationDirs,
                        writingDirs: directories.writingDirs
                    )
                } catch {
                    log("Failed to reconcile the watched capture index")
                }
            }
        }
        do {
            try MCPStartupIndexing.prepareForAttach(
                index: index,
                meetingDirs: directories.meetingDirs,
                dictationDirs: directories.dictationDirs,
                writingDirs: directories.writingDirs
            )
            log(MCPStartupDiagnostics.message(
                phase: .lexicalIndexReady,
                elapsedSeconds: ProcessInfo.processInfo.systemUptime - startupStartedAt
            ))
        } catch {
            log("MCP startup failed during lexical index preparation")
            throw error
        }
        watchers.forEach { $0.start() }

        // Create MCP server
        let server = Server(
            name: "transcripted",
            version: serverVersion,
            title: "Transcripted",
            instructions: ServerInstructions.text,
            capabilities: .init(
                tools: .init(listChanged: false)
            )
        )

        // `status` reports meaning search as loading until the start-up pass
        // below finishes.
        if index.embeddingStore != nil {
            SemanticStartupTracker.shared.begin()
        }

        await registerToolHandlers(server: server, index: index, directories: directories)

        // Start stdio transport
        let transport = CompanionTransport()
        try await server.start(transport: transport)
        log(MCPStartupDiagnostics.message(
            phase: .transportReady,
            elapsedSeconds: ProcessInfo.processInfo.systemUptime - startupStartedAt
        ))

        if index.embeddingStore != nil {
            Task.detached(priority: .utility) {
                let semanticStartedAt = ProcessInfo.processInfo.systemUptime
                log(MCPStartupDiagnostics.message(phase: .semanticIndexStarted, elapsedSeconds: 0))
                MCPStartupIndexing.completeAfterAttach(index: index)
                SemanticStartupTracker.shared.finish()
                log(MCPStartupDiagnostics.message(
                    phase: .semanticIndexReady,
                    elapsedSeconds: ProcessInfo.processInfo.systemUptime - semanticStartedAt
                ))
            }
        }

        await server.waitUntilCompleted()

        watchers.forEach { $0.stop() }
        log("MCP server stopped")
    }

    private static let helpText = """
    OVERVIEW: Local read-only MCP server for Transcripted meetings, dictations, and writing.

    USAGE: transcripted-mcp [--self-test] [--version] [--help]

    OPTIONS:
      --self-test   Verify directory resolution and SQLite indexing, then exit.
      --version     Show the version.
      -h, --help    Show help information.

    ENVIRONMENT:
      TRANSCRIPTED_DATA_DIR         Shared root with meetings/, dictations/, and writing/.
      TRANSCRIPTED_MEETINGS_DIR     Meeting directory override.
      TRANSCRIPTED_DICTATIONS_DIR   Dictation directory override.
      TRANSCRIPTED_WRITING_DIR      Writing directory override.
      TRANSCRIPTED_INDEX_DIR        SQLite index directory override.
      TRANSCRIPTED_MCP_DISABLE_ANALYTICS  Set to 1 to send no anonymous query analytics.
    """

    private static func runSelfTest() throws {
        let directories = TranscriptedDataDirectories.resolve()

        for directory in directories.directoriesToCreate {
            if !FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }

        try withLogsSuppressed {
            let index = try TranscriptIndex(indexDir: directories.indexDir)
            do {
                try index.reconcile(
                    meetingDirs: directories.meetingDirs,
                    dictationDirs: directories.dictationDirs,
                    writingDirs: directories.writingDirs
                )
            } catch is MCPReconcileFileFailures {
                // The index opened and every other file indexed; the server
                // would start fine. One bad meeting file must not fail the
                // self-test that "Connect Claude Desktop" runs.
            }
        }

        let result = TranscriptedMCPSelfTestResult(
            ok: true,
            meetingsDirectory: directories.meetingsDir.path,
            dictationsDirectory: directories.dictationsDir.path,
            meetingDirectories: directories.meetingDirs.map(\.path),
            dictationDirectories: directories.dictationDirs.map(\.path),
            writingDirectories: directories.writingDirs.map(\.path),
            indexDirectory: directories.indexDir.path,
            meetingFileCount: markdownFileCount(in: directories.meetingDirs),
            dictationFileCount: markdownFileCount(in: directories.dictationDirs),
            writingFileCount: markdownFileCount(in: directories.writingDirs)
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(result)
        print(String(decoding: data, as: UTF8.self))
    }

    private static func markdownFileCount(in directories: [URL]) -> Int {
        directories.reduce(0) { $0 + markdownFileCount(in: $1) }
    }

    private static func markdownFileCount(in directory: URL) -> Int {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var count = 0
        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "md" else { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true {
                count += 1
            }
        }
        return count
    }
}

private struct TranscriptedMCPSelfTestResult: Codable {
    let ok: Bool
    let meetingsDirectory: String
    let dictationsDirectory: String
    let meetingDirectories: [String]
    let dictationDirectories: [String]
    let writingDirectories: [String]
    let indexDirectory: String
    let meetingFileCount: Int
    let dictationFileCount: Int
    let writingFileCount: Int

    // Additive keys only: the app's installer decodes this payload with its
    // own struct (TranscriptedMCPSelfTest) that ignores keys it doesn't know.
    enum CodingKeys: String, CodingKey {
        case ok
        case meetingsDirectory = "meetings_directory"
        case dictationsDirectory = "dictations_directory"
        case meetingDirectories = "meeting_directories"
        case dictationDirectories = "dictation_directories"
        case writingDirectories = "writing_directories"
        case indexDirectory = "index_directory"
        case meetingFileCount = "meeting_file_count"
        case dictationFileCount = "dictation_file_count"
        case writingFileCount = "writing_file_count"
    }
}
