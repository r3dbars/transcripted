// DictationTranscriptWriterTests.swift
// Tests for daily dictation markdown aggregation.

import Foundation

func testDictationTranscriptWriter() {
    runSuite("An unreadable day preserves the old bytes and the stopped recording") {
        let fm = FileManager.default
        let root = temporaryDictationWriterTestRoot(fileManager: fm)
        defer { try? fm.removeItem(at: root) }
        let date = Date()
        do {
            guard let recovery = try DictationStoppedAudioRecoveryStore.persist(
                samples16k: [0.1, -0.1], sessionID: UUID(), directory: root
            ) else { return assertTrue(false, "missing recovery fixture") }
            let day = DictationTranscriptWriter.dailyFileURL(for: date, in: root)
            let original = Data("earlier entry".utf8)
            try original.write(to: day)
            try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: day.path)
            let result = DictationStoppedAudioRecoveryStore.saveTranscriptAndRetire(
                recovery: recovery, keepWindow: .off, dictationsFolder: root
            ) { _ in
                try DictationTranscriptWriter.save(
                    text: "new entry", sourceApp: nil, delivery: .copied, createdAt: date, directory: root
                )
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: day.path)
            assertTrue(result.saved == nil, "a read error must fail the save")
            assertEqual(try? Data(contentsOf: day), original)
            assertTrue(fm.fileExists(atPath: recovery.url.path), "the WAV must remain recoverable")
        } catch {
            assertTrue(false, "could not arrange recovery fixture")
        }
    }

    runSuite("A missing link target does not authorize replacing the day file") {
        let fm = FileManager.default
        let root = temporaryDictationWriterTestRoot(fileManager: fm)
        defer { try? fm.removeItem(at: root) }
        let date = Date()
        let day = DictationTranscriptWriter.dailyFileURL(for: date, in: root)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: day.path, withDestinationPath: "offline.md")
            let saved = try? DictationTranscriptWriter.save(
                text: "new entry", sourceApp: nil, delivery: .copied, createdAt: date, directory: root
            )
            assertTrue(saved == nil, "never replace an unavailable day")
            assertEqual(try? fm.destinationOfSymbolicLink(atPath: day.path), "offline.md")
        } catch {
            assertTrue(false, "could not arrange unavailable day")
        }
    }

    runSuite("DictationTranscriptWriter.save — groups dictations by day") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationWriterTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let firstDate = localDate(year: 2026, month: 4, day: 7, hour: 9, minute: 15)
        let secondDate = localDate(year: 2026, month: 4, day: 7, hour: 16, minute: 45)

        let firstSaved = try? DictationTranscriptWriter.save(
            text: "first note from the morning",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: firstDate,
            directory: outputDir
        )
        let expectedURL = outputDir.appendingPathComponent("Dictations_2026-04-07.md")
        assertEqual(firstSaved?.url.path, expectedURL.path, "first dictation should use daily filename")
        assertEqual(
            dictationWriterFilePermissions(of: expectedURL),
            NSNumber(value: 0o600),
            "new dictation markdown should be restricted to the owner"
        )

        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: expectedURL.path)
        let secondSaved = try? DictationTranscriptWriter.save(
            text: "second note from the afternoon",
            sourceApp: nil,
            delivery: .copied,
            createdAt: secondDate,
            directory: outputDir
        )
        assertEqual(secondSaved?.url.path, expectedURL.path, "second dictation should append to same daily file")
        assertEqual(
            dictationWriterFilePermissions(of: expectedURL),
            NSNumber(value: 0o600),
            "append path should restore owner-only permissions"
        )

        let contents = (try? String(contentsOf: expectedURL, encoding: .utf8)) ?? ""
        assertTrue(contents.contains("# Dictations for"), "daily file should include a single day header")
        assertTrue(contents.contains("capture_type: dictation_day"), "day header should mark the file as a dictation day capture")
        assertTrue(contents.contains("date: 2026-04-07"), "day header date field should keep the yyyy-MM-dd shape")
        assertEqual(
            contents.components(separatedBy: "format_version:").count - 1,
            1,
            "appending a second dictation must not write a second day header"
        )
        assertTrue(contents.contains("first note from the morning"), "first dictation text should be present")
        assertTrue(contents.contains("second note from the afternoon"), "second dictation text should be present")
    }

    runSuite("DictationTranscriptWriter.save — a failed append leaves the existing day intact") {
        let fm = FileManager.default
        let tempRoot = temporaryDictationWriterTestRoot(fileManager: fm)
        let outputDir = tempRoot.appendingPathComponent("dictations", isDirectory: true)
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: outputDir.path)
            try? fm.removeItem(at: tempRoot)
        }

        let firstSaved = try? DictationTranscriptWriter.save(
            text: "first note that must survive a crash",
            sourceApp: nil,
            delivery: .pasted,
            createdAt: localDate(year: 2026, month: 4, day: 7, hour: 9, minute: 15),
            directory: outputDir
        )

        guard let dayFile = firstSaved?.url else {
            assertTrue(false,"Expected first dictation to save")
            return
        }

        let before = (try? String(contentsOf: dayFile, encoding: .utf8)) ?? ""
        assertTrue(before.contains("first note that must survive a crash"), "first dictation should be on disk")

        try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: outputDir.path)

        let secondSaved = try? DictationTranscriptWriter.save(
            text: "second note from a doomed write",
            sourceApp: nil,
            delivery: .copied,
            createdAt: localDate(year: 2026, month: 4, day: 7, hour: 16, minute: 45),
            directory: outputDir
        )
        assertTrue(secondSaved == nil, "append into a read-only folder should fail rather than succeed")

        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: outputDir.path)

        let after = (try? String(contentsOf: dayFile, encoding: .utf8)) ?? ""
        assertEqual(after, before, "existing day file must be unchanged after a failed append")
        assertTrue(after.contains("first note that must survive a crash"), "first dictation must survive")
        assertTrue(!after.contains("second note from a doomed write"), "no partial second entry should leak in")
    }
}

private func temporaryDictationWriterTestRoot(fileManager: FileManager) -> URL {
    fileManager.temporaryDirectory.appendingPathComponent(
        "TranscriptedDictationWriterTests-\(UUID().uuidString)",
        isDirectory: true
    )
}

private func dictationWriterFilePermissions(of url: URL) -> NSNumber? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return attributes?[.posixPermissions] as? NSNumber
}

// Build the instant for the given wall-clock time in the machine's *local* timezone.
// DictationTranscriptWriter groups day files and renders section times in the local
// zone, so anchoring the inputs to local time keeps these assertions deterministic on
// any machine instead of only passing where the local zone matches a hard-coded offset.
private func localDate(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    let components = DateComponents(
        calendar: calendar,
        year: year,
        month: month,
        day: day,
        hour: hour,
        minute: minute,
        second: 0
    )
    return components.date ?? Date(timeIntervalSince1970: 0)
}
