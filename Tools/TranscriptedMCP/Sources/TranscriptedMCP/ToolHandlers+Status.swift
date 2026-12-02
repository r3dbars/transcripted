import Foundation
import MCP

// MARK: - status

func handleStatus(
    index: TranscriptIndex,
    directories: TranscriptedDataDirectories,
    time: MCPTimeContext = .live(),
    meaningState: MeaningState? = nil,
    sources: MCPSearchSourcesConfig = .allEnabled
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
        newestMeeting: sources.meetings ? newest.meeting.map(time.localTimestamp) : nil,
        newestDictation: sources.dictations ? newest.dictation.map(time.localTimestamp) : nil,
        newestWriting: sources.writing ? newest.writing.map(time.localTimestamp) : nil,
        semanticSearch: meaning.statusValue,
        semanticSearchDetail: meaning.detail,
        semanticProgress: meaning.progress,
        enabledSources: sources,
        meetingDirectories: directories.meetingDirs.map(\.path),
        dictationDirectories: directories.dictationDirs.map(\.path),
        writingDirectories: directories.writingDirs.map(\.path),
        resolutionSource: directories.resolutionSource.rawValue,
        legacyFallbackAppended: directories.legacyFallbackAppended,
        indexDirectory: directories.indexDir.path,
        indexedMeetings: sources.meetings ? counts.meetings : 0,
        indexedDictationDays: sources.dictations ? counts.dictationDays : 0,
        indexedDictationEntries: sources.dictations ? counts.dictationEntries : 0,
        indexedWritingDays: sources.writing ? counts.writingDays : 0,
        indexedWritingEntries: sources.writing ? counts.writingEntries : 0
    )

    let json = try JSONEncoder.pretty.encode(result)
    return textResult(String(data: json, encoding: .utf8) ?? "{}")
}
