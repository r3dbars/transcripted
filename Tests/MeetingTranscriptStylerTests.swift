import Foundation

func testMeetingTranscriptStyler() {
    runSuite("MeetingTranscriptStylerTests") {
        testMeetingTranscriptStylerRenamesArtifacts()
        testMeetingTranscriptStylerDoesNotCreateSiblingArtifacts()
        testMeetingTranscriptStylerIsIdempotent()
        testMeetingTranscriptStylerPreservesExplicitTitle()
        testMeetingTranscriptStylerKeepsQuotedTitleValidYAML()
        testMeetingTranscriptStylerRoundTripsQuotedTitle()
        testMeetingTranscriptStylerDisplaysExplicitTitleWithoutFullBodyRead()
        testMeetingTranscriptStylerPreviewReadsBoundedMeetingMetadata()
        testMeetingTranscriptStylerPreviewReadsLegacyHeadingAtBodyStart()
        testMeetingTranscriptStylerPreviewReadsOversizedMeetingFrontmatter()
        testMeetingTranscriptStylerPreviewRejectsPlainMarkdown()
        testMeetingTranscriptStylerSkipsNonMeetingFrontmatter()
        testMeetingTranscriptStylerRenamesRetainedAudioDirectory()
        testMeetingTranscriptStylerBlocksPostProcessingWhenRecoveryJournalIsUnavailable()
        testMeetingTranscriptStylerBlockedFallbackStopsPostProcessing()
        testMeetingTranscriptStylerAvoidsAudioDirectoryCollisions()
        testMeetingTranscriptStylerPreservesObsidianSpeakerLinks()
        testMeetingTranscriptStylerPreservesLegacyTrailingSections()
        testMeetingTranscriptStylerRestrictsRewrittenTranscript()
        testMeetingTranscriptStylerSerializesAgainstStaleWholeFileWriters()
        testMeetingTranscriptStylerPreservesImportedRecordingDate()
        testMeetingTranscriptStylerFailsClosedOnUnparseableBody()
        testMeetingTranscriptStylerStillRewritesGenuinelyEmptyTranscript()
        testMeetingTranscriptStylerUsesTimeOnlyFallbackTitle()
        testMeetingTranscriptStylerRewritesTranscriptStyleMarker()
        testMeetingTranscriptStylerLeavesLegacyFilesWithoutFormatVersion()
        testMeetingTranscriptStylerPreservesSystemOnlyRecordingNote()
        testMeetingTranscriptStylerFollowsReviewCorrectedNameInItsOwnTitle()
        testMeetingTranscriptStylerKeepsGivenTitleWhenNamesChange()
    }
}

/// A speaker review renames a voice in the body only; the `title:` line and
/// the `# ` heading stay as they were.
private func renameRemoteSpeakerInBody(at url: URL, from oldName: String, to newName: String) {
    let raw = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    let lines = raw.components(separatedBy: "\n").map { line -> String in
        line.hasPrefix("title:") || line.hasPrefix("# ") ? line : line.replacingOccurrences(of: oldName, with: newName)
    }
    try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
}

private func meetingTranscript(captureID: UUID, title: String?, remoteName: String) -> String {
    sampleVersionedMeetingTranscript()
        .replacingOccurrences(of: "capture_type: meeting", with: "capture_type: meeting\ncapture_id: \"\(captureID.uuidString)\"" + (title.map { "\ntitle: \"\($0)\"" } ?? ""))
        .replacingOccurrences(of: "System/Alex", with: "System/\(remoteName)")
}

private func testMeetingTranscriptStylerFollowsReviewCorrectedNameInItsOwnTitle() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    let captureID = UUID()
    try? meetingTranscript(captureID: captureID, title: nil, remoteName: "Taylor")
        .write(to: transcriptURL, atomically: true, encoding: .utf8)
    let saved = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    assertEqual(saved.title, "Meeting with Taylor", "the voice was auto-named Taylor at save")
    // The marker lives on disk (so a review answered after a relaunch still
    // counts) and holds no name.
    let sidecarURL = MeetingMetadataSidecar.url(forTranscript: saved.url, captureID: captureID)
    let sidecarText = (try? String(contentsOf: sidecarURL, encoding: .utf8)) ?? ""
    assertTrue(sidecarText.contains("rule_title_hash"), "the app's own title is marked in the sidecar")
    assertFalse(sidecarText.contains("Taylor"), "the sidecar never holds a name or title")

    renameRemoteSpeakerInBody(at: saved.url, from: "Taylor", to: "Jordan")
    let reviewed = MeetingTranscriptStyler.restyleTranscript(at: saved.url)
    let markdown = (try? String(contentsOf: reviewed.url, encoding: .utf8)) ?? ""

    assertEqual(reviewed.title, "Meeting with Jordan", "the app's own names title follows the corrected name")
    assertEqual(reviewed.url.lastPathComponent, "2026-04-07 Meeting with Jordan.md", "the file follows the title")
    assertFalse(FileManager.default.fileExists(atPath: saved.url.path), "no copy is left under the old name")
    assertEqual(TranscriptFrontmatter.values(in: markdown)?["title"], "Meeting with Jordan")
    assertTrue(markdown.contains("# Meeting with Jordan"), "the heading follows too")
    assertFalse(markdown.contains("Taylor"), "the corrected name is gone everywhere")
    assertTrue(reviewed.titleWasGenerated, "the new title is the app's, so on-device titles may still stand in for it")
}

private func testMeetingTranscriptStylerKeepsGivenTitleWhenNamesChange() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    // A calendar or typed title that happens to read like the rule's.
    let givenURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    try? meetingTranscript(captureID: UUID(), title: "Meeting with Taylor", remoteName: "Taylor")
        .write(to: givenURL, atomically: true, encoding: .utf8)
    let given = MeetingTranscriptStyler.restyleTranscript(at: givenURL)
    renameRemoteSpeakerInBody(at: given.url, from: "Taylor", to: "Jordan")
    let givenAfter = MeetingTranscriptStyler.restyleTranscript(at: given.url)
    assertEqual(givenAfter.title, "Meeting with Taylor", "a title the app didn't make is never rewritten")
    assertEqual(givenAfter.url, given.url)

    // The app's title that the person then kept by renaming to it.
    let renamedURL = directory.appendingPathComponent("Call_2026-04-07_10-14-00.md")
    try? meetingTranscript(captureID: UUID(), title: nil, remoteName: "Taylor")
        .write(to: renamedURL, atomically: true, encoding: .utf8)
    let generated = MeetingTranscriptStyler.restyleTranscript(at: renamedURL)
    let marked = MeetingTitlesKeys.markingTitleSetByUser((try? String(contentsOf: generated.url, encoding: .utf8)) ?? "")
    try? marked.write(to: generated.url, atomically: true, encoding: .utf8)
    renameRemoteSpeakerInBody(at: generated.url, from: "Taylor", to: "Jordan")
    let renamedAfter = MeetingTranscriptStyler.restyleTranscript(at: generated.url)
    assertEqual(renamedAfter.title, "Meeting with Taylor", "a title the person set stays")
}

private func testMeetingTranscriptStylerBlockedFallbackStopsPostProcessing() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    try? sampleMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)
    let styled = MeetingTranscriptStyler.blockedRestyleResult(at: transcriptURL)

    assertTrue(
        styled.artifactPostProcessingBlocked,
        "active replacement should block quick-summary and retained-audio post-processing"
    )
    assertEqual(styled.url, transcriptURL, "active replacement should preserve the owned transcript path")
}

private func testMeetingTranscriptStylerBlocksPostProcessingWhenRecoveryJournalIsUnavailable() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    let recoveryStoreDirectory = directory.appendingPathComponent("recovery", isDirectory: true)
    let raw = sampleMeetingTranscript()
    try? raw.write(to: transcriptURL, atomically: true, encoding: .utf8)
    try? FileManager.default.createDirectory(at: recoveryStoreDirectory, withIntermediateDirectories: true)
    try? Data("not-json".utf8).write(
        to: recoveryStoreDirectory.appendingPathComponent("damaged.json")
    )

    let styled = MeetingTranscriptStyler.restyleTranscript(
        at: transcriptURL,
        recoveryStoreDirectory: recoveryStoreDirectory
    )

    assertTrue(
        styled.artifactPostProcessingBlocked,
        "journal failure should block quick-summary and retained-audio post-processing"
    )
    assertNil(
        styled.artifactRecoveryNotice,
        "an unreadable journal should surface through the journal alert instead of inventing an artifact location"
    )
    assertEqual(styled.url, transcriptURL, "journal failure should keep the original transcript path")
    assertEqual(
        try? String(contentsOf: transcriptURL, encoding: .utf8),
        raw,
        "journal failure should leave transcript contents unchanged"
    )
}

private func testMeetingTranscriptStylerPreservesSystemOnlyRecordingNote() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    let raw = sampleVersionedMeetingTranscript().replacingOccurrences(
        of: "transcript_style: raw",
        with: "transcript_style: raw\nmicrophone_audio_unusable: true"
    )
    try? raw.write(to: transcriptURL, atomically: true, encoding: .utf8)

    let firstPass = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let firstUpdated = (try? String(contentsOf: firstPass.url, encoding: .utf8)) ?? ""
    let secondPass = MeetingTranscriptStyler.restyleTranscript(at: firstPass.url)
    let secondUpdated = (try? String(contentsOf: secondPass.url, encoding: .utf8)) ?? ""
    let note = "> **Recording note:** The microphone track was missing or could not be transcribed, so this meeting contains system audio only."

    assertTrue(
        firstUpdated.contains(note),
        "Restyling must keep the partial-transcript warning visible to the user"
    )
    assertEqual(
        secondUpdated.components(separatedBy: note).count - 1,
        1,
        "Repeated restyles must preserve exactly one system-only warning"
    )
}

private func testMeetingTranscriptStylerRewritesTranscriptStyleMarker() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    try? sampleVersionedMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let updated = (try? String(contentsOf: styled.url, encoding: .utf8)) ?? ""

    assertTrue(
        updated.contains("format_version: 2") && !updated.contains("format_version: 1"),
        "Restyling must mark the v2 body grammar with format_version: 2"
    )
    assertTrue(
        updated.contains("transcript_style: styled"),
        "Persisted restyles must rewrite the transcript_style marker to styled"
    )
    assertFalse(
        updated.contains("transcript_style: raw"),
        "The raw transcript_style marker must not survive a persisted restyle"
    )
    assertEqual(
        updated.components(separatedBy: "transcript_style:").count - 1,
        1,
        "Restyling must update the transcript_style key in place, not duplicate it"
    )

    // Second pass stays idempotent: still exactly one styled marker.
    let secondPass = MeetingTranscriptStyler.restyleTranscript(at: styled.url)
    let secondUpdated = (try? String(contentsOf: secondPass.url, encoding: .utf8)) ?? ""
    assertEqual(
        secondUpdated.components(separatedBy: "transcript_style:").count - 1,
        1,
        "Repeated restyle passes must keep a single transcript_style key"
    )
    assertEqual(
        secondUpdated.components(separatedBy: "format_version:").count - 1,
        1,
        "Repeated restyle passes must keep a single format_version key"
    )
}

private func testMeetingTranscriptStylerLeavesLegacyFilesWithoutFormatVersion() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    try? sampleMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let updated = (try? String(contentsOf: styled.url, encoding: .utf8)) ?? ""

    assertTrue(
        updated.contains("format_version: 2"),
        "A restyled pre-versioning transcript carries the v2 body, so it says format_version: 2"
    )
    assertTrue(
        updated.contains("transcript_style: styled"),
        "Restyled bodies always carry the styled marker so parsers can skip sniffing"
    )
}

private func testMeetingTranscriptStylerUsesTimeOnlyFallbackTitle() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    try? sampleUnnamedMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)

    assertTrue(
        styled.title.hasPrefix("Meeting at "),
        "Unnamed meetings should fall back to a time-only title with no date prefix"
    )
    assertFalse(
        styled.title.contains("2026") || styled.title.contains("Apr"),
        "The fallback title must not carry the meeting date"
    )
    assertTrue(
        styled.url.lastPathComponent.hasPrefix("2026-04-07 Meeting at "),
        "The filename should carry the YYYY-MM-dd date prefix even for fallback titles"
    )
}

private func testMeetingTranscriptStylerFailsClosedOnUnparseableBody() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    let raw = """
    ---
    date: "2026-04-07"
    time: "09:14:00"
    duration: "12:30"
    total_word_count: "42"
    mic_utterances: "1"
    system_utterances: "1"
    ---

    ## Full Transcript

    Transcript text in a shape the entry parser does not understand.
    More lines that must survive the restyle pass untouched.
    """
    try? raw.write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let updated = try? String(contentsOf: transcriptURL, encoding: .utf8)

    assertEqual(styled.url, transcriptURL, "Unparseable transcripts should keep their original path")
    assertEqual(updated, raw, "Unparseable transcript bodies must never be rewritten")
    assertFalse(
        updated?.contains("_No transcript captured._") == true,
        "Unparseable transcript bodies must not be replaced with the empty placeholder"
    )
}

private func testMeetingTranscriptStylerStillRewritesGenuinelyEmptyTranscript() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    let raw = """
    ---
    date: "2026-04-07"
    time: "09:14:00"
    duration: "0:12"
    total_word_count: "0"
    mic_utterances: "0"
    system_utterances: "0"
    ---

    ## Full Transcript

    ---

    *Generated by Transcripted with Parakeet + PyAnnote (local) | Duration: 0:12 | 0 words | 0 speakers*
    """
    try? raw.write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let updated = (try? String(contentsOf: styled.url, encoding: .utf8)) ?? ""

    assertEqual(styled.title, "Quick notes", "Empty transcripts should still get the short-meeting title")
    assertTrue(
        updated.contains("_No transcript captured._"),
        "Genuinely empty transcripts should still be rewritten with the empty placeholder"
    )
}

private func testMeetingTranscriptStylerRenamesArtifacts() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let originalStem = "Call_2026-04-07_09-14-00"
    let transcriptURL = directory.appendingPathComponent("\(originalStem).md")
    try? sampleMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)
    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let updatedMarkdown = try? String(contentsOf: styled.url, encoding: .utf8)

    assertEqual(styled.title, "Meeting with Alex", "Styler should promote named remote speakers into the title")
    assertEqual(styled.url.lastPathComponent, "2026-04-07 Meeting with Alex.md", "Styler should rename the markdown artifact to the date-prefixed final title")
    assertTrue(FileManager.default.fileExists(atPath: styled.url.path), "Renamed markdown should exist")
    assertFalse(FileManager.default.fileExists(atPath: transcriptURL.path), "Original markdown should be replaced")
    assertTrue(updatedMarkdown?.contains("# Meeting with Alex") == true, "Markdown body should be rewritten with the canonical title (no date prefix)")
}

private func testMeetingTranscriptStylerDoesNotCreateSiblingArtifacts() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let originalStem = "Call_2026-04-07_09-14-00"
    let transcriptURL = directory.appendingPathComponent("\(originalStem).md")

    try? sampleMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    let jsonArtifacts = files.filter { $0.pathExtension == "json" }

    assertTrue(jsonArtifacts.isEmpty, "Styler should not create or depend on sibling JSON artifacts")
    assertTrue(styled.url.lastPathComponent == "2026-04-07 Meeting with Alex.md", "Markdown rename should still use the date-prefixed canonical title")
}

private func testMeetingTranscriptStylerIsIdempotent() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Meeting with Alex.md")
    try? sampleMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let firstPass = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let secondPass = MeetingTranscriptStyler.restyleTranscript(at: firstPass.url)

    assertEqual(firstPass.url.lastPathComponent, "2026-04-07 Meeting with Alex.md", "First pass should land on the date-prefixed canonical name")
    assertEqual(firstPass.url, secondPass.url, "Styler should not create duplicate files once the name is canonical")
    assertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("2026-04-07 Meeting with Alex 2.md").path), "Styler should not append duplicate suffixes on repeated passes")
}

private func testMeetingTranscriptStylerPreservesExplicitTitle() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    try? sampleImportedTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let updatedMarkdown = try? String(contentsOf: styled.url, encoding: .utf8)

    assertEqual(styled.title, "Customer Interview April", "Styler should respect an explicit imported transcript title")
    assertEqual(styled.url.lastPathComponent, "2026-04-07 Customer Interview April.md", "Explicit titles should drive the date-prefixed final transcript filename")
    assertTrue(updatedMarkdown?.contains("# Customer Interview April") == true, "Explicit titles should be written back into the rendered markdown")
}

private func testMeetingTranscriptStylerKeepsQuotedTitleValidYAML() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    // The line Core writes for the title `Plan "B" C:\x`.
    let savedTitleLine = #"title: "Plan \"B\" C:\\x""#
    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    try? sampleImportedTranscript()
        .replacingOccurrences(of: #"title: "Customer Interview April""#, with: savedTitleLine)
        .write(to: transcriptURL, atomically: true, encoding: .utf8)

    let firstPass = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let secondPass = MeetingTranscriptStyler.restyleTranscript(at: firstPass.url)
    let markdown = (try? String(contentsOf: secondPass.url, encoding: .utf8)) ?? ""

    assertEqual(secondPass.title, #"Plan "B" C:\x"#, "Styler should show the saved title as plain text")
    assertTrue(markdown.hasPrefix("---\n\(savedTitleLine)\n"), "Restyle should keep the writer's escaped title line as written")
    assertTrue(markdown.contains("\n# Plan \"B\" C:\\x\n"), "The heading should show the plain title")
}

private func testMeetingTranscriptStylerRoundTripsQuotedTitle() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let title = #"Review "Atlas" \ ops "Q3""#
    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    let raw = sampleImportedTranscript().replacingOccurrences(
        of: #"title: "Customer Interview April""#,
        with: "title: \(TranscriptFrontmatter.quotedYAMLScalar(title))"
    )
    try? raw.write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let updatedMarkdown = (try? String(contentsOf: styled.url, encoding: .utf8)) ?? ""

    assertEqual(styled.title, title, "Styler should show the decoded saved title")
    assertEqual(TranscriptFrontmatter.values(in: updatedMarkdown)?["title"], title, "Restyled frontmatter should round-trip a title with quotes and backslashes")
}

private func testMeetingTranscriptStylerPreservesImportedRecordingDate() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    // The styler renames an imported note off its Call_<date> stem to a title
    // stem. It must not drop or rewrite the recording date carried in the front
    // matter — preserving that source date end-to-end is the point of issue #850.
    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    try? sampleImportedTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let updatedMarkdown = (try? String(contentsOf: styled.url, encoding: .utf8)) ?? ""

    assertEqual(
        styled.url.lastPathComponent,
        "2026-04-07 Customer Interview April.md",
        "Imported notes should still be renamed to their date-prefixed explicit title"
    )
    assertTrue(
        updatedMarkdown.contains("date: \"2026-04-07\""),
        "Restyling must preserve the imported recording date in the front matter"
    )
    assertTrue(
        updatedMarkdown.contains("time: \"09:14:00\""),
        "Restyling must preserve the imported recording time in the front matter"
    )
}

private func testMeetingTranscriptStylerSerializesAgainstStaleWholeFileWriters() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    try? sampleMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let staleReadFinished = DispatchSemaphore(value: 0)
    let releaseStaleWriter = DispatchSemaphore(value: 0)
    let writerFinished = DispatchSemaphore(value: 0)
    var writerError: String?

    DispatchQueue.global(qos: .userInitiated).async {
        let staleRaw: String
        do {
            staleRaw = try String(contentsOf: transcriptURL, encoding: .utf8)
        } catch {
            writerError = "stale read failed: \(error)"
            staleReadFinished.signal()
            writerFinished.signal()
            return
        }

        staleReadFinished.signal()
        releaseStaleWriter.wait()

        do {
            try MeetingTranscriptFileUpdateSerializer.sync {
                guard FileManager.default.fileExists(atPath: transcriptURL.path) else { return }
                let staleRename = staleRaw.replacingOccurrences(of: "[System/Alex]", with: "[System/Jamie]")
                try staleRename.write(to: transcriptURL, atomically: true, encoding: .utf8)
            }
        } catch {
            writerError = "stale write failed: \(error)"
        }
        writerFinished.signal()
    }

    assertEqual(
        staleReadFinished.wait(timeout: .now() + 2),
        .success,
        "stale writer should capture its old snapshot before restyle starts"
    )

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    releaseStaleWriter.signal()

    assertEqual(
        writerFinished.wait(timeout: .now() + 2),
        .success,
        "stale writer should finish after restyle releases the shared serializer"
    )
    assertNil(writerError, "stale writer should not fail")
    assertFalse(
        FileManager.default.fileExists(atPath: transcriptURL.path),
        "A stale whole-file writer must not recreate the pre-restyle path"
    )
    assertTrue(
        FileManager.default.fileExists(atPath: styled.url.path),
        "The restyled transcript should remain at its canonical path"
    )
    let finalMarkdown = (try? String(contentsOf: styled.url, encoding: .utf8)) ?? ""
    assertTrue(
        finalMarkdown.contains("**Alex:**") && !finalMarkdown.contains("Jamie"),
        "The stale snapshot must not overwrite the canonical transcript"
    )
}

private func testMeetingTranscriptStylerDisplaysExplicitTitleWithoutFullBodyRead() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Customer Interview April.md")
    let frontmatter = """
    ---
    title: "Customer Interview April"
    date: "2026-04-07"
    time: "09:14:00"
    duration: "12:30"
    ---

    """
    var data = Data(frontmatter.utf8)
    data.append(Data(repeating: UInt8(ascii: "x"), count: 70_000))
    data.append(0xff)
    try? data.write(to: transcriptURL)

    let styled = MeetingTranscriptStyler.displayTranscript(at: transcriptURL)

    assertEqual(
        styled.title,
        "Customer Interview April",
        "Display-only titles should come from frontmatter without requiring a full transcript body read"
    )
}

private func testMeetingTranscriptStylerPreviewReadsBoundedMeetingMetadata() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    let oversizedBody = String(repeating: "extra transcript text\n", count: 8_000)
    try? (sampleImportedTranscript() + "\n" + oversizedBody).write(to: transcriptURL, atomically: true, encoding: .utf8)

    let preview = MeetingTranscriptStyler.displayTranscriptPreview(at: transcriptURL)

    assertEqual(preview?.title, "Customer Interview April", "Preview should derive the same title without requiring a full restyle pass")
    assertEqual(preview?.url, transcriptURL, "Preview should not rename or rewrite the transcript")
}

private func testMeetingTranscriptStylerPreviewReadsLegacyHeadingAtBodyStart() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Legacy_Call.md")
    let raw = """
    ---
    title: "Legacy Meeting"
    date: "2026-04-07"
    time: "09:14:00"
    duration: "12:30"
    total_word_count: "42"
    mic_utterances: "0"
    system_utterances: "1"
    ---
    ## Transcript

    [00:00] [System/Speaker 1] Hello.
    """
    try? raw.write(to: transcriptURL, atomically: true, encoding: .utf8)

    let preview = MeetingTranscriptStyler.displayTranscriptPreview(at: transcriptURL)

    assertEqual(preview?.title, "Legacy Meeting", "Preview should include legacy meeting transcripts when the body starts with the transcript heading")
    assertEqual(preview?.url, transcriptURL, "Preview should not rename or rewrite legacy meeting transcripts")
}

private func testMeetingTranscriptStylerPreviewReadsOversizedMeetingFrontmatter() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Long_Call_2026-04-07_09-14-00.md")
    let gapEvents = (0..<3_000)
        .map { "  - \"gap \($0) \(String(repeating: "x", count: 24))\"" }
        .joined(separator: "\n")
    let raw = """
    ---
    capture_type: meeting
    title: "Long Customer Call"
    date: 2026-04-07
    time: 09:14:00
    duration: "120:00"
    mic_utterances: 1
    system_utterances: 24
    total_word_count: 5000
    gap_events:
    \(gapEvents)
    ---

    ## Full Transcript

    [00:00] [System/Speaker 1] Hello.
    """
    try? raw.write(to: transcriptURL, atomically: true, encoding: .utf8)

    let preview = MeetingTranscriptStyler.displayTranscriptPreview(at: transcriptURL)

    assertEqual(preview?.title, "Long Customer Call", "Preview should include long meetings even when frontmatter exceeds the first preview chunk")
    assertEqual(preview?.url, transcriptURL, "Preview should not rename or rewrite oversized meeting transcripts")
}

private func testMeetingTranscriptStylerPreviewRejectsPlainMarkdown() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let noteURL = directory.appendingPathComponent("notes.md")
    try? "# Notes\n\nNot a Transcripted meeting.".write(to: noteURL, atomically: true, encoding: .utf8)

    assertNil(MeetingTranscriptStyler.displayTranscriptPreview(at: noteURL), "Preview should skip non-meeting markdown files")
}

private func testMeetingTranscriptStylerSkipsNonMeetingFrontmatter() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let noteURL = directory.appendingPathComponent("notes.md")
    let raw = """
    ---
    title: "Project Note"
    date: "2026-04-07"
    ---

    # Project Note

    This is not a Transcripted meeting.
    """
    try? raw.write(to: noteURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: noteURL)
    let updated = try? String(contentsOf: noteURL, encoding: .utf8)

    assertEqual(styled.url, noteURL, "Styler should leave non-meeting notes at their original path")
    assertEqual(styled.title, "Project Note", "Styler may display the explicit title without taking ownership")
    assertEqual(updated, raw, "Styler should not rewrite Markdown that is not a Transcripted meeting")
    assertFalse(
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("Project Note.md").path),
        "Styler should not rename non-meeting notes"
    )
}

private func testMeetingTranscriptStylerRenamesRetainedAudioDirectory() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let originalStem = "Call_2026-04-07_09-14-00"
    let transcriptURL = directory.appendingPathComponent("\(originalStem).md")
    let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
    let audioDirectory = audioRoot.appendingPathComponent("\(originalStem)_audio", isDirectory: true)
    let micURL = audioDirectory.appendingPathComponent("microphone.wav")
    try? FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: micURL.path, contents: Data("mic".utf8))
    try? sampleMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let styledAudioDirectory = audioRoot.appendingPathComponent("2026-04-07 Meeting with Alex_audio", isDirectory: true)

    assertEqual(styled.url.lastPathComponent, "2026-04-07 Meeting with Alex.md", "Styler should still rename the transcript")
    assertTrue(FileManager.default.fileExists(atPath: styledAudioDirectory.path), "Retained audio directory should follow the transcript rename")
    assertTrue(FileManager.default.fileExists(atPath: styledAudioDirectory.appendingPathComponent("microphone.wav").path), "Retained audio files should move with the directory")
    assertFalse(FileManager.default.fileExists(atPath: audioDirectory.path), "Original retained audio directory should be replaced")
}

private func testMeetingTranscriptStylerAvoidsAudioDirectoryCollisions() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let originalStem = "Call_2026-04-07_09-14-00"
    let transcriptURL = directory.appendingPathComponent("\(originalStem).md")
    let audioRoot = directory.appendingPathComponent("audio", isDirectory: true)
    let originalAudioDirectory = audioRoot.appendingPathComponent("\(originalStem)_audio", isDirectory: true)
    let existingAudioDirectory = audioRoot.appendingPathComponent("2026-04-07 Meeting with Alex_audio", isDirectory: true)
    let movedAudioDirectory = audioRoot.appendingPathComponent("2026-04-07 Meeting with Alex 2_audio", isDirectory: true)
    try? FileManager.default.createDirectory(at: originalAudioDirectory, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: existingAudioDirectory, withIntermediateDirectories: true)
    FileManager.default.createFile(
        atPath: originalAudioDirectory.appendingPathComponent("microphone.wav").path,
        contents: Data("mic".utf8)
    )
    try? sampleMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)

    assertEqual(styled.url.lastPathComponent, "2026-04-07 Meeting with Alex 2.md", "Styler should avoid transcript/audio collisions together")
    assertTrue(FileManager.default.fileExists(atPath: movedAudioDirectory.path), "Audio directory should keep the matching transcript stem")
    assertTrue(
        FileManager.default.fileExists(atPath: movedAudioDirectory.appendingPathComponent("microphone.wav").path),
        "Retained audio should move to the collision-free matching directory"
    )
    assertTrue(FileManager.default.fileExists(atPath: existingAudioDirectory.path), "Existing audio directory should not be overwritten")
}

private func testMeetingTranscriptStylerPreservesObsidianSpeakerLinks() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    try? sampleObsidianTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let updatedMarkdown = try? String(contentsOf: styled.url, encoding: .utf8)

    assertTrue(updatedMarkdown?.contains("[00:04] **[[Alex]]:** Linked speaker text") == true, "Styler should preserve Obsidian speaker links")
    assertTrue(updatedMarkdown?.contains("Linked speaker text should stay intact.") == true, "Styler should keep the transcript text attached to the right speaker")
}

private func testMeetingTranscriptStylerPreservesLegacyTrailingSections() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    let markdown = sampleMeetingTranscript() + """

    ## Local Gemma Summary

    Team agreed to keep launch pricing simple.

    ## Follow-ups

    Keep the first version small.
    """
    try? markdown.write(to: transcriptURL, atomically: true, encoding: .utf8)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)
    let updatedMarkdown = (try? String(contentsOf: styled.url, encoding: .utf8)) ?? ""

    assertTrue(
        updatedMarkdown.contains("## Local Gemma Summary"),
        "Restyling should preserve an old trailing summary section"
    )
    assertTrue(
        updatedMarkdown.contains("Team agreed to keep launch pricing simple."),
        "Restyling should preserve old summary text"
    )
    assertTrue(
        updatedMarkdown.contains("## Follow-ups") && updatedMarkdown.contains("Keep the first version small."),
        "Restyling should preserve all old trailing sections"
    )
}

private func testMeetingTranscriptStylerRestrictsRewrittenTranscript() {
    let directory = makeTemporaryTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let transcriptURL = directory.appendingPathComponent("Call_2026-04-07_09-14-00.md")
    try? sampleMeetingTranscript().write(to: transcriptURL, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: transcriptURL.path)

    let styled = MeetingTranscriptStyler.restyleTranscript(at: transcriptURL)

    assertEqual(
        meetingTranscriptStylerFilePermissions(of: styled.url),
        NSNumber(value: 0o600),
        "rewriting a transcript should restore owner-only permissions"
    )
}

private func sampleMeetingTranscript() -> String {
    """
    ---
    date: "2026-04-07"
    time: "09:14:00"
    duration: "12:30"
    total_word_count: "42"
    mic_utterances: "1"
    system_utterances: "1"
    ---

    ## Full Transcript

    **[00:00] [Mic/You]**
    Thanks for making time today.

    **[00:04] [System/Alex]**
    Happy to help. Let's get started.
    """
}

private func sampleVersionedMeetingTranscript() -> String {
    """
    ---
    capture_type: meeting
    format_version: 1
    transcript_style: raw
    date: "2026-04-07"
    time: "09:14:00"
    duration: "12:30"
    total_word_count: "42"
    mic_utterances: "1"
    system_utterances: "1"
    ---

    ## Full Transcript

    **[00:00] [Mic/You]**
    Thanks for making time today.

    **[00:04] [System/Alex]**
    Happy to help. Let's get started.
    """
}

private func sampleImportedTranscript() -> String {
    """
    ---
    title: "Customer Interview April"
    date: "2026-04-07"
    time: "09:14:00"
    duration: "12:30"
    total_word_count: "42"
    mic_utterances: "0"
    system_utterances: "2"
    ---

    ## Full Transcript

    **[00:00] [System/Speaker 0]**
    Thanks for sitting down with us today.

    **[00:04] [System/Speaker 1]**
    Happy to help.
    """
}

private func sampleUnnamedMeetingTranscript() -> String {
    """
    ---
    date: "2026-04-07"
    time: "09:14:00"
    duration: "12:30"
    total_word_count: "42"
    mic_utterances: "2"
    system_utterances: "3"
    ---

    ## Full Transcript

    **[00:00] [Mic/You]**
    Thanks for making time today.

    **[00:04] [System/Speaker 1]**
    Happy to help. Let's get started.

    **[00:09] [System/Speaker 1]**
    Where should we begin?
    """
}

private func sampleObsidianTranscript() -> String {
    """
    ---
    date: "2026-04-07"
    time: "09:14:00"
    duration: "12:30"
    total_word_count: "42"
    mic_utterances: "0"
    system_utterances: "1"
    ---

    ## Full Transcript

    **[00:04] [System/[[Alex]]]**
    Linked speaker text should stay intact.
    """
}

private func makeTemporaryTestDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingTranscriptStylerTests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func meetingTranscriptStylerFilePermissions(of url: URL) -> NSNumber? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return attributes?[.posixPermissions] as? NSNumber
}
