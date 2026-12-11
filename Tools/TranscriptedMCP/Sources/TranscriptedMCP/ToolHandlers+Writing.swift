import Foundation
import MCP
import TranscriptedCaptureKit

// Writing day files (`Writing_<date>.md`): what the user wrote with the
// Transcripted keyboard. These mirror list_dictations / read_dictation so an
// agent that knows one knows the other.

// MARK: - list_writing

func handleListWriting(params: CallTool.Parameters, index: TranscriptIndex, writingDirs: [URL], time: MCPTimeContext = .live()) throws -> CallTool.Result {
    let args: ListArguments
    do { args = try ListArguments(params, time: time) } catch { return invalidInputResult(error) }

    var results = try index.listWritingDays(count: args.count, dateFrom: args.dates.from, dateTo: args.dates.to)
    for i in results.indices {
        results[i].datetime = time.dayTimestamp(stored: results[i].datetime, date: results[i].date, entryCount: results[i].entryCount)
    }

    if results.isEmpty {
        return try emptyResult(scope: .writing, searchedDirectories: writingDirs, index: index, dateRange: args.dates.echo)
    }

    trackAgentCaptureQueryObserved(
        toolKind: "list",
        captureKind: "writing",
        sourceCount: results.count,
        resultCount: results.count
    )

    let json = try JSONEncoder.pretty.encode(results)
    return textResult(String(data: json, encoding: .utf8) ?? "[]")
}

// MARK: - read_writing

func handleReadWriting(params: CallTool.Parameters, writingDirs: [URL], meetingDirs: [URL] = [], time: MCPTimeContext = .live()) throws -> CallTool.Result {
    let read: ReadArguments
    do { read = try ReadArguments(params, dayFilePrefix: "Writing_") } catch { return invalidInputResult(error) }
    let filename = read.filename
    if let pointer = CaptureFileSuggestions.otherToolMessage(for: filename, kind: .writing) {
        return invalidAgentCaptureQueryInputResult(pointer)
    }
    let notFound = { () -> CallTool.Result in
        if let pointer = CaptureFileSuggestions.otherToolMessage(for: filename, kind: .writing, meetingDirs: meetingDirs) {
            return invalidAgentCaptureQueryInputResult(pointer)
        }
        return emptyOrMissingAgentCaptureQueryResult(
            CaptureFileSuggestions.notFoundMessage(kind: .writing, requested: filename, in: writingDirs),
            isError: true
        )
    }
    let markdownURL: URL
    switch CapturePathSecurity.resolveReadableFile(named: filename, appendingExtension: "md", in: writingDirs) {
    case .valid(let url):
        markdownURL = url
    case .missing:
        return notFound()
    case .invalid:
        return invalidAgentCaptureQueryInputResult("Invalid filename: \(filename)")
    }

    // In the flat shared-folder layout the writing folder also holds meetings
    // and dictations; only a writing day file is readable through this tool.
    guard CaptureMarkdown.captureKind(of: markdownURL) == .writingDay,
          let (day, content) = TranscriptLoader.loadWritingDayWithContent(markdownURL) else {
        return notFound()
    }

    if let entryId = read.entryId {
        guard let entry = day.entries.first(where: { $0.id == entryId }) else {
            return emptyOrMissingAgentCaptureQueryResult(
                "Entry not found: \(entryId). Use recent_context or search to inspect entry IDs.",
                isError: true
            )
        }

        trackAgentCaptureQueryObserved(
            toolKind: "read",
            captureKind: "writing",
            sourceCount: 1,
            resultCount: 1
        )

        let result = """
        # \(entry.title)

        Captured: \(time.localTimestamp(entry.createdAt))
        Source app: \(entry.sourceAppName)
        Words: \(entry.wordCount)
        Accepted words: \(entry.acceptedWordCount)

        \(entry.text)
        """
        return textResult(result)
    }

    let offset = read.offset
    let limit = read.limit
    let paginationRequested = limit != nil || offset > 0

    if !paginationRequested, content.count <= maxUnpaginatedReadCharacters {
        trackAgentCaptureQueryObserved(
            toolKind: "read",
            captureKind: "writing",
            sourceCount: 1,
            resultCount: day.entries.count
        )
        return textResult(content)
    }

    return try writingDayPageResult(day: day, filename: filename, offset: offset, limit: limit, time: time, notices: read.notices)
}

/// Bounded writing-day read, mirroring the dictation-day window.
private func writingDayPageResult(
    day: AgentWritingDay,
    filename: String,
    offset: Int,
    limit: Int?,
    time: MCPTimeContext,
    notices: [String]
) throws -> CallTool.Result {
    let total = day.entries.count
    let start = min(offset, total)
    let end: Int
    if let limit {
        // Clamp before adding: `start + limit` overflows for a near-Int.max
        // limit. `start <= total`, so `total - start` can't overflow.
        let requested = max(1, limit)
        end = requested >= total - start ? total : start + requested
    } else {
        end = autoWindowEnd(items: day.entries, start: start) {
            $0.text.count + $0.title.count + paginationItemOverheadCharacters * 3
        }
    }

    var entries = Array(day.entries[start..<end])
    time.localizeTimestamps(in: &entries, at: \.createdAt)
    let returned = entries.count
    let truncated = start + returned < total
    let nextOffset = truncated ? start + returned : nil

    let hint: String
    if total == 0 {
        hint = "This writing day has no entries."
    } else if offset >= total {
        hint = "offset \(offset) is past the end — this day has \(total) entries. Retry with a smaller offset."
    } else if let nextOffset {
        hint = "Showing entries \(start)-\(end - 1) of \(total). Call read_writing again with offset=\(nextOffset) to continue, or pass entry_id for one specific entry."
    } else {
        hint = "End of day — all remaining entries included."
    }

    let page = WritingDayPage(
        filename: filename,
        date: day.date,
        totalEntries: total,
        offset: offset,
        returned: returned,
        truncated: truncated,
        nextOffset: nextOffset,
        hint: hint,
        entries: entries,
        notices: notices.isEmpty ? nil : notices
    )

    let json = try JSONEncoder.pretty.encode(page)
    trackAgentCaptureQueryObserved(
        toolKind: "read",
        captureKind: "writing",
        sourceCount: 1,
        resultCount: returned
    )
    return textResult(String(data: json, encoding: .utf8) ?? "{}")
}
