import Foundation

// Every meeting transcription entry point builds its request through
// MeetingTranscriptionRequestBuilder, which takes People-in-the-room from an
// injected preference. These suites flip that preference and check what each
// entry point would hand to the pipeline or the failed queue.

func testMeetingTranscriptionEntryPoint() {
    let micURL = URL(fileURLWithPath: "/synthetic/meeting_mic.wav")
    let systemURL = URL(fileURLWithPath: "/synthetic/meeting_system.wav")
    let transcriptURL = URL(fileURLWithPath: "/synthetic/meeting.md")
    let recordingDate = Date(timeIntervalSince1970: 1_800_000_000)

    runSuite("Saved-audio retranscribe takes People-in-the-room from the preference") {
        for enabled in [true, false] {
            let builder = MeetingTranscriptionRequestBuilder(localSpeakerPreference: { enabled })
            let request = builder.savedAudioRetranscription(
                micURL: micURL,
                systemURL: systemURL,
                meetingTitle: "Synthetic",
                replacementTranscriptURL: transcriptURL,
                recordingDate: recordingDate
            )
            assertEqual(request.options.splitLocalSpeakers, enabled, "retranscribe follows the setting (\(enabled))")
            assertEqual(request.micURL, micURL)
            assertEqual(request.systemURL, systemURL)
            assertEqual(request.replacementTranscriptURL, transcriptURL)
        }
    }

    runSuite("Transcribe again in a language hands that language to the pipeline; plain Transcribe again keeps the saved one") {
        let builder = MeetingTranscriptionRequestBuilder(localSpeakerPreference: { false })
        for picked in [TranscriptionLanguageSelection.explicit(code: "es"), .explicit(code: "de"), .automatic] {
            let request = builder.savedAudioRetranscription(
                micURL: micURL, systemURL: systemURL, meetingTitle: "Synthetic",
                replacementTranscriptURL: transcriptURL, recordingDate: recordingDate,
                languageSelection: picked
            )
            assertEqual(request.languageSelection, picked, "the picked language (\(picked.rawValue)) reaches the request")
        }
        let plain = builder.savedAudioRetranscription(
            micURL: micURL, systemURL: systemURL, meetingTitle: "Synthetic",
            replacementTranscriptURL: transcriptURL, recordingDate: recordingDate
        )
        assertNil(plain.languageSelection, "nil tells the pipeline to reuse the transcript's saved language")
    }

    runSuite("A live recording queued at Stop takes People-in-the-room from the preference") {
        for enabled in [true, false] {
            let builder = MeetingTranscriptionRequestBuilder(localSpeakerPreference: { enabled })
            let request = builder.recordedMeeting(
                micURL: micURL,
                systemURL: systemURL,
                meetingTitle: nil,
                recordingDate: recordingDate
            )
            assertEqual(request.options.splitLocalSpeakers, enabled, "live queue follows the setting (\(enabled))")
        }
    }

    runSuite("A queued job's failed-queue row keeps the People-in-the-room choice from enqueue") {
        for enabled in [true, false] {
            var preference = enabled
            let builder = MeetingTranscriptionRequestBuilder(localSpeakerPreference: { preference })
            let queued = builder.recordedMeeting(
                micURL: micURL,
                systemURL: systemURL,
                meetingTitle: "Synthetic",
                recordingDate: recordingDate
            )
            // The user flips the setting while the job waits; the row must
            // still run the way the meeting was queued.
            preference.toggle()
            let row = builder.failedQueueRow(
                forQueued: queued,
                errorMessage: "Transcription cancelled",
                languageSelection: .automatic,
                micOnlyByChoice: true
            )
            assertEqual(row.splitLocalSpeakers, enabled, "row keeps the enqueue snapshot (\(enabled))")
            assertEqual(row.micURL, micURL)
            assertEqual(row.systemURL, systemURL)
            assertEqual(row.recordingDate, recordingDate)
            assertTrue(row.micOnlyByChoice, "mic-only choice rides along with the row")
        }
    }

    runSuite("Imported audio's failed-queue row never splits the mic, whatever the preference") {
        let builder = MeetingTranscriptionRequestBuilder(localSpeakerPreference: { true })
        let row = builder.failedQueueRow(
            forImportedAudio: systemURL,
            suggestedTitle: "Imported",
            recordingDate: recordingDate,
            errorMessage: "Imported audio saved before cancellation.",
            languageSelection: .automatic
        )
        assertFalse(row.splitLocalSpeakers, "imports are one system-channel file")
        assertEqual(row.micURL, nil)
        assertEqual(row.systemURL, systemURL)
    }

    runSuite("Imported failure before journal creation keeps one confirmation identity across retry and reimport") {
        let builder = MeetingTranscriptionRequestBuilder(localSpeakerPreference: { true })
        let key = String(repeating: "a1", count: 32)
        let row = builder.failedQueueRow(forImportedAudio: systemURL, suggestedTitle: "Synthetic",
            recordingDate: recordingDate, errorMessage: "Queue journal could not be created",
            languageSelection: .automatic, sourceContentKey: key)
        let repeated = builder.failedQueueRow(forImportedAudio: systemURL, suggestedTitle: "Synthetic",
            recordingDate: recordingDate, errorMessage: "Models unavailable",
            languageSelection: .automatic, sourceContentKey: key)
        assertEqual(row.confirmationMeetingId, SpeakerConfirmationMeetingID.forImportedContent(key: key))
        assertEqual(row.confirmationMeetingId, repeated.confirmationMeetingId)
        do {
            let stored = FailedTranscription(micAudioURL: systemURL, systemAudioURL: systemURL,
                errorMessage: row.errorMessage, confirmationMeetingId: row.confirmationMeetingId)
            let reloaded = try JSONDecoder().decode(FailedTranscription.self, from: JSONEncoder().encode(stored))
            assertEqual(reloaded.confirmationMeetingId, repeated.confirmationMeetingId)
        } catch {
            assertTrue(false, "Synthetic retry identity should save and reload")
        }
    }

    runSuite("A failed-queue row's People-in-the-room choice survives a save and reload") {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-entrypoint-row-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for enabled in [true, false] {
            let builder = MeetingTranscriptionRequestBuilder(localSpeakerPreference: { enabled })
            let row = builder.failedQueueRow(
                forQueued: builder.recordedMeeting(
                    micURL: micURL,
                    systemURL: systemURL,
                    meetingTitle: "Synthetic",
                    recordingDate: recordingDate
                ),
                errorMessage: "Models not ready",
                languageSelection: .automatic,
                micOnlyByChoice: false
            )
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let stored = FailedTranscription(
                    recordingDate: row.recordingDate,
                    micAudioURL: row.micURL ?? systemURL,
                    systemAudioURL: row.systemURL,
                    errorMessage: row.errorMessage,
                    meetingTitle: row.meetingTitle,
                    splitLocalSpeakers: row.splitLocalSpeakers,
                    languageSelection: row.languageSelection,
                    micOnlyByChoice: row.micOnlyByChoice
                )
                let file = directory.appendingPathComponent("failed.json")
                try JSONEncoder().encode([stored]).write(to: file)
                let reloaded = try JSONDecoder().decode([FailedTranscription].self, from: Data(contentsOf: file))
                assertEqual(reloaded.first?.splitLocalSpeakers, enabled, "reloaded row keeps the choice (\(enabled))")
            } catch {
                assertTrue(false, "failed-queue row should round-trip: \(error)")
            }
        }
    }
}
