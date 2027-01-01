# Storage Paths

## Current App Layout On `main`

The current Transcripted app defaults to a Transcripted-named Application
Support root:

- app support root: `~/Library/Application Support/Transcripted/`
- default capture library: `~/Library/Application Support/Transcripted/captures/`

Users can point the capture library at a different folder in Settings via the
`transcriptSaveLocation` preference. When the current library still has saved
meetings, dictations, or writing, Settings offers to move or copy those captures
to the new folder before switching. Both skip destination name collisions instead of
overwriting. Copy never deletes originals. Move copies first, switches the
library, then sends each copied original to the Trash only if its copy exists
and the original hasn't changed since it was copied; anything else stays in
the old folder. App-owned state, cache, logs, and temp
files always stay under `~/Library/Application Support/Transcripted/`.

## Dictation

Dictation artifacts live under:

- root: `<capture-library>/dictations/`
- current runtime output: daily markdown files like `Dictations_2026-04-11.md`

`DictationStoragePaths.transcriptsFolder` points directly at the dictations
folder. There is no extra `transcripts/` subdirectory in the current app
layout.

Kept dictation audio lives in `<capture-library>/dictations/audio/`, one file
per take named from its session UUID: `<uuid>.m4a`, or `<uuid>.wav` until
background compression finishes (or if it failed). Files are 0600 in a 0700
folder. The day file's `Audio:` line stores the path relative to the dictations
folder (`audio/<uuid>.m4a`), so it survives a library move; Move and Copy carry
`dictations/audio/*.m4a|*.wav` like the day files (audio named by a day file
that stays behind on a name collision stays behind with it). Deleting a
dictation in Home deletes its kept audio once the undo window closes.
`DictationAudioArchive` (`Sources/Dictation/DictationAudioArchive.swift`) owns
keep, resolve, compress, and prune. How long audio stays is Settings → Storage →
Keep dictation audio (`dictation-audio-keep` in `AudioStoragePreferences`:
Don't keep, 7 days, 30 days (default), Forever); pruning runs at launch and
when the setting changes, and only touches regular files with those names,
never symlinks.

Until the transcript saves, a take's audio stays in the private recovery folder
`~/Library/Application Support/Transcripted/state/dictation-audio-recovery/`
(app state, not the library). After a successful save it moves into
`dictations/audio/` when audio is kept, or is deleted when it isn't. A failed
save leaves it in recovery.

## Writing

Saved writing lives under:

- root: `<capture-library>/writing/`
- runtime output: one Markdown file per local day, like `Writing_2026-09-25.md`.
  The format is in `docs/capture-format.md` ("Writing day files").

The main app writes these day files, never the keyboard. The folder is created
0700 and each file 0600. `FileManager.writingSupportDir` resolves the folder
(`FileManager.writingDirectory(in:)` for a library other than the current one),
and `mcp-directories.json` lists it as `writingDirectory`. That key is optional:
manifests written before Writing lack it and get rewritten once with it, and
tools that predate it ignore it. Choosing a new capture library prepares
`writing/` next to `meetings/` and `dictations/`, and Move and Copy carry
`writing/*.md` with the same collision and changed-since-copy rules as
dictation day files.

App-owned Writing state stays under Application Support when the capture
library moves:

- state root: `~/Library/Application Support/Transcripted/writing/`, holding
  the keyboard socket `ghost.sock`, `runtime.lock`, and `Pending Entries/`.
  Legacy `Personal History/`, `Outcome Ledger/`, `Word Diary/`, and
  `~/Library/Application Support/Transcripted/next-sentence/` folders left
  behind by older builds (along with the legacy Personal History Keychain key)
  are cleaned up automatically on launch and by Delete all saved writing
- leftover models: any old `~/Library/Application Support/Transcripted/models/writing/`
  files left behind by older builds are reclaimable from Settings › Storage ›
  Free up space (refusing symlinks)
- diagnostics log: `~/Library/Application Support/Transcripted/logs/writing-diagnostics.log`,
  rolled to `writing-diagnostics.log.1` at 4 MB (one old generation kept)

The on-device meeting titles model (Settings › Meetings › Titles and
summaries, on by default on Macs with 16 GB of memory or more, where it
downloads by itself after the first meeting) lives at:
`~/Library/Application Support/Transcripted/models/meeting-titles/gemma-4-e2b-it-q4km/model.gguf`
(3.1 GB, owner-only, excluded from backup; `model.gguf.partial` while
downloading, and `model.gguf.lock`, which two copies of the app running at
once take turns on; a later pin's partial is named
`model.gguf.<first 12 hex of its sha256>.partial`). It stays when the capture
library moves. Storage › Free up space
removes the `meeting-titles` folder while the feature is off.

The Smart search model (Settings › Agent › What your AI can read › Smart search;
`AgentSearchFeature.bundledServerCanLoadSearchModel` turns the whole feature
off in code) lives at:
`~/Library/Application Support/Transcripted/models/agent-search/embeddinggemma-2-Q8_0.gguf`
(310 MB, owner-only, excluded from backup;
`embeddinggemma-2-Q8_0.gguf.2188ac1deca4.partial` while downloading, named
for the pin's sha256 so an older pin's bytes are never resumed, plus
`embeddinggemma-2-Q8_0.gguf.lock`, which two copies of the app running at once
take turns on). Off until an AI tool is connected (0 MB before connecting);
connecting an agent turns Smart search on automatically over Wi-Fi unless the
user explicitly turned it off (`agentSearchModelEnabled` set to `false` via
"Turn off & free 310 MB" in the Smart search info popover). Interrupted
downloads resume quietly off personal hotspot and Low Data Mode networks at
launch or when Settings opens.
The file present at its pinned size is the whole signal; there is no manifest,
and the helper checks the sha256 itself before it starts the model. When that
check fails, the helper leaves the model in place and writes
`mcp/embedding-server/model-failure.json`; while that file exists, the app
hashes the model again at launch and when Settings opens, and deletes and
downloads it again if it really is damaged. Storage › Free up space removes the
`agent-search` folder whenever Smart search is off (or in a build without the
feature). The `agentSearchModelEnabled` preference records the user's explicit
opt-in or opt-out state (`defaults write com.justinbetker.draft agentSearchModelEnabled -bool false`
also turns it off from Terminal). The shared MCP embedding helper unloads
automatically after 3 minutes of search inactivity on Macs under 32 GB (10
minutes on 32 GB+, or 60 seconds after background indexing alone); power users
can override the idle timeout (1–600 s) with `TRANSCRIPTED_EMBEDDING_IDLE_SECONDS`
in their MCP client environment. Per-source MCP visibility (Recorded Meetings, Dictations,
Writing) is stored in
`~/Library/Application Support/Transcripted/mcp-search-config.json` (0600,
read live by `transcripted-mcp`). Both stay when the capture library moves.

Closed, secret-scrubbed writing waiting for its day-file save is owned by
`~/Library/Application Support/Transcripted/writing/Pending Entries/pending-writing.json`.
This private 0600 journal in a 0700 folder stays local when the capture library
moves or goes offline. Publication is replayed by Entry ID so a restart cannot
append the same entry twice. Up to 256 closed entries / 8 MiB may wait; a full or
unavailable recovery store refuses new closed-entry admission rather than dropping
old entries. Save errors stay visible until every pending entry is resolved.
Consent changes, scope narrowing, opt-out and Delete all discard pending writing
intentionally. Raw open entries and scrubber context are never journaled; a
crash/force quit can still lose unfinished writing. When the final open entry
can't be closed into durable ownership, graceful Quit asks first (Keep Open /
Quit Anyway); logout, restart and shutdown go ahead and lose that entry.

## Meetings

**Agents → What agents can see → Live Meeting** uses the existing
`shareLiveMeetingTranscriptWithAgents` consent UUID, absent by default.
With live sharing enabled, provisional words stay under
`~/Library/Application Support/Transcripted/LiveMeetings.noindex/` (0700,
files 0600). Each session has its own append-only text file and a small
snapshot for drafts and progress. These files stay outside the capture
library and search index. The session stays readable while the final
transcript is being made. Once saved, only a reference to that meeting
remains for follow-ups. The running app keeps up to 16 of these references
until sharing is revoked or the app quits. Discard, failure or revocation removes the live
text. A crash releases the session lock so reads stop immediately. The
next launch removes abandoned files.

Meeting captures live under:

- root: `<capture-library>/meetings/`

The meetings capture folder contains user-facing artifacts:

- markdown transcripts: `<capture-library>/meetings/*.md`
- retained recording audio: `<capture-library>/meetings/audio/*_audio/`

Before scratch cleanup, Transcripted copies the separate WAV tracks to
`~/Library/Application Support/Transcripted/tmp/pending-meeting-audio/<transcript_id>/`.
Home can play these copies immediately. The empty `<stem>_audio/` folder
follows the Markdown through renames and library moves. The ID links it to
the private tracks even when its name changes. If a sync app or library move
drops that empty folder, Home still plays the tracks, and maintenance puts the
folder back before it converts. When two transcripts share an ID (a sync app's
conflicted copy), the original owns the audio, and a star on either keeps it.
Retention and “Don't keep”
cover those tracks too.

Compression runs beside the private WAVs. The playback mix is built in
`TranscriptedPlaybackMix/` in the system temp folder. Only finished M4As go
to the library. On another volume, a hidden M4A copy is checked before its
final rename. Transcripted checks duration, channels and the decodable tail
before retiring a WAV. A failed or interrupted export leaves the private WAV
for the next launch. Pending tracks have no scratch expiry. Copying a library
finishes them first, so both copies have the audio.

The Storage settings page controls whether retained audio is deleted
after 7 days, 30 days, or never, or not kept at all. "Don't keep" deletes a
meeting's audio as soon as its transcript is saved and final and its speakers
are named (no voice still waiting on the Speakers page, or the call skipped
there), and after 7 days if they never are. Starred meetings keep theirs under
every setting. Markdown transcripts are not removed by audio
retention cleanup. Retention checks each `meetings/audio/*_audio/` folder
and its pending tracks. It never touches the speaker
databases under `state/` or the saved clips in `tmp/recordings/speaker_clips/`,
so existing saved voiceprints and clips remain available. This preserves the
stored voices; it does not guarantee recognition accuracy. Retention does take
away the old meeting's own audio, so naming a voice in a meeting whose audio
was deleted saves the name but can't teach its voiceprint.

When the meeting session starts, Transcripted checks the age of failed
recordings from when they entered the retry queue. Forever skips this cleanup.
Newly confirmed 7-day and 30-day choices remove expired recordings and retry
rows, even when no transcript exists. Don't keep uses 7 days for failures.
If you picked 7 days or Don't keep before the warning covered failed recordings,
those failures still get 30 days. To shorten that window, choose **Use 7 days…**
in Settings › Storage and confirm. Retrying a failure does not reset its age.

On launch, Transcripted also performs best-effort compression for existing
retained audio folders that already have matching Markdown transcripts,
including older in-library WAVs. Failed meetings keep retry tracks under
`~/Library/Application Support/Transcripted/tmp/recordings/failed/Failed_*_audio/`.
They're compressed there, and the queue switches to the M4As before the WAVs are
removed. Audio reaches the library when a retry saves the meeting. Orphaned audio without a saved
transcript or failed-queue entry is left alone instead of guessing ownership.

App-owned meeting state is stored separately under:

- speaker DB: `~/Library/Application Support/Transcripted/state/speakers.sqlite` (WeSpeaker voiceprints);
  the default ReDimNet2 voiceprint model keeps its own `state/speakers_redimnet2-b4.sqlite`, since
  voiceprints from different models can't be compared
- stats DB: `~/Library/Application Support/Transcripted/state/stats.sqlite`
- failed queue: `~/Library/Application Support/Transcripted/state/failed_transcriptions.json`
- queued import journals: `~/Library/Application Support/Transcripted/state/imported_transcription_queue/`
- runtime diagnostics marker: `~/Library/Application Support/Transcripted/state/runtime-diagnostics.json`
- stopped dictation audio: `~/Library/Application Support/Transcripted/state/dictation-audio-recovery/` (a private WAV plus `.json` written when a dictation stops, deleted once its text is saved; a short failed take's WAV is usually dropped with the error, while a take of 30 s or more keeps it behind a Transcribe It button. At the next launch a leftover under 30 s is deleted; one of 30 s or more, or one whose length can't be read, stays here quietly with nothing asking about it)
- dictionary-fix backups: `~/Library/Application Support/Transcripted/state/dictionary-fix-backups/` (one folder per "Fix them" from the Corrections list: the original text of each meeting it changed plus a `receipt.json`; kept 3 days so Undo survives a relaunch, pruned at launch, and dropped when the meeting is deleted from Home). Backups follow the meeting's file name, so renaming a fixed meeting drops its Undo at the next launch; the prune is skipped while the meetings folder is missing (for example on an unmounted drive)

Claude Desktop integration installs the bundled read-only MCP helper under:

- MCP helper: `~/Library/Application Support/Transcripted/mcp/transcripted-mcp`
- embedding program: `~/Library/Application Support/Transcripted/mcp/llama-server`, copied
  from `Contents/Helpers/llama-server` by every path that installs or refreshes the helper,
  on the same rule (missing or different bytes, or a copy the helper won't run: a link,
  another owner, group- or world-writable), and by the agent-use check when only the
  `wanted` marker is there, only while agent search is switched on in the build
- embedding server state: `~/Library/Application Support/Transcripted/mcp/embedding-server/`
  (owned by the helper: its lock, `state.json`, last-used time, and the `wanted` marker and
  `model-failure.json` whose presence the app checks; the app never writes or deletes them)
- MCP directory manifest: `~/Library/Application Support/Transcripted/mcp-directories.json`

On launch, the app also removes any leftover `~/Library/Application Support/Transcripted/companion/`
directory left by earlier experimental builds (verified strictly under the app-support root, never following symlinks).

Hand-installed experimental models (never downloaded by the app) live under:

- Parakeet Ultra: `~/Library/Application Support/Transcripted/models/parakeet-ultra/parakeet-tdt-0.6b-v3/`, only used when its `transcripted-model.json` marker is present

The ReDimNet2 voiceprint model ships inside the app
(`Transcripted.app/Contents/Resources/redimnet2-voiceprint/Model.mlmodelc`). The build copies it
from the shared FluidAudio model cache, where the app also looks when the bundle has none:
`~/Library/Application Support/FluidAudio/Models/redimnet2-b4-slim/Model.mlmodelc`, put there by
`scripts/models/redimnet2/install.sh`. The app never downloads it.

Temporary audio scratch paths live under:

- raw recordings: `~/Library/Application Support/Transcripted/tmp/recordings/`
- speaker clips: `~/Library/Application Support/Transcripted/tmp/recordings/speaker_clips/`

Scratch cleanup waits for a durable copy of each retained track. Imports
in other formats keep their original extension in the library. Explicitly
discarded recordings still delete their scratch audio.

These paths are defined on the app side in `Sources/Meeting/MeetingStoragePaths.swift`
and then injected into `TranscriptedCore` through `CoreStoragePaths`.

## Logs And Events

App-side observability output currently lives under:

- debug log: `~/Library/Application Support/Transcripted/logs/debug.log`
- events: `~/Library/Application Support/Transcripted/logs/events.jsonl`
- Writing diagnostics: `~/Library/Application Support/Transcripted/logs/writing-diagnostics.log`

The embedded `TranscriptedCore` logger also writes JSONL under the same logs
directory:

- core pipeline log: `~/Library/Application Support/Transcripted/logs/app.jsonl`

## `TranscriptedCore` Defaults

`CoreStoragePaths.default` now uses the same Transcripted-named Application
Support layout:

- meeting captures: `~/Library/Application Support/Transcripted/captures/meetings/`
- databases + failed queue: `~/Library/Application Support/Transcripted/state/`
- raw audio scratch: `~/Library/Application Support/Transcripted/tmp/recordings/`
- logs: `~/Library/Application Support/Transcripted/logs/`

The app still injects its own `CoreStoragePaths` so the meeting capture folder
can follow the user-selected capture library.

## Standalone Tool Fallbacks

The standalone tools do not all resolve paths the same way:

- `TranscriptedCLI` first follows the app-selected capture library from `mcp-directories.json` or the app's `transcriptSaveLocation` preference, then falls back to the current Transcripted capture folders, then legacy Draft `.../transcripts/`, then `~/Documents/Transcripted/`; explicit `--data-dir`, `--meetings-dir`, `--dictations-dir`, or matching env vars still override this
- `TranscriptedMCP` first follows the app-selected capture library from `mcp-directories.json` or the app's `transcriptSaveLocation` preference, then falls back to the current-plus-legacy read order. It keeps its SQLite index under `~/Library/Application Support/Transcripted/cache/` by default; if `TRANSCRIPTED_DATA_DIR` is set, it instead keeps the index in that shared root unless `TRANSCRIPTED_INDEX_DIR` is also set
- `TranscriptedQA` follows the app-selected capture library from `mcp-directories.json` or the `transcriptSaveLocation` preference, scans the current and existing legacy fallback capture directories, keeps state/log validation under the app-owned `~/Library/Application Support/Transcripted/` root, and accepts explicit `--path`, `--dictations-path`, `--state-dir`, and `--log-path` overrides for nonstandard setups
