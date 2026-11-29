import Foundation
import MCP

// MARK: - status

func handleStatus(
    index: TranscriptIndex,
    directories: TranscriptedDataDirectories,
    time: MCPTimeContext = .live(),
    meaningState: MeaningState? = nil
) throws -> CallTool.Result {
    // The same state the search reply reads, so the two cannot disagree.
    let meaning = meaningState ?? index.meaningState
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
        semanticSearch: meaning.statusValue,
        semanticSearchDetail: meaning.detail,
        semanticProgress: meaning.progress,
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
