import Foundation

// MARK: - Retroactive Speaker Updates: File Scanning & Frontmatter Parsing
//
// Extracted from RetroactiveSpeakerUpdater.swift (audit 2026-07-08 wave 2).
// Pure code motion: the library-wide file scan/pre-filter helpers and the
// YAML frontmatter speaker-row parser, used by the rename/merge scans in
// RetroactiveSpeakerUpdater.swift.

extension TranscriptSaver {

    // MARK: - Settings Rename/Merge Helpers

    /// Markdown transcripts under the capture directory, including user-created
    /// subfolders. Depth-bounded so audio bundles and deep trees stay cheap;
    /// the db_id frontmatter check still gates every write.
    static func transcriptMarkdownFiles(under directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }

        var files: [URL] = []
        for case let url as URL in enumerator {
            if enumerator.level > 4 {
                enumerator.skipDescendants()
                continue
            }
            if url.pathExtension == "md" {
                files.append(url)
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    /// Verdict from the cheap frontmatter pre-scan that gates retroactive rewrites.
    typealias FrontmatterScanResult = TranscriptFrontmatterScanner.Result

    /// Cheap pre-filter for the library-wide rename/merge scans. `db_id` lines are
    /// only ever written inside the YAML frontmatter `speakers:` block
    /// (`TranscriptFormatter.formatTranscriptMarkdown` and
    /// `writeFrontmatterSpeakerMetadata`), so reading a file only up to its closing
    /// `---` decides whether it can reference the profile at all — without loading
    /// whole transcript bodies into memory. The search is byte-level so chunk
    /// boundaries can't split UTF-8 sequences or the needle, and anything that does
    /// not look like a well-formed frontmatter block (no leading `---`, no closing
    /// `\n---\n` within the scan cap) falls back to the historical full read so no
    /// file is ever silently skipped on ambiguity.
    static func scanFrontmatter(at url: URL, for needle: String) -> FrontmatterScanResult {
        scanFrontmatter(at: url, forAny: [needle])
    }

    /// Scans the header once for the complete alias set, instead of reopening it
    /// for every candidate. The full-content validation still belongs to callers.
    static func scanFrontmatter(at url: URL, forAny needles: [String]) -> FrontmatterScanResult {
        TranscriptFrontmatterScanner.scan(at: url, for: needles)
    }

    struct FrontmatterSpeakerRow {
        var nameLineIndex: Int?
        /// Line of the row's `name_source:` marker, if any (`call_app`).
        var nameSourceLineIndex: Int?
        var channel: UtteranceChannel?
        var dbId: UUID?
        var name: String?
    }

    /// Parse the `speakers:` rows out of YAML frontmatter. Tolerates rows without
    /// a channel field (older dictation-era transcripts).
    static func parseFrontmatterSpeakerRows(in lines: [String]) -> [FrontmatterSpeakerRow] {
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [] }

        var rows: [FrontmatterSpeakerRow] = []
        var current: FrontmatterSpeakerRow?
        var inSpeakers = false
        var speakersIndent = 0

        for index in 1..<lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" { break }

            if !inSpeakers {
                if trimmed == "speakers:" {
                    inSpeakers = true
                    speakersIndent = line.prefix(while: { $0 == " " }).count
                }
                continue
            }

            let indent = line.prefix(while: { $0 == " " }).count
            if !trimmed.isEmpty, indent <= speakersIndent, !trimmed.hasPrefix("-") {
                break
            }

            var key = trimmed
            if trimmed.hasPrefix("- ") {
                if let row = current { rows.append(row) }
                current = FrontmatterSpeakerRow()
                key = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            guard current != nil else { continue }

            // Keys match at the start of the line, so `call_app_name:` is never
            // read as the row's `name:`.
            if key.hasPrefix("db_id: ") {
                current?.dbId = extractYAMLQuotedString(from: key, prefix: "db_id: ").flatMap(UUID.init(uuidString:))
            } else if key.hasPrefix("name: ") {
                guard let value = extractYAMLQuotedString(from: key, prefix: "name: ") else { continue }
                current?.name = value
                current?.nameLineIndex = index
            } else if key.hasPrefix("name_source:") {
                current?.nameSourceLineIndex = index
            } else if key.hasPrefix("channel: ") {
                let raw = String(key.dropFirst("channel: ".count)).trimmingCharacters(in: .whitespaces)
                current?.channel = UtteranceChannel(rawValue: raw)
            }
        }
        if let row = current { rows.append(row) }
        return rows
    }

    /// Parse a YAML double-quoted string value after a known key prefix.
    /// Handles backslash escape sequences (`\"`, `\\`, etc.) and returns the unescaped value.
    /// Returns nil if the prefix is not found or the closing quote is missing.
    static func extractYAMLQuotedString(from line: String, prefix: String) -> String? {
        let fullPrefix = prefix + "\""
        guard let prefixRange = line.range(of: fullPrefix) else { return nil }
        return TranscriptFrontmatter.decodeYAMLQuoted(line, from: prefixRange.upperBound)?.value
    }

}
