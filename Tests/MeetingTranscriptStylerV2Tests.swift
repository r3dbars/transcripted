import Foundation

/// `format_version: 2` restyle: a blocked `.meta` sidecar never fails the
/// transcript save, and meeting delete never follows a symlinked `.meta`.
func testMeetingTranscriptStylerV2() {
    runSuite("MeetingTranscriptStylerV2Tests") {
        testV2SidecarFailureNeverFailsTheTranscriptSave()
        testV2DeletionIgnoresSymlinkedMetaDirectory()
    }
}

private let v2CaptureID = "5E9A0000-0000-0000-0000-0000000000C1"

private func v2RawTranscript() -> String {
    """
    ---
    capture_id: "\(v2CaptureID)"
    capture_type: meeting
    title: "Roadmap sync"
    format_version: 1
    transcript_style: raw
    transcript_id: "\(v2CaptureID)"
    date: 2026-11-26
    time: 19:58:41
    duration: "8:34"
    processing_time: "41.3s"
    transcription_engine: parakeet_local
    total_word_count: 4
    ---

    # Meeting Recording - Nov 26, 2026 at 7:58 PM

    ## Full Transcript

    [00:00] [Mic/You] Oh my god.

    [00:20] [System/Speaker 1] Right.
    """
}

private func v2Restyle(_ raw: String, in directory: URL) -> (url: URL, markdown: String) {
    let url = directory.appendingPathComponent("Call_2026-11-26_19-58-41.md")
    try? raw.write(to: url, atomically: true, encoding: .utf8)
    let styled = MeetingTranscriptStyler.restyleTranscript(at: url)
    assertEqual(styled.captureID, UUID(uuidString: v2CaptureID), "carry the saved meeting identity through rename")
    return (styled.url, (try? String(contentsOf: styled.url, encoding: .utf8)) ?? "")
}

private func v2TemporaryDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeetingTranscriptStylerV2Tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func testV2SidecarFailureNeverFailsTheTranscriptSave() {
    let directory = v2TemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    // A file where the `.meta` folder would go blocks the sidecar.
    try? "not a folder".write(to: directory.appendingPathComponent(".meta"), atomically: true, encoding: .utf8)
    let (url, markdown) = v2Restyle(v2RawTranscript(), in: directory)

    assertEqual(url.lastPathComponent, "2026-11-26 Roadmap sync.md")
    assertTrue(markdown.contains("format_version: 2"), "the transcript is still restyled")
    assertTrue(markdown.contains("transcription_engine: parakeet_local"), "pipeline keys stay in frontmatter when sidecar write fails")
    assertEqual(
        (try? String(contentsOf: directory.appendingPathComponent(".meta"), encoding: .utf8)) ?? "",
        "not a folder",
        "whatever was in the way is left alone"
    )
}

private func testV2DeletionIgnoresSymlinkedMetaDirectory() {
    let root = v2TemporaryDirectory()
    let outside = v2TemporaryDirectory()
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: outside)
    }
    let outsideFile = outside.appendingPathComponent("\(v2CaptureID).json")
    try? "{}".write(to: outsideFile, atomically: true, encoding: .utf8)
    let metaSymlink = root.appendingPathComponent(".meta")
    try? FileManager.default.createSymbolicLink(at: metaSymlink, withDestinationURL: outside)

    let transcriptURL = root.appendingPathComponent("2026-11-26 Roadmap sync.md")
    try? v2RawTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)
    guard let item = RecentMeetingsScanner.loadRecent(limit: 5, directory: root).first else {
        assertTrue(false, "expected scanned meeting item for symlinked .meta test")
        return
    }
    let plan = try! HomeMeetingDeletion.plan(for: item)
    assertTrue(plan.metadataSidecarURLs.isEmpty, "symlinked .meta directory is never targeted for deletion")

    // Positive check: a real .meta/<capture_id>.json inside the meetings root IS targeted.
    let cleanRoot = v2TemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: cleanRoot) }
    let (styledURL, _) = v2Restyle(v2RawTranscript(), in: cleanRoot)
    if let cleanItem = RecentMeetingsScanner.loadRecent(limit: 5, directory: cleanRoot).first(where: { $0.transcriptURL.lastPathComponent == styledURL.lastPathComponent }) {
        let cleanPlan = try! HomeMeetingDeletion.plan(for: cleanItem)
        assertEqual(cleanPlan.metadataSidecarURLs.count, 1, "real sidecar inside .meta is targeted for deletion")
        assertEqual(cleanPlan.metadataSidecarURLs.first?.lastPathComponent, "\(v2CaptureID).json")
    } else {
        assertTrue(false, "expected scanned meeting item for real .meta sidecar test")
    }
}
