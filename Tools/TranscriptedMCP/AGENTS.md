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
| Search | `search` (one ranked list across `all`/meetings/dictations/writing; matches any content word; `mode` is `hybrid` default, `lexical`, or `semantic`; writing has no meaning index; `speaker` keeps only that person's own turns), `recent_context`, `who_is` (named meeting speakers only) |
| Diagnostics | `status`: `now`, `time_zone`, `today`, `newest_meeting`/`newest_dictation`/`newest_writing`, `semantic_search` (`ready`/`loading`/`unavailable`), version, resolved dirs and which rule chose them, index location, counts |

Common shapes:

- latest meeting: `list_meetings {"count":3}` or `recent_context {"kind":"meeting","count":3}`. `recent_context` is a mixed feed by default.
- a person: `who_is {"speaker":"Name"}` for the meetings with them, then `read_meeting`; or `search {"query":"Name topic"}`. `search {"query":"topic","speaker":"Name"}` returns only what that person said (`"You"` is the user's own words).
- dictations by day: `list_dictations {"date":"2026-04-29"}`, then `read_dictation` with the returned filename
- by time: `recent_context {"date":"today"}`, `list_meetings {"date":"last week"}`

Every tool shares these argument rules (`ToolArguments.swift`, `DateExpressions.swift`):

- Every tool's annotations say read-only, idempotent, not destructive, closed world. Schemas carry `enum` for `kind`/`mode`/`section`, `minimum`/`maximum` for `count`/`offset`/`limit`, and `additionalProperties: false`.
- An unknown argument name, an unknown enum value (or a list where one value goes), `count` or `limit` below 1, a negative `offset`, an unreadable date, `date` together with `date_from`/`date_to`, `date_from` after `date_to`, and a `speaker` over 200 characters are input errors (through `invalidAgentCaptureQueryInputResult`) that say what to send instead. Case, surrounding spaces, plurals (`meetings`) and numbers as strings (`"10"`) are accepted; `null` and an empty or blank string both mean "not given". `count` above 50 and `limit` above 1,000 are capped; object replies say so in `notices`.
- Keys hosts add on their own are ignored: any name starting with `_` (`_meta`) and `random_string`. `status` ignores every argument. On `search`, `recent_context` and the list tools `limit` is another name for `count` (both given and different is an error); the read tools keep their own `limit`.
- `date`, `date_from`, `date_to` (all list tools, `search`, `recent_context`) take `YYYY-MM-DD`, an ISO date-time (its local day, except that a time of exactly midnight in any zone means the day as written, since clients send plain dates as midnight UTC), `today`, `yesterday`, a weekday name or its three-letter form (the most recent such day, today included), `N days ago`, `last N days`, `this week`/`last week` (Monday to Sunday), `this month`/`last month`. An expression is a day range: `date_from` takes its start, `date_to` its end, `date` both. `recent_context` and empty-result payloads echo the resolved `date_range`.
- Read tools accept a trailing `.md`; a missing file suggests up to three real filenames (same day, or a filename or meeting title containing the text). A `Dictations_` or `Writing_` name sent to another read tool, or an existing meeting sent to `read_dictation`/`read_writing`, is an input error that names the right tool.
- JSON replies do not escape slashes (`JSONEncoder.pretty` uses `.withoutEscapingSlashes`).
- Names removed in 1.1.78 (`RemovedTools.swift`) answer with what to use now, as errors. `search_meetings` runs as `search` with `kind: "meeting"` (its old `range` becomes date arguments), like the hidden `search_context` alias.

## Transport compatibility

- `CompanionTransport.swift` wraps `BlockingStdioTransport` and only rewrites the `initialize` experimental-capabilities field (SDK 0.12 expects strings, while newer MCP hosts send objects). Never rewrite tool requests or replies.

## Data flow and index

```text
captures/*.md -> TranscriptLoader (direct reads: read_meeting/read_dictation/read_writing)
              -> TranscriptIndex.reconcile() at startup -> FileWatcher incremental updates -> SQLite
```

- Index tables: meetings, speakers and utterance rows, `meeting_summary_documents` + FTS5 (summary title/attendees/decisions/action items/open questions so `search` matches summary fields alongside dialogue), dictation days and entries, `writing_days` / `writing_entries` + FTS5. All FTS tables use `porter unicode61`. Schema version is 10 (`TranscriptIndex.swift`); an older `user_version` rebuilds from disk. DDL is in `TranscriptIndex+Schema.swift`.
- Utterance rowids are consecutive within a meeting in transcript order (one insert batch per file), so rowid distance is turn distance. Word search relies on this for passages.
- `utterances_fts` also indexes `speaker_name`. Word search reads it only for named speakers (never `You`, `Speaker N`, `Unknown`), as one extra row per meeting, so a name finds the meetings that person spoke in. Entry app names are never matched.
- One `search` runs its lookups inside one deferred read transaction on the index connection (`inReadTransaction` in `TranscriptIndex+WordSearch.swift`), so a reindex by another server process can't split a reply; the transaction ends on every path, including thrown errors.
- `FileWatcher` debounces 500ms and also scans on a 5-minute timer.

## Word search

`search` is a word search first (`TranscriptIndex+WordSearch.swift` reads the index, `WordSearchScoring.swift` turns rows into items, rules in `SearchRanking.swift`). Ranking contract B in `docs/proposals/hybrid-search-ranking-decision.md`.

- One query builder, `SearchQuery.swift`, for every table. It drops function words and question filler (`SearchStopWords.swift`; checked on the whole word, so "can't" is filler), ORs the remaining content words as quoted FTS5 phrases (FTS syntax in user text is inert), keeps the first 16 terms, and adds spacing variants: a camel-case word also matches its split ("TideLine" finds "tide line") and two neighboring words also match their joined form. A word with inner punctuation (`'` `-` `.` `@` `:` `/` `_`) is one term: "o'clock", "follow-up", "1.1.78" match their parts in order or joined, and `query_terms` shows them as typed. Capitals keep a listed word that is a name or acronym ("Will" mid-sentence, "US", "IT"); month abbreviations and interjections never. A query that is all filler falls back to every word, and then an item must contain all of them.
- Columns matched: utterance `text`, a named speaker's label (one row per meeting; never `You`, `Speaker N`, `Unknown`), entry `text` and `title` (not the app name), every summary column. The `speaker` argument filters meeting turns by name variants and skips summaries, dictation and writing; with only dictation or writing in scope nothing is searched and the `note` says so.
- Weights: a term's weight is its BM25-style IDF over all four FTS tables plus the speaker rows, library-wide and unfiltered, so scores share one scale across kinds and scopes. A term absent from the scope weighs nothing (out of the denominator) and is listed in `missing_terms`.
- Common words: a term in at least 10% of the rows of the kinds searched, and in at least 50 rows, is common, in any language. It adds to a score but can't make a match alone; if every term is common the query needs every word, like filler.
- Passages: a dictation or writing entry, a meeting summary, or a window of up to 4 neighboring meeting turns. An item matches when one passage holds a term that is not common; its `score` is the weighted share of the query's terms in its best matching passage, so a long recording gains nothing from scattered lines.
- Order: `score`, then FTS relevance of the best passage, then newer first (local meeting times and UTC entry times compared as instants), then a stable key. Shares are summed in term order, so equal items tie exactly in every process. The pool is every qualifying item, so `count` only cuts it: the top never reorders and `total_items_matched` / `truncated` are real.
- `match_quality` is `strong` only when no term is missing, the query was not filler or common words only, and the best passage scores at least 0.6 while holding at least two terms (or the only one); `weak` for any other word match, with a `note` naming the absent words or what the top result lacks; `none` with no word match. Snippets come from the best passage first, then other matching turns, at most 3 per meeting; a meeting matched only by a speaker's name shows that speaker's first turns. Long snippets are cut to the stretch with the most query words, and every word that stretch was picked for is shown.
- The agent-facing text (`ServerInstructions.swift`, the `search` description in `ToolCatalog.swift`) says these rules in plain words; keep it in step with the engine.

## Semantic search

On-device meaning matches. Embeddings come from Apple `NLEmbedding.sentenceEmbedding` (no bundled model or download), behind the `EmbeddingProvider` protocol so a CoreML model can replace it. It ranks by sentence shape more than topic, so today the default ranking is word matching: meaning search runs only when `mode: "semantic"` is asked for, and `loose_matches` stays off until a better embedding model ships.

- Separate SQLite connection (`EmbeddingStore`), additive tables `embedding_meta`, `utterance_vectors`, `dictation_entry_vectors` (Float32 BLOBs keyed by lexical `rowid`), plus `embedding_cache` (content-keyed reuse, 72h TTL, cleared on model change; old helpers ignore it). Never alters the lexical write path. Writing is not embedded.
- Backfill: at most 100 missing rows per page by rowid; each table pass fixes its upper rowid first, advances past nil results, checks cancellation between provider calls. Reads are finalized and provider work finishes before short write transactions. Rows past the boundary wait for the next pass. Everything re-embeds on model-id or dimension change.
- `mcp_index.embed.lock` is a per-pass cross-process lock around `reconcileEmbeddings`. On timeout or open failure, backfill defers to a later reconcile (or the watcher's first 5-minute tick); it never runs an unlocked competing pass or unlinks a live lock. Exited holders release automatically. Until the first model reconciliation succeeds, meaning search is not admitted.
- Modes (`SemanticSearchFusion.swift`): `hybrid` and `lexical` return word matches only in `results`. `hybrid` uses meaning search only for up to 3 meaning-only `loose_matches` above `looseMatchFloor` when word matches are fewer than `count`. The floor is above 1 today (no floor separated right answers from unrelated lines on the evaluation question sets), so `SemanticSearchFusion.wantsMeaning` says no and `hybrid` never calls the embedder or scans vectors: it runs as `lexical`. The loose-match path and its tests stay for a better model; `searchContext(looseMatchFloor:)` turns it on in tests. `semantic` returns meaning matches in `results` (`"match": "meaning"`, `score` = cosine), meetings and dictation only.
- The embedder never gets more than `SearchQuery.maxQueryCharacters` of a query: `searchContext` and the store's `semanticSearch*IfAvailable` entry points both cut it, since a huge input can exhaust the embedder's memory.
- `mode_used` is what ran: `lexical` for `hybrid` while loose matches are off, and whenever meaning search was asked for but not admitted (just started, another server holds the embed lock, a pass is running, or no backend), with a `note` in that second case. `semantic_ready` reports the real state either way and is read after the query, so it never contradicts `mode_used`. Word results are identical cold or warm. If the backend is unavailable the store is never created; `semanticSearchState` is `unavailable`.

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
| `TranscriptIndex.swift`, `TranscriptIndex+*.swift` | Connection lifecycle, schema gate, reconcile, per-kind queries; `+WordSearch` is the search engine, `+Context` runs one `search` |
| `SearchQuery.swift`, `SearchStopWords.swift` | Query builder (content words, safe FTS phrases, words with inner punctuation, spacing variants); the English filler list |
| `SearchRanking.swift`, `WordSearchScoring.swift`, `SearchSnippetWindow.swift` | Scoring, passages, common words, match quality, ordering; the pure row-to-item step; the snippet cap |
| `SQLiteHelpers.swift` | Plumbing shared by `TranscriptIndex` and `EmbeddingStore` |
| `EmbeddingProvider.swift`, `EmbeddingStore.swift`, `SemanticSearchFusion.swift` | Semantic layer; `SemanticSearchFusion` builds the `search` reply from word and meaning matches |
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
- A day file with no entries stores a placeholder time; `list_dictations`/`list_writing` show local midnight of its `date` instead (`MCPTimeContext.dayTimestamp`), so `datetime` and `date` agree.
- Zero-result queries return self-describing JSON (`searched_directories`, counts, `hint`, and `date_range` when a date filter was given), not a bare "not found". `status` gives the full picture. A `search` with no word match returns the same payload plus the search fields (`results: []`, `match_quality: "none"`, `query_terms`, `missing_terms`, `mode_used`, ...), and its hint says an empty result is not proof.
- `search` snippets are capped at 400 characters (`SearchSnippetWindow`): a longer line or entry is cut to the stretch holding the most query words and marked `truncated`. Ranking runs on the full text first, so the cap never changes order.
- Search matches any content word, so a test that proves text is gone must search a word only the old text had (several words would still match the new text).
- New search source files must also go in `SWIFT_SOURCES` in `scripts/entrypoints/run-e2e-smoke.sh`, which compiles the index files directly.
- Times: meetings store local wall clock with no zone, dictation and writing store UTC. Every JSON reply converts through `CaptureTime` to local ISO 8601 with an offset (`2026-11-27T18:23:11-06:00`); a zone-less meeting time keeps its digits and takes the offset the user's current zone uses at that wall-clock time (fall-back overlap: the earlier, daylight offset; spring-forward gap: the offset before the jump). `date` is always the local day. Raw Markdown replies are never rewritten, so meeting turns keep their `**MM:SS**  [Mic/You]` header lines (minutes and seconds from the start of the recording, words on the next line) and day files keep UTC `Captured:` lines; `entry_id` reads show `Captured:` locally. Handlers take `time: MCPTimeContext` (default `.live()`); tests inject `now` and the zone and never read the clock.
- `status.semantic_search` is `loading` while the start-up semantic pass runs (`SemanticStartupTracker`, set in `Main.swift`) or no pass has validated the model (for example another server holds the embed lock), and `unavailable` with no embedding backend.
- Telemetry: `app_version` is the owning app version written by the installer, never `TranscriptedMCP.serverVersion`; omit it if missing rather than invent it. `source_count_bucket` counts distinct capture files, `result_count_bucket` counts returned records at the tool's natural grain.
- The index rebuilds from disk on startup, so it is disposable.
