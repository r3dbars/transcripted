# TranscriptedCore

The meeting transcription library: capture (mic + system audio), the pipeline and queue, diarization, speakers, and transcript save. The app links it prebuilt; it also builds as a standalone package (`swift test`). After any change here run `bash build-deps.sh --force` before `bash build.sh`, or the app links the old archive.

## Editing rules

- Nothing here may depend on the app. No app UI types, no permission UX, no `Bundle.main`, app globals or home-directory guesses; take paths and providers through injected seams (`CoreStoragePaths`, `AppServices`).
- CoreAudio real-time callbacks: no I/O, locks, allocations or ObjC calls. Deep-copy buffers before any async hop.
- `Audio/Audio+CaptureLifecycle.swift` (stop ordering) and `Audio/Audio+MeetingInputGraph.swift` (the AirPods-sensitive engine and `inputNode` touch) are the riskiest code here. Read the whole file first and add no new responsibility to them.
- A fresh `AVAudioEngine`'s `inputNode` binds the macOS default input, and AirPods there flip into call mode. Device recovery restarts the existing engine in place when it can (`MicInPlaceRestartPolicy`); don't swap that for a fresh engine. Every `installTap` goes through `AudioTapInstallGuard`, so a format mismatch fails the attempt instead of crashing.
- Stop ordering: the mic tap keeps delivering until its background teardown, so `stop()` holds mic admission in `finishing` from before the generation advances until the mic closes. Stop drains both admitted write tails before the host consumer is cleared. Reordering this loses the end of the recording.
- Overlay mute beats borrowed dictation. Mute zeros the mic buffer before host delivery, live preview and file writes, and belongs to the recording generation across replacement taps and stop-tail writes. The system track keeps recording.
- Borrowed-dictation gate: while `isMicGatedForBorrowedDictation` is set, real samples go only to the dictation consumer; the mic WAV and preview get a zeroed copy of the same length, so dictated words stay out of the meeting and the tracks stay aligned. System audio is never gated.
- Live preview audio is lossy on its own bounded queue. Overflow drops preview buffers only, never the saved recording. A slow disk must not delay dictation, so fan-out and file writes keep separate queues.
- Read the current meeting's tap through `recordingSystemAudioCapture`, never `systemAudioCapture`. The latter can be the previous meeting's tap, and mic-only-by-choice meetings have none.
- `MeetingRecordingJournalStore` writes are scoped to the session token from `begin(...)`. Late stop-path writes must not touch a newer recording's journal. Wake recovery must likewise reject a stopped or replaced session.
- Heavy pipeline work leaves the main actor (`TranscriptionPipelineRunner`'s `nonisolated` helpers) and runs at utility priority, so a transcription after Stop never stalls the UI or the person's other apps.
- Mic selection never changes the macOS input or output setting, never pins a Bluetooth headset or a closed MacBook's lid mic (it records silence without failing), and swaps a silent mic only when it's the lid mic with the lid closed, so a deliberately muted mic keeps recording.
- A lost or failing mic never ends a meeting while system audio is still capturing: mic write failures, watchdog give-up (`MicWatchdogGiveUpPolicy`) and a mic that is silent through the whole start (`MeetingStartMicFallbackPolicy`) keep recording and retry. Register recovery segments before their first frame so Stop keeps them.
- Silence on a quiet Mac is not a failure. Don't restart the system tap on amplitude silence; rebuilds are bounded and only while another process plays audio, because extra rebuilds cut real call audio.
- A closed MacBook keeps waking itself (dark wakes) with its audio hardware off and no wake notice, so awake time alone never proves a wake. Anything that ends a sleep hold goes through `SystemSleepHoldPolicy`.

## Audio you might delete

- Keep failed audio before deleting scratch. Core durably prepares cleanup (and `preserveForRecovery` on retry handoff) before deleting any scratch input, and reports done only after deletion. No async-copy promise stands in for durable bytes. There is deliberately no sweep of unreferenced snapshot folders: it could erase recovery audio.
- `FailedRecordingSignalProbe` is three-valued. Only `.absent` (whole file examined) means silent; unreadable or over-budget is `.inconclusive`, and hosts must still offer retry. A wrong silence verdict hides recoverable audio.
- Transcript rewrites read identity and protection metadata under the transcript-file serializer. Missing, mismatched, malformed or symlinked originals abort before any bytes change, and `starred: true` and `title_set_by_user: true` survive the same atomic write.
- Saved-transcript lookups resolve by stable ID in the host's current authorized folder. Never scan the home directory or infer identity from a filename; ambiguous or read-only matches fail closed, and a publication mismatch keeps the retry audio. Never log a replacement expectation or its digest.
- `SpeechLikeTrackScanner` keeps the track (returns nil) on any read error, short read or frame mismatch, and streams from disk; never use `AudioResampler` there, it can truncate silently. A wrong skip drops a real meeting.
- `Transcription.transcribeAudioFile` may mutate the injected `SpeakerStore`. Tools and harnesses must pass an isolated snapshot store, not the real speaker DB.
- Speaker review clips: deleting a meeting leaves the person's clip. Merge copies the source clip first, keeps the source profile if that copy fails, and deletes the source clip only after the merge commits.
- Every speaker-database writer waits on `SpeakerVoiceprintMigrationGate` first. Read a migration's source DB through `SpeakerVoiceprintSourceSnapshot`, never by opening it with `SpeakerDatabase`.

## Diarization and voiceprints

- Anything that loads diarizer models outside `DiarizationService` must call `FluidAudioCompatibility.keepUnpinnedDiarizerCaches()` first, or FluidAudio deletes every older model cache.
- Never zero-pad a turn before embedding it. Use a real 10 s window of meeting audio with the mask over the turn; padding skews the fbank normalization and breaks matches against saved people.
- A voiceprint embedder whose model failed to load or doesn't match returns nil, so a model-keyed speaker DB never receives another model's vectors.
- Run each voiceprint predict in its own `autoreleasepool`, or Core ML arrays pile up across a meeting.

## Privacy and format

- Diagnostics, telemetry and tap failures carry codes, buckets and counts only: never device names, UIDs, transcript text, titles, paths or audio.
- The `speaker_match_outcomes` table holds no names, embeddings, transcript text or audio references, and speaker-merge diagnostics log only metrics, never identities or names.
- `Tools/TranscriptedCaptureKit` parses the same Markdown without linking Core. If `TranscriptFormatter` or `TranscriptFrontmatter` changes the written format, update the kit's parser in the same change. Keep frontmatter keys flat; the shared parser skips indented lines.
