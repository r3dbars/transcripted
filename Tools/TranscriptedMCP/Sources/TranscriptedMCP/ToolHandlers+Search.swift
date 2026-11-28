import Foundation
import MCP
import TranscriptedCaptureKit

// MARK: - search

func handleSearch(
    params: CallTool.Parameters,
    index: TranscriptIndex,
    meetingDirs: [URL],
    dictationDirs: [URL] = [],
    writingDirs: [URL] = []
) throws -> CallTool.Result {
    guard let query = params.arguments?["query"]?.stringValue,
          !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return invalidAgentCaptureQueryInputResult("Missing required parameter: query")
    }

    let kind = parseContextKind(params.arguments?["kind"]?.stringValue)
    let speaker = params.arguments?["speaker"]?.stringValue
    let count = max(1, min(params.arguments?["count"]?.intValue ?? 10, 50))
    let dateFrom = params.arguments?["date_from"]?.stringValue
    let dateTo = params.arguments?["date_to"]?.stringValue
    let mode = parseSearchMode(params.arguments?["mode"]?.stringValue)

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
    if var loose = results.looseMatches {
        hydrateMeetingTitles(in: &loose, kind: \.kind, filename: \.filename, title: \.title, meetingDirs: meetingDirs)
        results.looseMatches = loose
    }

    if results.results.isEmpty {
        let empty = try contextEmptyResult(kind: kind, meetingDirs: meetingDirs, dictationDirs: dictationDirs, writingDirs: writingDirs, index: index)
        return try searchEmptyResult(empty, reply: results, kind: kind)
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

func handleRecentContext(params: CallTool.Parameters, index: TranscriptIndex, meetingDirs: [URL], dictationDirs: [URL], writingDirs: [URL] = []) throws -> CallTool.Result {
    let kind = parseContextKind(params.arguments?["kind"]?.stringValue)
    let count = max(1, min(params.arguments?["count"]?.intValue ?? 10, 50))
    let dateFrom = params.arguments?["date_from"]?.stringValue
    let dateTo = params.arguments?["date_to"]?.stringValue

    var result = try index.listRecentContext(kind: kind, count: count, dateFrom: dateFrom, dateTo: dateTo)
    hydrateMeetingTitles(in: &result.items, kind: \.kind, filename: \.filename, title: \.title, meetingDirs: meetingDirs)

    if result.items.isEmpty {
        return try contextEmptyResult(kind: kind, meetingDirs: meetingDirs, dictationDirs: dictationDirs, writingDirs: writingDirs, index: index)
    }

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
    guard let speaker = params.arguments?["speaker"]?.stringValue,
          !speaker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return invalidAgentCaptureQueryInputResult("Missing required parameter: speaker")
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

private func parseContextKind(_ raw: String?) -> ContextKind {
    guard let raw, let kind = ContextKind(rawValue: raw.lowercased()) else {
        return .all
    }
    return kind
}

/// Default to hybrid so paraphrase matches surface without the caller opting in.
/// Falls back to lexical automatically when no embedding backend is available.
private func parseSearchMode(_ raw: String?) -> SearchMode {
    guard let raw, let mode = SearchMode(rawValue: raw.lowercased()) else {
        return .hybrid
    }
    return mode
}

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
    index: TranscriptIndex
) throws -> CallTool.Result {
    switch kind {
    case .meeting:
        return try emptyResult(scope: .meetings, searchedDirectories: meetingDirs, index: index)
    case .dictation:
        return try emptyResult(scope: .dictations, searchedDirectories: dictationDirs, index: index)
    case .writing:
        return try emptyResult(scope: .writing, searchedDirectories: writingDirs, index: index)
    case .all:
        return try emptyResult(scope: .mixed, searchedDirectories: meetingDirs + dictationDirs + writingDirs, index: index)
    }
}

/// The `search` reply when nothing matched by words: today's self-describing
/// empty payload (searched directories, indexed counts, hint) with the search
/// fields beside it. The hint says an empty result is not proof, unless the
/// library itself is empty, where the indexing hint is the useful one.
private func searchEmptyResult(_ empty: CallTool.Result, reply: ContextSearchResult, kind: ContextKind) throws -> CallTool.Result {
    guard case .text(let text, _, _) = empty.content.first,
          var payload = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          let fields = try JSONSerialization.jsonObject(with: JSONEncoder.pretty.encode(reply)) as? [String: Any] else {
        return empty
    }
    let counts = try JSONDecoder().decode(EmptyQueryResult.self, from: Data(text.utf8))
    let indexed: Int
    let subject: String
    switch kind {
    case .meeting:
        indexed = counts.indexedMeetings ?? 0
        subject = "No meetings"
    case .dictation:
        indexed = counts.indexedDictationDays ?? 0
        subject = "No dictations"
    case .writing:
        indexed = counts.indexedWritingDays ?? 0
        subject = "No writing"
    case .all:
        indexed = (counts.indexedMeetings ?? 0) + (counts.indexedDictationDays ?? 0) + (counts.indexedWritingDays ?? 0)
        subject = "No items"
    }
    payload.merge(fields) { _, new in new }
    if indexed > 0 {
        payload["hint"] = "\(subject) matched these words or filters. An empty result is not proof it was never said: try other words (a name, a project, a distinctive term), fewer words, or a wider date range."
    }
    let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
    return textResult(String(data: data, encoding: .utf8) ?? text, isError: empty.isError ?? false)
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
