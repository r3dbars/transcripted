import Foundation
import MCP

// MARK: - status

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

/// What `status` reports for meaning search. It reads the same readiness the
/// `search` reply uses (`TranscriptIndex.semanticSearchState`), so `status`
/// and `semantic_ready` cannot disagree; the start-up pass counts as loading.
func semanticSearchState(index: TranscriptIndex, startupRunning: Bool = SemanticStartupTracker.shared.isRunning) -> SemanticSearchState {
    let state = index.semanticSearchState
    if state == .ready, startupRunning { return .loading }
    return state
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
