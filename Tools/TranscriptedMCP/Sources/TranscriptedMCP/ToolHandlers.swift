import Foundation
import MCP
import TranscriptedCaptureKit

// MARK: - Tool Registration & Dispatch
//
// The MCP tool surface: registration and call dispatch. Names, schemas and
// descriptions live in ToolCatalog.swift; tool bodies live in the
// ToolHandlers+*.swift files alongside this one.

func registerToolHandlers(server: Server, index: TranscriptIndex, directories: TranscriptedDataDirectories) async {
    await server.withMethodHandler(ListTools.self) { _ in
        .init(tools: ToolCatalog.tools)
    }
    await server.withMethodHandler(CallTool.self) { params in
        dispatchToolCall(params: params, index: index, directories: directories, time: .live())
    }
}

/// Routes one `tools/call`. Old names are handled before telemetry so
/// `search_meetings` counts as the `search` call it now is.
func dispatchToolCall(
    params incoming: CallTool.Parameters,
    index: TranscriptIndex,
    directories: TranscriptedDataDirectories,
    time: MCPTimeContext
) -> CallTool.Result {
    if let guidance = RemovedTools.guidance(for: incoming.name) {
        return invalidAgentCaptureQueryInputResult(guidance)
    }
    let params = incoming.name == "search_meetings" ? RemovedTools.searchMeetingsAsSearch(incoming) : incoming
    // Any tool call starts (or resumes) meaning indexing in the background.
    index.meaning?.noteActivity()

    do {
        return try withAgentCaptureQueryTelemetry(params: params) {
            switch params.name {
            case "list_meetings":
                return try handleListMeetings(params: params, index: index, meetingDirs: directories.meetingDirs, time: time)
            case "read_meeting":
                return try handleReadMeeting(params: params, meetingDirs: directories.meetingDirs, time: time)
            case "list_dictations":
                return try handleListDictations(params: params, index: index, dictationDirs: directories.dictationDirs, time: time)
            case "read_dictation":
                return try handleReadDictation(
                    params: params, dictationDirs: directories.dictationDirs, meetingDirs: directories.meetingDirs, time: time
                )
            case "list_writing":
                return try handleListWriting(params: params, index: index, writingDirs: directories.writingDirs, time: time)
            case "read_writing":
                return try handleReadWriting(
                    params: params, writingDirs: directories.writingDirs, meetingDirs: directories.meetingDirs, time: time
                )
            case "search", "search_context":
                return try handleSearch(
                    params: params,
                    index: index,
                    meetingDirs: directories.meetingDirs,
                    dictationDirs: directories.dictationDirs,
                    writingDirs: directories.writingDirs,
                    time: time
                )
            case "recent_context":
                return try handleRecentContext(
                    params: params,
                    index: index,
                    meetingDirs: directories.meetingDirs,
                    dictationDirs: directories.dictationDirs,
                    writingDirs: directories.writingDirs,
                    time: time
                )
            case "who_is":
                return try handleWhoIs(params: params, index: index)
            case "status":
                // status takes no arguments and ignores any it is sent:
                // some clients add a placeholder key to argument-less tools.
                return try handleStatus(index: index, directories: directories, time: time)
            default:
                return invalidAgentCaptureQueryInputResult(RemovedTools.unknownToolMessage(params.name))
            }
        }
    } catch {
        return textResult("Error: \(error.localizedDescription)", isError: true)
    }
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
