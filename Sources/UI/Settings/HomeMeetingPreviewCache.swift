import Foundation

/// The last few opened meeting transcripts, so reopening a card shows its
/// transcript at once instead of a "Loading transcript…" row while the
/// Markdown is read and parsed again. Each entry is keyed by transcript URL
/// and remembers the file's modification date and size; `load` re-reads only
/// when those changed (stale-while-revalidate: the cached copy shows first).
@MainActor
final class HomeMeetingPreviewCache {
    struct Signature: Equatable, Sendable {
        let modified: Date?
        let size: Int?

        /// Disk read: call off the main actor.
        nonisolated static func read(_ url: URL) -> Signature? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            return Signature(
                modified: attributes[.modificationDate] as? Date,
                size: (attributes[.size] as? NSNumber)?.intValue
            )
        }
    }

    private struct Entry {
        let markdown: String
        let content: HomeMeetingPreviewContent
        let timed: HomeMeetingTimedLines
        let signature: Signature
    }

    private let capacity: Int
    private var entries: [URL: Entry] = [:]
    /// Least recently used first.
    private var order: [URL] = []

    init(capacity: Int = 6) {
        self.capacity = max(1, capacity)
    }

    var count: Int { entries.count }

    /// The transcript last read for `item`, rebuilt around the item's current
    /// title and audio. `nil` when it was never read or was evicted.
    func cachedPreview(for item: RecentMeetingItem) -> HomeMeetingPreview? {
        guard let entry = entries[item.transcriptURL] else { return nil }
        touch(item.transcriptURL)
        return HomeMeetingPreview(item: item, markdown: entry.markdown, content: entry.content, timed: entry.timed)
    }

    /// Reads and parses the transcript off the main actor. Returns `nil` when
    /// the cached copy is still current (same modification date and size),
    /// so the caller keeps what it already shows. Failed reads aren't cached.
    func load(_ item: RecentMeetingItem) async -> HomeMeetingMarkdownReadResult? {
        let url = item.transcriptURL
        let known = entries[url]?.signature
        let outcome: (HomeMeetingMarkdownReadResult, Signature?)? = await Task.detached(priority: .userInitiated) {
            // Follow transcripts renamed since scanning.
            let resolved = OwnFileResolver.resolveExistingFile(candidateURLs: [url]) ?? url
            let signature = Signature.read(resolved)
            if let known, signature == known { return nil }
            do {
                let markdown = try String(contentsOf: resolved, encoding: .utf8)
                let content = HomeMeetingPreviewContent.make(from: markdown)
                let timed = HomeMeetingTimedLines(content.transcriptLines)
                return (.success(markdown, content, timed), signature)
            } catch {
                return (.failure(error.localizedDescription), nil)
            }
        }.value
        guard let outcome else {
            touch(url)
            return nil
        }
        let (result, signature) = outcome
        switch result {
        case .success(let markdown, let content, let timed):
            if let signature {
                store(Entry(markdown: markdown, content: content, timed: timed, signature: signature), for: url)
            } else {
                forget(url)
            }
        case .failure:
            forget(url)
        }
        return result
    }

    func removeAll() {
        entries.removeAll()
        order.removeAll()
    }

    private func store(_ entry: Entry, for url: URL) {
        entries[url] = entry
        touch(url)
        while order.count > capacity {
            entries.removeValue(forKey: order.removeFirst())
        }
    }

    private func forget(_ url: URL) {
        entries.removeValue(forKey: url)
        order.removeAll { $0 == url }
    }

    private func touch(_ url: URL) {
        order.removeAll { $0 == url }
        order.append(url)
    }
}
