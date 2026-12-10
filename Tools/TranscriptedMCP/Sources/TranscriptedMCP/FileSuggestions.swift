import Foundation
import TranscriptedCaptureKit

// MARK: - "Not found" replies that point at real files
//
// When a read tool gets a filename that does not exist, the reply suggests up
// to three real ones: same day, or a filename or meeting title containing the
// given text. Only the capture folders are listed, and only on a miss.

enum CaptureFileSuggestions {
    enum Kind {
        case meeting, dictation, writing

        var noun: String {
            switch self {
            case .meeting: return "Meeting"
            case .dictation: return "Dictation"
            case .writing: return "Writing"
            }
        }

        var plural: String {
            switch self {
            case .meeting: return "meetings"
            case .dictation: return "dictation days"
            case .writing: return "writing days"
            }
        }

        var listTool: String {
            switch self {
            case .meeting: return "list_meetings"
            case .dictation: return "list_dictations"
            case .writing: return "list_writing"
            }
        }

        func matches(stem: String) -> Bool {
            let isDictation = stem.hasPrefix("Dictations_")
            let isWriting = stem.hasPrefix("Writing_")
            switch self {
            case .meeting: return !isDictation && !isWriting && !stem.hasSuffix(".summary")
            case .dictation: return isDictation
            case .writing: return isWriting
            }
        }
    }

    struct Suggestion: Equatable {
        let filename: String
        let title: String?
    }

    /// A requested filename with surrounding spaces and a trailing `.md`
    /// (any case) removed.
    static func normalizedFilename(_ requested: String) -> String {
        var name = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".md") {
            name = String(name.dropLast(3))
        }
        return name
    }

    /// When `requested` is a file for a different read tool, the message that
    /// names that tool. Day files are told apart by their prefix; a meeting is
    /// recognized only when that meeting file exists in `meetingDirs`.
    static func otherToolMessage(for requested: String, kind: Kind, meetingDirs: [URL] = []) -> String? {
        let name = normalizedFilename(requested)
        let lower = name.lowercased()
        let day = dayPattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name))
            .flatMap { Range($0.range, in: name) }
            .map { name[$0].replacingOccurrences(of: "_", with: "-") }

        func pointer(_ what: String, tool: String, prefix: String) -> String {
            let filename = day.map { prefix + $0 } ?? name
            return "\"\(name)\" is \(what), not a \(kind.noun.lowercased()). Read it with \(tool) {\"filename\":\"\(filename)\"}."
        }
        if kind != .dictation, lower.hasPrefix("dictation") {
            return pointer("a dictation day file", tool: "read_dictation", prefix: "Dictations_")
        }
        if kind != .writing, lower.hasPrefix("writing") {
            return pointer("a writing day file", tool: "read_writing", prefix: "Writing_")
        }
        if kind != .meeting, !meetingDirs.isEmpty,
           case .valid(let url) = CapturePathSecurity.resolveReadableFile(named: name, appendingExtension: "md", in: meetingDirs),
           CaptureMarkdown.captureKind(of: url) == .meeting {
            return "\"\(name)\" is a meeting, not a \(kind.noun.lowercased()) day. Read it with read_meeting {\"filename\":\"\(name)\"}."
        }
        return nil
    }

    static func notFoundMessage(kind: Kind, requested: String, in directories: [URL]) -> String {
        let found = suggestions(for: requested, kind: kind, in: directories)
        guard !found.isEmpty else {
            return "\(kind.noun) not found: \(requested). Use \(kind.listTool) or search to see available \(kind.plural)."
        }
        let list = found.map { suggestion in
            if let title = suggestion.title { return "\"\(suggestion.filename)\" (\(title))" }
            return "\"\(suggestion.filename)\""
        }.joined(separator: ", ")
        return "\(kind.noun) not found: \(requested). Closest saved \(kind.plural): \(list). Pass one of these as filename, or use \(kind.listTool) or search to find others."
    }

    static func suggestions(for requested: String, kind: Kind, in directories: [URL], limit: Int = 3) -> [Suggestion] {
        let needle = normalizedFilename(requested).lowercased()
        guard !needle.isEmpty else { return [] }
        let day = dayPattern.firstMatch(in: needle, range: NSRange(needle.startIndex..., in: needle))
            .flatMap { Range($0.range, in: needle) }
            .map { needle[$0].replacingOccurrences(of: "_", with: "-") }
        // Words with letters only: digits are covered by the same-day rule,
        // and "2026" alone would match every file of the year.
        let words = needle.split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 3 && $0.contains(where: \.isLetter) }

        var scored: [(score: Int, suggestion: Suggestion)] = []
        var seen: Set<String> = []
        for stem in stems(kind: kind, in: directories) where seen.insert(stem).inserted {
            let lowerStem = stem.lowercased()
            let title = kind == .meeting ? meetingTitle(stem: stem, in: directories) : nil
            let lowerTitle = title?.lowercased() ?? ""

            var score = 0
            if lowerStem.contains(needle) || needle.contains(lowerStem) {
                score = 100
            } else if !lowerTitle.isEmpty, lowerTitle.contains(needle) {
                score = 90
            } else if let day, lowerStem.contains(day) {
                score = 80
            } else {
                let hits = words.filter { lowerStem.contains($0) || lowerTitle.contains($0) }.count
                score = min(hits * 10, 70)
            }
            guard score > 0 else { continue }
            let shownTitle = (title?.isEmpty == false && title != stem) ? title : nil
            scored.append((score, Suggestion(filename: stem, title: shownTitle)))
        }

        // With a same-day or name match in hand, loose word hits are noise.
        if let best = scored.map(\.score).max(), best >= 80 {
            scored.removeAll { $0.score < 50 }
        }
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.suggestion.filename > $1.suggestion.filename }
            .prefix(limit)
            .map(\.suggestion)
    }

    private static let dayPattern = try! NSRegularExpression(pattern: #"\d{4}[-_]\d{2}[-_]\d{2}"#)

    private static func stems(kind: Kind, in directories: [URL]) -> [String] {
        var stems: [String] = []
        for directory in directories {
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in urls where url.pathExtension.lowercased() == "md" {
                let stem = url.deletingPathExtension().lastPathComponent
                if kind.matches(stem: stem) { stems.append(stem) }
            }
        }
        return stems
    }

    /// The meeting title from the file's first 16 KB (the frontmatter).
    private static func meetingTitle(stem: String, in directories: [URL]) -> String? {
        guard case .valid(let url) = CapturePathSecurity.resolveReadableFile(named: stem, appendingExtension: "md", in: directories),
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16_384) else { return nil }
        let prefix = String(decoding: data, as: UTF8.self)
        return CaptureMarkdown.displayTitle(from: prefix)
    }
}
