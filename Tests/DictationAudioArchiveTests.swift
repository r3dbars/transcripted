// DictationAudioArchiveTests.swift
// Kept dictation audio: the setting decides whether a saved take keeps its
// audio, a failed save keeps the recovery WAV, delete removes only its own
// audio, and library moves bring audio along.
// Everything runs against fresh temp folders; nothing touches the real library.

import Foundation

func testDictationAudioArchive() async {
    let fm = FileManager.default

    func makeRoot(_ label: String) -> URL {
        fm.temporaryDirectory.appendingPathComponent(
            "DictationAudioArchiveTests-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
    }

    func makeRecovery(in root: URL, sessionID: UUID = UUID()) -> DictationStoppedAudioRecovery? {
        try? DictationStoppedAudioRecoveryStore.persist(
            samples16k: [0.1, -0.1, 0.2],
            sessionID: sessionID,
            directory: root.appendingPathComponent("recovery", isDirectory: true)
        )
    }

    func write(_ text: String, to url: URL) {
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: url)
    }

    func failedResult() -> DictationTranscriptPersistenceResult {
        DictationTranscriptPersistenceResult.measure { throw CocoaError(.fileWriteNoPermission) }
    }

    runSuite("Once a dictation's delete is final, its kept audio goes, and only its own") {
        let root = makeRoot("delete")
        defer { try? fm.removeItem(at: root) }
        let base = Date(timeIntervalSince1970: 1_790_000_000)
        let mine = UUID().uuidString.lowercased()
        let other = UUID().uuidString.lowercased()
        let audio = DictationAudioArchive.audioFolder(in: root)
        write("m4a", to: audio.appendingPathComponent("\(mine).m4a"))
        write("wav", to: audio.appendingPathComponent("\(mine).wav"))
        write("m4a", to: audio.appendingPathComponent("\(other).m4a"))
        _ = try? DictationTranscriptStore.save(
            text: "the one to delete", sourceApp: nil, delivery: .pasted,
            createdAt: base, directory: root, audioRelativePath: "audio/\(mine).m4a"
        )
        _ = try? DictationTranscriptStore.save(
            text: "the one to keep", sourceApp: nil, delivery: .pasted,
            createdAt: base.addingTimeInterval(60), directory: root, audioRelativePath: "audio/\(other).m4a"
        )
        guard let doomed = DictationTranscriptStore.recentSavedDictations(limit: 5, directory: root)
            .first(where: { $0.text == "the one to delete" }) else { return assertTrue(false, "entry saved") }

        assertTrue((try? DictationTranscriptStore.deleteEntryReversibly(doomed)) != nil)
        assertEqual(
            ((try? fm.contentsOfDirectory(atPath: audio.path)) ?? []).count,
            3,
            "the undo window keeps the audio so Undo can bring the entry back whole"
        )
        DictationAudioArchive.deleteKeptAudio(for: doomed, recoveryDirectory: root.appendingPathComponent("recovery"))
        assertEqual(
            Set((try? fm.contentsOfDirectory(atPath: audio.path)) ?? []),
            ["\(other).m4a"],
            "the deleted entry's M4A and WAV are gone; the other take's audio stays"
        )
    }

    runSuite("A saved take keeps its audio when the setting is on, and drops it when off") {
        for window in [DictationAudioKeepWindow.thirtyDays, .off] {
            let root = makeRoot("retire-\(window.rawValue)")
            defer { try? fm.removeItem(at: root) }
            let dictations = root.appendingPathComponent("dictations", isDirectory: true)
            guard let recovery = makeRecovery(in: root) else { return assertTrue(false, "recovery WAV should persist") }
            var compressed: [URL] = []

            let result = DictationStoppedAudioRecoveryStore.saveTranscriptAndRetire(
                recovery: recovery,
                keepWindow: window,
                dictationsFolder: dictations,
                compressKeptAudio: { compressed.append($0) }
            ) { audioPath in
                try DictationTranscriptWriter.save(
                    text: "a finished take",
                    sourceAppName: "Notes",
                    sourceBundleID: nil,
                    delivery: .pasted,
                    directory: dictations,
                    audioRelativePath: audioPath
                )
            }

            assertNotNil(result.saved, "the transcript saved")
            assertFalse(fm.fileExists(atPath: recovery.url.path), "a saved take leaves recovery either way")
            let entry = DictationTranscriptStore.latestSavedDictation(directory: dictations)
            if window == .off {
                assertNil(entry?.audioRelativePath ?? nil, "Don't keep writes no Audio line")
                assertTrue(compressed.isEmpty, "nothing to compress")
                assertFalse(fm.fileExists(atPath: DictationAudioArchive.audioFolder(in: dictations).path), "no audio folder")
            } else {
                let path = entry?.audioRelativePath ?? ""
                assertEqual(path, DictationAudioArchive.relativePath(for: recovery.sessionID), "the entry points at its audio")
                let resolved = DictationAudioArchive.resolveURL(relativePath: path, dictationsFolder: dictations)
                assertNotNil(resolved, "the kept audio resolves from the entry's path")
                assertEqual(compressed, resolved.map { [$0] } ?? [], "the kept WAV is handed to compression once")
            }
        }
    }

    runSuite("A failed save keeps the recovery WAV whatever the setting") {
        for window in DictationAudioKeepWindow.allCases {
            let root = makeRoot("retire-failed-\(window.rawValue)")
            defer { try? fm.removeItem(at: root) }
            let dictations = root.appendingPathComponent("dictations", isDirectory: true)
            guard let recovery = makeRecovery(in: root) else { return assertTrue(false, "recovery WAV should persist") }

            let retired = DictationStoppedAudioRecoveryStore.retire(
                recovery,
                afterSaving: failedResult(),
                keptAudioRelativePath: DictationAudioArchive.plannedRelativePath(for: recovery, window: window),
                dictationsFolder: dictations,
                compressKeptAudio: { _ in }
            )

            assertFalse(retired)
            assertTrue(fm.fileExists(atPath: recovery.url.path), "\(window.rawValue): the WAV stays in recovery")
            assertEqual(
                DictationStoppedAudioRecoveryStore.pendingRecoveries(directory: recovery.url.deletingLastPathComponent()).count,
                1,
                "\(window.rawValue): the take can still be recovered"
            )
            assertFalse(fm.fileExists(atPath: DictationAudioArchive.audioFolder(in: dictations).path), "nothing archived")
        }
    }

    runSuite("Moving the capture library brings kept dictation audio along") {
        let source = makeRoot("relocate-from")
        let destination = makeRoot("relocate-to")
        defer {
            try? fm.removeItem(at: source)
            try? fm.removeItem(at: destination)
        }
        let id = UUID().uuidString.lowercased()
        let sourceDictations = source.appendingPathComponent("dictations", isDirectory: true)
        write("day", to: sourceDictations.appendingPathComponent("Dictations_2026-10-05.md"))
        write("aac", to: DictationAudioArchive.audioFolder(in: sourceDictations).appendingPathComponent("\(id).m4a"))

        let planner = CaptureLibraryMigrationPlanner()
        let plan = planner.makePlan(from: source, to: destination)
        _ = try? planner.copy(plan)

        let destinationDictations = destination.appendingPathComponent("dictations", isDirectory: true)
        assertNotNil(
            DictationAudioArchive.resolveURL(relativePath: "audio/\(id).m4a", dictationsFolder: destinationDictations),
            "the day file's relative Audio path resolves in the new library"
        )
    }
}
