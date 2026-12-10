import CryptoKit
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Writes the on-device title, line and summary into a saved meeting's
/// frontmatter (`ai_*` keys; see docs/capture-format.md). Same safety as
/// `MeetingQuickSummaryWriter`: one read-modify-write under the transcript
/// serializer, an atomic rewrite, idempotent. The file is never renamed, and
/// `title:` is never changed. The body gets two readable mirrors of the keys:
/// a `## Summary` section before the transcript, and the `# ` heading follows
/// `ai_title` while it stands in for `title:`.
enum MeetingTitlesFrontmatterWriter {
    static let version = "1"
    static let model = "gemma-4-e2b-it-q4km"

    enum Outcome: Equatable {
        case written
        /// Not a meeting, no frontmatter, already done at this version, or
        /// nothing to write.
        case skipped
        /// The transcript changed since the model read it (a speaker rename,
        /// a text fix): nothing written, and the job should read it again.
        case transcriptChanged
        case failed
    }

    /// True when the file carries this version's keys (the rescan's cheap,
    /// frontmatter-only check).
    static func isCurrentVersion(values: [String: String]) -> Bool {
        values[MeetingTitlesKeys.version] == version
    }

    /// True when the file is done: this version's keys, written from the
    /// speaker names it has now. A too-short meeting stays done whatever the
    /// names; anything else whose names changed since is labeled again.
    static func isCurrent(values: [String: String], speakers: String) -> Bool {
        guard isCurrentVersion(values: values) else { return false }
        if values[MeetingTitlesKeys.status] == NoSummaryStatus.tooShort.rawValue { return true }
        return values[MeetingTitlesKeys.speakers] == speakers
    }

    /// True when this version already wrote a line, a summary or a title.
    static func hasLabel(values: [String: String]) -> Bool {
        guard isCurrentVersion(values: values), values[MeetingTitlesKeys.status] == nil else { return false }
        return [MeetingTitlesKeys.title, MeetingTitlesKeys.line, MeetingTitlesKeys.summary]
            .contains { !(values[$0] ?? "").isEmpty }
    }

    /// `replaceableTitle` is the app-made `title:` the model's title may
    /// stand in for. `ai_title` is written only when the file's `title:`
    /// still equals it, so a rename (before or after) always wins.
    static func apply(
        _ label: MeetingTitlesLabel,
        replaceableTitle: String?,
        speakers: String,
        summaryLength: MeetingTitlesSummaryLength = .short,
        modelName: String = MeetingTitlesFrontmatterWriter.model,
        at url: URL,
        generatedAt: Date = Date(),
        fileManager: FileManager = .default,
        shouldWrite: () -> Bool = { true },
        isStillCurrent: (String) -> Bool = { _ in true }
    ) -> Outcome {
        do {
            return try MeetingTranscriptFileUpdateSerializer.sync(protecting: [url]) {
                guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return .failed }
                // The file changed under the job (a speaker rename): read it again.
                guard isStillCurrent(raw) else { return .transcriptChanged }
                guard let updated = markdown(
                    byApplying: label,
                    replaceableTitle: replaceableTitle,
                    speakers: speakers,
                    summaryLength: summaryLength,
                    modelName: modelName,
                    to: raw,
                    generatedAt: generatedAt
                ), updated != raw else { return .skipped }
                // Checked inside the serialized section, right before the write.
                guard shouldWrite() else { return .skipped }
                try TranscriptFileRewrite.write(updated, to: url)
                fileManager.restrictFileToOwnerOnly(at: url)
                return .written
            }
        } catch {
            return .failed
        }
    }

    /// Why a meeting has `ai_summary_version` but no summary. Values carry no
    /// content.
    enum NoSummaryStatus: String, Sendable {
        case tooShort = "too_short"
        case noUsableReply = "no_usable_reply"
    }

    /// Records that this version had nothing to write, so the meeting isn't
    /// read or sent to the model again until the version changes.
    @discardableResult
    static func recordNoSummary(
        _ status: NoSummaryStatus,
        speakers: String,
        at url: URL,
        generatedAt: Date = Date(),
        fileManager: FileManager = .default,
        shouldWrite: () -> Bool = { true },
        isStillCurrent: (String) -> Bool = { _ in true }
    ) -> Outcome {
        do {
            return try MeetingTranscriptFileUpdateSerializer.sync(protecting: [url]) {
                guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return .failed }
                guard isStillCurrent(raw) else { return .transcriptChanged }
                guard let updated = markdown(recordingNoSummary: status, speakers: speakers, to: raw, generatedAt: generatedAt),
                      updated != raw else { return .skipped }
                guard shouldWrite() else { return .skipped }
                try TranscriptFileRewrite.write(updated, to: url)
                fileManager.restrictFileToOwnerOnly(at: url)
                return .written
            }
        } catch {
            return .failed
        }
    }

    static func markdown(
        recordingNoSummary status: NoSummaryStatus,
        speakers: String,
        to raw: String,
        generatedAt: Date = Date()
    ) -> String? {
        guard let document = TranscriptFrontmatter.document(in: raw),
              document.values["capture_type"] == "meeting",
              !isCurrent(values: document.values, speakers: speakers) else { return nil }
        if status == .noUsableReply, hasLabel(values: document.values) {
            // A relabel (the speaker names changed) came back with nothing
            // usable. The earlier title and summary stay; only the names
            // this was tried with are recorded, so it isn't tried again.
            let speakersLine = yamlLine(MeetingTitlesKeys.speakers, speakers)
            var lines = document.lines.filter { frontmatterKey(in: $0) != MeetingTitlesKeys.speakers }
            let anchor = lines.lastIndex { frontmatterKey(in: $0) == MeetingTitlesKeys.version }
            lines.insert(speakersLine, at: anchor.map { $0 + 1 } ?? lines.endIndex)
            return "---\n\(lines.joined(separator: "\n"))\n---\n\(document.body)"
        }
        let retained = document.lines.filter { line in
            guard let key = frontmatterKey(in: line) else { return true }
            return !MeetingTitlesKeys.all.contains(key)
        }
        // The earlier label's keys go, so its body mirrors go with them.
        var body = MeetingTitlesBody.removingSummary(document.values[MeetingTitlesKeys.summary], from: document.body)
        body = MeetingTitlesBody.replacingHeading(
            from: [document.values[MeetingTitlesKeys.title]].compactMap { $0 },
            to: document.values["title"],
            in: body
        )
        let appended = [
            yamlLine(MeetingTitlesKeys.status, status.rawValue),
            yamlLine(MeetingTitlesKeys.model, model),
            yamlLine(MeetingTitlesKeys.version, version),
            yamlLine(MeetingTitlesKeys.speakers, speakers),
            yamlLine(MeetingTitlesKeys.generatedAt, DateFormattingHelper.formatISO8601(generatedAt)),
        ]
        return "---\n\((retained + appended).joined(separator: "\n"))\n---\n\(body)"
    }

    /// Pure transform. Nil when nothing should change.
    static func markdown(
        byApplying label: MeetingTitlesLabel,
        replaceableTitle: String?,
        speakers: String,
        summaryLength: MeetingTitlesSummaryLength = .short,
        modelName: String = MeetingTitlesFrontmatterWriter.model,
        to raw: String,
        generatedAt: Date = Date()
    ) -> String? {
        guard !label.isEmpty,
              let document = TranscriptFrontmatter.document(in: raw),
              document.values["capture_type"] == "meeting",
              !isCurrent(values: document.values, speakers: speakers) else { return nil }

        let savedTitle = document.values["title"].map(MeetingTitlesKeys.normalizedTitle)
        let mayReplaceTitle = document.values[MeetingTitlesKeys.titleSetByUser] != "true"
            && savedTitle != nil
            && !(savedTitle ?? "").isEmpty
            && replaceableTitle.map(MeetingTitlesKeys.normalizedTitle) == savedTitle

        let retained = document.lines.filter { line in
            guard let key = frontmatterKey(in: line) else { return true }
            return !MeetingTitlesKeys.all.contains(key)
        }
        var appended: [String] = []
        var writtenTitle: String?
        if let title = label.title, mayReplaceTitle, let savedTitle {
            appended.append(yamlLine(MeetingTitlesKeys.title, title))
            appended.append(yamlLine(MeetingTitlesKeys.titleReplaces, savedTitle))
            writtenTitle = yamlSafe(title)
        }
        if let line = label.line { appended.append(yamlLine(MeetingTitlesKeys.line, line)) }
        if let summary = label.summary {
            appended.append(yamlLine(MeetingTitlesKeys.summary, summary))
            // Only the non-default length is recorded, so Short files read
            // exactly as before.
            if summaryLength != .short { appended.append(yamlLine(MeetingTitlesKeys.summaryLength, summaryLength.rawValue)) }
        }
        guard !appended.isEmpty else { return nil }
        let resolvedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        appended += [
            yamlLine(MeetingTitlesKeys.model, resolvedModel.isEmpty ? model : resolvedModel),
            yamlLine(MeetingTitlesKeys.version, version),
            yamlLine(MeetingTitlesKeys.speakers, speakers),
            yamlLine(MeetingTitlesKeys.generatedAt, DateFormattingHelper.formatISO8601(generatedAt)),
        ]

        // The heading shows what Home shows: the model's title while it
        // stands in for `title:`, else `title:` again (an earlier model title
        // that this label doesn't repeat).
        var body = MeetingTitlesBody.replacingHeading(
            from: [savedTitle, document.values[MeetingTitlesKeys.title]].compactMap { $0 },
            to: writtenTitle ?? document.values["title"],
            in: document.body
        )
        let previousSummary = document.values[MeetingTitlesKeys.summary]
        if let summary = label.summary.map(yamlSafe), !summary.isEmpty {
            body = MeetingTitlesBody.settingSummary(summary, replacing: previousSummary, in: body)
        } else {
            body = MeetingTitlesBody.removingSummary(previousSummary, from: body)
        }
        return "---\n\((retained + appended).joined(separator: "\n"))\n---\n\(body)"
    }

    private static func frontmatterKey(in line: String) -> String? {
        guard line.first?.isWhitespace != true else { return nil }
        return line.split(separator: ":", maxSplits: 1).first.map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func yamlLine(_ key: String, _ value: String) -> String {
        "\(key): \(TranscriptFrontmatter.quotedYAMLScalar(yamlSafe(value)))"
    }

    /// One line of plain text a strict YAML reader accepts inside double
    /// quotes: line breaks (including U+0085, U+2028, U+2029) become spaces,
    /// and the byte-order mark and anything else outside YAML's printable set
    /// (control characters, U+FFFE, U+FFFF) are dropped. Quotes, backslashes and tabs are escaped by `quotedYAMLScalar`.
    static func yamlSafe(_ value: String) -> String {
        TranscriptFrontmatter.yamlPrintable(value)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
    }
}

/// A short, stable hash of the speaker names a label was written from. It
/// holds no names: only the first 12 hex digits of a SHA-256 over the sorted,
/// distinct names the model read ("You" and "Unknown speaker" included).
enum MeetingTitlesSpeakers {
    static func fingerprint(of turns: [MeetingTitlesTurn]) -> String {
        let names = Set(turns.map(\.speaker)).sorted()
        let digest = SHA256.hash(data: Data(names.joined(separator: "\n").utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}
