import Foundation
import MCP

// MARK: - Reading and checking tool arguments
//
// Bad input is refused out loud: an unknown argument name, an unknown enum
// value, or a number out of range is an input error that names the fix.
// Harmless variants are accepted instead of failing: case and surrounding
// spaces in enum values, plurals (`meetings`), numbers sent as strings
// (`"10"`), and `null` or an empty string for "not given". Keys that hosts
// add on their own (`_meta` and anything else starting with `_`, or a
// `random_string` placeholder) are ignored, and the tools that take `count`
// also take `limit` as another name for it.

/// An input problem the caller can fix. Handlers turn it into an error reply
/// through `invalidAgentCaptureQueryInputResult`.
struct ToolInputError: Error, Equatable {
    let message: String

    init(_ message: String) {
        self.message = message
    }
}

/// The error reply for a parse failure.
func invalidInputResult(_ error: Error) -> CallTool.Result {
    if let input = error as? ToolInputError {
        return invalidAgentCaptureQueryInputResult(input.message)
    }
    return invalidAgentCaptureQueryInputResult("Invalid arguments: \(error.localizedDescription)")
}

struct ToolArguments {
    let toolName: String
    /// Arguments with `null`, blank strings and host-added keys dropped.
    let values: [String: Value]
    /// Argument names as the caller sent them, for error text (`limit` when
    /// it stood in for `count`).
    private let sentNames: [String: String]

    /// Tools where `limit` is another name for `count`. The read tools keep
    /// their own `limit` (the window size).
    static let limitMeansCount: Set<String> = [
        "search", "search_context", "recent_context", "list_meetings", "list_dictations", "list_writing",
    ]

    /// A key a host or client adds on its own; the model cannot remove it.
    static func isHostAdded(_ key: String) -> Bool {
        key.hasPrefix("_") || key == "random_string"
    }

    /// `null` and an empty or whitespace-only string both mean "not given".
    static func isNotGiven(_ value: Value) -> Bool {
        switch value {
        case .null:
            return true
        case .string(let text):
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return false
        }
    }

    /// Reads `params.arguments` for `toolName` (defaults to `params.name`) and
    /// rejects argument names the tool does not take.
    init(_ params: CallTool.Parameters, toolName: String? = nil) throws {
        let name = toolName ?? params.name
        self.toolName = name
        var values = (params.arguments ?? [:]).filter { key, value in
            !Self.isHostAdded(key) && !Self.isNotGiven(value)
        }
        var sentNames: [String: String] = [:]
        if Self.limitMeansCount.contains(name), let limit = values.removeValue(forKey: "limit") {
            if let count = values["count"] {
                if Self.numberText(count) != Self.numberText(limit) {
                    throw ToolInputError(
                        "Pass count or limit, not both: limit is another name for count here, and they differ (count \(Self.numberText(count)), limit \(Self.numberText(limit))). Send just count."
                    )
                }
            } else {
                values["count"] = limit
                sentNames["count"] = "limit"
            }
        }
        self.values = values
        self.sentNames = sentNames

        guard let allowed = ToolCatalog.argumentNames(for: name) else { return }
        let unknown = values.keys.filter { !allowed.contains($0) }.sorted()
        guard let first = unknown.first else { return }

        let valid = ToolCatalog.orderedArgumentNames(for: name).joined(separator: ", ")
        var message = "Unknown argument \"\(first)\" for \(name)."
        if let suggestion = Self.suggestion(for: first, allowed: allowed) {
            message += " \(suggestion)"
        }
        if unknown.count > 1 {
            message += " Also unknown: \(unknown.dropFirst().map { "\"\($0)\"" }.joined(separator: ", "))."
        }
        message += valid.isEmpty ? " This tool takes no arguments." : " Valid arguments: \(valid)."
        throw ToolInputError(message)
    }

    /// The name to use in an error about `key`.
    private func shown(_ key: String) -> String {
        sentNames[key] ?? key
    }

    /// A value as comparable text: `3`, `3.0` and `" 3 "` are the same.
    private static func numberText(_ value: Value) -> String {
        switch value {
        case .int(let n):
            return String(n)
        case .double(let n) where n.rounded() == n && abs(n) < 1e15:
            return String(Int(n))
        case .double(let n):
            return String(n)
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let n = Double(trimmed), n.rounded() == n, abs(n) < 1e15 { return String(Int(n)) }
            return trimmed
        default:
            return String(describing: value)
        }
    }

    // MARK: Strings

    /// A string argument, or nil when absent. Numbers are accepted as their
    /// text; other types are an error.
    func string(_ key: String) throws -> String? {
        guard let value = values[key] else { return nil }
        switch value {
        case .string(let text):
            return text
        case .int(let number):
            return String(number)
        case .double(let number) where number.rounded() == number && abs(number) < 1e15:
            return String(Int(number))
        default:
            throw ToolInputError("\(shown(key)) must be text, got \(Self.typeName(value)).")
        }
    }

    /// A non-blank string argument, or nil when absent or blank.
    func nonEmptyString(_ key: String) throws -> String? {
        guard let text = try string(key),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    // MARK: Numbers

    /// A whole-number argument. Below `minimum` is an error; above `maximum`
    /// is clamped and `notice` says so.
    func integer(_ key: String, default defaultValue: Int?, minimum: Int, maximum: Int? = nil) throws -> (value: Int?, notice: String?) {
        guard let value = values[key] else { return (defaultValue, nil) }
        let name = shown(key)
        let fix = Self.numberFix(key: key, default: defaultValue, minimum: minimum, maximum: maximum)

        let number: Double
        switch value {
        case .int(let n):
            number = Double(n)
        case .double(let n):
            number = n
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = Double(trimmed), parsed.isFinite else {
                throw ToolInputError("\(name) must be a whole number, got \"\(Self.shortened(text))\". \(fix)")
            }
            number = parsed
        default:
            throw ToolInputError("\(name) must be a whole number, got \(Self.typeName(value)). \(fix)")
        }
        guard number.isFinite else {
            throw ToolInputError("\(name) must be a whole number. \(fix)")
        }

        let truncated = number.rounded(.towardZero)
        if truncated < Double(minimum) {
            throw ToolInputError("\(name) must be at least \(minimum), got \(Self.describe(number)). \(fix)")
        }
        if let maximum, truncated > Double(maximum) {
            return (maximum, "\(name) \(Self.describe(number)) is above the maximum of \(maximum), so \(maximum) was used.")
        }
        // Out of Int's range only above (minimum is checked first); with no
        // maximum, saturate rather than trap.
        return (Int(exactly: truncated) ?? Int.max, nil)
    }

    // MARK: Enums

    /// One of `allowed`. Matching ignores case, surrounding spaces, dashes vs
    /// underscores and a trailing plural "s"; `aliases` maps other harmless
    /// spellings. An unknown value is an error that lists the allowed values.
    func choice(_ key: String, allowed: [String], aliases: [String: String] = [:], hints: [String: String] = [:]) throws -> String? {
        let list = allowed.map { "\"\($0)\"" }.joined(separator: ", ")
        switch values[key] {
        case .array?, .object?, .bool?:
            var message = "\(key) takes one value as text, one of \(list); got \(values[key].map(Self.typeName) ?? "something else")."
            if allowed.contains("all") {
                message += " To cover several, send \"all\" or make one call per value."
            }
            throw ToolInputError(message)
        default:
            break
        }
        guard let raw = try string(key) else { return nil }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        if allowed.contains(normalized) { return normalized }
        if let alias = aliases[normalized] { return alias }
        if normalized.hasSuffix("s") {
            let singular = String(normalized.dropLast())
            if allowed.contains(singular) { return singular }
            if let alias = aliases[singular] { return alias }
        }
        if allowed.contains(normalized + "s") { return normalized + "s" }

        var message = "\(key) must be one of \(list); got \"\(Self.shortened(raw))\"."
        if let hint = hints[normalized] ?? hints[String(normalized.dropLast())] {
            message += " \(hint)"
        }
        throw ToolInputError(message)
    }

    // MARK: Helpers

    static func shortened(_ text: String, limit: Int = 60) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }

    /// What to send instead of a bad number.
    private static func numberFix(key: String, default defaultValue: Int?, minimum: Int, maximum: Int?) -> String {
        if key == "offset" {
            return "Send 0 to start at the beginning, or the next_offset from the previous reply."
        }
        var fix = maximum.map { "Send a whole number from \(minimum) to \($0)" } ?? "Send a whole number of \(minimum) or more"
        fix += defaultValue.map { ", or leave it out for the default of \($0)." } ?? ", or leave it out."
        return fix
    }

    private static func typeName(_ value: Value) -> String {
        switch value {
        case .array: return "a list"
        case .object: return "an object"
        case .bool: return "true/false"
        case .null: return "null"
        case .string: return "text"
        case .int, .double: return "a number"
        default: return "another type"
        }
    }

    private static func describe(_ number: Double) -> String {
        if number.rounded() == number, abs(number) < 1e15 { return String(Int(number)) }
        return String(number)
    }

    /// Common mix-ups: a name from another tool or another API, mapped to the
    /// argument this tool actually takes.
    private static let mixUps: [String: [String]] = [
        "limit": ["count"],
        "max_results": ["count"],
        "max": ["count"],
        "n": ["count"],
        "top_k": ["count"],
        "count": ["limit"],
        "q": ["query"],
        "text": ["query"],
        "keywords": ["query"],
        "search": ["query"],
        "term": ["query"],
        "type": ["kind"],
        "kinds": ["kind"],
        "person": ["speaker"],
        "name": ["speaker"],
        "who": ["speaker"],
        "start_date": ["date_from"],
        "from": ["date_from"],
        "since": ["date_from"],
        "after": ["date_from"],
        "end_date": ["date_to"],
        "to": ["date_to"],
        "until": ["date_to"],
        "before": ["date_to"],
        "day": ["date", "date_from"],
        "range": ["date", "date_from"],
        "id": ["entry_id", "filename"],
        "file": ["filename"],
        "file_name": ["filename"],
        "path": ["filename"],
        "meeting": ["filename"],
        "start": ["offset"],
        "page": ["offset"],
    ]

    private static func suggestion(for key: String, allowed: Set<String>) -> String? {
        let lowered = key.lowercased().trimmingCharacters(in: .whitespaces)
        if lowered != key, allowed.contains(lowered) {
            return "Did you mean \"\(lowered)\"? Names are lowercase."
        }
        if let target = mixUps[lowered]?.first(where: allowed.contains) {
            return "Did you mean \"\(target)\"?"
        }
        return nil
    }
}

// MARK: - Argument sets shared by several tools

/// `count` plus the date arguments, for the list tools and `recent_context`.
struct ListArguments {
    let count: Int
    let countNotice: String?
    let dates: DateFilter

    init(_ arguments: ToolArguments, time: MCPTimeContext) throws {
        let count = try arguments.integer("count", default: 10, minimum: 1, maximum: ToolCatalog.maxCount)
        self.count = count.value ?? 10
        self.countNotice = count.notice
        self.dates = try arguments.dateFilter(time: time)
    }

    init(_ params: CallTool.Parameters, time: MCPTimeContext) throws {
        try self.init(ToolArguments(params), time: time)
    }
}

/// `filename`, `entry_id`, `offset` and `limit` for the read tools.
struct ReadArguments {
    let arguments: ToolArguments
    /// Trimmed, with a trailing `.md` removed.
    let filename: String
    let entryId: String?
    let offset: Int
    let limit: Int?
    let notices: [String]

    init(_ params: CallTool.Parameters, dayFilePrefix: String? = nil) throws {
        let arguments = try ToolArguments(params)
        self.arguments = arguments
        let entryId = try arguments.nonEmptyString("entry_id")
        self.entryId = entryId

        guard let raw = try arguments.nonEmptyString("filename") else {
            var message = "Missing required parameter: filename"
            if let entryId, let dayFilePrefix, let day = Self.day(fromEntryId: entryId) {
                message += ". Pass the day file with the entry_id, for this entry probably \"\(dayFilePrefix)\(day)\"."
            }
            throw ToolInputError(message)
        }
        self.filename = CaptureFileSuggestions.normalizedFilename(raw)

        let offset = try arguments.integer("offset", default: 0, minimum: 0)
        let limit = try arguments.integer("limit", default: nil, minimum: 1, maximum: ToolCatalog.maxReadLimit)
        self.offset = offset.value ?? 0
        self.limit = limit.value
        self.notices = [limit.notice].compactMap { $0 }
    }

    /// `dictation-20261127-182333-...` -> `2026-11-27`.
    static func day(fromEntryId entryId: String) -> String? {
        let digits = entryId.split { !$0.isNumber }.first { $0.count == 8 }
        guard let digits else { return nil }
        let text = String(digits)
        let year = text.prefix(4), month = text.dropFirst(4).prefix(2), day = text.suffix(2)
        return "\(year)-\(month)-\(day)"
    }
}
