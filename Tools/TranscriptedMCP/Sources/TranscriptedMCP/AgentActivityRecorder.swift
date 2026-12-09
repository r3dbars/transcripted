import Foundation
import MCP
import TranscriptedCaptureKit

// MARK: - Agent activity log
//
// A local-only record of what AI tools asked this helper for, so the app's
// Agents page can show it: when, which tool, which client (from the MCP
// handshake), a short note on what was asked, and which captures came back.
//
// Privacy contract (docs/privacy-first-observability.md): the file stays on
// this Mac in Application Support, is owner-only, bounded (200 lines), cleared
// from the app, and is never read by analytics, crash reports or the network.
// It is deliberately separate from `AgentCaptureQueryTelemetry`, which sends
// only coarse buckets. Search words and meeting titles may be written here
// because they never leave the file.
//
// The line format and its bounds live in `AgentActivityLog`
// (TranscriptedCaptureKit, synced with the app). This file decides what a
// call contributes.

protocol AgentActivityRecording: Sendable {
    /// Notes the MCP client's name from the `initialize` handshake.
    func setClient(name: String?)
    /// Called after every tool call. Must return immediately: nothing here may
    /// slow a reply.
    func record(params: CallTool.Parameters, result: CallTool.Result)
    /// Waits for queued lines to reach the file. Called once the client has
    /// gone, so the last call of a session is not lost.
    func flush()
}

/// Records nothing. The default, so tests and harnesses that dispatch tool
/// calls never write into a real Application Support folder.
struct NoAgentActivityRecorder: AgentActivityRecording {
    func setClient(name: String?) {}
    func record(params: CallTool.Parameters, result: CallTool.Result) {}
    func flush() {}
}

final class AgentActivityRecorder: AgentActivityRecording, @unchecked Sendable {
    /// Set by a caller inside Transcripted (Write for Me's context search) whose
    /// queries aren't an agent's. The same switch that keeps them out of analytics.
    static let disableEnvironmentKey = AgentCaptureQueryTelemetryConfiguration.disableEnvironmentKey

    private let fileURL: URL
    private let queue: DispatchQueue
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var clientName: String?
    private var reportedFailure = false

    init(
        fileURL: URL,
        queue: DispatchQueue = DispatchQueue(label: "com.transcripted.mcp.agent-activity", qos: .utility),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.queue = queue
        self.now = now
    }

    /// The recorder `transcripted-mcp` runs with: writes under `supportRoot`,
    /// unless the caller said its queries aren't an agent's.
    static func live(
        supportRoot: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AgentActivityRecording {
        guard environment[disableEnvironmentKey] != "1" else { return NoAgentActivityRecorder() }
        return AgentActivityRecorder(fileURL: AgentActivityLog.fileURL(supportRoot: supportRoot))
    }

    func setClient(name: String?) {
        lock.lock()
        clientName = name
        lock.unlock()
    }

    func record(params: CallTool.Parameters, result: CallTool.Result) {
        guard AgentActivityEntryBuilder.isLogged(tool: params.name) else { return }
        lock.lock()
        let client = clientName
        lock.unlock()
        let at = now()
        // Reading the reply, picking out capture names and writing the file
        // all happen on the utility queue, after the reply has gone out.
        queue.async { [self] in
            let entry = AgentActivityEntryBuilder.entry(params: params, result: result, client: client, at: at)
            do {
                try AgentActivityLog.append(entry, to: fileURL)
            } catch {
                reportFailureOnce()
            }
        }
    }

    func flush() {
        queue.sync {}
    }

    private func reportFailureOnce() {
        lock.lock()
        let alreadyReported = reportedFailure
        reportedFailure = true
        lock.unlock()
        guard !alreadyReported else { return }
        log("Couldn't write the local agent activity log")
    }
}

/// What one tool call contributes to the log. Pure, so tests can pin it.
enum AgentActivityEntryBuilder {
    private static let captureTools: Set<String> = [
        "list_meetings", "read_meeting", "list_dictations", "read_dictation",
        "list_writing", "read_writing", "search", "recent_context", "who_is",
    ]
    private static let loggedTools: Set<String> = captureTools.union(["status", "add_dictionary_words"])
    private static let maxWalkDepth = 8

    /// `search_context` is the hidden alias of `search`; the old
    /// `search_meetings` was rewritten to `search` before dispatch.
    static func isLogged(tool: String) -> Bool {
        loggedTools.contains(canonicalName(tool))
    }

    static func entry(
        params: CallTool.Parameters,
        result: CallTool.Result,
        client: String?,
        at: Date
    ) -> AgentActivityEntry {
        let tool = canonicalName(params.name)
        let arguments = params.arguments ?? [:]
        let text = replyText(result)
        let failed = result.isError == true
        var found: [Reference] = []
        if captureTools.contains(tool), !failed {
            found = references(inReply: text, tool: tool, arguments: arguments)
        }
        return AgentActivityEntry(
            at: at,
            client: client,
            tool: tool,
            summary: summary(tool: tool, arguments: arguments),
            resultCount: captureTools.contains(tool) && !failed ? found.count : nil,
            captures: found.map { AgentActivityEntry.Capture(kind: $0.kind, name: $0.name) },
            failed: failed
        )
    }

    private static func canonicalName(_ name: String) -> String {
        name == "search_context" ? "search" : name
    }

    // MARK: - What was asked

    private static func summary(tool: String, arguments: [String: Value]) -> String? {
        switch tool {
        case "search":
            return arguments["query"]?.stringValue
        case "who_is":
            return arguments["speaker"]?.stringValue
        case "read_meeting", "read_dictation", "read_writing":
            return arguments["filename"]?.stringValue.map(stem(of:))
        case "list_meetings", "list_dictations", "list_writing", "recent_context":
            return dateSummary(arguments)
        case "add_dictionary_words":
            // The words themselves are never written down, only how many.
            if case .array(let words)? = arguments["words"] { return "\(words.count) words" }
            return nil
        default:
            return nil
        }
    }

    private static func dateSummary(_ arguments: [String: Value]) -> String? {
        if let date = arguments["date"]?.stringValue { return date }
        let from = arguments["date_from"]?.stringValue
        let to = arguments["date_to"]?.stringValue
        switch (from, to) {
        case let (from?, to?): return "\(from) to \(to)"
        case let (from?, nil): return "from \(from)"
        case let (nil, to?): return "until \(to)"
        default: return nil
        }
    }

    // MARK: - What came back

    struct Reference: Equatable {
        let kind: String
        let filename: String
        let name: String
    }

    private static func replyText(_ result: CallTool.Result) -> String {
        result.content.compactMap { item -> String? in
            if case .text(let text, _, _) = item { return text }
            return nil
        }.joined(separator: "\n")
    }

    /// Every capture the reply named, once each, in reply order. JSON replies
    /// are walked for objects with a `filename`; a plain-Markdown read reply
    /// is the capture named in the arguments.
    static func references(inReply text: String, tool: String, arguments: [String: Value]) -> [Reference] {
        var references: [Reference] = []
        var seen = Set<String>()

        func add(kind declaredKind: String?, filename: String, title: String?) {
            let fileStem = stem(of: filename)
            guard !fileStem.isEmpty else { return }
            let resolvedKind = declaredKind.flatMap(validKind) ?? kind(fromFilename: fileStem)
            guard seen.insert("\(resolvedKind)|\(fileStem)").inserted else { return }
            // Meeting titles are the person's own; a dictation or writing
            // day is named by its file, since its entry titles come from the
            // text itself.
            let name = resolvedKind == "meeting" ? (nonEmpty(title) ?? fileStem) : fileStem
            references.append(Reference(kind: resolvedKind, filename: fileStem, name: name))
        }

        if let first = text.first(where: { !$0.isWhitespace }), first == "{" || first == "[",
           let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
            walk(json, depth: 0) { object in
                guard let filename = object["filename"] as? String else { return }
                add(kind: object["kind"] as? String, filename: filename, title: object["title"] as? String)
            }
        }

        if let argumentFilename = arguments["filename"]?.stringValue,
           ["read_meeting", "read_dictation", "read_writing"].contains(tool) {
            let fixedKind = ["read_meeting": "meeting", "read_dictation": "dictation", "read_writing": "writing"][tool]
            // A raw Markdown reply carries its own title in the frontmatter.
            let title = fixedKind == "meeting" ? CaptureMarkdown.displayTitle(from: text) : nil
            add(kind: fixedKind, filename: argumentFilename, title: title)
        }
        return references
    }

    private static func walk(_ node: Any, depth: Int, visit: ([String: Any]) -> Void) {
        guard depth <= maxWalkDepth else { return }
        if let object = node as? [String: Any] {
            visit(object)
            for value in object.values { walk(value, depth: depth + 1, visit: visit) }
        } else if let array = node as? [Any] {
            for value in array { walk(value, depth: depth + 1, visit: visit) }
        }
    }

    private static func validKind(_ raw: String) -> String? {
        ["meeting", "dictation", "writing"].contains(raw) ? raw : nil
    }

    private static func kind(fromFilename stem: String) -> String {
        if stem.hasPrefix("Dictations_") { return "dictation" }
        if stem.hasPrefix("Writing_") { return "writing" }
        return "meeting"
    }

    private static func stem(of filename: String) -> String {
        var name = (filename as NSString).lastPathComponent
        if name.lowercased().hasSuffix(".md") { name = String(name.dropLast(3)) }
        return name
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
