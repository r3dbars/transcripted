import Foundation

@MainActor
func testHomeMeetingPreviewCache() async {
    await runSuite("Reopening an unchanged meeting shows its transcript at once and skips the re-read") {
        let folder = previewCacheFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = previewCacheItem(folder, "standup", lines: ["Morning all."])
        let cache = HomeMeetingPreviewCache()

        assertNil(cache.cachedPreview(for: item), "a never-opened card has nothing cached")
        let first = await cache.load(item)
        assertTrue(previewCacheLines(first) == ["Morning all."], "the first open reads the transcript")

        let reopened = cache.cachedPreview(for: item)
        assertEqual(reopened?.content.transcriptLines.map(\.text), ["Morning all."],
                    "a reopened card has its transcript before any disk read")
        assertNil(await cache.load(item), "an unchanged file is not read again")
    }

    await runSuite("An edited transcript is read again instead of showing the stale copy") {
        let folder = previewCacheFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = previewCacheItem(folder, "review", lines: ["First draft."])
        let cache = HomeMeetingPreviewCache()
        _ = await cache.load(item)

        try? previewCacheMarkdown(["First draft.", "Second line added later."])
            .write(to: item.transcriptURL, atomically: true, encoding: .utf8)
        let reread = await cache.load(item)
        assertTrue(previewCacheLines(reread) == ["First draft.", "Second line added later."],
                   "a changed file is re-read")
        assertEqual(cache.cachedPreview(for: item)?.content.transcriptLines.count, 2,
                    "the cache keeps the fresh copy")
    }

    await runSuite("A failed read is not cached, and the cache stays bounded") {
        let folder = previewCacheFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = HomeMeetingPreviewCache(capacity: 2)
        let missing = RecentMeetingItem(title: "Gone", date: Date(timeIntervalSince1970: 1_700_000_000),
                                        startDate: nil, endDate: nil,
                                        transcriptURL: folder.appendingPathComponent("gone.md"),
                                        audio: nil, speakerStatus: .ready)
        if case .success = await cache.load(missing) { assertTrue(false, "a missing file must fail") }
        assertNil(cache.cachedPreview(for: missing))

        let a = previewCacheItem(folder, "a", lines: ["A."])
        let b = previewCacheItem(folder, "b", lines: ["B."])
        let c = previewCacheItem(folder, "c", lines: ["C."])
        _ = await cache.load(a)
        _ = await cache.load(b)
        _ = cache.cachedPreview(for: a)  // a is now the most recent
        _ = await cache.load(c)
        assertEqual(cache.count, 2)
        assertNil(cache.cachedPreview(for: b), "the least recently opened card is dropped first")
        assertNotNil(cache.cachedPreview(for: a))
        assertNotNil(cache.cachedPreview(for: c))
    }
}

private func previewCacheFolder() -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("TranscriptedPreviewCacheTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private func previewCacheMarkdown(_ lines: [String]) -> String {
    let body = lines.enumerated().map { index, text in
        "[00:0\(index)] **Sam:** \(text)"
    }.joined(separator: "\n\n")
    return "---\ntitle: \"Synthetic\"\n---\n\n# Synthetic\n\n## Transcript\n\n\(body)\n"
}

private func previewCacheItem(_ folder: URL, _ name: String, lines: [String]) -> RecentMeetingItem {
    let url = folder.appendingPathComponent("\(name).md")
    try? previewCacheMarkdown(lines).write(to: url, atomically: true, encoding: .utf8)
    return RecentMeetingItem(title: name, date: Date(timeIntervalSince1970: 1_700_000_000),
                             startDate: nil, endDate: nil, transcriptURL: url,
                             audio: nil, speakerStatus: .ready)
}

private func previewCacheLines(_ result: HomeMeetingMarkdownReadResult?) -> [String]? {
    guard case .success(_, let content, _)? = result else { return nil }
    return content.transcriptLines.map(\.text)
}
