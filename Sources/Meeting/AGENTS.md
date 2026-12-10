# Meeting

The app side of meetings: live capture through Core, call detection and prompts, imports, the transcription queue, failed meetings, transcript restyling, titles and live captions. It's the only module with full `TranscriptedCore` access, so the rest of the app reaches the pipeline through it. Run `bash build-deps.sh --force` after changing anything Core-facing here.

## State and ownership

- `MeetingSessionController` state has single writers: `transition(to:reason:)` and `updateDisplayStatus` in `MeetingSessionController+State.swift`, with legal moves in `MeetingSessionStateMachine`. Don't write state anywhere else.
- `TranscriptionTaskManager` stays single-flight. App-level queueing goes in `TranscriptionQueueCoordinator`, not ad hoc background tasks.
- `FailedMeetingStore` owns failed-meeting persistence and retry. It must not regain a back-reference to the controller.
- `MeetingCaptureBridge` gets mic PCM through Core's one bounded serial handoff, never on the capture callback. `MeetingMicPCMRelay` is only a handler switch; no second queue.
- Restyling (`MeetingTranscriptStyler`) and other whole-transcript rewrites run off the main actor. Restyle fails closed when it can't parse a body, rather than replacing it with an empty placeholder.
- Restyling keeps unknown frontmatter, a `## Summary` section and old trailing sections. A second restyle of a version 2 file changes nothing. Body speaker labels are read and rewritten only through Core's `TranscriptFrontmatterDialogue`, since the channel lives in the frontmatter.
- `MeetingSTTAdapter.cleanup()` only clears the prepared meeting model. `TranscriptedAppState` owns the STT engine lifecycle.
- `SpeakerEmbedderFactory` never loads a model; it's called on the main actor at launch. Core loads the voiceprint model in the background.

## Recording, cancel and failure

- Discard deletes captured audio, so it must be explicit, visible and confirmed. Never wire Escape to it.
- Cancelling transcription never deletes a recorded meeting's audio: queued, preparing and running jobs become "Transcription cancelled" retry rows. Only an import's scratch copy is removed; the user's original is untouched.
- A live stop with mic audio but no system file still saves the mic-only transcript (`system_audio_missing`), not a failed-queue item.
- Retry stays offered until it's proven hopeless. Never hide it on an unproven verdict: `FailedMeetingUsableAudio.unknown` stays optimistic, since hiding it strands recoverable audio.
- Accidental-start and low-speech skips apply only to live recordings with clean capture health. Imports, retries and unknown lengths never take those paths. Low-speech measures speech from the audio, never from STT output, and any read error keeps the meeting.
- Successful recordings are copied into the capture library before scratch cleanup. Failed live ones copy their audio there too, and scratch stays for retry.
- Import recovery: only a journal record with no commit proof replays transcription. A committed record with uncertain cleanup moves its audio to the failed queue; never transcribe it twice or drop it.
- Boost Mic must not present or apply anything once stop, cancel or termination teardown has begun.
- Mic-only recordings write a silent system track at the mic's sample rate and length at stop, so review, re-transcribe and retry still see two tracks. Home playback takes its rate from that track.

## Live system-audio warnings

- Only an interruption or failure warning marks saved capture health degraded. A silence warning must not: it once stamped about 77% of meetings `degraded`. Silence can be legitimate (an in-person meeting).
- The inactivity warning wins prompt precedence because it can auto-stop.

## Storage and audio deletion

- Captures follow the current capture library; state, logs and scratch stay under Application Support. Destructive passes resolve the library fail-closed: never fall back to the default library when a custom one is offline.
- Retained-audio cleanup touches only Transcripted meeting audio (`capture_type: meeting` with a valid id). Markdown, unrelated files and symlinked folders stay. Starred meetings keep their audio.
- Before deleting a WAV for its M4A, check duration, channel count and a decodable tail. Non-empty isn't proof; a failed check keeps the WAV.
- Retention never deletes while "Transcribe again" is copying tracks or the voiceprint migration is moving people.
- Retention ages a meeting by its frontmatter date, not file edit time. Automatic sweeps reread the current retention setting, and each destructive decision rereads the meeting's identity and star under the transcript serializer.
- "Don't keep" deletes early only once the transcript is final and no speaker-review question still points at a saved voice; never while a review is shown or queued or any transcription runs.
- Failed-meeting audio is compressed only after the failed queue points at the converted files.
- "Transcribe again" works from its own snapshot of the inputs. If the output transcript moved or was deleted meanwhile, fail closed; don't recreate it.
- The voiceprint migration only reads `speakers.sqlite`; it writes a new per-model database.
- Anything that moves or renames saved artifacts must signal `CaptureLibraryChangeBroadcaster`, or Home keeps stale URLs. Artifact renames are journaled (`MeetingArtifactRecoveryStore`) before either file moves.
- Every speaker-database writer awaits `MeetingSessionController.voiceprintMigrationGate`. Transcribing against a database people are still moving into corrupts naming.

## Detection and privacy

- Window titles, call-app names and meeting titles are read in memory and dropped: never logged or sent. Detection telemetry uses bucketed enums only, never raw durations, bundle IDs or device names.
- Call-app speaker names, invitee names and emails, and speaker telemetry (names, ids, match scores) never reach logs or analytics. Speaker telemetry is enums and coarse counts only.
- Generated titles and summaries: never log or report transcript text, titles, summaries or the summary instruction. The titles helper listens only on 127.0.0.1 with a per-launch key, and a custom endpoint must be loopback-only.
- The titles writer never writes over a title the person set, and never touches `title:` or the filename.
- Accessibility and CoreAudio reads for detection and call-app names run off the main actor with short per-element and per-poll timeouts (never a system-wide AX element), and never prompt for Accessibility.
- Ad-hoc detection never prompts while Transcripted itself holds the mic (meeting or dictation).
- Call-app speaker names are evidence only: they never relabel a voice, prefill a name or teach a voiceprint unless the person confirms.
- The missed-call nudge never offers to record; the call is over.
- An unattended prompt countdown is not a dismissal. Only an explicit Not now earns backoff.
- `MeetingPromptDetector`'s default init reads the real Mac (Calendar, running apps, Accessibility titles). Tests must inject isolated sources, never the bare init; it made a suite flaky only on Macs with Calendar access.
- The meeting titles helper starts only with free memory for it plus 2 GB, and never while a meeting records, transcribes or dictation runs. Starting it on a full 16 GB Mac stalls the whole machine.
- Live captions and the dictation preview add nothing to the audio engine and never touch `inputNode`; they read Core's live-PCM queue, so AirPods are unaffected.
- Live captions pause while a dictation runs, and stop waits for an in-flight model load before freeing models. Never compile a second EOU model alongside the dictation model's compile or a take. The dictation preview never runs during a meeting or under `AutomatedLaunchEnvironment`.
