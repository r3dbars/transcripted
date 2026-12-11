// DictationTranscriptStoreTests.swift
// Tests that deleting one dictation removes only that entry and Undo restores only it.

import Foundation

func testDictationTranscriptStore() {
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
