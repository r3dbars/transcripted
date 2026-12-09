# TranscriptedCaptureKit

Shared, dependency-free library behind `Tools/TranscriptedCLI`, `Tools/TranscriptedMCP` and `Tools/TranscriptedQA` (each depends on it via `.package(path: "../TranscriptedCaptureKit")`). It is the single source of truth for:

- capture-library directory resolution (env overrides, app manifest, `transcriptSaveLocation`, legacy Draft / `~/Documents/Transcripted` fallback) for meetings, dictations, writing
- capture-Markdown detection, frontmatter title extraction, and parsing (meeting transcripts, dictation day files, writing day files)
- structured meeting-summary parsing (Decisions / Action Items / Open Questions)
- the local agent activity log's line format and bounds (`AgentActivityLog`)
- the custom dictionary's shared rules, the CLI's direct write and the MCP helper's approval requests (`CustomDictionary*`; see Rules)

That logic used to be duplicated in both tools and drifted. Do not re-inline it.

## Files

All under `Sources/TranscriptedCaptureKit/`:

- `CaptureLibraryPathSafety.swift` - is a directory safe as a capture-library root (absolute, no `..`, not `/`, no forbidden system prefix). Byte-identical copy of `Sources/Support/CaptureLibraryPathSafety.swift` and `Sources/TranscriptedCore/Services/CaptureLibraryPathSafety.swift`. Edit all three together.
- `CaptureLibraryResolver.swift` - `resolve(...)` returns `ResolvedCaptureDirectories` (meeting/dictation/writing dirs, optional shared data root, winning rule, legacy-fallback flag). Writing follows `TRANSCRIPTED_WRITING_DIR`, the manifest's optional `writingDirectory`, then `<library>/writing`. A meetings or dictations override without a writing override reads no writing folder. Also owns `legacyCaptureDirectories`, which `TranscriptedQA` reuses.
- `CaptureMarkdown.swift` - `captureKind(of:)` (`Writing_` / `capture_type: writing_day` first, then `Dictations_`, then any frontmatter file as a meeting candidate), `title:` extraction, and `displayTitle(from:)`, the app's title precedence (`title_set_by_user` / a renamed `title:`, else the on-device `ai_title`, else `title:`), which the MCP uses through its `extractTitle` wrapper (read and list meetings, and the frontmatter hydration that replaces index-backed titles in search and recent context). Titles stored in the SQLite index itself (`meeting_summary_documents.title`) are summary titles, not this rule.
- `CaptureLegacyEntryIdentity.swift` - deterministic SHA-256 fallback for legacy sections without an Entry ID. Uses the system CryptoKit module; no package dependency. A filename and section content identify a row, with an occurrence suffix for identical duplicates.
- `CaptureDayFileModels.swift` - `ParsedDictationDayCapture` / `ParsedWritingDayCapture`. A dictation entry's optional `audioRelativePath` is its `Audio:` line, relative to the dictations folder. The file may have aged out (dictation audio retention defaults to 30 days and can be Off, 7 days, 30 days, or Forever), so never assume it exists.
- `CaptureMarkdownParser.swift` - frontmatter, meeting, dictation-day, writing-day parsing. Dictation and writing share one day-file section parser; each flavor recognizes only its own keys (only dictation reads `Audio:`).
- `CaptureMarkdownParser+Dialogue.swift` - `format_version: 2` meeting rows (`[MM:SS] **Speaker:** text`, channel from the frontmatter `speakers:` rows: their one channel, else `You` is the mic and anyone else the call; `**Mic/Name:**` spells it out) and `recorded_at`.
- `CaptureMeetingMetadataSidecar.swift` - reads `<meetings>/.meta/<capture_id>.json`, the pipeline keys a version 2 restyle moved out of the Markdown; `parseMeeting(from:metadataSidecar:)` fills engines from it (frontmatter wins).
- `CapturePathSecurity.swift` - guards caller-supplied filenames against traversal, symlink escape, and out-of-root paths. Canonical logic behind the CLI's `CLIPathSecurity` and MCP's `PathSecurity` wrappers.
- `CustomDictionaryFormat.swift`, `CustomDictionaryTransaction.swift`, `CustomDictionaryRequests.swift` - byte-identical copies of the app's files in `Sources/Support/`; edit both sides together (`scripts/dev/check-synced-copies.py`). Format: the line format and parse rules (`"Term"` or `"heard -> Term"`, first rule per heard phrase wins, 200 rules, 12,000 characters), transcription's matcher pattern and `isEquivalentHeard` (case folding included), `CustomDictionaryValidation` (1-20 words, 60 characters, one line, no `->`/`=>`/`=`, no list marker, not only common words, no conflicting duplicates) and `CustomDictionaryMergePlan` (append-only; `added`/`already_present`/`conflict`; both limits checked on the result). Transaction: every dictionary write in any process: `custom-dictionary.lock` in Application Support (fails closed; waits at most `lockTimeout`, 10 s by default and 0.15 s for a Settings keystroke, so nothing hangs on a stuck holder), `CFPreferencesAppSynchronize` before reading and after writing, read-back. A merge compiles each phrase's matcher once (`HeardMatcher`) and looks up same-key rules first, so a 200 x 20 merge stays in the milliseconds while the lock is held. Requests: the MCP's staged approval requests in `dictionary-requests/` (staged under `.stage.lock`, atomic, owner-only, under 64 KB, revalidated on read, 7-day expiry, at most 10 waiting; a symlinked folder holds nothing, only `<UUID>.json` files are ever removed, a newer version is skipped, stale `.<UUID>.tmp` files go after an hour). Validation also caps each phrase at 240 UTF-8 bytes.
- `CustomDictionaryStore.swift` - the public API: `add(_:at:)` is the CLI's direct write (one transaction); `requestApproval(_:at:)` is the MCP's path and writes no rule. `CustomDictionaryLocation.resolve()` pairs the app's domain (`com.justinbetker.draft`) only with the real Application Support folder, refuses it (in any spelling) whenever a harness key is set, requires a `TRANSCRIPTED_APP_DEFAULTS_DOMAIN` override to start with `test.`, and gives it a test folder. Replies never include an existing rule's fix.
- `AgentActivityLog.swift` - byte-identical copy of `Sources/Support/AgentActivityLog.swift`; edit both. The local record of what AI tools asked for: `AgentActivityEntry` (format 2: tool, client, per-kind counts, failed/blocked, a checked note; text capped in characters and UTF-8 bytes), JSON Lines in `agent-activity.jsonl`, at most 200 lines, 256 KB and 8 KB a line, every write a locked (`agent-activity.lock`, flock) read-prune-rewrite through an owner-only, fsynced temp file and rename (orphan temp files are removed under the lock). Reads use one no-follow descriptor; a passing read error fails the write instead of wiping the log. Readers skip bad, oversize or other-format lines and refuse a symlinked or oversize file; `clear` deletes it and refuses a symlink; `removeEntries` prunes. The lock can wait, so callers use a dedicated queue. The MCP helper appends (`AgentActivityRecorder`); the app reads and clears. Never sent anywhere (docs/privacy-first-observability.md).
- `CaptureSummaryParser.swift` - `ParsedMeetingSummary` from inline transcript summaries and generated `meeting_summary` sidecars. `summary` is the on-device `ai_summary` (or the body `## Summary`, or `ai_summary_line`); `title` is `ai_title` only while it stands in for `title:`. Legacy `auto_summary_*` still parses.

Tests are in `Tests/TranscriptedCaptureKitTests/`, one file per area (`CustomDictionaryStoreTests` for the dictionary writer): resolver and writing-resolver precedence, parser, summary parser, `WritingDayParserTests` (format-contract example, byte-exact text), `TranscriptTimestampCompatibilityTests` (`MM:SS` and `H:MM:SS` clocks, raw and styled), and `FrontmatterCorpusParityTests` (pins the parser to `Tests/Fixtures/frontmatter-corpus`, shared with `TranscriptFrontmatter` and MCP's `frontmatterBlock`).

## Build and test

```bash
swift test --package-path Tools/TranscriptedCaptureKit
swift test --package-path Tools/TranscriptedCLI
swift test --package-path Tools/TranscriptedMCP
bash run-e2e-smoke.sh
```

The e2e smoke matters: `scripts/entrypoints/run-e2e-smoke.sh` compiles `Sources/TranscriptedCaptureKit/*.swift` with raw `swiftc` (`-emit-module`) and links it into the smoke binary. See `.agents/test-matrix.yml`.

## Rules

- Parsers take Markdown content (plus the source URL for filename-derived fallbacks) and never write. No filesystem-layout opinions beyond resolution.
- The dictionary files are the kit's only writers: the CLI's transaction and the MCP's request files. Only append; never edit or delete rules, never write a rule from the MCP path, never log the words, and keep tests on a throwaway `test.` defaults domain with a temp folder.
- `ParsedMeetingCapture` and the day-capture types carry the superset of fields the tools need; each tool maps them to its own output models. Add fields here rather than re-parsing in a tool.
- Stay dependency-free so the raw-`swiftc` compile stays simple. Do not link this into the app target.

## Gotchas

- Legacy candidate directories are included only when they contain capture Markdown, and the root is symlink-resolved before enumeration (a former CLI/MCP drift point; this behavior is canonical).
- Frontmatter speaker metadata is channel-scoped: `channel: mic` maps to `mic_<rawId>`, `channel: system` to `system_<rawId>`, channelless legacy metadata counts as system.
- Dictation and writing entries come back sorted ascending by `createdAt`.
- The writing day-file format lives in `docs/capture-format.md` ("Writing day files"). Keep the parser, `WritingDayParserTests`, and that doc in step.
