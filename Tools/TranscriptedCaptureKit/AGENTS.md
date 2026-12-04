# TranscriptedCaptureKit

Shared, dependency-free library behind `Tools/TranscriptedCLI`, `Tools/TranscriptedMCP` and `Tools/TranscriptedQA` (each depends on it via `.package(path: "../TranscriptedCaptureKit")`). It is the single source of truth for:

- capture-library directory resolution (env overrides, app manifest, `transcriptSaveLocation`, legacy Draft / `~/Documents/Transcripted` fallback) for meetings, dictations, writing
- capture-Markdown detection, frontmatter title extraction, and parsing (meeting transcripts, dictation day files, writing day files)
- structured meeting-summary parsing (Decisions / Action Items / Open Questions)
- appending words to the app's custom dictionary (`CustomDictionaryStore`, the kit's one writer; see Rules)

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
- `CustomDictionaryFormat.swift` - the dictionary's line format and parse rules (`"Term"` or `"heard -> Term"`, first rule per heard phrase wins, 200 rules, 12,000 characters). Byte-identical copy of `Sources/Support/CustomDictionaryFormat.swift`; edit both together (`scripts/dev/check-synced-copies.py`).
- `CustomDictionaryStore.swift` - `add(_:to:)` behind the MCP helper's `add_dictionary_words` and the CLI's `add-dictionary-words`: validates (1-20 words, 60 characters, one line, no `->`/`=>`/`=`, no list marker, not only common words, no conflicting duplicates), appends only new rules, reports `added`/`already_present`/`conflict` and never changes an existing rule, serializes tool writers on a lock file (in `~/Library/Application Support/Transcripted` for the real domain, the temp dir for a test domain), and reads back to confirm (re-merging up to 3 times). The app's Settings editor doesn't take the lock; it merges stored rules into its rows before each save (`CustomDictionaryOutsideChange`). `AppDefaultsDictionaryStorage.resolve()` picks the app's defaults domain (`com.justinbetker.draft`), or `TRANSCRIPTED_APP_DEFAULTS_DOMAIN`, and refuses the real domain while a capture-dir or support-root override is set.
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
- `CustomDictionaryStore` is the only writer, and only appends dictionary rules. Never add edits or deletes there, never log the words, and keep tests on in-memory storage or a throwaway `test.` defaults domain.
- `ParsedMeetingCapture` and the day-capture types carry the superset of fields the tools need; each tool maps them to its own output models. Add fields here rather than re-parsing in a tool.
- Stay dependency-free so the raw-`swiftc` compile stays simple. Do not link this into the app target.

## Gotchas

- Legacy candidate directories are included only when they contain capture Markdown, and the root is symlink-resolved before enumeration (a former CLI/MCP drift point; this behavior is canonical).
- Frontmatter speaker metadata is channel-scoped: `channel: mic` maps to `mic_<rawId>`, `channel: system` to `system_<rawId>`, channelless legacy metadata counts as system.
- Dictation and writing entries come back sorted ascending by `createdAt`.
- The writing day-file format lives in `docs/capture-format.md` ("Writing day files"). Keep the parser, `WritingDayParserTests`, and that doc in step.
