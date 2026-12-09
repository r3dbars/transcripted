import Foundation

func testMeetingFailureCopy() {
    runSuite("MeetingFailureCopy noSpeechDetected points at Try again on the Meetings page") {
        let copy = MeetingFailureCopy.make(
            forMessage: "No speech detected",
            shortErrorMessage: "No speech detected",
            isRetryable: true
        )

        assertEqual(copy.title, "No speech found", "no-speech outcomes should be named plainly")
        assertTrue(
            copy.detail.contains("audio is saved"),
            "no-speech copy should say the audio was kept"
        )
        assertTrue(
            copy.detail.contains("Meetings") && copy.detail.contains("try again"),
            "saved no-speech rows now offer Try again, so the copy should say where to find it"
        )
        assertTrue(
            copy.detail.contains("If people talked"),
            "the retry pointer is conditional, because a silent recording hides the action"
        )
        assertFalse(copy.detail.contains("\u{2014}"), "user copy avoids em dashes")
    }

    runSuite("MeetingFailureCopy noSpeechDetected keeps import and saved-audio copy") {
        // Read from the real table, so a wording change there fails here
        // instead of silently falling back to the Home retry pointer.
        let savedAudio = PipelineFailureDisplayCopy.message(for: .noSpeechDetected, flow: .savedAudioRetranscription)
        let savedCopy = MeetingFailureCopy.make(
            forMessage: savedAudio,
            shortErrorMessage: savedAudio,
            isRetryable: true
        )
        assertEqual(savedCopy.title, "No speech found", "saved-audio no-speech still reads as no speech")
        assertEqual(savedCopy.detail, savedAudio, "a saved-meeting retranscription has no Home row, so it keeps its own copy")

        let imported = PipelineFailureDisplayCopy.message(for: .noSpeechDetected, flow: .importedAudio)
        let importCopy = MeetingFailureCopy.make(
            forMessage: imported,
            shortErrorMessage: imported,
            isRetryable: true
        )
        assertEqual(importCopy.detail, imported, "an import failure keeps its own copy instead of pointing at Home")
    }

    runSuite("MeetingFailureCopy recordingTooShort says capture broke when the session ran long") {
        // TranscriptionTaskManager.recordingTooShortCaptureStoppedEarlyMessage
        let message = "Recording too short because audio capture stopped early"
        let copy = MeetingFailureCopy.make(
            forMessage: message,
            shortErrorMessage: message,
            isRetryable: false
        )
        assertEqual(copy.title, "Recording ended too soon", "it is still a too-short recording")
        assertFalse(copy.detail.contains("Nothing broke"), "capture did break here, so the copy must not say otherwise")
        assertTrue(copy.detail.contains("stopped early"), "the copy should say capture stopped early")
        assertFalse(copy.detail.contains("\u{2014}"), "user copy avoids em dashes")

        let plain = MeetingFailureCopy.make(
            forMessage: "Recording too short",
            shortErrorMessage: "Recording too short",
            isRetryable: false
        )
        assertEqual(plain.detail, "Record at least 2 seconds before you stop.", "a plain too-short recording just says how long to record")
    }

    runSuite("A recording that stopped because audio couldn't be saved says to free disk space") {
        // Core's own stop messages: the disk check and a failed audio write.
        let coreMessages = [
            "Recording stopped \u{2014} disk space critically low (12MB free)",
            "Recording stopped \u{2014} Transcripted couldn't save audio to disk. Check that there's free space and the save location is still available, then start a new recording.",
        ]
        for message in coreMessages {
            let kind = MeetingFailureKind.classify(message: message)
            assertEqual(kind, .audioSaveFailed, "a full disk must not read as an unexplained failure")
            let copy = MeetingFailureCopy.make(forMessage: message, shortErrorMessage: message, isRetryable: true)
            assertTrue(copy.detail.contains("disk space"), "the Meetings row says what to fix")
            assertTrue(
                HomeFailedMeetingInlinePresentation.retryReason(for: kind)?.contains("disk space") == true,
                "Home's row says what to fix before Try again"
            )
        }

        let island = MeetingFailureCopy.unexpectedStopMessage(preserved: true, failureKind: .audioSaveFailed)
        assertEqual(MeetingFailureKind.classify(message: island), .audioSaveFailed, "the island's own message keeps the reason")
        assertTrue(
            MeetingFailureCopy.make(forMessage: island, shortErrorMessage: island, isRetryable: true).detail.contains("disk space")
        )
        assertEqual(
            MeetingFailureCopy.unexpectedStopMessage(preserved: true, failureKind: .audioDeviceUnavailable),
            "Recording stopped early. Open the Meetings page to retry the saved audio.",
            "other unexpected stops keep their copy"
        )
        assertEqual(
            MeetingFailureCopy.unexpectedStopMessage(preserved: false, failureKind: .audioSaveFailed),
            "Recording stopped early and no meeting audio was saved.",
            "with nothing saved there's nothing to retry"
        )
        assertEqual(
            MeetingFailureKind.classify(message: "Transcripted couldn't copy that audio file into its working area. Check disk space and try again."),
            .importCopyFailed,
            "an import copy failure keeps its own bucket"
        )
    }

    runSuite("MeetingFailureCopy recordingTooShort keeps import and saved-audio copy") {
        for flow in [PipelineFailureDisplayCopy.Flow.importedAudio, .savedAudioRetranscription] {
            let message = PipelineFailureDisplayCopy.message(for: .recordingTooShort, flow: flow)
            let copy = MeetingFailureCopy.make(forMessage: message, shortErrorMessage: message, isRetryable: false)
            assertEqual(copy.title, "Recording ended too soon")
            assertEqual(copy.detail, message, "a file the user didn't record must not be told to record longer")
        }
    }

    runSuite("MeetingFailureCopy gives classified engine failures plain copy") {
        // Each of these used to fall through to "Transcript needs another
        // pass" with the raw engine error as the detail.
        let cases: [(message: String, title: String)] = [
            ("Parakeet inference failed: MLMultiArray shape mismatch", "Transcription didn't finish"),
            ("Parakeet model not loaded", "Voice model still loading"),
            ("Model download failed: offline", "Voice model didn't download"),
            ("Invalid audio format: unsupported sample rate", "Couldn't read the recording"),
            ("PyAnnote diarization crashed", "Couldn't tell speakers apart"),
            ("Transcription already in progress", "Transcription didn't start"),
            ("Transcription pipeline error", "Transcription didn't finish"),
            ("No microphone found", "No mic found"),
        ]
        for (message, title) in cases {
            let copy = MeetingFailureCopy.make(
                forMessage: message,
                shortErrorMessage: message,
                isRetryable: true
            )
            assertEqual(copy.title, title, "\(message) should get a plain title")
            assertFalse(copy.detail == message, "\(message) should not show the raw engine error")
            assertFalse(copy.detail.lowercased().contains("parakeet"), "engine names stay out of user copy")
            assertFalse(copy.detail.contains("\u{2014}"), "user copy avoids em dashes")
        }
    }

    runSuite("MeetingFailureCopy keeps Core's catch-all live failure neutral") {
        // TranscriptionTaskManager publishes "Transcription failed" for every
        // live throw, so the pill must not pin it on the speech model.
        let copy = MeetingFailureCopy.make(
            forMessage: "Transcription failed",
            shortErrorMessage: "Transcription failed",
            isRetryable: true
        )
        assertEqual(copy.title, "Transcription didn't finish", "the catch-all still gets a plain title")
        assertFalse(copy.detail.contains("speech model"), "the cause is unknown here, so the copy must not name one")
        assertTrue(copy.detail.contains("Meetings"), "the failed row on the Meetings page says the real reason")
    }

    runSuite("MeetingFailureCopy says when nothing was recorded") {
        for message in [
            "No meeting audio was captured.",
            "Recording stopped early and no meeting audio was saved.",
        ] {
            let copy = MeetingFailureCopy.make(
                forMessage: message,
                shortErrorMessage: message,
                isRetryable: true
            )
            assertEqual(copy.title, "Nothing was recorded", "no-audio stops should not read as a transcript retry")
            assertTrue(copy.detail.contains("nothing to retry"), "there is no saved audio, so the copy must not offer a retry")
        }
        assertEqual(
            MeetingFailureKind.classify(message: "No meeting audio was captured."),
            .unexpectedError,
            "the copy match must not move the analytics kind"
        )
    }

    runSuite("MeetingFailureCopy names stopped-early and unclean-close pills") {
        let early = MeetingFailureCopy.make(
            forMessage: "Recording stopped early. Open the Meetings page to retry the saved audio.",
            shortErrorMessage: "Recording stopped early. Open the Meetings page to retry the saved audio.",
            isRetryable: true
        )
        assertEqual(early.title, "Recording stopped early", "an early stop should say so")

        let unclean = MeetingFailureCopy.make(
            forMessage: "Recording didn't close cleanly. Open the Meetings page to retry.",
            shortErrorMessage: "Recording didn't close cleanly. Open the Meetings page to retry.",
            isRetryable: true
        )
        assertEqual(unclean.title, "Recording may be cut off", "the stop-timeout pill should match the failed row")
    }

    runSuite("MeetingFailureCopy never points at a Home page") {
        // The sidebar calls it Meetings; there is no page named Home.
        let messages = [
            "No audio",
            "Empty audio file",
            "No speech detected",
            "Meeting saved before quit.",
            "Recording didn't close cleanly.",
            "Parakeet inference failed: x",
            "Model not loaded",
        ]
        for message in messages {
            let copy = MeetingFailureCopy.make(forMessage: message, shortErrorMessage: message, isRetryable: true)
            assertFalse(copy.detail.contains("Home"), "\(message) copy should say Meetings page, not Home")
        }
    }

    runSuite("MeetingFailureCopy names a Bluetooth mic that is not ready without blaming permission") {
        let copy = MeetingFailureCopy.make(
            forMessage: MeetingStartFailureCopy.userMessage(
                raw: "Recording failed to start: The microphone route did not become ready.",
                cause: "bluetooth_unready"
            ),
            shortErrorMessage: "Recording failed to start",
            isRetryable: true
        )
        assertEqual(copy.title, "Mic didn't start")
        assertTrue(copy.detail.lowercased().contains("bluetooth"), "the person is told the headset is the problem")
        assertFalse(copy.detail.lowercased().contains("permission"), "a Bluetooth settle miss is not a Microphone TCC denial")
        assertFalse(copy.detail.contains("\u{2014}"), "user copy avoids em dashes")
    }
}
