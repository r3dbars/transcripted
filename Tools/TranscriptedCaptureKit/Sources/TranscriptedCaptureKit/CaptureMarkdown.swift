import Foundation

/// Shared size guards for reading capture Markdown from disk.
public enum CaptureFileLimits {
    /// Maximum byte size for a capture Markdown file we will read into memory.
    /// 16 MB is far larger than normal transcript text while bounding worst-case allocation.
    public static let maxTranscriptBytes = 16 * 1024 * 1024

    /// How much of a file `looksLikeCaptureMarkdown` reads to classify it.
    /// Classification only needs the frontmatter fences, so there is no reason
    /// to pull a whole transcript into memory — the MCP index watcher calls it
    /// once per file on every reconcile tick. 512 KB matches
    /// `TranscriptFrontmatter.maximumFrontmatterByteLimit`, so a valid file
    /// with a large speakers block still classifies, while the read stays bounded.
    public static let classificationPrefixBytes = 512 * 1024

    /// Initial prefix read size for frontmatter-only reads (8 KiB). Covers
    /// almost every capture's frontmatter in one small read; callers fall back
    /// to `classificationPrefixBytes` (512 KiB) only when the closing fence
    /// sits past the first 8 KiB.
    public static let initialFrontmatterPrefixBytes = 8 * 1024
}

/// Which kind of capture artifact a Markdown file is, as far as the filename
/// and flat frontmatter can tell (see `CaptureMarkdown.captureKind(of:)`).
public enum CaptureMarkdownKind: String, Sendable {
    /// `Dictations_<date>.md` day file, or any file with `capture_type: dictation_day`.
    case dictationDay = "dictation_day"
    /// `Writing_<date>.md` day file, or any file with `capture_type: writing_day`.
    case writingDay = "writing_day"
    /// Any other Markdown file with YAML frontmatter. Callers apply their own
    /// meeting filters on top (summary sidecars, `meeting_summary`, ...).
    case meeting
}

/// Detection helpers for Transcripted capture Markdown artifacts (meetings,
/// dictation day files, and writing day files). Shared by TranscriptedCLI,
/// TranscriptedMCP, and TranscriptedQA.
public enum CaptureMarkdown {
    /// Filename prefix of dictation day files (`Dictations_<YYYY-MM-dd>.md`).
    public static let dictationDayFilenamePrefix = "Dictations_"
    /// Filename prefix of writing day files (`Writing_<YYYY-MM-dd>.md`).
    public static let writingDayFilenamePrefix = "Writing_"

    /// Read a capture Markdown file as UTF-8, refusing files larger than
    /// `CaptureFileLimits.maxTranscriptBytes`.
    public static func readBoundedContents(of url: URL) -> String? {
        guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int,
              size <= CaptureFileLimits.maxTranscriptBytes else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Whether a Markdown file looks like a Transcripted capture artifact:
    /// either a dictation or writing day file by name, or a file with YAML
    /// frontmatter.
    public static func looksLikeCaptureMarkdown(_ url: URL) -> Bool {
        captureKind(of: url) != nil
    }

    /// Classify a capture Markdown file, or nil when it isn't one.
    ///
    /// Writing day files are recognized first, by the `Writing_` prefix or by
    /// `capture_type: writing_day`, so a writing file sitting in a shared
    /// folder (the `TRANSCRIPTED_DATA_DIR` fallback) is never mistaken for a
    /// meeting. Dictation days are recognized by their filename prefix or
    /// explicit `capture_type: dictation_day`, including renamed exports.
    public static func captureKind(of url: URL) -> CaptureMarkdownKind? {
        let filename = url.deletingPathExtension().lastPathComponent
        if filename.hasPrefix(writingDayFilenamePrefix) {
            return .writingDay
        }
        if filename.hasPrefix(dictationDayFilenamePrefix) {
            return .dictationDay
        }

        // Keep the oversized-file refusal, but classify from a bounded prefix
        // rather than the whole transcript: this runs once per file on every
        // MCP reconcile tick, before any mod-date staleness check can skip it.
        // The 8 KiB -> 512 KiB fallback covers almost every file in one small
        // read while still supporting large speakers blocks up to 512 KiB.
        guard let head = readFrontmatterPrefix(of: url) else {
            return nil
        }

        guard head.hasPrefix("---\n") && head.contains("\n---\n") else {
            return nil
        }

        switch CaptureMarkdownParser.parseFrontmatter(from: head)?.values["capture_type"] {
        case CaptureMarkdownKind.writingDay.rawValue: return .writingDay
        case CaptureMarkdownKind.dictationDay.rawValue: return .dictationDay
        default: return .meeting
        }
    }

    /// Reads enough of a capture file's prefix to cover its YAML frontmatter:
    /// starts with an 8 KiB read and extends up to 512 KiB from the same file
    /// descriptor only if the file begins with `---` and the closing `\n---\n`
    /// fence has not yet appeared. Refuses files larger than
    /// `CaptureFileLimits.maxTranscriptBytes`, matching `readBoundedContents`.
    public static func readFrontmatterPrefix(of url: URL) -> String? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= CaptureFileLimits.maxTranscriptBytes else {
            return nil
        }

        let fileSize = Int(info.st_size)
        guard fileSize > 0 else { return "" }

        let initialCap = min(fileSize, CaptureFileLimits.initialFrontmatterPrefixBytes)
        var buffer = [UInt8](repeating: 0, count: initialCap)
        let firstRead = readExact(fd: fd, into: &buffer, offset: 0, count: initialCap)
        guard firstRead >= 0 else { return nil }
        if firstRead < initialCap { buffer.removeSubrange(firstRead..<initialCap) }

        // Only extend to 512 KiB when the file opens with a frontmatter fence
        // and the closing `\n---\n` fence didn't fit in the initial 8 KiB.
        if firstRead == CaptureFileLimits.initialFrontmatterPrefixBytes,
           fileSize > firstRead,
           startsWithFrontmatterFence(buffer),
           !containsClosingFrontmatterFence(buffer) {
            let maxCap = min(fileSize, CaptureFileLimits.classificationPrefixBytes)
            if maxCap > firstRead {
                buffer.append(contentsOf: repeatElement(0, count: maxCap - firstRead))
                let extraRead = readExact(fd: fd, into: &buffer, offset: firstRead, count: maxCap - firstRead)
                guard extraRead >= 0 else { return nil }
                let total = firstRead + extraRead
                if total < maxCap { buffer.removeSubrange(total..<maxCap) }
            }
        }

        return String(decoding: buffer, as: UTF8.self)
    }

    private static func readExact(fd: Int32, into buffer: inout [UInt8], offset: Int, count: Int) -> Int {
        var total = 0
        while total < count {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: offset + total), count - total)
            }
            if n > 0 {
                total += n
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return -1
            }
        }
        return total
    }

    private static func startsWithFrontmatterFence(_ bytes: [UInt8]) -> Bool {
        // "---" (0x2D, 0x2D, 0x2D)
        bytes.count >= 3 && bytes[0] == 0x2D && bytes[1] == 0x2D && bytes[2] == 0x2D
    }

    private static func containsClosingFrontmatterFence(_ bytes: [UInt8]) -> Bool {
        // "\n---\n" starting at offset >= 4 (past opening "---\n")
        guard bytes.count >= 9 else { return false }
        let limit = bytes.count - 5
        var i = 4
        while i <= limit {
            if bytes[i] == 0x0A,
               bytes[i + 1] == 0x2D,
               bytes[i + 2] == 0x2D,
               bytes[i + 3] == 0x2D,
               bytes[i + 4] == 0x0A {
                return true
            }
            i += 1
        }
        return false
    }

    /// Whether a directory directly contains at least one regular (non-symlink)
    /// capture Markdown file. The directory itself may be a symlink; it is
    /// resolved before enumeration.
    public static func directoryHasCaptureMarkdownFiles(
        _ directory: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let enumerationRoot = directory.resolvingSymlinksInPath().standardizedFileURL
        guard let contents = try? fileManager.contentsOfDirectory(
            at: enumerationRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }

        return contents.contains { url in
            guard url.pathExtension == "md",
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            else {
                return false
            }
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                return false
            }
            return looksLikeCaptureMarkdown(url)
        }
    }

    /// The title to show a person or an agent, by the app's rule: `title:`
    /// when the person (or a calendar event) set it (`title_set_by_user:
    /// true`, or `title:` no longer equals `ai_title_replaces`), else the
    /// on-device `ai_title` when present, else `title:`. See
    /// docs/capture-format.md.
    public static func displayTitle(from content: String) -> String? {
        let values = flatFrontmatterValues(from: content)
        let saved = values["title"].flatMap { $0.isEmpty ? nil : $0 }
        guard values["title_set_by_user"] != "true",
              let aiTitle = values["ai_title"], !aiTitle.isEmpty,
              let replaces = values["ai_title_replaces"],
              let saved,
              collapsedWhitespace(saved) == collapsedWhitespace(replaces) else { return saved }
        return aiTitle
    }

    private static func collapsedWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Unindented `key: value` lines of the frontmatter, values unquoted.
    /// A repeated key keeps its last value, the way the app reads
    /// frontmatter, so Home and agents show the same title.
    private static func flatFrontmatterValues(from content: String) -> [String: String] {
        guard content.count >= 8, content.hasPrefix("---"),
              let endRange = content.range(
                of: "\n---\n",
                range: content.index(content.startIndex, offsetBy: 4)..<content.endIndex
              ) else { return [:] }
        let yaml = String(content[content.index(content.startIndex, offsetBy: 4)..<endRange.lowerBound])
        var values: [String: String] = [:]
        for line in yaml.components(separatedBy: "\n") {
            guard line.first?.isWhitespace != true, let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            values[key] = unquoteYAMLScalar(String(line[line.index(after: colon)...]))
        }
        return values
    }

    /// Extract the `title:` value from YAML frontmatter, if present.
    public static func extractTitle(from content: String) -> String? {
        // Minimum valid frontmatter is "---\n...\n---\n" (8+ chars). The closing
        // delimiter search must start at offset 4 (past the opening "---\n", same
        // as CaptureMarkdownParser.parseFrontmatter): from offset 3, a file
        // beginning "---\n---\n" matches at index 3 and the YAML slice below
        // becomes an inverted range, which traps.
        guard content.count >= 8, content.hasPrefix("---"),
              let endRange = content.range(
                of: "\n---\n",
                range: content.index(content.startIndex, offsetBy: 4)..<content.endIndex
              ) else { return nil }
        let yaml = String(content[content.index(content.startIndex, offsetBy: 4)..<endRange.lowerBound])
        // An unindented `title:`; a repeated one keeps the last, as the app does.
        var title: String?
        for line in yaml.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            guard line.first?.isWhitespace != true, line.hasPrefix("title:") else { continue }
            title = unquoteYAMLScalar(String(line.dropFirst(6)))
        }
        return title?.isEmpty == false ? title : nil
    }

    /// Decode a YAML double-quoted scalar (`\"`, `\\`, `\n`, `\r`, `\t`).
    /// Anything that isn't one whole quoted scalar comes back trimmed and
    /// otherwise unchanged.
    static func unquoteYAMLScalar(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.first == "\"",
              let decoded = decodeYAMLQuoted(trimmed, from: trimmed.index(after: trimmed.startIndex)),
              decoded.end == trimmed.endIndex else {
            return trimmed
        }
        return decoded.value
    }

    /// Decode a double-quoted scalar whose opening quote sits just before
    /// `start`. Returns the value and the index after the closing quote, or
    /// nil when the closing quote is missing.
    static func decodeYAMLQuoted(_ text: String, from start: String.Index) -> (value: String, end: String.Index)? {
        var index = start
        var result = ""
        while index < text.endIndex {
            let c = text[index]
            index = text.index(after: index)
            if c == "\\" && index < text.endIndex {
                let next = text[index]
                index = text.index(after: index)
                switch next {
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                case "n":  result.append("\n")
                case "r":  result.append("\r")
                case "t":  result.append("\t")
                default:
                    result.append("\\")
                    result.append(next)
                }
            } else if c == "\"" {
                return (result, index)
            } else {
                result.append(c)
            }
        }
        return nil
    }
}
