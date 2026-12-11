import Foundation

func testFailedMeetingRetention() {
    let suite = "FailedMeetingRetentionTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    func cleanupDays() -> [Int] {
        var calls: [Int] = []
        AudioStoragePreferences.pruneFailedMeetings(userDefaults: defaults) { calls.append($0) }
        return calls
    }

    runSuite("Upgrading a short meeting window preserves failed recordings until confirmed") {
        for window in [AudioRetentionWindow.sevenDays, .dontKeep] {
            defaults.removePersistentDomain(forName: suite)
            defaults.set(window.rawValue, forKey: AudioStoragePreferences.deleteAudioAfterKey)
            assertEqual(cleanupDays(), [30], "an upgrade must not expire recordings aged 8–29 days")
            var prompts = StorageRetentionPrompts()
            prompts.requestShortFailedWindow(window)
            assertEqual(StorageConfirmationPolicy.activeSlot(prompts.states()), .failedMeetingAudio)
            assertEqual(prompts.confirmEffect(for: .failedMeetingAudio), .none, "leave completed recordings alone")
            prompts.dismiss(.failedMeetingAudio)
            assertTrue(prompts.pendingFailedWindow == nil)
            assertEqual(cleanupDays(), [30], "cancel preserves the existing window")
            prompts.requestShortFailedWindow(window)
            guard let pending = prompts.pendingFailedWindow else {
                assertTrue(false, "missing approval prompt")
                continue
            }
            AudioStoragePreferences.confirmFailedWindow(pending, userDefaults: defaults)
            assertEqual(cleanupDays(), [7], "explicit approval shortens expiry")
            assertEqual(AudioStoragePreferences.deleteAudioAfter(userDefaults: defaults), window)
            AudioStoragePreferences.setDeleteAudioAfter(.never, userDefaults: defaults)
            AudioStoragePreferences.confirmFailedWindow(pending, userDefaults: defaults)
            assertEqual(cleanupDays(), [], "a stale approval can't override Forever")
            defaults.set(window.rawValue, forKey: AudioStoragePreferences.deleteAudioAfterKey)
            assertEqual(cleanupDays(), [30], "the previous approval did not survive switching to Forever")
        }
    }

    runSuite("Failed meeting cleanup honors the Storage window, including Forever") {
        let cases: [(AudioRetentionWindow, [Int])] = [
            (.never, []), (.dontKeep, [7]), (.sevenDays, [7]), (.thirtyDays, [30])
        ]
        for (window, expected) in cases {
            AudioStoragePreferences.setDeleteAudioAfter(window, userDefaults: defaults)
            assertEqual(cleanupDays(), expected, "failed recording expiry for \(window)")
            if let days = expected.first {
                let message = StorageConfirmationPolicy.meetingAudioMessage(for: window)
                assertTrue(message.contains("failed recordings older than \(days) days"), "warn before expiring retry audio")
                assertTrue(message.contains("only copy"), "explain the risk of deleting an untranscribed take")
            }
        }
    }

    runSuite("Meeting retries report only verified retention evidence") {
        func reported(_ row: FailedTranscription?, published: Bool = false) -> String? {
            let retained = MeetingFailureKind.retryArtifactRetained(published: published, rowAfter: row)
            return WorkflowRecoveryTelemetry.baseProperties(
                workflowKind: "meeting_transcription", failureKind: "failed_meeting",
                retrySource: "failed_meeting_retry", attempt: 1, surface: "home",
                artifactRetained: retained
            )["artifact_retained"]
        }

        assertEqual(reported(nil), "false", "failed retry with no remaining retry source")
        assertEqual(reported(nil, published: true), nil, "publishing may move the audio to another location")

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("FailedMeetingRetentionTests-\(UUID().uuidString)", isDirectory: true)
        let mic = folder.appendingPathComponent("microphone_placeholder.wav")
        let system = folder.appendingPathComponent("system.wav")
        let row = FailedTranscription(micAudioURL: mic, systemAudioURL: system, errorMessage: "Synthetic failure")
        assertEqual(reported(row), nil, "an offline library cannot prove either loss or retention")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer {
                if folder.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL,
                   folder.lastPathComponent.hasPrefix("FailedMeetingRetentionTests-") {
                    try? FileManager.default.removeItem(at: folder)
                }
            }
            try Data([0]).write(to: mic)
            assertEqual(reported(row), nil, "a placeholder alone is not a surviving recording")
            try Data([1]).write(to: system)
            assertEqual(reported(row), "true", "the system track survives")
        } catch {
            assertTrue(false, "failed to prepare isolated retry tracks")
        }
    }
}
