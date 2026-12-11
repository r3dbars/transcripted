import Foundation

/// Truncate-in-place rotation for growing log files: keeps only the newest
/// lines and atomically rewrites the file under the same path.
public enum LogTailTrimmer {
    /// Keeps the newest `keepLines` lines. With `maxLines` set, trims only past that
    /// count; with nil, always rewrites. Returns `true` if the file was rewritten.
    @discardableResult
    public static func trimIfNeeded(
        at path: String,
        maxLines: Int?,
        keepLines: Int,
        filterEmptyLines: Bool,
        appendsTrailingNewline: Bool
    ) -> Bool {
        guard let data = FileManager.default.contents(atPath: path),
              let content = String(data: data, encoding: .utf8) else {
            return false
        }

        var lines = content.components(separatedBy: "\n")
        if filterEmptyLines {
            lines = lines.filter { !$0.isEmpty }
        }

        if let maxLines, lines.count <= maxLines {
            return false
        }

        let kept = Array(lines.suffix(keepLines))
        let newContent = appendsTrailingNewline
            ? kept.joined(separator: "\n") + "\n"
            : kept.joined(separator: "\n")

        do {
            try newContent.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            fputs("⚠️ LOGGER | log tail trim write failed: \(error.localizedDescription)\n", stderr)
            return false
        }

        // Security: atomic rewrite creates a replacement inode that may inherit
        // default permissions (for example 0644). Re-tighten after every trim
        // so sensitive logs never drift from owner-only access.
        FileManager.default.restrictToOwnerOnly(atPath: path)

        return true
    }
}
