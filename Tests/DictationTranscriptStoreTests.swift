// DictationTranscriptStoreTests.swift
// Tests for newest-saved-dictation lookup.

import Foundation

func testDictationTranscriptStore() {
    runSuite("DictationTranscriptStore.latestSavedText — returns the newest saved dictation across days") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        _ = try? DictationTranscriptStore.save(
            text: "older saved dictation",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: isoDate("2026-04-07T09:15:00-0500"),
            directory: outputDir
        )
        _ = try? DictationTranscriptStore.save(
            text: "newest saved dictation",
            sourceApp: nil,
            delivery: .copied,
            createdAt: isoDate("2026-04-08T08:30:00-0500"),
            directory: outputDir
        )

        let latest = DictationTranscriptStore.latestSavedDictation(directory: outputDir)

        assertEqual(latest?.text, "newest saved dictation", "latest saved dictation text")
        assertEqual(latest?.delivery, .copied, "latest saved dictation delivery")
        assertEqual(latest?.url.lastPathComponent, "Dictations_2026-04-08.md", "latest saved dictation file")
        assertEqual(DictationTranscriptStore.latestSavedText(directory: outputDir), "newest saved dictation", "text-only helper")
    }

    runSuite("DictationTranscriptStore.latestSavedText — reads older Timestamp metadata too") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let legacyFile = outputDir.appendingPathComponent("Dictations_2026-04-09.md")
        let legacyMarkdown = """
        ---
        title: "Dictations for April 9, 2026"
        date: 2026-04-09
        capture_type: dictation_day
        ---

        # Dictations for April 9, 2026

        ## 10:05 AM - Legacy entry

        Entry ID: `dictation-legacy`
        Timestamp: 2026-04-09T10:05:00Z
        Source app: Notes
        Delivery: failed
        Words: 2
        Characters: 11

        legacy text
        """
        try? legacyMarkdown.write(to: legacyFile, atomically: true, encoding: .utf8)

        let latest = DictationTranscriptStore.latestSavedDictation(directory: outputDir)
        assertEqual(latest?.text, "legacy text", "legacy dictation text")
        assertEqual(latest?.entryID, "dictation-legacy", "legacy dictation entry ID")
    }

    runSuite("DictationTranscriptStore.recentSavedDictations — returns the newest entries across day files and same-day sections") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        _ = try? DictationTranscriptStore.save(
            text: "older notes entry",
            sourceApp: nil,
            delivery: .copied,
            createdAt: isoDate("2026-04-06T09:00:00-0500"),
            directory: outputDir
        )
        _ = try? DictationTranscriptStore.save(
            text: "same day first entry",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: isoDate("2026-04-08T08:30:00-0500"),
            directory: outputDir
        )
        _ = try? DictationTranscriptStore.save(
            text: "same day newest entry",
            sourceApp: nil,
            delivery: .failed,
            createdAt: isoDate("2026-04-08T09:15:00-0500"),
            directory: outputDir
        )
        _ = try? DictationTranscriptStore.save(
            text: "latest day entry",
            sourceApp: nil,
            delivery: .copied,
            createdAt: isoDate("2026-04-09T07:45:00-0500"),
            directory: outputDir
        )

        let recent = DictationTranscriptStore.recentSavedDictations(limit: 3, directory: outputDir)

        assertEqual(recent.count, 3, "recent dictation count")
        assertEqual(recent[0].text, "latest day entry", "first recent dictation")
        assertEqual(recent[1].text, "same day newest entry", "second recent dictation")
        assertEqual(recent[2].text, "same day first entry", "third recent dictation")
        assertEqual(recent[1].url.lastPathComponent, "Dictations_2026-04-08.md", "same-day dictations reuse the day file")
    }

    runSuite("DictationTranscriptStore.latestSavedText — preserves markdown headings inside dictation body") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let text = """
        Start with this.
        ## Follow-up heading
        Keep this line too.
        """

        _ = try? DictationTranscriptStore.save(
            text: text,
            sourceApp: nil,
            delivery: .pasted,
            createdAt: isoDate("2026-04-10T11:20:00-0500"),
            directory: outputDir
        )

        assertEqual(
            DictationTranscriptStore.latestSavedText(directory: outputDir),
            text,
            "body headings should not split one saved dictation into multiple entries"
        )
    }

    runSuite("DictationTranscriptStore.savedDictationCounts — totals entries and dictated words") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let today = isoDate("2026-04-11T12:00:00-0500")
        _ = try? DictationTranscriptStore.save(
            text: "one two three",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: isoDate("2026-04-10T11:20:00-0500"),
            directory: outputDir
        )
        _ = try? DictationTranscriptStore.save(
            text: "four five",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: today,
            directory: outputDir
        )

        let counts = DictationTranscriptStore.savedDictationCounts(directory: outputDir, today: today)

        assertEqual(counts.total, 2, "total dictation count")
        assertEqual(counts.today, 1, "today dictation count")
        assertEqual(counts.totalWords, 5, "total dictated word count")
    }

    runSuite("DictationTranscriptStore.savedDictationCounts — caches unchanged day-file stats") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }
        defer { DictationTranscriptStore.resetSavedDictationCountsCacheForTesting() }

        let today = isoDate("2026-04-11T12:00:00-0500")
        _ = try? DictationTranscriptStore.save(
            text: "one two three",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: isoDate("2026-04-10T11:20:00-0500"),
            directory: outputDir
        )
        _ = try? DictationTranscriptStore.save(
            text: "four five",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: today,
            directory: outputDir
        )

        DictationTranscriptStore.resetSavedDictationCountsCacheForTesting()
        let first = DictationTranscriptStore.savedDictationCounts(directory: outputDir, today: today)
        let firstMisses = DictationTranscriptStore.savedDictationCountsCacheMissesForTesting()
        let second = DictationTranscriptStore.savedDictationCounts(directory: outputDir, today: today)
        let secondMisses = DictationTranscriptStore.savedDictationCountsCacheMissesForTesting()

        assertEqual(first.total, 2, "first cached count total")
        assertEqual(second.total, 2, "second cached count total")
        assertEqual(firstMisses, 2, "first scan should parse each day file once")
        assertEqual(secondMisses, firstMisses, "unchanged second scan should not reparse day files")
    }

    runSuite("DictationTranscriptStore.savedDictationCounts — invalidates changed files and prunes deleted files") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }
        defer { DictationTranscriptStore.resetSavedDictationCountsCacheForTesting() }

        let olderDay = isoDate("2026-04-10T11:20:00-0500")
        let today = isoDate("2026-04-11T12:00:00-0500")
        _ = try? DictationTranscriptStore.save(
            text: "one two three",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: olderDay,
            directory: outputDir
        )
        _ = try? DictationTranscriptStore.save(
            text: "four five",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: today,
            directory: outputDir
        )

        DictationTranscriptStore.resetSavedDictationCountsCacheForTesting()
        _ = DictationTranscriptStore.savedDictationCounts(directory: outputDir, today: today)
        let initialMisses = DictationTranscriptStore.savedDictationCountsCacheMissesForTesting()

        _ = try? DictationTranscriptStore.save(
            text: "six seven eight nine",
            sourceApp: nil,
            delivery: .copied,
            createdAt: today.addingTimeInterval(60),
            directory: outputDir
        )
        let changed = DictationTranscriptStore.savedDictationCounts(directory: outputDir, today: today)
        let changedMisses = DictationTranscriptStore.savedDictationCountsCacheMissesForTesting()
        let olderURL = DictationTranscriptWriter.dailyFileURL(for: olderDay, in: outputDir)
        try? fm.removeItem(at: olderURL)
        let pruned = DictationTranscriptStore.savedDictationCounts(directory: outputDir, today: today)

        assertEqual(initialMisses, 2, "initial scan should parse both day files")
        assertEqual(changed.total, 3, "changed scan should include appended dictation")
        assertEqual(changed.today, 2, "changed scan should refresh today's count")
        assertEqual(changed.totalWords, 9, "changed scan should refresh today's word total")
        assertEqual(changedMisses, initialMisses + 1, "changed scan should only reparse the touched day file")
        assertEqual(pruned.total, 2, "deleted day files should be removed from totals")
        assertEqual(pruned.totalWords, 6, "deleted day files should be removed from word totals")
    }

    runSuite("DictationTranscriptStore.deleteEntryReversibly — removes only the matching entry ID") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let dayFile = outputDir.appendingPathComponent("Dictations_2026-04-12.md")
        let markdown = """
        ---
        title: "Dictations for April 12, 2026"
        date: 2026-04-12
        capture_type: dictation_day
        ---

        # Dictations for April 12, 2026

        ## 10:05 AM - First duplicate timestamp

        Entry ID: `dictation-first`
        Captured: 2026-04-12T10:05:00Z
        Source app: Notes
        Delivery: pasted
        Words: 2
        Characters: 11

        first text

        ## 10:05 AM - Second duplicate timestamp

        Entry ID: `dictation-second`
        Captured: 2026-04-12T10:05:00Z
        Source app: Notes
        Delivery: pasted
        Words: 2
        Characters: 12

        second text
        """
        try? markdown.write(to: dayFile, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dayFile.path)

        let entries = DictationTranscriptStore.recentSavedDictations(limit: 2, directory: outputDir)
        guard let second = entries.first(where: { $0.entryID == "dictation-second" }) else {
            assertTrue(false,"Expected second dictation entry")
            return
        }

        do {
            _ = try DictationTranscriptStore.deleteEntryReversibly(second)
        } catch {
            assertTrue(false,"deleteEntryReversibly should not throw: \(error)")
        }

        let remainingContent = (try? String(contentsOf: dayFile, encoding: .utf8)) ?? ""
        assertTrue(remainingContent.contains("dictation-first"), "first entry ID remains")
        assertTrue(remainingContent.contains("first text"), "first entry body remains")
        assertFalse(remainingContent.contains("dictation-second"), "second entry ID removed")
        assertFalse(remainingContent.contains("second text"), "second entry body removed")
        assertEqual(
            dictationStoreFilePermissions(of: dayFile),
            NSNumber(value: 0o600),
            "deleteEntryReversibly rewrites should restore owner-only permissions"
        )
    }

    runSuite("DictationTranscriptStore.deleteEntryReversibly — same-timestamp saved entries keep distinct IDs") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let createdAt = isoDate("2026-04-12T10:05:00Z")
        _ = try? DictationTranscriptWriter.save(
            text: "first saved text",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: createdAt,
            directory: outputDir
        )
        _ = try? DictationTranscriptWriter.save(
            text: "second saved text",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: createdAt,
            directory: outputDir
        )

        let entries = DictationTranscriptStore.recentSavedDictations(limit: 5, directory: outputDir)
        assertEqual(entries.count, 2, "both same-timestamp entries should be readable")
        let uniqueEntryIDs = Set(entries.compactMap(\.entryID))
        assertEqual(uniqueEntryIDs.count, 2, "same-timestamp saves should still get unique entry IDs")

        guard let second = entries.first(where: { $0.text == "second saved text" }) else {
            assertTrue(false,"Expected second saved dictation entry")
            return
        }

        do {
            _ = try DictationTranscriptStore.deleteEntryReversibly(second)
        } catch {
            assertTrue(false,"deleteEntryReversibly should not throw for unique same-timestamp save: \(error)")
        }

        let remainingEntries = DictationTranscriptStore.recentSavedDictations(limit: 5, directory: outputDir)
        assertEqual(remainingEntries.count, 1, "deleting one same-timestamp entry should keep the other")
        assertEqual(remainingEntries.first?.text, "first saved text", "first same-timestamp entry should remain")
    }

    runSuite("DictationTranscriptStore.restoreDeletedEntry — undo after a newer save brings back only the deleted entry") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        for (index, text) in ["alpha note one", "bravo note two", "charlie note three"].enumerated() {
            _ = try? DictationTranscriptWriter.save(
                text: text,
                sourceApp: nil,
                delivery: .pasted,
                createdAt: isoDate("2026-04-12T10:0\(index):00Z"),
                directory: outputDir
            )
        }

        guard let middle = DictationTranscriptStore.recentSavedDictations(limit: 10, directory: outputDir)
            .first(where: { $0.text == "bravo note two" }),
            let undo = try? DictationTranscriptStore.deleteEntryReversibly(middle) else {
            assertTrue(false,"Expected to delete the middle entry reversibly")
            return
        }

        // A new dictation lands during the undo window.
        _ = try? DictationTranscriptWriter.save(
            text: "delta note four",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: isoDate("2026-04-12T10:05:00Z"),
            directory: outputDir
        )

        do {
            try DictationTranscriptStore.restoreDeletedEntry(undo)
        } catch {
            assertTrue(false,"restoreDeletedEntry should not throw: \(error)")
        }

        let texts = DictationTranscriptStore.recentSavedDictations(limit: 20, directory: outputDir).map(\.text).sorted()
        assertEqual(
            texts,
            ["alpha note one", "bravo note two", "charlie note three", "delta note four"],
            "undo should restore the deleted entry once and keep every other entry exactly once"
        )
    }

    runSuite("DictationTranscriptStore.restoreDeletedEntry — undo after the day file went away brings back only the undone entry") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        for (index, text) in ["echo first note", "foxtrot second note"].enumerated() {
            _ = try? DictationTranscriptWriter.save(
                text: text,
                sourceApp: nil,
                delivery: .pasted,
                createdAt: isoDate("2026-04-14T10:0\(index):00Z"),
                directory: outputDir
            )
        }

        guard let first = DictationTranscriptStore.recentSavedDictations(limit: 10, directory: outputDir)
            .first(where: { $0.text == "echo first note" }),
            let firstUndo = try? DictationTranscriptStore.deleteEntryReversibly(first) else {
            assertTrue(false, "Expected to delete the first entry reversibly")
            return
        }

        // The second, now-only entry is deleted too: its delete moves the
        // whole day file away while both Undo windows are still open. Remove
        // the file directly so the test never touches the real Trash.
        try? fm.removeItem(at: first.url)

        do {
            try DictationTranscriptStore.restoreDeletedEntry(firstUndo)
        } catch {
            assertTrue(false, "restoreDeletedEntry should not throw: \(error)")
        }
        assertEqual(
            DictationTranscriptStore.recentSavedDictations(limit: 20, directory: outputDir).map(\.text),
            ["echo first note"],
            "undoing the first delete must not bring back the second, still-pending delete"
        )
        let restored = (try? String(contentsOf: first.url, encoding: .utf8)) ?? ""
        assertTrue(restored.hasPrefix("---\n"), "the restored day file keeps its front matter header")
    }

    runSuite("DictationTranscriptStore.restoreDeletedEntry — undo after a newer save keeps hand-edited trailing whitespace") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let dayFile = outputDir.appendingPathComponent("Dictations_2026-04-12.md")
        let trailingBody = "hand edited body   "
        let markdown = """
        ---
        title: "Dictations for April 12, 2026"
        date: 2026-04-12
        capture_type: dictation_day
        ---

        # Dictations for April 12, 2026

        ## 10:05 AM - Hand edited note

        Entry ID: `dictation-hand-edited`
        Captured: 2026-04-12T10:05:00Z
        Source app: Notes
        Delivery: pasted
        Words: 3
        Characters: 16

        \(trailingBody)
        ## 10:10 AM - Keeper note

        Entry ID: `dictation-keeper`
        Captured: 2026-04-12T10:10:00Z
        Source app: Notes
        Delivery: pasted
        Words: 2
        Characters: 11

        keeper text
        """
        try? markdown.write(to: dayFile, atomically: true, encoding: .utf8)

        guard let edited = DictationTranscriptStore.recentSavedDictations(limit: 10, directory: outputDir)
            .first(where: { $0.entryID == "dictation-hand-edited" }),
            let undo = try? DictationTranscriptStore.deleteEntryReversibly(edited) else {
            assertTrue(false,"Expected to delete the hand-edited entry reversibly")
            return
        }

        _ = try? DictationTranscriptWriter.save(
            text: "newer note after delete",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: isoDate("2026-04-12T10:15:00Z"),
            directory: outputDir
        )

        do {
            try DictationTranscriptStore.restoreDeletedEntry(undo)
        } catch {
            assertTrue(false,"restoreDeletedEntry should not throw: \(error)")
        }

        let restored = (try? String(contentsOf: dayFile, encoding: .utf8)) ?? ""
        assertTrue(
            restored.contains(trailingBody),
            "undo should write the original section bytes, including trailing spaces the user left"
        )
        let texts = DictationTranscriptStore.recentSavedDictations(limit: 20, directory: outputDir).map(\.text).sorted()
        assertEqual(
            texts,
            ["hand edited body", "keeper text", "newer note after delete"],
            "undo should restore the edited entry once and keep the newer save"
        )
    }

    runSuite("DictationTranscriptStore.restoreDeletedEntry — repeated undo after newer saves does not grow the day file (#2187)") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationStoreTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let dayFile = outputDir.appendingPathComponent("Dictations_2026-04-13.md")
        // Explicit escapes: the target ends with three trailing spaces and is
        // followed by two blank lines before the next heading.
        let targetSection = "## 10:05 AM - Target note\n\nEntry ID: `dictation-target`\nCaptured: 2026-04-13T10:05:00Z\nSource app: Notes\nDelivery: pasted\nWords: 2\nCharacters: 11\n\ntarget body\u{20}\u{20}\u{20}"
        let keeperSection = "## 10:10 AM - Keeper note\n\nEntry ID: `dictation-keeper`\nCaptured: 2026-04-13T10:10:00Z\nSource app: Notes\nDelivery: pasted\nWords: 2\nCharacters: 11\n\nkeeper text"
        let header = "---\ntitle: \"Dictations for April 13, 2026\"\ndate: 2026-04-13\ncapture_type: dictation_day\n---\n\n# Dictations for April 13, 2026\n\n"
        try? (header + targetSection + "\n\n\n" + keeperSection + "\n").write(to: dayFile, atomically: true, encoding: .utf8)

        var snapshots: [String] = []
        for cycle in 0..<4 {
            guard let target = DictationTranscriptStore.recentSavedDictations(limit: 20, directory: outputDir)
                .first(where: { $0.entryID == "dictation-target" }),
                let undo = try? DictationTranscriptStore.deleteEntryReversibly(target) else {
                assertTrue(false,"cycle \(cycle): expected to delete the target entry reversibly")
                return
            }
            _ = try? DictationTranscriptWriter.save(
                text: "newer note \(cycle)",
                sourceApp: nil,
                delivery: .pasted,
                createdAt: isoDate("2026-04-13T11:0\(cycle):00Z"),
                directory: outputDir
            )
            do {
                try DictationTranscriptStore.restoreDeletedEntry(undo)
            } catch {
                assertTrue(false,"cycle \(cycle): restoreDeletedEntry should not throw: \(error)")
            }
            let afterUndo = (try? String(contentsOf: dayFile, encoding: .utf8)) ?? ""
            assertTrue(afterUndo.hasSuffix(targetSection + "\n"), "cycle \(cycle): undo should append the exact target bytes")
            assertTrue(!afterUndo.hasSuffix("\n\n"), "cycle \(cycle): undo should not leave trailing blank lines")
            snapshots.append(afterUndo)
        }

        // Every cycle adds one same-length newer note and nothing else, so
        // the day file must grow by exactly the same number of bytes each time.
        let sizes = snapshots.map { $0.utf8.count }
        let deltas = zip(sizes.dropFirst(), sizes).map { $0 - $1 }
        assertTrue(Set(deltas).count == 1, "undo cycles must not add stray bytes; size deltas were \(deltas)")
        let expectedTail = targetSection + "\n"
        for (cycle, snapshot) in snapshots.enumerated() {
            assertEqual(Array(snapshot.utf8.suffix(expectedTail.utf8.count)), Array(expectedTail.utf8), "cycle \(cycle): tail must be byte-for-byte the target section plus one newline")
        }
    }
}

private func temporaryDictationStoreTestRoot(fileManager: FileManager) -> URL {
    fileManager.temporaryDirectory.appendingPathComponent(
        "TranscriptedDictationStoreTests-\(UUID().uuidString)",
        isDirectory: true
    )
}

private func dictationStoreFilePermissions(of url: URL) -> NSNumber? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return attributes?[.posixPermissions] as? NSNumber
}

private func isoDate(_ string: String) -> Date {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
    return formatter.date(from: string) ?? Date(timeIntervalSince1970: 0)
}
