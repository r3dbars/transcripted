import Darwin
import Foundation

// MARK: - App-side models decoded from `transcripted-mcp` CLI modes

struct SearchIndexSnapshot: Codable, Equatable, Sendable {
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
    let folders: [SearchIndexFolder]
    let searchableFiles: [SearchIndexFile]
    let skippedFiles: [SearchIndexSkippedFile]
}

struct SearchIndexFolder: Codable, Equatable, Identifiable, Sendable {
    let kind: String
    let label: String
    let path: String
    let exists: Bool
    let isLegacy: Bool
    let searchableCount: Int
    let skippedCount: Int

    var id: String { path }
}

struct SearchIndexFile: Codable, Equatable, Identifiable, Sendable {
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
    let indexState: String
    /// Entries in a dictation or writing day file. Nil for a meeting, and for
    /// a helper from before this field existed.
    var entryCount: Int? = nil
}

struct SearchIndexSkippedFile: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let displayName: String
    let kind: String
    let path: String
    let folderPath: String
    let reason: String
    let actionable: Bool

    init(
        id: String,
        displayName: String,
        kind: String = "meeting",
        path: String,
        folderPath: String,
        reason: String,
        actionable: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.path = path
        self.folderPath = folderPath
        self.reason = reason
        self.actionable = actionable
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "meeting"
        path = try container.decode(String.self, forKey: .path)
        folderPath = try container.decode(String.self, forKey: .folderPath)
        reason = try container.decode(String.self, forKey: .reason)
        actionable = try container.decodeIfPresent(Bool.self, forKey: .actionable) ?? true
    }
}

struct SearchIndexProgress: Codable, Equatable, Sendable {
    let event: String
    let state: String?
    let done: Int?
    let total: Int?
}

struct SearchCompareHit: Codable, Equatable, Identifiable, Sendable {
    let kind: String
    let title: String
    let filename: String
    let entryId: String?
    let date: String
    let quote: String

    init(
        kind: String,
        title: String,
        filename: String,
        entryId: String? = nil,
        date: String,
        quote: String
    ) {
        self.kind = kind
        self.title = title
        self.filename = filename
        self.entryId = entryId
        self.date = date
        self.quote = quote
    }

    var id: String { "\(kind)|\(filename)|\(entryId ?? "")|\(quote)" }
}

struct SearchCompareResult: Codable, Equatable, Sendable {
    let query: String
    let smarterSearchAvailable: Bool
    let meaningState: String
    let wordsOnly: [SearchCompareHit]
    let withSmarterSearch: [SearchCompareHit]?
}

enum SearchIndexBridgeError: Error, Equatable {
    case helperUnavailable
    case timedOut
    case executionFailed(Int32)
    case invalidOutput
}

/// Async, cancellable bridge between the Transcripted app's Search tab and the
/// bundled `transcripted-mcp` binary's non-stdio CLI modes.
///
/// Performance & safety contract:
/// - Never runs on the main actor; never blocks Swift cooperative pool threads.
/// - Passes search queries via stdin (never argv) so queries stay out of process lists.
/// - Respects `TRANSCRIPTED_CONTAINER_DIR` and custom `supportRoot` so automated
///   harnesses never read or write real user state.
/// - Cancelling the caller's Swift `Task` sends `SIGTERM` (escalating to `SIGKILL`
///   after 2s) and cleanly drains stdout via a single serial reader.
struct SearchIndexBridge: Sendable {
    let helperExecutableURL: @Sendable () -> URL?
    let environmentOverrides: [String: String]

    static var live: SearchIndexBridge {
        forSupportRoot(FileManager.default.transcriptedAppSupportRootURL)
    }

    static func forSupportRoot(
        _ supportRoot: URL,
        captureLibraryDir: URL? = nil,
        helperExecutableURL: @escaping @Sendable () -> URL? = { Self.resolveHelperExecutable() }
    ) -> SearchIndexBridge {
        var overrides: [String: String] = [
            "TRANSCRIPTED_SUPPORT_ROOT": supportRoot.path,
            "TRANSCRIPTED_MCP_DISABLE_ANALYTICS": "1",
            "TRANSCRIPTED_MCP_INTERNAL_CALLER": "1",
        ]
        let defaultRoot = FileManager.default.transcriptedAppSupportRootURL.standardizedFileURL.path
        let isIsolated = AutomatedLaunchEnvironment.isActive()
            || supportRoot.standardizedFileURL.path != defaultRoot
        if isIsolated {
            let dataDir = captureLibraryDir ?? supportRoot.appendingPathComponent("captures", isDirectory: true)
            let indexDir = supportRoot.appendingPathComponent("cache", isDirectory: true)
            overrides["TRANSCRIPTED_DATA_DIR"] = dataDir.path
            overrides["TRANSCRIPTED_INDEX_DIR"] = indexDir.path
            overrides["TRANSCRIPTED_DISABLE_FILE_LOGGER"] = "1"
        }
        return SearchIndexBridge(
            helperExecutableURL: helperExecutableURL,
            environmentOverrides: overrides
        )
    }

    /// Only invokes the bundled helper inside the running app bundle so an
    /// outdated helper in Application Support can never be launched with
    /// unknown CLI flags (which would fall through to stdio server mode).
    static func resolveHelperExecutable(fileManager: FileManager = .default) -> URL? {
        guard let bundled = ClaudeDesktopIntegrationInstaller.bundledMCPBinaryURL(),
              fileManager.isExecutableFile(atPath: bundled.path) else {
            return nil
        }
        return bundled
    }

    func inspectIndex(timeout: Duration = .seconds(15)) async throws -> SearchIndexSnapshot {
        let output = try await runProcess(arguments: ["--inspect-index"], stdinData: nil, timeout: timeout, onLine: nil)
        guard let decoded = try? JSONDecoder().decode(SearchIndexSnapshot.self, from: output) else {
            throw SearchIndexBridgeError.invalidOutput
        }
        return decoded
    }

    func runIndexing(
        timeout: Duration = .seconds(600),
        onProgress: @escaping @Sendable (SearchIndexProgress) -> Void
    ) async throws -> SearchIndexProgress? {
        let lastEvent = LockedBox<SearchIndexProgress?>(nil)
        _ = try await runProcess(arguments: ["--index-now"], stdinData: nil, timeout: timeout) { line in
            guard let data = line.data(using: .utf8),
                  let event = try? JSONDecoder().decode(SearchIndexProgress.self, from: data) else { return }
            lastEvent.set(event)
            onProgress(event)
        }
        return lastEvent.get()
    }

    func compareSearch(query: String, timeout: Duration = .seconds(20)) async throws -> SearchCompareResult {
        // Send the query over stdin rather than argv so user search text
        // never appears in process listings or exec-audit telemetry.
        let output = try await runProcess(
            arguments: ["--compare-search"],
            stdinData: Data(query.utf8),
            timeout: timeout,
            onLine: nil
        )
        guard let decoded = try? JSONDecoder().decode(SearchCompareResult.self, from: output) else {
            throw SearchIndexBridgeError.invalidOutput
        }
        return decoded
    }

    // MARK: - Subprocess runner

    private static let readQueue = DispatchQueue(
        label: "com.transcripted.search-index-bridge.read",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private func runProcess(
        arguments: [String],
        stdinData: Data?,
        timeout: Duration,
        onLine: (@Sendable (String) -> Void)?
    ) async throws -> Data {
        guard let executableURL = helperExecutableURL() else {
            throw SearchIndexBridgeError.helperUnavailable
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        env["TRANSCRIPTED_MCP_DISABLE_ANALYTICS"] = "1"
        env["TRANSCRIPTED_MCP_INTERNAL_CALLER"] = "1"
        for (k, v) in environmentOverrides {
            env[k] = v
        }
        process.environment = env

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        // All three CLI modes suppress stderr logs; routing stderr to /dev/null
        // avoids pipe overhead, EOF spin-loops, and full-buffer deadlocks.
        process.standardError = FileHandle.nullDevice

        let stdinPipe: Pipe?
        if stdinData != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            stdinPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
            stdinPipe = nil
        }

        let stdoutBuffer = LockedDataAccumulator(onLine: onLine)
        let timedOut = LockedBox<Bool>(false)
        let lifecycleLock = NSLock()
        let cancelledBeforeStart = LockedBox<Bool>(false)
        let started = LockedBox<Bool>(false)
        let exited = LockedBox<Bool>(false)
        let childPID = LockedBox<pid_t>(0)

        let terminateWithEscalation: @Sendable () -> Void = {
            lifecycleLock.lock()
            let shouldKill = started.get() && !exited.get() && process.isRunning
            let pid = childPID.get()
            lifecycleLock.unlock()
            guard shouldKill else { return }
            process.terminate()
            if pid > 0 {
                Task.detached(priority: .utility) {
                    try? await Task.sleep(for: .seconds(2))
                    let stillAlive: Bool = lifecycleLock.withLock { !exited.get() && process.isRunning }
                    if stillAlive {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                }
            }
        }

        let terminationStatus: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let finished = LockedBox<Bool>(false)
                let completionGroup = DispatchGroup()
                let statusBox = LockedBox<Int32>(0)

                let timeoutTask = Task.detached(priority: .utility) {
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    let alive: Bool = lifecycleLock.withLock { started.get() && !exited.get() && process.isRunning }
                    if alive {
                        timedOut.set(true)
                        terminateWithEscalation()
                    }
                }

                completionGroup.enter() // Process exit
                completionGroup.enter() // Stdout EOF drain

                process.terminationHandler = { proc in
                    timeoutTask.cancel()
                    lifecycleLock.withLock { exited.set(true) }
                    statusBox.set(proc.terminationStatus)
                    completionGroup.leave()
                }

                lifecycleLock.lock()
                if cancelledBeforeStart.get() {
                    lifecycleLock.unlock()
                    timeoutTask.cancel()
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stdoutPipe.fileHandleForWriting.close()
                    if let stdinPipe {
                        try? stdinPipe.fileHandleForReading.close()
                        try? stdinPipe.fileHandleForWriting.close()
                    }
                    if finished.swap(true) == false {
                        continuation.resume(throwing: CancellationError())
                    }
                    return
                }
                do {
                    try process.run()
                    started.set(true)
                    childPID.set(process.processIdentifier)
                    lifecycleLock.unlock()
                } catch {
                    lifecycleLock.unlock()
                    timeoutTask.cancel()
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stdoutPipe.fileHandleForWriting.close()
                    if let stdinPipe {
                        try? stdinPipe.fileHandleForReading.close()
                        try? stdinPipe.fileHandleForWriting.close()
                    }
                    if finished.swap(true) == false {
                        continuation.resume(throwing: error)
                    }
                    return
                }

                // Close parent-side write end of stdout so EOF arrives promptly on child exit.
                try? stdoutPipe.fileHandleForWriting.close()
                // Close parent-side read end of stdin, write query, and close write end.
                if let stdinPipe {
                    try? stdinPipe.fileHandleForReading.close()
                    let payload = stdinData ?? Data()
                    Self.readQueue.async {
                        if !payload.isEmpty {
                            try? stdinPipe.fileHandleForWriting.write(contentsOf: payload)
                        }
                        try? stdinPipe.fileHandleForWriting.close()
                    }
                }

                // Single dedicated reader for stdout — eliminates any readabilityHandler
                // vs terminationHandler close race or chunk reordering.
                let readHandle = stdoutPipe.fileHandleForReading
                Self.readQueue.async {
                    while let chunk = try? readHandle.read(upToCount: 65_536), !chunk.isEmpty {
                        stdoutBuffer.append(chunk)
                    }
                    try? readHandle.close()
                    stdoutBuffer.flushRemainder()
                    completionGroup.leave()
                }

                completionGroup.notify(queue: Self.readQueue) {
                    guard finished.swap(true) == false else { return }
                    continuation.resume(returning: statusBox.get())
                }
            }
        } onCancel: {
            lifecycleLock.withLock {
                cancelledBeforeStart.set(true)
            }
            terminateWithEscalation()
        }

        try Task.checkCancellation()
        if timedOut.get() {
            throw SearchIndexBridgeError.timedOut
        }
        guard terminationStatus == 0 else {
            throw SearchIndexBridgeError.executionFailed(terminationStatus)
        }
        return stdoutBuffer.snapshot()
    }
}

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value {
        lock.withLock { value }
    }

    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }

    func swap(_ newValue: Value) -> Value {
        lock.withLock {
            let old = value
            value = newValue
            return old
        }
    }
}

private final class LockedDataAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var lineBuffer = Data()
    private let onLine: (@Sendable (String) -> Void)?

    init(onLine: (@Sendable (String) -> Void)?) {
        self.onLine = onLine
    }

    func append(_ chunk: Data) {
        let lines: [String] = lock.withLock {
            if onLine == nil {
                data.append(chunk)
                return []
            }
            lineBuffer.append(chunk)
            var completed: [String] = []
            var scanStart = lineBuffer.startIndex
            while scanStart < lineBuffer.endIndex,
                  let newlineIndex = lineBuffer[scanStart...].firstIndex(of: 0x0A) {
                let slice = lineBuffer[scanStart..<newlineIndex]
                scanStart = lineBuffer.index(after: newlineIndex)
                if let text = String(data: slice, encoding: .utf8), !text.isEmpty {
                    completed.append(text)
                }
            }
            if scanStart > lineBuffer.startIndex {
                lineBuffer.removeSubrange(lineBuffer.startIndex..<scanStart)
            }
            return completed
        }
        if let onLine {
            for line in lines { onLine(line) }
        }
    }

    func flushRemainder() {
        guard let onLine else { return }
        let remainder: String? = lock.withLock {
            guard !lineBuffer.isEmpty else { return nil }
            let text = String(data: lineBuffer, encoding: .utf8)
            lineBuffer.removeAll(keepingCapacity: false)
            return text?.isEmpty == true ? nil : text
        }
        if let remainder { onLine(remainder) }
    }

    func snapshot() -> Data {
        lock.withLock { data }
    }
}
