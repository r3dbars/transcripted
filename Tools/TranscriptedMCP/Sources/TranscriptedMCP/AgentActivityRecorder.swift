import Foundation
import MCP
import TranscriptedCaptureKit

// MARK: - Agent activity log
//
// A local-only record of what AI tools asked this helper for, so the app's
// Agents page can show it: when, which tool, which client (from the MCP
// handshake), and how many captures of each kind came back.
//
// Privacy contract (docs/privacy-first-observability.md): the file stays on
// this Mac in Application Support, is owner-only, bounded (200 lines), cleared
// from the app, and is never read by analytics, crash reports or the network.
// It is deliberately separate from `AgentCaptureQueryTelemetry`, which sends
// only coarse buckets. Even locally it stores nothing an agent typed or a
// capture contains: no search words, speaker names, titles or filenames.
//
// The line format and its bounds live in `AgentActivityLog`
// (TranscriptedCaptureKit, synced with the app). This file decides what a
// call contributes and where the file is.

protocol AgentActivityRecording: Sendable {
    /// Notes the MCP client's name from the `initialize` handshake.
    func setClient(name: String?)
    /// Called after every tool call. Must return immediately: nothing here may
    /// slow a reply. `blocked` means the call asked for a source that's off.
    func record(params: CallTool.Parameters, result: CallTool.Result, blocked: Bool)
    /// Waits (briefly) for queued lines to reach the file. Called once the
    /// client has gone, so the last call of a session is not lost.
    func flush()
}

/// Records nothing. The default, so tests and harnesses that dispatch tool
/// calls never write into a real Application Support folder.
struct NoAgentActivityRecorder: AgentActivityRecording {
    func setClient(name: String?) {}
    func record(params: CallTool.Parameters, result: CallTool.Result, blocked: Bool) {}
    func flush() {}
}

final class AgentActivityRecorder: AgentActivityRecording, @unchecked Sendable {
    /// Set by a caller inside Transcripted whose queries aren't an agent's.
    /// Separate from the analytics opt-out, so turning analytics off in an
    /// agent's config never hides that agent's calls from the Agents page.
    static let internalCallerEnvironmentKey = "TRANSCRIPTED_MCP_INTERNAL_CALLER"
    /// Calls waiting for the file beyond this are dropped, not queued.
    static let maxPendingCalls = 32
    /// How long `flush` waits for the queue at shutdown.
    static let flushTimeout: TimeInterval = 2

    private let fileURL: URL
    private let queue: DispatchQueue
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var clientName: String?
    private var pending = 0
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

    /// The recorder `transcripted-mcp` runs with. Nil-equivalent (records
    /// nothing) for an internal caller, and for a test, lab or harness run
    /// (any of `CustomDictionaryLocation.harnessEnvironmentKeys`) that hasn't
    /// pointed the support folder somewhere other than the real one.
    static func live(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        realSupportRoot: URL = TranscriptedMCP.defaultSupportRoot
    ) -> AgentActivityRecording {
        guard let url = logURL(environment: environment, realSupportRoot: realSupportRoot) else {
            return NoAgentActivityRecorder()
        }
        return AgentActivityRecorder(fileURL: url)
    }

    /// Where the live recorder writes, or nil when it must not write at all.
    static func logURL(environment: [String: String], realSupportRoot: URL) -> URL? {
        func value(_ key: String) -> String {
            environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        guard value(internalCallerEnvironmentKey) != "1" else { return nil }
        let root = TranscriptedMCP.supportRoot(environment: environment, defaultRoot: realSupportRoot)
        let isHarness = CustomDictionaryLocation.harnessEnvironmentKeys.contains { !value($0).isEmpty }
        if isHarness {
            func canonical(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
            guard canonical(root) != canonical(realSupportRoot) else { return nil }
        }
        return AgentActivityLog.fileURL(supportRoot: root)
    }

    func setClient(name: String?) {
        lock.lock()
        clientName = name
        lock.unlock()
    }

    func record(params: CallTool.Parameters, result: CallTool.Result, blocked: Bool) {
        guard AgentActivityEntryBuilder.isLogged(tool: params.name) else { return }
        lock.lock()
        guard pending < Self.maxPendingCalls else {
            lock.unlock()
            return
        }
        pending += 1
        let client = clientName
        lock.unlock()
        let at = now()
        // Reading the reply, counting captures and writing the file all
        // happen on the utility queue, after the reply has gone out.
        queue.async { [self] in
            let entry = AgentActivityEntryBuilder.entry(
                params: params, result: result, client: client, at: at, blocked: blocked
            )
            do {
                try AgentActivityLog.append(entry, to: fileURL)
            } catch {
                reportFailureOnce()
            }
            lock.lock()
            pending -= 1
            lock.unlock()
        }
    }

    func flush() {
        let drained = DispatchSemaphore(value: 0)
        queue.async { drained.signal() }
        _ = drained.wait(timeout: .now() + Self.flushTimeout)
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
    private static let loggedTools: Set<String> = captureTools.union(["status", "add_dictionary_words", "live_transcript"])
    private static let readTools: [String: String] = [
        "read_meeting": "meeting", "read_dictation": "dictation", "read_writing": "writing",
    ]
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
        at: Date,
        blocked: Bool = false
    ) -> AgentActivityEntry {
        let tool = canonicalName(params.name)
        // A source that's off was never read: no count, no note.
        if blocked {
            return AgentActivityEntry(at: at, client: client, tool: tool, blocked: true)
        }
        let arguments = params.arguments ?? [:]
        let failed = result.isError == true
        // The note is built only from checked values, so a failed call can
        // keep it; what came back is not counted.
        guard !failed else {
            return AgentActivityEntry(
                at: at, client: client, tool: tool,
                summary: summary(tool: tool, arguments: arguments), failed: true
            )
        }
        var kinds: [String: Int] = [:]
        var count: Int?
        if captureTools.contains(tool) {
            let found = references(inReply: replyText(result), tool: tool, arguments: arguments)
            for reference in found { kinds[reference.kind, default: 0] += 1 }
            count = found.count
        }
        return AgentActivityEntry(
            at: at,
            client: client,
            tool: tool,
            summary: summary(tool: tool, arguments: arguments),
            resultCount: count,
            kinds: kinds
        )
    }

    private static func canonicalName(_ name: String) -> String {
        name == "search_context" ? "search" : name
    }

    // MARK: - What was asked

    /// Only notes the helper can vouch for: a checked day or range, or a
    /// count. Search words, speaker names and filenames are never kept.
    static func summary(tool: String, arguments: [String: Value]) -> String? {
        switch tool {
        case "list_meetings", "list_dictations", "list_writing", "recent_context":
            return dateSummary(arguments)
        case "add_dictionary_words":
            guard let words = arguments["words"], let items = try? DictionaryWordArguments.items(of: words) else {
                return nil
            }
            return items.count == 1 ? "1 word" : "\(items.count) words"
        default:
            return nil
        }
    }

    private static func dateSummary(_ arguments: [String: Value]) -> String? {
        func day(_ key: String) -> String? {
            guard let text = arguments[key]?.stringValue?.trimmingCharacters(in: .whitespaces),
                  text.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
            return text
        }
        if let date = day("date") { return date }
        switch (day("date_from"), day("date_to")) {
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
    }

    private static func replyText(_ result: CallTool.Result) -> String {
        result.content.compactMap { item -> String? in
            if case .text(let text, _, _) = item { return text }
            return nil
        }.joined(separator: "\n")
    }

    /// Every capture the reply named, once each, in reply order. JSON replies
    /// are walked (keys sorted) for objects with a `filename`; a
    /// plain-Markdown read reply is the capture named in the arguments.
    /// Filenames are used only to count each capture once; they are not kept.
    static func references(inReply text: String, tool: String, arguments: [String: Value]) -> [Reference] {
        var references: [Reference] = []
        var seen = Set<String>()
        // What an object without its own `kind` is: the tool's source when
        // it reads one source, else a guess from the file's name.
        let toolKind = AgentActivityEntry.source(ofTool: tool)

        func add(kind declaredKind: String?, filename: String) {
            let fileStem = stem(of: filename)
            guard !fileStem.isEmpty else { return }
            let resolvedKind = declaredKind.flatMap(validKind) ?? toolKind ?? kind(fromFilename: fileStem)
            guard seen.insert("\(resolvedKind)|\(fileStem)").inserted else { return }
            references.append(Reference(kind: resolvedKind, filename: fileStem))
        }

        if let first = text.first(where: { !$0.isWhitespace }), first == "{" || first == "[",
           let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
            walk(json, depth: 0) { object in
                guard let filename = object["filename"] as? String else { return }
                add(kind: object["kind"] as? String, filename: filename)
            }
        }

        if let fixedKind = readTools[tool], let argumentFilename = arguments["filename"]?.stringValue {
            add(kind: fixedKind, filename: argumentFilename)
        }
        return references
    }

    private static func walk(_ node: Any, depth: Int, visit: ([String: Any]) -> Void) {
        guard depth <= maxWalkDepth else { return }
        if let object = node as? [String: Any] {
            visit(object)
            for key in object.keys.sorted() {
                if let value = object[key] { walk(value, depth: depth + 1, visit: visit) }
            }
        } else if let array = node as? [Any] {
            for value in array { walk(value, depth: depth + 1, visit: visit) }
        }
    }

    private static func validKind(_ raw: String) -> String? {
        AgentActivityEntry.knownKinds.contains(raw) ? raw : nil
    }

    private static func kind(fromFilename stem: String) -> String {
        if stem.hasPrefix("Dictations_") { return "dictation" }
        if stem.hasPrefix("Writing_") { return "writing" }
        return "meeting"
    }

    private static func stem(of filename: String) -> String {
        var name = (filename.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).lastPathComponent
        if name.lowercased().hasSuffix(".md") { name = String(name.dropLast(3)) }
        return name
    }
}
