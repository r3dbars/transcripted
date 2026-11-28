# TranscriptedMCP

Standalone stdio MCP server (`transcripted-mcp`) for querying saved Transcripted meetings, dictations, and writing from Claude Desktop or any MCP client. Setup and client config are in [README.md](README.md).

It never writes capture data and has no compile-time dependency on the app target. It builds its own SQLite index from the Markdown on disk.

## Where it reads

Resolution is shared with `Tools/TranscriptedCLI` through `Tools/TranscriptedCaptureKit`; change it there, not here.

1. App-selected capture library: `~/Library/Application Support/Transcripted/mcp-directories.json` or the saved `transcriptSaveLocation` preference.
2. `~/Library/Application Support/Transcripted/captures/{meetings,dictations,writing}`. Index in `~/Library/Application Support/Transcripted/cache`.
3. Legacy: `~/Library/Application Support/Draft/{meetings,dictations}/transcripts`, then `~/Documents/Transcripted`.

Overrides: `TRANSCRIPTED_DATA_DIR`, `TRANSCRIPTED_MEETINGS_DIR`, `TRANSCRIPTED_DICTATIONS_DIR`, `TRANSCRIPTED_WRITING_DIR`, `TRANSCRIPTED_INDEX_DIR`.

- A `TRANSCRIPTED_DATA_DIR` with `meetings/`, `dictations/`, or `writing/` subfolders uses them. Otherwise every kind reads the root, kinds are told apart by filename prefix and `capture_type` (a `Writing_` file is never a meeting), and the index defaults to that root unless `TRANSCRIPTED_INDEX_DIR` is set.
- With a meetings or dictations override and no writing override, no writing folder is read, so per-kind test harnesses cannot reach the real one.
- Startup creates missing meeting, dictation, and index dirs, never the writing dir (the app creates it).

## Tools

All 10 tools are read-only. Names, titles, descriptions, schemas and annotations live in `ToolCatalog.swift`; `ToolHandlers.swift` registers them and dispatches calls; bodies live in `ToolHandlers+*.swift`. `initialize` sends `ServerInstructions.text` (keep it under 1,500 characters, key words first, nothing the tools don't do).

| Family | Tools |
|--------|-------|
| Meetings | `list_meetings`, `read_meeting` (`section` full/transcript/speakers, `offset`/`limit`) |
| Dictations | `list_dictations`, `read_dictation` (day, `entry_id`, or `offset`/`limit`) |
| Writing | `list_writing`, `read_writing` (same shape as dictations) |
| Search | `search` (unified across `all`/meetings/dictations/writing; `mode` is `hybrid` default, `lexical`, or `semantic`; writing is full-text only), `recent_context`, `who_is` (named meeting speakers only) |
| Diagnostics | `status`: `now`, `time_zone`, `today`, `newest_meeting`/`newest_dictation`/`newest_writing`, `semantic_search` (`ready`/`loading`/`unavailable`), version, resolved dirs and which rule chose them, index location, counts |

Common shapes:

- latest meeting: `list_meetings {"count":3}` or `recent_context {"kind":"meeting","count":3}`. `recent_context` is a mixed feed by default.
- by speaker: `search {"query":"topic","speaker":"Name"}` or `who_is {"speaker":"Name"}`
- dictations by day: `list_dictations {"date":"2026-04-29"}`, then `read_dictation` with the returned filename
- by time: `recent_context {"date":"today"}`, `list_meetings {"date":"last week"}`

Every tool shares these argument rules (`ToolArguments.swift`, `DateExpressions.swift`):

- Every tool's annotations say read-only, idempotent, not destructive, closed world. Schemas carry `enum` for `kind`/`mode`/`section`, `minimum`/`maximum` for `count`/`offset`/`limit`, and `additionalProperties: false`.
- An unknown argument name, an unknown enum value, `count` or `limit` below 1, a negative `offset`, an unreadable date, `date` together with `date_from`/`date_to`, and `date_from` after `date_to` are input errors (through `invalidAgentCaptureQueryInputResult`) that name the fix. Case, surrounding spaces, plurals (`meetings`), numbers as strings (`"10"`) and `null` ("not given") are accepted. `count` above 50 and `limit` above 1,000 are capped; object replies say so in `notices`.
- `date`, `date_from`, `date_to` (all list tools, `search`, `recent_context`) take `YYYY-MM-DD`, an ISO date-time (its local day), `today`, `yesterday`, `N days ago`, `last N days`, `this week`/`last week` (Monday to Sunday), `this month`/`last month`. An expression is a day range: `date_from` takes its start, `date_to` its end, `date` both. `recent_context` and empty-result payloads echo the resolved `date_range`.
- Read tools accept a trailing `.md`; a missing file suggests up to three real filenames (same day, or a filename or meeting title containing the text).
- Names removed in 1.1.78 (`RemovedTools.swift`) answer with what to use now, as errors. `search_meetings` runs as `search` with `kind: "meeting"` (its old `range` becomes date arguments), like the hidden `search_context` alias.

## Transport compatibility

- `CompanionTransport.swift` wraps `BlockingStdioTransport` and only rewrites the `initialize` experimental-capabilities field (SDK 0.12 expects strings, while newer MCP hosts send objects). Never rewrite tool requests or replies.

## Data flow and index

```text
captures/*.md -> TranscriptLoader (direct reads: read_meeting/read_dictation/read_writing)
              -> TranscriptIndex.reconcile() at startup -> FileWatcher incremental updates -> SQLite
```

- Index tables: meetings, speakers and utterance rows, `meeting_summary_documents` + FTS5 (summary title/attendees/decisions/action items/open questions so `search` matches summary fields alongside dialogue), dictation days and entries, `writing_days` / `writing_entries` + FTS5. Schema version is 11 (`TranscriptIndex.swift`); an older `user_version` rebuilds from disk. DDL is in `TranscriptIndex+Schema.swift`.
- `FileWatcher` debounces 500ms and also scans on a 5-minute timer.

## Semantic search

On-device, to catch paraphrases FTS misses. Embeddings come from Apple `NLEmbedding.sentenceEmbedding` (no bundled model or download), behind the `EmbeddingProvider` protocol so a CoreML model can replace it.

- Separate SQLite connection (`EmbeddingStore`), additive tables `embedding_meta`, `utterance_vectors`, `dictation_entry_vectors` (Float32 BLOBs keyed by lexical `rowid`), plus `embedding_cache` (content-keyed reuse, 72h TTL, cleared on model change; old helpers ignore it). Never alters the lexical write path.
- Backfill: at most 100 missing rows per page by rowid; each table pass fixes its upper rowid first, advances past nil results, checks cancellation between provider calls. Reads are finalized and provider work finishes before short write transactions. Rows past the boundary wait for the next pass. Everything re-embeds on model-id or dimension change.
- `mcp_index.embed.lock` is a per-pass cross-process lock around `reconcileEmbeddings`. On timeout or open failure, backfill defers to a later reconcile (or the watcher's first 5-minute tick); it never runs an unlocked competing pass or unlinks a live lock. Exited holders release automatically. Until the first model reconciliation succeeds, semantic queries use the lexical fallback.
- Hybrid ranks the FTS and semantic candidate union with reciprocal-rank fusion (`SemanticSearchFusion.swift`), then applies the result limit. Semantic candidates can displace lexical hits; there is no lexical-recall superset guarantee. Returned meetings keep lexical snippets first within the snippet limit. If the backend is unavailable (for example missing OS language assets) the store is never created and every mode runs lexical-only. NLEmbedding's similarity floor is high, so `semantic` alone is best-effort.

## Files

All under `Sources/TranscriptedMCP/`:

| File | Owns |
|------|------|
| `Main.swift` | Entry point, `--help` / `--version` / `--self-test`, startup order, watchers |
| `BlockingStdioTransport.swift`, `CompanionTransport.swift` | Stdio transport and SDK 0.12 `initialize` compatibility wrapper |
| `DataDirectories.swift`, `PathSecurity.swift` | Index-dir resolution over the kit resolver; traversal/symlink guard for direct reads |
| `ToolCatalog.swift`, `ServerInstructions.swift`, `RemovedTools.swift` | What agents are told: tool list, `initialize` instructions, guidance for old tool names |
| `ToolHandlers.swift`, `ToolHandlers+*.swift` | Registration and dispatch (`dispatchToolCall`), `status`, and per-family handlers |
| `ToolArguments.swift`, `SearchArguments.swift`, `DateExpressions.swift`, `FileSuggestions.swift` | Argument checks and variants, date expressions, not-found suggestions |
| `CaptureTime.swift` | `MCPTimeContext` (injectable clock and zone) and the one stored-time to local-ISO-with-offset conversion |
| `TranscriptIndex.swift`, `TranscriptIndex+*.swift` | Connection lifecycle, schema gate, reconcile, per-kind queries |
| `SQLiteHelpers.swift` | Plumbing shared by `TranscriptIndex` and `EmbeddingStore` |
| `EmbeddingProvider.swift`, `EmbeddingStore.swift`, `SemanticSearchFusion.swift` | Semantic layer |
| `TranscriptLoader.swift` | Loads and classifies files (writing first, so it never falls into the meeting default); parsing is the kit's |
| `Models.swift`, `NameVariants.swift`, `FileWatcher.swift` | Codable models and `MCPIndexError`, speaker-name fuzzy matching (mirrors the app's), incremental reindex |
| `AgentCaptureQueryTelemetry.swift` | One anonymous, bucketed terminal event per tracked capture query |

Also `mcpb/manifest.json` (Claude Desktop bundle manifest; its tool list must match the tools you ship).

## Build and test

```bash
cd Tools/TranscriptedMCP
swift build -c release && swift test
# The self-test writes an index: isolate every directory, including inherited
# per-kind overrides. The subshell owns the fixture and its cleanup trap.
(
    mcp_fixture_parent="${TMPDIR:-/tmp}"
    mcp_fixture_parent="${mcp_fixture_parent%/}"
    mcp_fixture_root="$(mktemp -d "$mcp_fixture_parent/transcripted-mcp-self-test.XXXXXX")" || exit 1
    trap 'case "$mcp_fixture_root" in "$mcp_fixture_parent"/transcripted-mcp-self-test.*) rm -rf -- "$mcp_fixture_root" ;; esac' EXIT
    TRANSCRIPTED_DATA_DIR="$mcp_fixture_root/captures" \
    TRANSCRIPTED_MEETINGS_DIR="$mcp_fixture_root/captures/meetings" \
    TRANSCRIPTED_DICTATIONS_DIR="$mcp_fixture_root/captures/dictations" \
    TRANSCRIPTED_WRITING_DIR="$mcp_fixture_root/captures/writing" \
    TRANSCRIPTED_INDEX_DIR="$mcp_fixture_root/index" \
    TRANSCRIPTED_DISABLE_FILE_LOGGER=1 \
        ./.build/release/transcripted-mcp --self-test
)
```

- `Tests/TranscriptedMCPTests/` covers directory resolution, index lifecycle, tool handlers, loader and frontmatter parity, embeddings (backfill, cache, search), transports, telemetry, and writing. `ProcessStartupTests` launches the built executable for `initialize`, `tools/list`, and `--self-test` round trips. `TestHelpers.swift` has the fixtures.
- App builds bundle a signed copy at `Transcripted.app/Contents/Helpers/transcripted-mcp`. The in-app Claude Desktop installer copies it to `~/Library/Application Support/Transcripted/mcp/transcripted-mcp`.

## Gotchas

- Transport is stdio, not HTTP.
- Do not switch back to the SDK's `StdioTransport`: 0.12 sets O_NONBLOCK on the client's fds and polls stdin every 10 ms forever (~0.5% of a core, ~200 context switches/s per idle server) and sleeps 10 ms per full pipe on large replies. `BlockingStdioTransport` sleeps in read(2)/poll(2). Running servers keep the old binary until their client restarts.
- `read_meeting`, `read_dictation`, `read_writing` read Markdown from disk, not the index, and are path-validated against traversal and symlink escapes.
- Read size guard: raw dumps over `maxUnpaginatedReadCharacters` (30,000 chars), or any call with `offset`/`limit`, return a paginated JSON window (`total_utterances`/`total_entries`, `offset`, `returned`, `truncated`, `next_offset`, `hint`). Small unpaginated reads stay byte-identical raw Markdown; `entry_id` reads are unaffected.
- Zero-result queries return self-describing JSON (`searched_directories`, counts, `hint`, and `date_range` when a date filter was given), not a bare "not found". `status` gives the full picture.
- Times: meetings store local wall clock with no zone, dictation and writing store UTC. Every JSON reply converts through `CaptureTime` to local ISO 8601 with an offset (`2026-11-27T18:23:11-06:00`); a zone-less meeting time keeps its digits and takes the offset the user's current zone uses at that wall-clock time (fall-back overlap: the earlier, daylight offset; spring-forward gap: the offset before the jump). `date` is always the local day. Raw Markdown replies are never rewritten, so `[MM:SS]` meeting times stay offsets from the start and day files keep UTC `Captured:` lines; `entry_id` reads show `Captured:` locally. Handlers take `time: MCPTimeContext` (default `.live()`); tests inject `now` and the zone and never read the clock.
- `status.semantic_search` is `loading` while the start-up semantic pass runs (`SemanticStartupTracker`, set in `Main.swift`) or no pass has validated the model (for example another server holds the embed lock), and `unavailable` with no embedding backend.
- Telemetry: `app_version` is the owning app version written by the installer, never `TranscriptedMCP.serverVersion`; omit it if missing rather than invent it. `source_count_bucket` counts distinct capture files, `result_count_bucket` counts returned records at the tool's natural grain.
- The index rebuilds from disk on startup, so it is disposable.
