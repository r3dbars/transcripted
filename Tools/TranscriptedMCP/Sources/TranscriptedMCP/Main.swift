import Foundation
import MCP

@main
struct TranscriptedMCP {
    static let serverVersion = MCPBuildVersion.value

    static func main() async throws {
        // A helper relaunched as the shared embedding process's supervisor
        // never reaches the MCP server below.
        EmbeddingBackend.runSupervisorIfRequested(arguments: CommandLine.arguments)

        let startupStartedAt = ProcessInfo.processInfo.systemUptime

        if let command = CommandLine.arguments.dropFirst().first {
            switch command {
            case "--help", "-h":
                print(Self.helpText)
                return
            case "--version":
                print("transcripted-mcp \(serverVersion)")
                return
            case "--self-test":
                try runSelfTest()
                return
            case "--inspect-index":
                try SearchIndexCLI.runInspectIndex(supportRoot: supportRoot())
                return
            case "--index-now":
                try await SearchIndexCLI.runIndexNow(supportRoot: supportRoot())
                return
            case "--compare-search":
                let query = CommandLine.arguments.count > 2
                    ? CommandLine.arguments[2]
                    : SearchIndexCLI.readQueryFromStdin()
                try SearchIndexCLI.runCompareSearch(query: query, supportRoot: supportRoot())
                return
            default:
                break
            }
        }

        let directories = TranscriptedDataDirectories.resolve()
        let sourcesLoader = MCPSearchSourcesLoader(supportRoot: supportRoot())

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
            // Meaning search goes through the shared embedding process. Nothing
            // starts here: the meaning index begins on the first tool call, and
            // only when the model and the program are installed.
            let meetingDirs = directories.meetingDirs
            index = try TranscriptIndex(
                indexDir: directories.indexDir,
                embedder: EmbeddingBackend.shared(supportRoot: supportRoot()),
                meetingTitle: { frontmatterMeetingTitle(for: $0, meetingDirs: meetingDirs) },
                enabledKinds: { sourcesLoader.current().enabledKinds }
            )
        } catch {
            log("MCP startup failed during lexical index preparation")
            throw error
        }

        // Snapshot each directory before initial indexing. Changes during that
        // pass remain visible to the watcher's first catch-up scan.
        let watchers = directories.watchedDirectories.enumerated().map { offset, directory in
            // One watcher's timer resumes meaning indexing that was put off
            // (another helper held the lock, or a pass failed and backed off).
            FileWatcher(
                directory: directory,
                onPeriodicTick: offset == 0 ? { index.meaning?.notePeriodicTick() } : nil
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

        // The local record of what AI tools ask for, shown on the app's Agents
        // page. It writes only to Application Support and is never sent anywhere.
        let activity = AgentActivityRecorder.live()
        await registerToolHandlers(server: server, index: index, directories: directories, activity: activity) {
            sourcesLoader.current()
        }

        // Start stdio transport
        let transport = CompanionTransport()
        try await server.start(transport: transport) { clientInfo, _ in
            activity.setClient(name: clientInfo.name.isEmpty ? clientInfo.title : clientInfo.name)
        }
        log(MCPStartupDiagnostics.message(
            phase: .transportReady,
            elapsedSeconds: ProcessInfo.processInfo.systemUptime - startupStartedAt
        ))

        await server.waitUntilCompleted()

        activity.flush()
        watchers.forEach { $0.stop() }
        log("MCP server stopped")
    }

    private static let helpText = """
    OVERVIEW: Local read-only MCP server for Transcripted meetings, dictations, and writing.

    USAGE: transcripted-mcp [--self-test] [--inspect-index] [--index-now] [--compare-search <query>] [--version] [--help]

    OPTIONS:
      --self-test               Verify directory resolution and SQLite indexing, then exit.
      --inspect-index           Print a read-only JSON snapshot of searchable and skipped files.
      --index-now               Reconcile and run one meaning-index pass, streaming progress lines.
      --compare-search <query>  Compare word-only and hybrid search results as JSON, then exit.
      --version                 Show the version.
      -h, --help                Show help information.

    ENVIRONMENT:
      TRANSCRIPTED_DATA_DIR         Shared root with meetings/, dictations/, and writing/.
      TRANSCRIPTED_MEETINGS_DIR     Meeting directory override.
      TRANSCRIPTED_DICTATIONS_DIR   Dictation directory override.
      TRANSCRIPTED_WRITING_DIR      Writing directory override.
      TRANSCRIPTED_INDEX_DIR        SQLite index directory override.
      TRANSCRIPTED_SUPPORT_ROOT     Folder holding models/ and mcp/ for meaning search
                                    (default: ~/Library/Application Support/Transcripted).
      TRANSCRIPTED_CONTAINER_DIR    Absolute folder standing in for that support folder.
      TRANSCRIPTED_MCP_DISABLE_ANALYTICS  Set to 1 to send no anonymous query analytics.
                                    The Agents page's local activity list is separate.
    """

    /// The app's Application Support folder, which holds the search model
    /// and the embedding program, unless `TRANSCRIPTED_SUPPORT_ROOT` or
    /// `TRANSCRIPTED_CONTAINER_DIR` names another (tests and harnesses). A
    /// container is the whole support folder, as in the app
    /// (`transcriptedAppSupportRootURL`), and only counts when absolute.
    static func supportRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaultRoot: URL = defaultSupportRoot
    ) -> URL {
        if let override = environment["TRANSCRIPTED_SUPPORT_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        if let container = environment["TRANSCRIPTED_CONTAINER_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           container.hasPrefix("/") {
            return URL(fileURLWithPath: container, isDirectory: true).standardizedFileURL
        }
        return defaultRoot
    }

    /// `~/Library/Application Support/Transcripted`, the user's real folder.
    static var defaultSupportRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Transcripted", isDirectory: true)
    }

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
