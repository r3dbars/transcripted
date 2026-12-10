# TranscriptedCLI

The `transcripted-cli` package that ships inside the app: reads saved context, transcribes and diarizes files offline, and imports meetings headlessly. It doesn't build or run the app target. Commands are in [README.md](README.md).

## Build modes

`Package.swift` picks the mode from env vars at manifest time: retrieval (default, macOS 14), basic audio (`TRANSCRIPTEDCLI_ENABLE_TRANSCRIPTION=1` or `TRANSCRIPTEDCLI_ENABLE_DIARIZATION=1`, macOS 14), and meeting import (`TRANSCRIPTEDCLI_ENABLE_MEETING_IMPORT=1`, macOS 26, links `TranscriptedCore`). The app ships the meeting-import build.

- Audio modes need the prebuilt artifacts: run `bash build-deps.sh` from the repo root first.
- Never enable the Core import in the other modes or quietly raise their OS requirement.
- An explicit audio build request must fail manifest evaluation when the module files or archive are missing. Never fall back silently to retrieval.
- The audio archive already contains `ArgumentParser` and `ArgumentParserToolInfo`. Audio targets must not also link SwiftPM's source-built parser; keep the remote package and its pin for retrieval builds.
- After touching `Package.swift`, build retrieval, basic audio, meeting import, then retrieval again in one build directory.

## Rules

- **Speaker database only on a private snapshot.** `import-audio` opens `SpeakerDatabase` only on a read-only job snapshot (`SpeakerDatabaseSnapshot.swift`), never the live database, so it can't corrupt or race the app's speakers.
- **Never hard-code a speaker database filename or allowed-model list.** Take both from Core's `SpeakerVoiceprintSelection`, the same rule the app uses.
- **Publish imports through `MeetingImportPublisher`**, never `TranscriptSaver.saveTranscript`: that one can update app stats and has no cross-process no-clobber guarantee. Markdown is written last as the commit marker. Input audio stays read-only.
- **Directory resolution lives in `Tools/TranscriptedCaptureKit`.** Change it there, never re-inline it in `ContextStore.swift`. Direct file reads go through `CLIPathSecurity`.
- **`add-dictionary-words` writes through the kit's shared transaction** (`CustomDictionaryStore.add`), the same lock the app uses, so neither side saves over the other. Any harness key refuses the real domain. Never print an existing rule's fix, and never log the words.
- **Keep stdout parseable.** Diagnostics and library prints go to stderr.
- **Never silently swap diarization engines.** An explicit `--diarization-engine nemotron` that can't load is an error, not a pyannote run, and `--no-download` never downloads anything.
- **`build-info` stays inert.** Packaging runs it before signing, so it never loads models, reads recordings or touches the network.
- **Date filters are real zero-padded `YYYY-MM-DD` days**, from not after to, because days compare as text.
- **Tests never touch real app data.** Test libraries, speaker databases and dictionary domains live in temp folders.
