# TranscriptedCLI

Standalone Swift package (`transcripted-cli`) for command-line access to saved Transcripted context, offline transcription, offline diarization, and headless meeting import. It does not build or run the app target. Flags and recipes live in [README.md](README.md).

Two audiences share one binary. Do not describe it as diarization-only or as retrieval-only.

## Build modes

Chosen at manifest time by env vars in `Package.swift`:

| Mode | Env | Commands | macOS |
|------|-----|----------|-------|
| Retrieval (default) | none | context commands, `build-info` | 14 |
| Basic audio | `TRANSCRIPTEDCLI_ENABLE_TRANSCRIPTION=1` or `TRANSCRIPTEDCLI_ENABLE_DIARIZATION=1` (either links the same bundle and enables both) | adds `transcribe`, `diarize`, `batch` | 14 |
| Meeting import | `TRANSCRIPTEDCLI_ENABLE_MEETING_IMPORT=1` | adds `import-audio`; links the shared `TranscriptedCore` pipeline | 26 |

- Audio modes need repo-level artifacts: run `bash build-deps.sh` from the repo root first. Without them the audio commands exit with that instruction.
- Never enable the Core import in the other modes or quietly raise their OS requirement.
- An explicit audio build request fails manifest evaluation if the module files or archive are missing. Never fall back silently to retrieval.
- The audio archive already contains `ArgumentParser` and `ArgumentParserToolInfo`. Audio targets must not also link SwiftPM's source-built parser product; explicit module-file mappings pick the prebuilt interfaces even when a retrieval build left older modules in the same build dir. Keep the remote package declaration and resolution pin for retrieval builds.
- After touching `Package.swift`, verify retrieval -> basic audio -> meeting import -> retrieval in one build directory (native SwiftPM and Swift Build layouts both).
- `BuildModeTests` checks expected/requested mode against compiled capabilities. CI sets `TRANSCRIPTEDCLI_EXPECT_BUILD_MODE` independently.

## Local context commands

`context-recent`, `context-search <query>`, `read-meeting <filename>`, `list-dictations`, `read-dictation <filename>`, `list-writing`, `read-writing <filename>`.

Directory resolution (shared with `Tools/TranscriptedMCP`, implemented in `Tools/TranscriptedCaptureKit`; change it there, never re-inline it in `ContextStore.swift`):

1. App-selected capture library: `~/Library/Application Support/Transcripted/mcp-directories.json` or the saved `transcriptSaveLocation` preference. Follow it before any default.
2. `~/Library/Application Support/Transcripted/captures/{meetings,dictations,writing}`
3. Legacy Draft exports with capture Markdown: `~/Library/Application Support/Draft/{meetings,dictations}/transcripts`
4. Older `~/Documents/Transcripted`

Overrides: `--data-dir`, `--meetings-dir`, `--dictations-dir`, `--writing-dir`, and `TRANSCRIPTED_DATA_DIR`, `TRANSCRIPTED_MEETINGS_DIR`, `TRANSCRIPTED_DICTATIONS_DIR`, `TRANSCRIPTED_WRITING_DIR`. With a meetings or dictations override and no writing override, no writing folder is read.

Output rules:

- `context-recent`, `context-search`, `list-dictations`, `list-writing` print a bare JSON array with `--json` when there are results. Zero results emit `{"results": [], "searched_directories": [...], "hint": "..."}`; text mode prints `No results. Searched: <dirs>` to stderr.
- `context-search --speaker` with `--kind all|dictation|writing` skips dictations and writing by design. Text mode notes it on stderr; `--json` wraps as `{"results": [...], "notes": [...]}`.
- `--count` is clamped to 1-50.
- `read-meeting --json` adds `recording`, `speakers`, `utterances` next to raw `markdown`. `read-dictation --json` adds `date` and `entries`. `read-writing --json` matches it, with `accepted_word_count` per entry and no `delivery`.
- Writing day files never read as meetings, even in a flat folder (`--data-dir` at one folder).
- Diagnostics go to stderr so piped stdout stays parseable. Keep it that way.
- `context-recent` is a mixed feed. For the latest meeting use `--kind meeting`.
- Direct file reads go through `CLIPathSecurity` so filenames cannot escape the resolved data roots.
- `--date-from` / `--date-to` must be a real zero-padded `YYYY-MM-DD` day, with from not after to (`CLIDateFilter`, checked in `validate()`), since days compare as text.
- Misuse (bad flags, bad dates, an invalid filename) is a `ValidationError`: exit 64 with usage. A capture that isn't there is a `CLIRuntimeError`: exit 1, no usage block.

## add-dictionary-words

The user at their own terminal, so it writes directly (the MCP helper's `add_dictionary_words` only stages a request the app asks about). `"Term"` or `"heard -> Term"` arguments go through `CustomDictionaryStore.add` in `Tools/TranscriptedCaptureKit`: the shared `CustomDictionaryTransaction` (lock, fresh read, append, read back) that the app's Settings and approval prompt also use, so neither side saves over the other. `DictionaryCommand.swift` only parses arguments and prints; change rules in the kit. Input errors exit 64 with the kit's message; no words at all is caught first in `validate()` with a CLI-shaped example. Any harness key (`TRANSCRIPTED_*_DIR`, `TRANSCRIPTED_SUPPORT_ROOT`, `TRANSCRIPTED_CONTAINER_DIR`, the app's automated-launch keys) refuses the real domain unless `TRANSCRIPTED_APP_DEFAULTS_DOMAIN` names a test one. Output never shows an existing rule's fix. Never print the words to logs. `DictionaryCommandTests` run several CLI processes at once and both writer orders against a throwaway domain.

## Offline audio commands

- `transcribe <media...>`: plain text (default), `--json`, or `--srt` with the local Parakeet model. Exists so coding agents can use the on-device model on arbitrary files. Audio decodes via `AVAudioFile`; MP4/MOV/M4V fall back to `AVAssetReader` and mix all tracks to mono. WebM/MKV are not decodable; the error suggests `ffmpeg`.
- `transcribe a b c` and `batch` keep going when one file fails: the failure goes to stderr, the finished files are still written or printed (one JSON document for `transcribe --json`: an array whenever there are several inputs, even if only one or none finished), and the run exits 1. One `transcribe` input fails with its own error, as before. `batch` skips hidden files (exFAT `._name.wav` AppleDouble files) and folders, and its summary adds `files_failed`. Both use `CLIBatchFiles`.
- RTTM files end with a newline, so `cat *.rttm` keeps one segment per line.
- `diarize <audio>`: RTTM or JSON. `batch <directory>`: diarize matching files. Default engine is Nemotron (`--diarization-engine app`), same as the app and `import-audio`. pyannote is `--diarization-engine pyannote` only. A thin audio-only build (no Core) cannot run Nemotron: `app` falls back to pyannote and says so on stderr; an explicit `--diarization-engine nemotron` still errors. If Nemotron is in the build but fails to load, explicit `--diarization-engine nemotron` errors instead of silently emitting pyannote; `app` prints a fallback note. JSON and the batch summary record the engine that actually ran. An unknown engine value is an error, never a silent Nemotron. Both paths share `CLIDiarization.windowing` / `FluidAudioCompatibility.tunedOfflineDiarizerConfig()` so they cannot drift to different window counts. `diarize --json` keeps its existing keys (`audioFile`, `segments`, `speakerCount`, `processingSeconds`, `timings`) and only adds fields. `timings` stays an object even when the engine has no measured stages.
- pyannote in `diarize` / `batch` loads from `--models-dir` (the `speaker-diarization` folder or its parent; FluidAudio appends that name, so the parent is what it gets), else the app's bundled `offline-diarizer-models`, else FluidAudio's cache. `CLIDiarizationModels` in `CLIModelPaths.swift` owns these folder rules for `import-audio` too.
- Model lookup order: `--models-dir` (Parakeet, or a flat Nemotron folder the way `diarize`/`batch` use `--models-dir`), `--diarization-models-dir` (pyannote or Nemotron), the containing app's bundled models, standard installed `Transcripted.app` locations, shared FluidAudio cache (`~/Library/Application Support/FluidAudio/Models/`, including `nemotron-3-diarization/` with the provisioned `monolithic/v2/` layout, `split/` for `*-split-*` presets, and `.fluidaudio-nemotron3-weights` marker), then a one-time ~600MB download there. `--no-download` fails instead, checks the resolved engine (the app's saved preference when `--diarization-engine` is `app`) and the resolved `TRANSCRIPTED_NEMOTRON_PRESET` files, never lets a Nemotron load failure download pyannote, never calls `loadFromHuggingFace` for a cache-only Nemotron model (the cache is passed as a local load directory), and never downloads WeSpeaker (offline FBank/Embedding or lab `TRANSCRIPTED_NEMOTRON_EMBEDDER=online`) when Nemotron has no injected voiceprint. `diarize`/`batch --config` is a pyannote `OfflineDiarizerConfig` file and selects pyannote; `--diarization-engine pyannote` is not required. An explicit `--diarization-engine nemotron` with `--config` is an error, not a silent pyannote run.
- Output formatting lives in dependency-free `TranscribeOutput.swift` and `DiarizeOutput.swift` so plain `swift test` covers it. Put new formatting there, not in the gated command.
- `transcribe` decodes whole files to 16kHz mono Float32 in memory, about 230MB per hour of audio.

## import-audio

Full meeting Markdown from local transcription and diarization, read-only recognition of eligible saved speakers, and optional retained audio.

- Writes to `CaptureLibraryResolver`'s first meeting directory, or `--output-dir`.
- Formats with `TranscriptSaver` but publishes through `MeetingImportPublisher`: exclusive, descriptor-relative writes, Markdown last as the commit marker. Do not call `TranscriptSaver.saveTranscript`: it can update app stats and has no cross-process no-clobber guarantee.
- `SpeakerDatabase` is only opened on a private job snapshot, never the live database. `SpeakerDatabaseSnapshot` uses SQLite read-only backup including WAL. `MeetingImportSpeakerMapping` applies the app's conservative naming policy with the active model's thresholds, omits temporary new profile IDs, and gives a stderr reason for every numbered speaker (from Core's `SpeakerNamingPolicy.silentNamingBlockers`).
- Voiceprint model and speaker database come from Core's `SpeakerVoiceprintSelection`, the rule the app's `SpeakerEmbedderFactory` uses too (`MeetingImportVoiceprint.swift`). Never hard-code a database filename or an allowed-model list here; the shared table `Tests/Fixtures/speaker-voiceprint-resolution.json` is asserted by Core, the app, and this package. The note date comes from Core's `ImportedRecordingDate`, shared with the app's "Transcribe a file".
- Deliberately absent: speaker learning/review, AI styling, app stats, failed-job UI.
- Library prints are routed to stderr (`ImportAudioProcess.swift`) so they cannot corrupt the receipt. SIGINT/SIGTERM cancel cooperatively.
- Keep diagnostics on stderr, input audio read-only, and test libraries/databases outside real app data.

## Files

All under `Sources/TranscriptedCLI/`:

| File | Owns |
|------|------|
| `TranscriptedCLI.swift` | `@main` root, subcommand registration |
| `ContextCommands.swift`, `ContextStore.swift`, `ContextModels.swift` | Context commands, loading/filtering, Codable models |
| `CLIPathSecurity.swift` | Path validation for direct reads |
| `TranscribeCommand.swift`, `TranscribeMediaLoader.swift`, `TranscribeOutput.swift` | Transcribe command, AVFoundation decode, formatting |
| `CLIModelPaths.swift` | Containing-app-first model lookup, relocated apps, symlinked helper invocation; `CLIDiarizationModels` pyannote folder rules |
| `CLIBatchFiles.swift` | Multi-file runs for `transcribe` / `batch`: batch input listing, keep going past a failed file, nonzero exit |
| `DiarizeCommand.swift`, `BatchCommand.swift`, `ConfigLoader.swift`, `RTTMWriter.swift`, `CLIDiarization.swift`, `CLIDiarizationService.swift`, `DiarizeOutput.swift` | Diarization commands, shared engine/windowing, JSON-to-`OfflineDiarizerConfig`, RTTM output, `diarize --json` shape. Default engine is the app's (Nemotron); pyannote is `--diarization-engine pyannote`. |
| `BuildInfoCommand.swift` | Read-only compiled-capability JSON for packaging validation |
| `ImportAudioCommand.swift`, `ImportAudioProcess.swift` | `import-audio` options, validation, stdout routing, signals |
| `MeetingImportWorkflow.swift` | Input validation, private scratch job, WAV decode, model resolution, Core run |
| `MeetingImportDiarization.swift` | `import-audio` engine choice (Core's `DiarizationBackend` rule, same as the app) and the per-engine model bundle provider |
| `MeetingImportPublisher.swift` | No-clobber publish, returns `MeetingImportReceipt` |
| `MeetingImportVoiceprint.swift` | Voiceprint model + speaker DB choice (via Core's `SpeakerVoiceprintSelection`), model loading and fallback |
| `MeetingImportSpeakerMapping.swift`, `SpeakerDatabaseSnapshot.swift` | Silent-recognition policy, numbered-speaker reasons, `--name-likely-speakers`, read-only DB snapshot |

## Test

```bash
cd Tools/TranscriptedCLI
swift build && swift test
TRANSCRIPTEDCLI_ENABLE_MEETING_IMPORT=1 swift test    # full mode
./.build/debug/transcripted-cli context-recent --kind meeting --count 3
```

- Plain `swift test` covers the context resolver, `ContextStore`, writing context, transcribe output, build mode, model paths, and the import command/publisher/snapshot seams (`Tests/TranscriptedCLITests/`).
- `MeetingImportWorkflowTests`, `MeetingImportSpeakerMappingTests`, and `ImportAudioExecutableE2ETests` compile only with `TRANSCRIPTEDCLI_ENABLE_MEETING_IMPORT=1`; `ConfigLoaderTests` is partly behind the diarization flag.
- Opt-in real-executable/model tests and synthetic audio generation are in README.md.
- Verify changes here independently of the app build.

## Packaging

App builds ship a release, meeting-import-mode binary at `Transcripted.app/Contents/Helpers/transcripted-cli`, signed by the nested-helper signing loop. No PATH shim is installed; use the absolute path.

- Packaging runs `build-info` to reject stale or incomplete capabilities before signing. It never loads models, reads recordings, or touches the network.
- `transcribe` and `import-audio` search their containing app's Resources before installed apps or caches, so a relocated bundle works.
- Verify with `bash Tests/BuildDependencies/CLIPackagingTests.sh`, the resolver tests, and a real offline import from the relocated packaged executable.
