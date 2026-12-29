import Foundation
import MCP
import TranscriptedCaptureKit

// MARK: - Tool Registration & Dispatch
//
// The MCP tool surface: registration and call dispatch. Names, schemas and
// descriptions live in ToolCatalog.swift; tool bodies live in the
// ToolHandlers+*.swift files alongside this one.

func registerToolHandlers(
    server: Server,
    index: TranscriptIndex,
    directories: @escaping @Sendable () -> TranscriptedDataDirectories,
    activity: AgentActivityRecording = NoAgentActivityRecorder(),
    sources: @escaping @Sendable () -> MCPSearchSourcesConfig = { .allEnabled }
) async {
    await server.withMethodHandler(ListTools.self) { _ in
        .init(tools: ToolCatalog.tools)
    }
    await server.withMethodHandler(CallTool.self) { params in
        dispatchToolCall(
            params: params,
            index: index,
            directories: directories(),
            time: .live(),
            sources: sources(),
            dictionaryLocation: liveDictionaryLocation,
            liveReader: LiveTranscriptReader.resolve(),
            activity: activity
        )
    }
}

/// Routes one `tools/call`. Old names are handled before telemetry so
/// `search_meetings` counts as the `search` call it now is. Only the live
/// server passes the real `dictionaryLocation`; the default refuses, so a test
/// that dispatches `add_dictionary_words` can never reach the app's dictionary.
/// Likewise only the live server passes a real activity recorder and live
/// reader. Resolve the latter only for an allowed live_transcript request.
func dispatchToolCall(
    params incoming: CallTool.Parameters,
    index: TranscriptIndex,
    directories: TranscriptedDataDirectories,
    time: MCPTimeContext,
    sources: MCPSearchSourcesConfig = .allEnabled,
    dictionaryLocation: DictionaryLocationProvider = noDictionaryLocation,
    liveReader: @autoclosure () -> LiveTranscriptReader? = nil,
    activity: AgentActivityRecording = NoAgentActivityRecorder()
) -> CallTool.Result {
    if let guidance = RemovedTools.guidance(for: incoming.name) {
        return invalidAgentCaptureQueryInputResult(guidance)
    }
    let params = incoming.name == "search_meetings" ? RemovedTools.searchMeetingsAsSearch(incoming) : incoming

    // A source that's turned off answers without reading anything; the
    // activity log records that call as blocked, never as a read.
    var blockedBySource = false
    func turnedOff(_ message: String) -> CallTool.Result {
        blockedBySource = true
        return emptyOrMissingAgentCaptureQueryResult(message)
    }

    let result: CallTool.Result
    do {
        result = try withAgentCaptureQueryTelemetry(params: params) {
            switch params.name {
            case "list_meetings":
                guard sources.meetings else {
                    return turnedOff("Meetings are turned off in Transcripted › Agent.")
                }
                return try handleListMeetings(params: params, index: index, meetingDirs: directories.meetingDirs, time: time)
            case "read_meeting":
                guard sources.meetings else {
                    return turnedOff("Meetings are turned off in Transcripted › Agent.")
                }
                return try handleReadMeeting(params: params, meetingDirs: directories.meetingDirs, time: time)
            case "live_transcript":
                guard sources.meetings else {
                    return turnedOff("Meetings are turned off in Transcripted › Agents.")
                }
                return handleLiveTranscript(
                    params: params, reader: liveReader(), meetingsFolder: directories.meetingsDir,
                    time: time, turnedOff: turnedOff
                )
            case "list_dictations":
                guard sources.dictations else {
                    return turnedOff("Dictations are turned off in Transcripted › Agent.")
                }
                return try handleListDictations(params: params, index: index, dictationDirs: directories.dictationDirs, time: time)
            case "read_dictation":
                guard sources.dictations else {
                    return turnedOff("Dictations are turned off in Transcripted › Agent.")
                }
                return try handleReadDictation(
                    params: params,
                    dictationDirs: directories.dictationDirs,
                    meetingDirs: sources.meetings ? directories.meetingDirs : [],
                    time: time
                )
            case "list_writing":
                guard sources.writing else {
                    return turnedOff("Writing is turned off in Transcripted › Agent.")
                }
                return try handleListWriting(params: params, index: index, writingDirs: directories.writingDirs, time: time)
            case "read_writing":
                guard sources.writing else {
                    return turnedOff("Writing is turned off in Transcripted › Agent.")
                }
                return try handleReadWriting(
                    params: params,
                    writingDirs: directories.writingDirs,
                    meetingDirs: sources.meetings ? directories.meetingDirs : [],
                    time: time
                )
            case "search", "search_context":
                return try handleSearch(
                    params: params,
                    index: index,
                    meetingDirs: directories.meetingDirs,
                    dictationDirs: directories.dictationDirs,
                    writingDirs: directories.writingDirs,
                    time: time,
                    enabledKinds: sources.enabledKinds,
                    turnedOff: turnedOff
                )
            case "recent_context":
                return try handleRecentContext(
                    params: params,
                    index: index,
                    meetingDirs: directories.meetingDirs,
                    dictationDirs: directories.dictationDirs,
                    writingDirs: directories.writingDirs,
                    time: time,
                    enabledKinds: sources.enabledKinds,
                    turnedOff: turnedOff
                )
            case "who_is":
                guard sources.meetings else {
                    return turnedOff("Meetings are turned off in Transcripted › Agent.")
                }
                return try handleWhoIs(params: params, index: index)
            case "add_dictionary_words":
                // Stages a request for the user's approval. Not a capture query, so
                // telemetry skips it.
                return try handleAddDictionaryWords(params: params, location: dictionaryLocation)
            case "status":
                // status takes no arguments and ignores any it is sent:
                // some clients add a placeholder key to argument-less tools.
                return try handleStatus(index: index, directories: directories, time: time, sources: sources)
            default:
                return invalidAgentCaptureQueryInputResult(RemovedTools.unknownToolMessage(params.name))
            }
        }
    } catch {
        result = textResult("Error: \(error.localizedDescription)", isError: true)
    }
    // Hands the reply to a background queue; the reply itself is not delayed.
    activity.record(params: params, result: result, blocked: blockedBySource)
    return result
}

extension JSONEncoder {
    static let pretty: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}

extension Value {
    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var intValue: Int? {
        if case .int(let i) = self { return i }
        // `Int(someDouble)` traps on anything outside Int's range, and every
        // count/offset/limit argument reaches this before its clamp runs — so
        // a legal-JSON `{"count": 1e30}` would abort the server rather than
        // fail the request. Truncate toward zero (preserving the old
        // behavior for ordinary fractions) and let out-of-range read as nil,
        // which every call site already handles with `?? default`.
        if case .double(let n) = self { return Int(exactly: n.rounded(.towardZero)) }
        return nil
    }
}
