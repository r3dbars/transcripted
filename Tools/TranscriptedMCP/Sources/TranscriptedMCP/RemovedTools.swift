import Foundation
import MCP

// MARK: - Tool names that no longer exist
//
// Version 1.1.78 cut the server to 10 tools. Agents (and saved prompts) still
// call the old names, so each one answers with what to use now instead of a
// bare "Unknown tool". `search_meetings` keeps working as `search` limited to
// meetings, the way the hidden `search_context` alias keeps working as `search`.

enum RemovedTools {
    private static let summaryTools: Set<String> = [
        "recap", "digest", "decisions", "list_decisions", "list_action_items", "commitments", "open_questions",
    ]

    private static let liveTools: Set<String> = [
        "show_companion", "browse_companion_context", "read_context_passage", "get_recording_status",
        "start_meeting", "stop_meeting", "set_live_context_sharing", "read_live_transcript", "get_live_meeting_context",
    ]

    /// Guidance for a removed tool name, or nil when `name` was never a tool.
    static func guidance(for name: String) -> String? {
        if summaryTools.contains(name) {
            return "The \(name) tool was removed. A meeting's summary, decisions, action items and open questions are saved in the meeting file: find the meeting with search (for example {\"query\":\"decisions about pricing\",\"kind\":\"meeting\"}) or list_meetings / recent_context with a date, then call read_meeting with its filename (section \"speakers\" returns just the header with the saved summary fields)."
        }
        if name == "show_recent_meetings" {
            return "The show_recent_meetings tool was removed. Use recent_context {\"kind\":\"meeting\"} or list_meetings for the latest meetings, then read_meeting for one transcript."
        }
        if liveTools.contains(name) {
            return "The \(name) tool was removed: this server reads saved captures only and cannot see or control a meeting in progress. A meeting shows up in list_meetings and recent_context once it is saved."
        }
        return nil
    }

    /// `search_meetings` as a `search` call limited to meetings. Its old
    /// `range` argument (`YYYY-MM-DD`, `A..B`, `today`, `all`) becomes date
    /// arguments; everything else passes through to `search`'s own checks.
    static func searchMeetingsAsSearch(_ params: CallTool.Parameters) -> CallTool.Parameters {
        var arguments = params.arguments ?? [:]
        arguments["kind"] = .string("meeting")
        if let range = arguments.removeValue(forKey: "range"), case .string(let raw) = range {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = value.components(separatedBy: "..")
            if parts.count == 2 {
                if !parts[0].isEmpty { arguments["date_from"] = .string(parts[0]) }
                if !parts[1].isEmpty { arguments["date_to"] = .string(parts[1]) }
            } else if !value.isEmpty, value.lowercased() != "all" {
                arguments["date"] = .string(value)
            }
        }
        return CallTool.Parameters(name: "search", arguments: arguments)
    }

    static func unknownToolMessage(_ name: String) -> String {
        "Unknown tool: \(name). This server's tools are \(ToolCatalog.toolNames.joined(separator: ", "))."
    }
}
