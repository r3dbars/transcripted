#if canImport(TranscriptedWritingCore)
import TranscriptedWritingCore
#endif
import Foundation

/// Runs `WritingSecretScrubber` over day files that are already on disk:
/// builds before the scrubber wrote typed passwords, codes and tokens
/// straight into them, and the agent tools read those files. Each section's
/// text is scrubbed the way a new entry is (its own app, the previous
/// section as context). A section that changes gets its title and counts
/// redone from the clean text. One left with nothing but redactions keeps
/// its heading with just the tokens as its text: removing it would put the
/// command before it next to the line after it, and a later pass would
/// read that line as the prompt's answer. So a second pass over a
/// rescrubbed file changes nothing. Everything else stays byte for byte,
/// and a file with nothing to scrub isn't rewritten. Not part of Tilde.
enum WritingDayFileRescrubber {
    struct Outcome: Equatable, Sendable {
        var filesScanned = 0
        var filesChanged = 0
        /// Worth another try next launch: Writing stopped part way, or the
        /// file changed, couldn't be opened or read, or couldn't be written.
        var failures = 0
        /// Never readable as a day file (a symlink, another user's file, not
        /// UTF-8). Trying again next launch wouldn't help, so these don't
        /// hold the rules version back.
        var skipped = 0

        mutating func record(_ result: FileResult) {
            filesScanned += 1
            switch result {
            case .unchanged: break
            case .changed: filesChanged += 1
            case .failed: failures += 1
            case .skipped: skipped += 1
            }
        }
    }

    enum FileResult: Equatable, Sendable {
        case unchanged
        case changed(URL)
        case failed
        case skipped
    }

    /// Scrubs every `Writing_*.md` directly inside `directory`, rewriting
    /// only the ones that change.
    static func rescrubAll(in directory: URL, timeZone: TimeZone, locale: Locale) -> Outcome {
        var outcome = Outcome()
        for name in WritingDayFileStore.dayFileNames(in: directory) {
            outcome.record(rescrub(dayFile: name, in: directory, timeZone: timeZone, locale: locale))
        }
        return outcome
    }

    /// Scrubs one day file. A file that changed on disk between the read
    /// and the write is left alone and counts as a failure, so the next
    /// launch tries again. One that can't be read as a day file at all is
    /// skipped.
    static func rescrub(dayFile name: String, in directory: URL, timeZone: TimeZone, locale: Locale) -> FileResult {
        let data: Data
        do {
            guard let contents = try WritingDayFileStore.contents(ofDayFile: name, in: directory) else { return .unchanged }
            data = contents
        } catch {
            // A symlink or folder stays one; an open or read error may not.
            return WritingDayFileStore.isNeverReadableDayFile(name, in: directory) ? .skipped : .failed
        }
        guard let text = String(data: data, encoding: .utf8) else { return .skipped }
        do {
            guard let scrubbed = rescrubbed(text, timeZone: timeZone, locale: locale) else { return .unchanged }
            let url = try WritingDayFileStore.replace(
                dayFile: name,
                in: directory,
                expected: data,
                with: Data(scrubbed.utf8)
            )
            return .changed(url)
        } catch {
            return .failed
        }
    }

    /// The file with its sections scrubbed, or `nil` when nothing changed.
    static func rescrubbed(_ contents: String, timeZone: TimeZone, locale: Locale) -> String? {
        let lines = contents.components(separatedBy: "\n")
        let starts = lines.indices.filter { lines[$0].hasPrefix("## ") }
        guard let firstStart = starts.first else { return nil }

        var blocks: [[String]] = [trimmingTrailingBlankLines(Array(lines[..<firstStart]))]
        var changed = false
        // The composer's context: each app's last few lines, while the
        // earlier section is within the context window.
        var recent: [String: (capturedAtMilliseconds: Int64?, lines: [String])] = [:]
        for (position, start) in starts.enumerated() {
            let end = position + 1 < starts.count ? starts[position + 1] : lines.count
            let original = trimmingTrailingBlankLines(Array(lines[start..<end]))
            guard let section = Section(original) else {
                blocks.append(original)
                continue
            }
            var context: [String] = []
            if let earlier = recent[section.bundleIdentifier],
               let earlierTime = earlier.capturedAtMilliseconds, let time = section.capturedAtMilliseconds,
               time - earlierTime <= WritingEntryComposer.contextWindowMilliseconds {
                context = earlier.lines
            }
            recent[section.bundleIdentifier] = (
                section.capturedAtMilliseconds,
                Array((context + section.text.components(separatedBy: "\n")).suffix(WritingEntryComposer.contextLineLimit))
            )
            let result = WritingSecretScrubber.scrub(
                section.text,
                appBundleIdentifier: section.bundleIdentifier,
                precedingLines: context
            )
            guard !result.kinds.isEmpty else {
                blocks.append(original)
                continue
            }
            changed = true
            let clean = result.clean.trimmingCharacters(in: .whitespacesAndNewlines)
            // Only tokens left: kept as tokens (see the type's comment).
            if !result.isOnlyRedactions, clean.count < WritingEntryComposer.minimumCharacters { continue }
            blocks.append(section.rebuilt(with: clean, timeZone: timeZone, locale: locale))
        }
        guard changed else { return nil }
        let trailing = String(contents.reversed().prefix { $0 == "\n" })
        return blocks.filter { !$0.isEmpty }.map { $0.joined(separator: "\n") }.joined(separator: "\n\n") + trailing
    }

    private static func trimmingTrailingBlankLines(_ lines: [String]) -> [String] {
        var lines = lines
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return lines
    }

    /// One `## ` section: heading, metadata, blank line, text.
    private struct Section {
        let heading: String
        let metadata: [String]
        /// The text with the `\## ` escape undone.
        let text: String
        let bundleIdentifier: String
        let capturedAtMilliseconds: Int64?

        init?(_ lines: [String]) {
            guard let heading = lines.first,
                  let acceptedIndex = lines.firstIndex(where: { $0.hasPrefix("Accepted words:") }),
                  acceptedIndex + 1 < lines.count,
                  lines[acceptedIndex + 1].isEmpty else { return nil }
            self.heading = heading
            metadata = Array(lines[1...acceptedIndex])
            text = lines[(acceptedIndex + 2)...]
                .map { $0.hasPrefix("\\## ") ? String($0.dropFirst()) : $0 }
                .joined(separator: "\n")
            bundleIdentifier = metadata.lazy.compactMap { line -> String? in
                guard line.hasPrefix("Bundle ID: `"), line.hasSuffix("`") else { return nil }
                return String(line.dropFirst("Bundle ID: `".count).dropLast())
            }.first ?? ""
            capturedAtMilliseconds = metadata.lazy.compactMap { line -> Int64? in
                guard line.hasPrefix("Captured: ") else { return nil }
                return Self.milliseconds(fromISO8601: String(line.dropFirst("Captured: ".count)))
            }.first
        }

        /// Same heading time and metadata, with the title, `Words:` and
        /// `Characters:` redone from `clean`, and `Accepted words:` no more
        /// than the new word count.
        func rebuilt(with clean: String, timeZone: TimeZone, locale: Locale) -> [String] {
            var newHeading = heading
            if let separator = heading.range(of: " - ") {
                let captured = capturedAtMilliseconds.map { Date(timeIntervalSince1970: TimeInterval($0 / 1_000)) }
                    ?? Date(timeIntervalSince1970: 0)
                let title = WritingDayFileFormatter.title(
                    for: clean,
                    capturedAt: captured,
                    timeZone: timeZone,
                    locale: locale
                ).replacingOccurrences(of: "\n", with: " ")
                newHeading = String(heading[..<separator.upperBound]) + title
            }
            let words = clean.split(whereSeparator: \.isWhitespace).count
            let newMetadata = metadata.map { line -> String in
                if line.hasPrefix("Words: ") { return "Words: \(words)" }
                if line.hasPrefix("Characters: ") { return "Characters: \(clean.count)" }
                if line.hasPrefix("Accepted words: "),
                   let accepted = Int(line.dropFirst("Accepted words: ".count)), accepted > words {
                    return "Accepted words: \(words)"
                }
                return line
            }
            return [newHeading] + newMetadata + [""] + [WritingDayFileFormatter.body(clean)]
        }

        /// Locked wrapper so the static is `Sendable`: `ISO8601DateFormatter` isn't.
        private final class FallbackISOFormatter: @unchecked Sendable {
            private let lock = NSLock()
            private let formatter: ISO8601DateFormatter = {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return formatter
            }()

            func date(from value: String) -> Date? {
                lock.withLock { formatter.date(from: value) }
            }
        }

        private static let fallbackISOFormatter = FallbackISOFormatter()

        private static func milliseconds(fromISO8601 value: String) -> Int64? {
            if let fast = fastParseUTCISO8601Milliseconds(value) {
                return fast
            }
            guard let date = fallbackISOFormatter.date(from: value) else {
                return nil
            }
            return Int64((date.timeIntervalSince1970 * 1_000).rounded())
        }

        /// Fast ASCII integer parser for the exact `YYYY-MM-DDTHH:MM:SS.SSSZ` format
        /// emitted by `WritingDayFileFormatter.iso8601UTC`. Falls back to Foundation
        /// on any other timezone offset or fractional length.
        private static func fastParseUTCISO8601Milliseconds(_ value: String) -> Int64? {
            let bytes = Array(value.utf8)
            guard bytes.count == 24,
                  bytes[4] == 0x2D, bytes[7] == 0x2D,
                  bytes[10] == 0x54,
                  bytes[13] == 0x3A, bytes[16] == 0x3A,
                  bytes[19] == 0x2E, bytes[23] == 0x5A else {
                return nil
            }
            func digits(_ start: Int, _ count: Int) -> Int64? {
                var result: Int64 = 0
                for i in start..<(start + count) {
                    let b = bytes[i]
                    guard b >= 0x30 && b <= 0x39 else { return nil }
                    result = result * 10 + Int64(b - 0x30)
                }
                return result
            }
            guard let year = digits(0, 4),
                  let month = digits(5, 2), (1...12).contains(month),
                  let day = digits(8, 2), (1...31).contains(day),
                  let hour = digits(11, 2), (0...23).contains(hour),
                  let minute = digits(14, 2), (0...59).contains(minute),
                  let second = digits(17, 2), (0...59).contains(second),
                  let ms = digits(20, 3) else {
                return nil
            }
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            let maxDay: Int64
            switch month {
            case 2: maxDay = isLeap ? 29 : 28
            case 4, 6, 9, 11: maxDay = 30
            default: maxDay = 31
            }
            guard day <= maxDay else { return nil }
            let y = year - (month <= 2 ? 1 : 0)
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            let days = era * 146_097 + doe - 719_468
            let totalSeconds = days * 86_400 + hour * 3_600 + minute * 60 + second
            return totalSeconds * 1_000 + ms
        }
    }
}
