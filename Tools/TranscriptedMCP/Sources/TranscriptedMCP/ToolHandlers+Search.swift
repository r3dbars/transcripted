import Foundation
import MCP
import TranscriptedCaptureKit

// MARK: - search

func handleSearch(
    params: CallTool.Parameters,
    index: TranscriptIndex,
    meetingDirs: [URL],
    dictationDirs: [URL] = [],
    writingDirs: [URL] = [],
    time: MCPTimeContext = .live()
) throws -> CallTool.Result {
    let args: SearchArguments
    do { args = try SearchArguments(params, time: time) } catch { return invalidInputResult(error) }
    let query = args.query
    let kind = args.kind
    let speaker = args.speaker
    let count = args.count
    let dateFrom = args.dates.from
    let dateTo = args.dates.to
    let mode = args.mode

    var results = try index.searchContext(
        query: query,
        speaker: speaker,
        kind: kind,
        dateFrom: dateFrom,
        dateTo: dateTo,
        maxItems: count,
        mode: mode
    )

    hydrateMeetingTitles(in: &results.results, kind: \.kind, filename: \.filename, title: \.title, meetingDirs: meetingDirs)

    if results.results.isEmpty {
        return try contextEmptyResult(kind: kind, meetingDirs: meetingDirs, dictationDirs: dictationDirs, writingDirs: writingDirs, index: index)
    }

    trackAgentCaptureQueryObserved(
        toolKind: "search",
        captureKind: artifactKind(for: results.results.map(\.kind)),
        sourceCount: Set(results.results.map(\.filename)).count,
        resultCount: results.results.count
    )

    let json = try JSONEncoder.pretty.encode(results)
    return textResult(String(data: json, encoding: .utf8) ?? "{}")
}

// MARK: - recent_context

func handleRecentContext(
    params: CallTool.Parameters,
    index: TranscriptIndex,
    meetingDirs: [URL],
    dictationDirs: [URL],
    writingDirs: [URL] = [],
    time: MCPTimeContext = .live()
) throws -> CallTool.Result {
    let kind: ContextKind
    let list: ListArguments
    do {
        let arguments = try ToolArguments(params)
        kind = try arguments.contextKind()
        list = try ListArguments(arguments, time: time)
    } catch {
        return invalidInputResult(error)
    }

    var result = try index.listRecentContext(
        kind: kind,
        count: list.count,
        dateFrom: list.dates.from,
        dateTo: list.dates.to,
        timeZone: time.timeZone
    )
    hydrateMeetingTitles(in: &result.items, kind: \.kind, filename: \.filename, title: \.title, meetingDirs: meetingDirs)
    time.localizeTimestamps(in: &result.items, at: \.datetime)

    if result.items.isEmpty {
        return try contextEmptyResult(
            kind: kind,
            meetingDirs: meetingDirs,
            dictationDirs: dictationDirs,
            writingDirs: writingDirs,
            index: index,
            dateRange: list.dates.echo
        )
    }
    result.dateRange = list.dates.echo
    result.notices = list.countNotice.map { [$0] }

    trackAgentCaptureQueryObserved(
        toolKind: "recent",
        captureKind: artifactKind(for: result.items.map(\.kind)),
        sourceCount: Set(result.items.map(\.filename)).count,
        resultCount: result.items.count
    )

    let json = try JSONEncoder.pretty.encode(result)
    return textResult(String(data: json, encoding: .utf8) ?? "{}")
}

// MARK: - who_is

func handleWhoIs(params: CallTool.Parameters, index: TranscriptIndex) throws -> CallTool.Result {
    let speaker: String
    do {
        guard let name = try ToolArguments(params).nonEmptyString("speaker") else {
            throw ToolInputError("Missing required parameter: speaker")
        }
        speaker = name
    } catch {
        return invalidInputResult(error)
    }

    let profile = try index.getPersonProfile(speaker: speaker)

    if profile.meetingCount == 0 {
        return emptyOrMissingAgentCaptureQueryResult(
            "No meetings found for \"\(speaker)\". Try a different name or use list_meetings to see known speakers."
        )
    }

    trackAgentCaptureQueryObserved(
        toolKind: "speaker_lookup",
        captureKind: "meeting",
        sourceCount: profile.meetingCount,
        resultCount: profile.recentMeetings.count
    )

    let json = try JSONEncoder.pretty.encode(profile)
    return textResult(String(data: json, encoding: .utf8) ?? "{}")
}

// MARK: - Helpers

private func hydrateMeetingTitles<T>(
    in collection: inout [T],
    kind: KeyPath<T, ContextKind>,
    filename: KeyPath<T, String>,
    title: WritableKeyPath<T, String>,
    meetingDirs: [URL]
) {
    let filenames = collection.filter { $0[keyPath: kind] == .meeting }.map { $0[keyPath: filename] }
    let titles = frontmatterMeetingTitles(for: filenames, meetingDirs: meetingDirs)
    for index in collection.indices where collection[index][keyPath: kind] == .meeting {
        let name = collection[index][keyPath: filename]
        collection[index][keyPath: title] = titles[name] ?? name
    }
}

/// Empty payload for the mixed-context tools. A single-kind query reports only
/// that kind's folder and counts; `all` covers meetings, dictations, and writing.
private func contextEmptyResult(
    kind: ContextKind,
    meetingDirs: [URL],
    dictationDirs: [URL],
    writingDirs: [URL],
    index: TranscriptIndex,
    dateRange: ResolvedDateRange? = nil
) throws -> CallTool.Result {
    switch kind {
    case .meeting:
        return try emptyResult(scope: .meetings, searchedDirectories: meetingDirs, index: index, dateRange: dateRange)
    case .dictation:
        return try emptyResult(scope: .dictations, searchedDirectories: dictationDirs, index: index, dateRange: dateRange)
    case .writing:
        return try emptyResult(scope: .writing, searchedDirectories: writingDirs, index: index, dateRange: dateRange)
    case .all:
        return try emptyResult(
            scope: .mixed,
            searchedDirectories: meetingDirs + dictationDirs + writingDirs,
            index: index,
            dateRange: dateRange
        )
    }
}

private func artifactKind(for kinds: [ContextKind]) -> String {
    let set = Set(kinds).subtracting([.all])
    guard set.count == 1, let only = set.first else {
        return "mixed"
    }
    switch only {
    case .meeting:
        return "meeting"
    case .dictation:
        return "dictation"
    case .writing:
        return "writing"
    case .all:
        return "mixed"
    }
}
