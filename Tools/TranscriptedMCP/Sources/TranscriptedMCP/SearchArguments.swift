import Foundation
import MCP

// MARK: - search / recent_context arguments

extension ToolArguments {
    /// `kind`: all (default), meeting, dictation or writing; plurals and case
    /// are fine, anything else is an error.
    func contextKind() throws -> ContextKind {
        guard let raw = try choice("kind", allowed: ToolCatalog.kinds, aliases: ToolCatalog.kindAliases) else {
            return .all
        }
        return ContextKind(rawValue: raw) ?? .all
    }

    /// The longest `speaker` accepted. A name is short; a pasted paragraph
    /// is a mistake, and would otherwise surface as a database error.
    static let maxSpeakerCharacters = 200

    /// `speaker` for `search` and `who_is`: a person's name, at most
    /// `maxSpeakerCharacters` long.
    func speakerName() throws -> String? {
        guard let name = try nonEmptyString("speaker") else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= Self.maxSpeakerCharacters else {
            throw ToolInputError(
                "speaker is too long (\(trimmed.count) characters, at most \(Self.maxSpeakerCharacters)). Send just the person's name as it appears in meeting transcripts, for example \"Dana\" or \"You\"."
            )
        }
        return name
    }

    /// `mode`: hybrid (default), lexical or semantic. A host without an
    /// embedding backend still runs word matching for every mode.
    func searchMode() throws -> SearchMode {
        guard let raw = try choice("mode", allowed: ToolCatalog.modes, aliases: ToolCatalog.modeAliases) else {
            return .hybrid
        }
        return SearchMode(rawValue: raw) ?? .hybrid
    }
}

/// Everything `search` takes, checked. `dateRange` and `notices` are what the
/// reply echoes back (see `SearchReplyExtras`).
struct SearchArguments {
    let query: String
    let kind: ContextKind
    let mode: SearchMode
    let speaker: String?
    let count: Int
    let dates: DateFilter
    let notices: [String]

    init(_ params: CallTool.Parameters, time: MCPTimeContext) throws {
        let arguments = try ToolArguments(params)
        guard let query = try arguments.nonEmptyString("query") else {
            throw ToolInputError("Missing required parameter: query")
        }
        self.query = query
        self.kind = try arguments.contextKind()
        self.mode = try arguments.searchMode()
        self.speaker = try arguments.speakerName()
        let list = try ListArguments(arguments, time: time)
        self.count = list.count
        self.dates = list.dates
        self.notices = [list.countNotice].compactMap { $0 }
    }

    /// What the `search` reply should carry besides its results.
    var replyExtras: SearchReplyExtras {
        SearchReplyExtras(dateRange: dates.echo, notices: notices.isEmpty ? nil : notices)
    }
}

/// Fields the `search` reply adds next to its results: the resolved date
/// filter (`date_range`) and argument adjustments such as a capped count
/// (`notices`). Both are omitted when empty.
struct SearchReplyExtras: Codable, Equatable {
    let dateRange: ResolvedDateRange?
    let notices: [String]?

    enum CodingKeys: String, CodingKey {
        case dateRange = "date_range"
        case notices
    }
}
