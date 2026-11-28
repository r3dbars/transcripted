import Foundation
import MCP

// MARK: - status

/// Whether meaning (semantic) search can answer right now.
enum SemanticSearchState: String, Codable {
    /// Vectors are reconciled; `hybrid` and `semantic` use them.
    case ready
    /// Start-up backfill is still running, or another server process holds
    /// the embedding lock; search uses word matches until it finishes.
    case loading
    /// No on-device embedding backend on this Mac; word matches only.
    case unavailable
}

/// Tracks the start-up semantic pass, which runs after the client attaches.
/// `Main` marks it; `status` reads it.
final class SemanticStartupTracker: @unchecked Sendable {
    static let shared = SemanticStartupTracker()

    private let lock = NSLock()
    private var running = false

    func begin() { lock.lock(); running = true; lock.unlock() }
    func finish() { lock.lock(); running = false; lock.unlock() }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }
}

func semanticSearchState(index: TranscriptIndex, startupRunning: Bool = SemanticStartupTracker.shared.isRunning) -> SemanticSearchState {
    guard let store = index.embeddingStore else { return .unavailable }
    if startupRunning || store.needsModelReconciliation { return .loading }
    return .ready
}

func handleStatus(
    index: TranscriptIndex,
    directories: TranscriptedDataDirectories,
    time: MCPTimeContext = .live(),
    semanticState: SemanticSearchState? = nil
) throws -> CallTool.Result {
    let counts = try index.counts()
    let newest = try index.newestCaptures()
    let result = StatusResult(
        serverVersion: TranscriptedMCP.serverVersion,
        now: time.nowString,
        timeZone: time.timeZone.identifier,
        today: time.today,
        newestMeeting: newest.meeting.map(time.localTimestamp),
        newestDictation: newest.dictation.map(time.localTimestamp),
        newestWriting: newest.writing.map(time.localTimestamp),
        semanticSearch: (semanticState ?? semanticSearchState(index: index)).rawValue,
        meetingDirectories: directories.meetingDirs.map(\.path),
        dictationDirectories: directories.dictationDirs.map(\.path),
        writingDirectories: directories.writingDirs.map(\.path),
        resolutionSource: directories.resolutionSource.rawValue,
        legacyFallbackAppended: directories.legacyFallbackAppended,
        indexDirectory: directories.indexDir.path,
        indexedMeetings: counts.meetings,
        indexedDictationDays: counts.dictationDays,
        indexedDictationEntries: counts.dictationEntries,
        indexedWritingDays: counts.writingDays,
        indexedWritingEntries: counts.writingEntries
    )

    let json = try JSONEncoder.pretty.encode(result)
    return textResult(String(data: json, encoding: .utf8) ?? "{}")
}
