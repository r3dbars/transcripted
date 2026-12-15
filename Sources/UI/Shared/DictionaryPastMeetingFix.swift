import CryptoKit
import Foundation
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

/// Which saved meetings a dictionary correction would still change.
struct DictionaryPastMeetingScan: Equatable, Sendable {
    let meetingURLs: [URL]
    /// Total spots across those meetings, for the confirm message.
    let spotCount: Int

    var meetingCount: Int { meetingURLs.count }
}

/// One meeting a fix rewrote. The original text lives in the backup file, so
/// Undo still works after the app quits.
struct DictionaryPastMeetingFileChange: Codable, Equatable, Sendable {
    let path: String
    let backupFilename: String
    /// What the fix wrote. Undo only restores a meeting that still matches it.
    let updatedSHA256: String

    /// The meeting's file name. Undo and cleanup look it up in the current
    /// meetings folder, so a library moved in Settings still finds it.
    var filename: String { URL(fileURLWithPath: path).lastPathComponent }

    func url(in meetingsDirectory: URL) -> URL {
        meetingsDirectory.appendingPathComponent(filename, isDirectory: false)
    }
}

/// What one "Fix them" click changed, saved next to the backups.
struct DictionaryPastMeetingFixReceipt: Codable, Equatable, Sendable {
    let id: String
    let createdAt: Date
    let spoken: String
    let replacement: String
    var changes: [DictionaryPastMeetingFileChange]
    /// Meetings that matched but were busy (being re-transcribed), missing, or
    /// could not be read or backed up. They are left exactly as they were.
    let skippedCount: Int

    var entry: CustomDictionaryEntry {
        CustomDictionaryEntry(spoken: spoken, replacement: replacement)
    }

    var fixedCount: Int { changes.count }
}

struct DictionaryPastMeetingUndoResult: Equatable, Sendable {
    let restoredURLs: [URL]
    /// Meetings that changed again after the fix (a rename, a re-transcribe,
    /// another fix), so undo left the newer version alone.
    let keptCount: Int
    /// Meetings whose backup is gone (deleted with the meeting, or aged out),
    /// so there was nothing to put back.
    var missingBackupCount: Int = 0
    /// Meetings that were busy (being re-transcribed) or couldn't be written.
    /// Their backups stay, so Undo can try them again.
    var busyCount: Int = 0
    /// What's left to undo, or nil when nothing is.
    var remaining: DictionaryPastMeetingFixReceipt?
}

/// Copy for the line under a correction and its confirm step. Kept out of the
/// SwiftUI file so fast tests can pin it.
enum DictionaryPastMeetingFixCopy {
    static func found(_ meetings: Int) -> String {
        "Also in \(meetingPhrase(meetings, past: true))."
    }

    static func fixAction(_ meetings: Int) -> String {
        meetings == 1 ? "Fix it" : "Fix them"
    }

    static let fixing = "Fixing\u{2026}"
    static let undoing = "Undoing\u{2026}"
    static let undoAction = "Undo"
    static let retryAction = "Try again"

    static func fixed(count: Int, remaining: Int) -> String {
        let fixed = "Fixed \(meetingPhrase(count, past: false))."
        guard remaining > 0 else { return fixed }
        return fixed + " \(remaining) more couldn\u{2019}t be changed yet."
    }

    static func fixOutcomeNote(_ receipt: DictionaryPastMeetingFixReceipt) -> String? {
        guard receipt.fixedCount == 0 else { return nil }
        return receipt.skippedCount > 0
            ? "Couldn\u{2019}t change those meetings. They may be busy or gone."
            : "Those meetings are already fixed."
    }

    static func undone(_ result: DictionaryPastMeetingUndoResult) -> String? {
        var notes: [String] = []
        if result.keptCount > 0 {
            notes.append(result.keptCount == 1
                ? "1 meeting was edited since the fix, so it wasn\u{2019}t undone."
                : "\(result.keptCount) meetings were edited since the fix, so they weren\u{2019}t undone.")
        }
        if result.missingBackupCount > 0 {
            notes.append(result.missingBackupCount == 1
                ? "1 meeting\u{2019}s backup is gone, so it stays fixed."
                : "\(result.missingBackupCount) meetings\u{2019} backups are gone, so they stay fixed.")
        }
        if result.busyCount > 0 {
            notes.append(result.busyCount == 1
                ? "1 meeting was busy, so it wasn\u{2019}t undone yet."
                : "\(result.busyCount) meetings were busy, so they weren\u{2019}t undone yet.")
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    /// A fix whose correction is no longer in the list, shown under the list
    /// so it can still be undone.
    static func earlierFix(_ entry: CustomDictionaryEntry, meetings: Int) -> String {
        "Changed \u{201C}\(entry.spoken)\u{201D} to \u{201C}\(entry.replacement)\u{201D} in \(meetings == 1 ? "1 meeting" : "\(meetings) meetings")."
    }

    static func confirmTitle(_ scan: DictionaryPastMeetingScan) -> String {
        "Fix \(meetingPhrase(scan.meetingCount, past: true))?"
    }

    static func confirmMessage(_ entry: CustomDictionaryEntry, scan: DictionaryPastMeetingScan) -> String {
        let spots = scan.spotCount == 1 ? "1 spot" : "\(scan.spotCount) spots"
        return "\u{201C}\(entry.spoken)\u{201D} becomes \u{201C}\(entry.replacement)\u{201D} in \(spots), in any capitalization. Only what was said changes, not titles, names or notes. You can undo this for 3 days."
    }

    static func confirmAction(_ scan: DictionaryPastMeetingScan) -> String {
        "Fix \(meetingPhrase(scan.meetingCount, past: false))"
    }

    private static func meetingPhrase(_ count: Int, past: Bool) -> String {
        let noun = count == 1 ? "meeting" : "meetings"
        return past ? "\(count) past \(noun)" : "\(count) \(noun)"
    }
}

/// Applies a Settings dictionary correction to meetings that were saved before
/// the correction existed. New meetings already get the dictionary at
/// transcription time; this runs the same rules over the saved Markdown.
///
/// Only the spoken transcript changes: the turns between the `## Transcript`
/// heading and the next section. Frontmatter, the title, the "Recorded …"
/// line, timestamps, speaker labels, the footer and any section after the
/// transcript (the user's notes, old summaries) are never touched. Words
/// inside links, email addresses, file paths and code spans are skipped too.
/// Line breaks are never added or removed.
enum DictionaryPastMeetingFix {
    private static let excludedMarkdownFilenames: Set<String> = ["AGENT.md", "CLAUDE.md"]

    /// A rule that only lowercases ("Okay" -> "okay"), or doesn't change the
    /// text at all, is never offered for past meetings: it would flatten
    /// proper capitals across the library.
    static func offersPastFix(for entry: CustomDictionaryEntry) -> Bool {
        guard entry.spoken.caseInsensitiveCompare(entry.replacement) == .orderedSame else { return true }
        return entry.replacement != entry.spoken && entry.replacement != entry.replacement.lowercased()
    }

    // MARK: - Library

    /// Saved meeting transcripts directly in the meetings folder, newest name
    /// first. Mirrors the Home scanner's file filter.
    static func meetingTranscriptURLs(
        in directory: URL,
        fileManager: FileManager = .default
    ) -> [URL] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return urls
            .filter { url in
                url.pathExtension == "md"
                    && !url.deletingPathExtension().lastPathComponent.hasSuffix(".summary")
                    && !excludedMarkdownFilenames.contains(url.lastPathComponent)
                    && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// For each correction, the saved meetings it would still change. Each file
    /// is read at most once. Corrections with no matches, or that aren't
    /// offered (see `offersPastFix`), are left out of the result.
    static func scan(
        entries: [CustomDictionaryEntry],
        in directory: URL,
        cache: DictionaryPastMeetingTextCache? = nil,
        cacheGeneration: UInt64? = nil,
        fileManager: FileManager = .default,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> [CustomDictionaryEntry: DictionaryPastMeetingScan] {
        scan(offering: entries, allEntries: entries, in: directory, cache: cache, cacheGeneration: cacheGeneration, fileManager: fileManager, isCancelled: isCancelled)
    }

    /// The saved meetings one correction would still change, or nil when none
    /// would. Only this correction's matcher runs; `allEntries` only decides
    /// which longer phrases win over it, the same as `fix`.
    static func scan(
        entry: CustomDictionaryEntry,
        allEntries: [CustomDictionaryEntry],
        in directory: URL,
        fileManager: FileManager = .default,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> DictionaryPastMeetingScan? {
        scan(offering: [entry], allEntries: allEntries, in: directory, cache: nil, cacheGeneration: nil, fileManager: fileManager, isCancelled: isCancelled)[entry]
    }

    private static func scan(
        offering entries: [CustomDictionaryEntry],
        allEntries: [CustomDictionaryEntry],
        in directory: URL,
        cache: DictionaryPastMeetingTextCache?,
        cacheGeneration: UInt64?,
        fileManager: FileManager,
        isCancelled: () -> Bool
    ) -> [CustomDictionaryEntry: DictionaryPastMeetingScan] {
        let matchers = entries
            .filter(offersPastFix(for:))
            .compactMap { entry -> (Matcher, String)? in
                guard let matcher = Matcher(entry: entry, allEntries: allEntries),
                      let firstWord = entry.spoken.split(whereSeparator: \.isWhitespace).first else {
                    return nil
                }
                return (matcher, String(firstWord))
            }
        guard !matchers.isEmpty else { return [:] }
        let generation = cacheGeneration ?? cache?.generation

        var urlsByEntry: [CustomDictionaryEntry: [URL]] = [:]
        var spotsByEntry: [CustomDictionaryEntry: Int] = [:]
        let meetingURLs = meetingTranscriptURLs(in: directory, fileManager: fileManager)
        defer {
            if !isCancelled() { cache?.retainOnly(meetingURLs) }
        }
        for url in meetingURLs {
            if isCancelled() { return [:] }
            let read = { () -> [String]? in
                guard let markdown = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                return spokenSegments(in: markdown)
            }
            let segments: [String]?
            if let cache {
                segments = cache.segments(for: url, generation: generation, read: read)
            } else {
                segments = read()
            }
            guard let segments, !segments.isEmpty else { continue }
            let spoken = segments.joined(separator: "\n")

            for (matcher, firstWord) in matchers {
                // Cheap prefilter so a long dictionary doesn't run every regex
                // over every meeting.
                guard spoken.range(of: firstWord, options: [.caseInsensitive, .diacriticInsensitive]) != nil else {
                    continue
                }
                let spots = segments.reduce(0) { $0 + matcher.fixRanges(in: $1).count }
                if spots > 0 {
                    urlsByEntry[matcher.entry, default: []].append(url)
                    spotsByEntry[matcher.entry, default: 0] += spots
                }
            }
        }
        var result: [CustomDictionaryEntry: DictionaryPastMeetingScan] = [:]
        for (entry, urls) in urlsByEntry {
            result[entry] = DictionaryPastMeetingScan(meetingURLs: urls, spotCount: spotsByEntry[entry] ?? 0)
        }
        return result
    }

    // MARK: - File updates

    /// Rewrites every listed meeting that still has something to fix. Each
    /// meeting's original text is backed up before it is written. A meeting
    /// that is being re-transcribed, can't be read, or can't be backed up is
    /// skipped and counted, never half-written. The file's creation date is
    /// kept so Home's order doesn't change.
    static func fix(
        _ entry: CustomDictionaryEntry,
        allEntries: [CustomDictionaryEntry],
        meetingsAt urls: [URL],
        backups: DictionaryPastMeetingBackupStore,
        now: Date = Date(),
        fileManager: FileManager = .default,
        isSameCapture: (URL, String) -> Bool = { _, _ in true }
    ) -> DictionaryPastMeetingFixReceipt {
        let id = UUID().uuidString
        var changes: [DictionaryPastMeetingFileChange] = []
        var skipped = 0

        if offersPastFix(for: entry), let matcher = Matcher(entry: entry, allEntries: allEntries) {
            for (index, url) in urls.enumerated() {
                do {
                    let change: DictionaryPastMeetingFileChange? = try MeetingTranscriptFileUpdateSerializer.sync(protecting: [url]) { () throws -> DictionaryPastMeetingFileChange? in
                        let raw = try String(contentsOf: url, encoding: .utf8)
                        // A different capture under a counted name is left
                        // alone, and counted as skipped.
                        guard isSameCapture(url, raw) else { throw DifferentCaptureError() }
                        let result = replacing(with: matcher, in: raw)
                        guard result.count > 0, result.markdown != raw else { return nil }
                        let backupFilename = try backups.writeBackup(raw, id: id, index: index, fileManager: fileManager)
                        try writePreservingCreationDate(result.markdown, to: url, fileManager: fileManager)
                        return DictionaryPastMeetingFileChange(
                            path: url.path,
                            backupFilename: backupFilename,
                            updatedSHA256: sha256(result.markdown)
                        )
                    }
                    if let change {
                        changes.append(change)
                        // Saved every few meetings, so a crash mid-fix still
                        // leaves an Undo for most of the meetings changed.
                        guard changes.count % 10 == 1 else { continue }
                        try? backups.save(DictionaryPastMeetingFixReceipt(
                            id: id,
                            createdAt: now,
                            spoken: entry.spoken,
                            replacement: entry.replacement,
                            changes: changes,
                            skippedCount: skipped
                        ), fileManager: fileManager)
                    }
                } catch {
                    skipped += 1
                }
            }
        }

        let receipt = DictionaryPastMeetingFixReceipt(
            id: id,
            createdAt: now,
            spoken: entry.spoken,
            replacement: entry.replacement,
            changes: changes,
            skippedCount: skipped
        )
        if changes.isEmpty {
            backups.remove(id: id, fileManager: fileManager)
        } else {
            // Undo still works this session if saving the receipt fails; only
            // the after-relaunch Undo is lost.
            try? backups.save(receipt, fileManager: fileManager)
        }
        return receipt
    }

    /// Puts each meeting back from its backup, but only when nothing else has
    /// written it since the fix. Otherwise undo would silently throw that work
    /// away. Meetings are looked up by name in `meetingsDirectory`. A meeting
    /// that is busy keeps its backup, and comes back in `remaining` so Undo
    /// can try it again.
    static func undo(
        _ receipt: DictionaryPastMeetingFixReceipt,
        meetingsDirectory: URL,
        backups: DictionaryPastMeetingBackupStore,
        fileManager: FileManager = .default
    ) -> DictionaryPastMeetingUndoResult {
        var restored: [URL] = []
        var kept = 0
        var missingBackups = 0
        var busy: [DictionaryPastMeetingFileChange] = []

        for change in receipt.changes {
            guard let original = try? backups.readBackup(change, id: receipt.id) else {
                missingBackups += 1
                continue
            }
            let url = change.url(in: meetingsDirectory)
            do {
                let didRestore: Bool = try MeetingTranscriptFileUpdateSerializer.sync(protecting: [url]) { () throws -> Bool in
                    guard let current = try? String(contentsOf: url, encoding: .utf8),
                          sha256(current) == change.updatedSHA256 else { return false }
                    try writePreservingCreationDate(original, to: url, fileManager: fileManager)
                    return true
                }
                if didRestore {
                    restored.append(url)
                } else {
                    kept += 1
                }
            } catch {
                busy.append(change)
            }
        }

        let remaining = backups.keepOnly(busy, of: receipt, fileManager: fileManager)
        return DictionaryPastMeetingUndoResult(
            restoredURLs: restored,
            keptCount: kept,
            missingBackupCount: missingBackups,
            busyCount: busy.count,
            remaining: remaining
        )
    }

    private static func writePreservingCreationDate(_ text: String, to url: URL, fileManager: FileManager) throws {
        try TranscriptFileRewrite.write(text, to: url, fileManager: fileManager)
        fileManager.restrictFileToOwnerOnly(at: url)
    }

    static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Pure text

    /// One correction plus the longer corrections that win over it, the same
    /// way live transcription applies the longest phrase first.
    struct Matcher {
        let entry: CustomDictionaryEntry
        let regex: NSRegularExpression
        let longerRules: [NSRegularExpression]

        init?(entry: CustomDictionaryEntry, allEntries: [CustomDictionaryEntry]) {
            guard let regex = CustomDictionaryTextProcessor.matcher(for: entry.spoken) else { return nil }
            self.entry = entry
            self.regex = regex
            let spoken = Self.normalized(entry.spoken)
            self.longerRules = allEntries.compactMap { other in
                let otherSpoken = Self.normalized(other.spoken)
                guard otherSpoken.count > spoken.count, otherSpoken.contains(spoken) else { return nil }
                return CustomDictionaryTextProcessor.matcher(for: other.spoken)
            }
        }

        private static func normalized(_ text: String) -> String {
            text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        /// Matches that would actually change something.
        func fixRanges(in segment: String) -> [NSRange] {
            let text = segment as NSString
            let fullRange = NSRange(location: 0, length: text.length)
            let matches = regex.matches(in: segment, range: fullRange).map(\.range)
            guard !matches.isEmpty else { return [] }
            let claimedByLongerRules = longerRules.flatMap { $0.matches(in: segment, range: fullRange).map(\.range) }
            let replacement = entry.replacement as NSString
            return matches.filter { match in
                !claimedByLongerRules.contains(where: { NSIntersectionRange($0, match).length > 0 })
                    && !DictionaryPastMeetingFix.isAlreadyReplacement(match, in: text, replacement: replacement)
                    && !DictionaryPastMeetingFix.isInsideLinkOrCode(match, in: text)
            }
        }
    }

    /// How many spots in a meeting's spoken text the correction would change.
    static func fixCount(
        of entry: CustomDictionaryEntry,
        allEntries: [CustomDictionaryEntry] = [],
        in markdown: String
    ) -> Int {
        guard let matcher = Matcher(entry: entry, allEntries: allEntries) else { return 0 }
        return spokenSegments(in: markdown).reduce(0) { $0 + matcher.fixRanges(in: $1).count }
    }

    static func replacing(
        _ entry: CustomDictionaryEntry,
        allEntries: [CustomDictionaryEntry] = [],
        in markdown: String
    ) -> (markdown: String, count: Int) {
        guard let matcher = Matcher(entry: entry, allEntries: allEntries) else { return (markdown, 0) }
        return replacing(with: matcher, in: markdown)
    }

    private static func replacing(with matcher: Matcher, in markdown: String) -> (markdown: String, count: Int) {
        var count = 0
        let rewritten = forEachSpokenSegment(in: markdown) { segment in
            let ranges = matcher.fixRanges(in: segment)
            guard !ranges.isEmpty else { return nil }
            count += ranges.count
            let mutable = NSMutableString(string: segment)
            for range in ranges.reversed() {
                mutable.replaceCharacters(in: range, with: matcher.entry.replacement)
            }
            return mutable as String
        }
        return (rewritten, count)
    }

    /// True when the text around a match already reads as the replacement:
    /// "PostHog" already cased right, or "Claude Code" for a
    /// "claude -> Claude Code" rule. That keeps a fix from stacking
    /// ("Claude Code Code") and makes a second run find nothing. Casing only
    /// counts when the replacement is the same length as the match, so a
    /// casing rule still fixes "posthog".
    fileprivate static func isAlreadyReplacement(
        _ match: NSRange,
        in text: NSString,
        replacement: NSString
    ) -> Bool {
        let length = replacement.length
        guard length >= match.length else { return false }
        let options: NSString.CompareOptions = length == match.length ? [] : [.caseInsensitive]
        let earliest = max(0, NSMaxRange(match) - length)
        let latest = min(match.location, text.length - length)
        guard earliest <= latest else { return false }
        for start in earliest...latest {
            let candidate = NSRange(location: start, length: length)
            if text.compare(replacement as String, options: options, range: candidate) == .orderedSame {
                return true
            }
        }
        return false
    }

    /// Links, email addresses, file paths and `code` stay exactly as written,
    /// so "cloud" -> "Claude" never turns cloud.google.com into Claude.google.com.
    fileprivate static func isInsideLinkOrCode(_ match: NSRange, in text: NSString) -> Bool {
        let backticksBefore = text.substring(to: match.location).filter { $0 == "`" }.count
        if backticksBefore % 2 == 1 { return true }

        let whitespace = CharacterSet.whitespacesAndNewlines
        var start = match.location
        while start > 0, let scalar = UnicodeScalar(text.character(at: start - 1)), !whitespace.contains(scalar) {
            start -= 1
        }
        var end = NSMaxRange(match)
        while end < text.length, let scalar = UnicodeScalar(text.character(at: end)), !whitespace.contains(scalar) {
            end += 1
        }
        let edgePunctuation = CharacterSet(charactersIn: ".,;:!?\"'()[]{}<>*_\u{2018}\u{2019}\u{201C}\u{201D}")
        let token = text.substring(with: NSRange(location: start, length: end - start))
            .trimmingCharacters(in: edgePunctuation)
        if token.contains("/") || token.contains("@") || token.contains("\\") { return true }

        // A dot between two letters or digits: a domain or file name.
        let scalars = Array(token.unicodeScalars)
        guard scalars.count >= 3 else { return false }
        for index in 1..<(scalars.count - 1) where scalars[index] == "." {
            if CharacterSet.alphanumerics.contains(scalars[index - 1]),
               CharacterSet.alphanumerics.contains(scalars[index + 1]) {
                return true
            }
        }
        return false
    }

    static func spokenSegments(in markdown: String) -> [String] {
        var segments: [String] = []
        forEachSpokenSegment(in: markdown) { segment in
            segments.append(segment)
            return nil
        }
        return segments
    }

    /// Walks the spoken-text part of every transcript line. `transform` returns
    /// replacement text for a segment, or nil to keep it. Only saved meetings
    /// are touched: the frontmatter must say `capture_type: meeting` (or carry
    /// a `capture_id`), and the file needs a `## Transcript` /
    /// `## Full Transcript` heading. The walk ends at the next heading,
    /// a `---` rule, or the footer, the same place the transcript styler ends
    /// the transcript.
    @discardableResult
    private static func forEachSpokenSegment(
        in markdown: String,
        _ transform: (String) -> String?
    ) -> String {
        forEachSpokenSegment(in: markdown) { segment, _ in transform(segment) }
    }

    /// The same walk; `startsTurn` is true for the first words of a turn (on
    /// its timestamp line, or the first line after it).
    @discardableResult
    private static func forEachSpokenSegment(
        in markdown: String,
        _ transform: (_ segment: String, _ startsTurn: Bool) -> String?
    ) -> String {
        var lines = markdown.components(separatedBy: "\n")

        guard lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) == "---",
              let closing = lines.indices.dropFirst().first(where: {
                  lines[$0].trimmingCharacters(in: .whitespacesAndNewlines) == "---"
              }) else {
            // No frontmatter, or unterminated: not a file Transcripted saved.
            return markdown
        }
        let isMeeting = lines[1..<closing].contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed == "capture_type: meeting"
                || trimmed == "capture_type: \"meeting\""
                || trimmed.hasPrefix("capture_id:")
        }
        guard isMeeting else { return markdown }

        guard let heading = lines.indices.dropFirst(closing + 1).first(where: {
            let trimmed = lines[$0].trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed == "## Full Transcript" || trimmed == "## Transcript"
        }) else {
            return markdown
        }

        var changed = false
        var turnPending = false
        for index in lines.indices.dropFirst(heading + 1) {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "---"
                || isHeading(trimmed)
                || trimmed.hasPrefix("*Generated by Transcripted")
                || trimmed.hasPrefix("**Participants:**") {
                break
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(">") || trimmed.hasPrefix("Recorded ")
                || isPlaceholder(trimmed) {
                continue
            }

            let textStart = spokenTextStart(in: line)
            let segment = String(line[textStart...])
            let startsTurn = textStart != line.startIndex || turnPending
            turnPending = textStart != line.startIndex && segment.allSatisfy(\.isWhitespace)
            if turnPending { continue }
            guard !segment.isEmpty, let replaced = transform(segment, startsTurn) else { continue }
            lines[index] = String(line[..<textStart]) + replaced
            changed = true
        }

        return changed ? lines.joined(separator: "\n") : markdown
    }

    /// Any Markdown heading ends the transcript, not just `## `.
    private static func isHeading(_ trimmed: String) -> Bool {
        let hashes = trimmed.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return false }
        let rest = trimmed.dropFirst(hashes)
        return rest.isEmpty || rest.first?.isWhitespace == true
    }

    /// App-written stand-ins like `_No transcript captured._`.
    private static func isPlaceholder(_ trimmed: String) -> Bool {
        trimmed.count > 2 && trimmed.hasPrefix("_") && trimmed.hasSuffix("_")
    }

    /// Where the spoken words begin on a line. Turn headers look like
    /// `[00:12] **Linus:** Hello` (styled, format 2), `**00:12**  [Mic/Linus]`
    /// (styled, format 1) or `[00:01] [System/[[Alex]]] Hello` (raw); both the
    /// time and the speaker label are skipped. Any other line is spoken text
    /// from its first character.
    private static func spokenTextStart(in line: String) -> String.Index {
        guard let first = line.firstIndex(where: { !$0.isWhitespace }) else { return line.endIndex }
        var cursor: String.Index

        if line[first...].hasPrefix("**") {
            let timeStart = line.index(first, offsetBy: 2)
            guard let close = line.range(of: "**", range: timeStart..<line.endIndex),
                  looksLikeTimestamp(line[timeStart..<close.lowerBound]) else {
                return line.startIndex
            }
            cursor = close.upperBound
        } else if line[first] == "[" {
            let timeStart = line.index(after: first)
            guard let close = line[timeStart...].firstIndex(of: "]"),
                  looksLikeTimestamp(line[timeStart..<close]) else {
                return line.startIndex
            }
            cursor = line.index(after: close)
        } else {
            return line.startIndex
        }

        while cursor < line.endIndex, line[cursor].isWhitespace {
            cursor = line.index(after: cursor)
        }
        if cursor < line.endIndex, line[cursor] == "[",
           let labelEnd = matchingClosingBracket(in: line, from: cursor) {
            cursor = line.index(after: labelEnd)
        } else if line[first] == "[", line[cursor...].hasPrefix("**"),
                  let labelEnd = line.range(of: ":**", range: cursor..<line.endIndex) {
            cursor = labelEnd.upperBound
            while cursor < line.endIndex, line[cursor].isWhitespace {
                cursor = line.index(after: cursor)
            }
        }
        return cursor
    }

    /// Outer closing bracket, so `[System/[[Alex]]]` doesn't stop inside the link.
    private static func matchingClosingBracket(in line: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var index = start
        while index < line.endIndex {
            switch line[index] {
            case "[":
                depth += 1
            case "]":
                depth -= 1
                if depth == 0 { return index }
            default:
                break
            }
            index = line.index(after: index)
        }
        return nil
    }

    private static func looksLikeTimestamp(_ value: Substring) -> Bool {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }
}

/// A counted meeting's name now holds a different capture.
private struct DifferentCaptureError: Error {}

// MARK: - One spot

extension DictionaryPastMeetingFix {
    /// The `capture_id` in a saved meeting's frontmatter, or nil without one.
    static func captureID(inMarkdown markdown: Substring) -> String? {
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        for line in lines.dropFirst().prefix(80) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" { return nil }
            guard trimmed.hasPrefix("capture_id:") else { continue }
            let value = trimmed.dropFirst("capture_id:".count)
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'")))
            return value.isEmpty ? nil : value
        }
        return nil
    }

    /// Changes only `spot` in one saved meeting: the "Fix spelling…" popover
    /// with "Add to Corrections" unticked. Backed up first and saved as a
    /// receipt, so `undo` puts it back like any other fix. Serialized with
    /// other transcript writes; the creation date is kept.
    static func fixOneSpot(
        _ fix: CustomDictionaryEntry,
        at spot: MisheardWordSpot,
        inMeetingAt url: URL,
        backups: DictionaryPastMeetingBackupStore,
        now: Date = Date(),
        fileManager: FileManager = .default,
        isSameCapture: (String) -> Bool = { _ in true }
    ) -> MisheardWordFix.SpotOutcome {
        let id = UUID().uuidString
        do {
            let change: DictionaryPastMeetingFileChange? = try MeetingTranscriptFileUpdateSerializer.sync(protecting: [url]) { () throws -> DictionaryPastMeetingFileChange? in
                let raw = try String(contentsOf: url, encoding: .utf8)
                guard isSameCapture(raw),
                      let updated = replacingOneSpot(fix, at: spot, in: raw), updated != raw else { return nil }
                let backupFilename = try backups.writeBackup(raw, id: id, index: 0, fileManager: fileManager)
                try writePreservingCreationDate(updated, to: url, fileManager: fileManager)
                return DictionaryPastMeetingFileChange(path: url.path, backupFilename: backupFilename, updatedSHA256: sha256(updated))
            }
            guard let change else {
                backups.remove(id: id, fileManager: fileManager)
                return .notFound
            }
            let receipt = DictionaryPastMeetingFixReceipt(
                id: id, createdAt: now, spoken: fix.spoken, replacement: fix.replacement,
                changes: [change], skippedCount: 0
            )
            // Undo still works this session if saving the receipt fails.
            try? backups.save(receipt, fileManager: fileManager)
            return .fixed(receipt)
        } catch {
            backups.remove(id: id, fileManager: fileManager)
            return .busy
        }
    }

    /// `markdown` with only the spot the person selected replaced, or nil when
    /// that spot can't be found exactly: the row is gone or its text changed,
    /// the selection isn't a whole match of the heard words, or the words sit
    /// in a link or code. Same rules as every fix: only spoken text changes,
    /// and no line is added or removed.
    ///
    /// The shown rows are lined up with the file's spoken lines (a row is one
    /// or more lines joined by spaces) up to the selected row. If any row
    /// before it doesn't line up exactly, nothing is changed, so a file the
    /// two parsers read differently is refused, never fixed in the wrong place.
    static func replacingOneSpot(
        _ fix: CustomDictionaryEntry,
        at spot: MisheardWordSpot,
        in markdown: String
    ) -> String? {
        guard let regex = CustomDictionaryTextProcessor.matcher(for: fix.spoken) else { return nil }
        let rows = HomeMeetingPreviewContent.make(from: markdown).transcriptLines
        // A turn holding a fenced code block is left alone: its lines read
        // as plain words one at a time.
        guard rows.indices.contains(spot.lineIndex), rows[spot.lineIndex].text == spot.lineText,
              rows[spot.lineIndex].time == spot.lineTime, !spot.lineText.contains("```"),
              !spot.lineText.contains("~~~"),
              isWholeMatch(regex, at: spot.range, in: spot.lineText) else { return nil }

        // The file's spoken lines, and which of them start a turn.
        var segments: [(text: String, startsTurn: Bool)] = []
        forEachSpokenSegment(in: markdown) { segment, startsTurn in
            segments.append((segment, startsTurn))
            return nil
        }
        let words = segments.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }

        // Each shown row is one turn: a line that starts a turn, then the
        // lines after it, joined by spaces. Line them up to the selected row.
        var next = 0
        var rowSegments: [Int] = []
        for rowIndex in 0...spot.lineIndex {
            // Spoken text before the first turn isn't shown as a row.
            if rowIndex == 0 {
                while next < segments.count, !segments[next].startsTurn { next += 1 }
            }
            guard next < segments.count, segments[next].startsTurn else { return nil }
            let row = rows[rowIndex].text
            var joined = ""
            var used: [Int] = []
            while next < segments.count, joined != row, used.isEmpty || !segments[next].startsTurn {
                let candidate = joined.isEmpty ? words[next] : joined + " " + words[next]
                guard row.hasPrefix(candidate) else { break }
                joined = candidate
                used.append(next)
                next += 1
            }
            guard joined == row else { return nil }
            rowSegments = used
        }

        // The selection must sit inside one of the selected row's lines.
        var offset = 0
        var target: (segment: Int, range: NSRange)?
        for index in rowSegments {
            let length = (words[index] as NSString).length
            if spot.range.location >= offset, NSMaxRange(spot.range) <= offset + length {
                let lead = segments[index].text.prefix { $0.isWhitespace || $0.isNewline }.utf16.count
                target = (index, NSRange(location: spot.range.location - offset + lead, length: spot.range.length))
                break
            }
            offset += length + 1
        }
        guard let target else { return nil }
        let text = segments[target.segment].text as NSString
        // Code stays exactly as written, even when the selection only crosses it.
        guard isWholeMatch(regex, at: target.range, in: text as String),
              !text.substring(with: target.range).contains("`"),
              !(text as String).contains("``"),
              !isInsideLinkOrCode(target.range, in: text),
              !isInsideMarkdownLink(target.range, in: text as String) else { return nil }

        var seen = -1
        var replaced = false
        let rewritten = forEachSpokenSegment(in: markdown) { segment, _ in
            seen += 1
            guard seen == target.segment else { return nil }
            replaced = true
            return (segment as NSString).replacingCharacters(in: target.range, with: fix.replacement)
        }
        guard replaced else { return nil }

        // The fix must stay spoken words: the same rows, the same lines, and
        // only the selected row's text changed (a "#" or "---" at the start of
        // a line would turn speech into Markdown structure).
        let rowText = spot.lineText as NSString
        let expected = rowText.replacingCharacters(in: spot.range, with: fix.replacement)
        let after = HomeMeetingPreviewContent.make(from: rewritten).transcriptLines
        guard after.count == rows.count,
              after[spot.lineIndex].text == expected,
              spokenSegments(in: rewritten).count == segments.count,
              zip(rows, after).enumerated().allSatisfy({ $0.offset == spot.lineIndex || $0.element.0 == $0.element.1 })
        else { return nil }
        return rewritten
    }

    /// Markdown links (`[label](url)`) and wiki links (`[[Name]]`), label
    /// included: their text is the link's, not something said.
    private static func isInsideMarkdownLink(_ range: NSRange, in text: String) -> Bool {
        let links = try? NSRegularExpression(pattern: #"\[\[[^\]]*\]\]|\[[^\]]*\]\([^)]*\)"#)
        let all = NSRange(location: 0, length: (text as NSString).length)
        return links?.matches(in: text, range: all).contains { NSIntersectionRange($0.range, range).length > 0 } ?? false
    }

    /// True when the heard words match exactly `range` of `text`, word
    /// boundaries checked against the text around it. Checked at the range
    /// itself, so "very very" in "very very very" counts from either word.
    private static func isWholeMatch(_ regex: NSRegularExpression, at range: NSRange, in text: String) -> Bool {
        let length = (text as NSString).length
        guard range.location != NSNotFound, range.length > 0, NSMaxRange(range) <= length else { return false }
        let match = regex.firstMatch(
            in: text,
            options: [.anchored, .withTransparentBounds],
            range: NSRange(location: range.location, length: length - range.location)
        )
        return match?.range == range
    }
}
