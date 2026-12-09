# TranscriptedMCP

Standalone stdio MCP server (`transcripted-mcp`) for querying saved Transcripted meetings, dictations, and writing from Claude Desktop or any MCP client. Setup and client config are in [README.md](README.md).

It never writes capture data and has no compile-time dependency on the app target. It builds its own SQLite index from the Markdown on disk. Its one write tool, `add_dictionary_words`, writes no rule: it stages a request the user approves in the app (see "The dictionary request").

## Where it reads

Resolution is shared with `Tools/TranscriptedCLI` through `Tools/TranscriptedCaptureKit`; change it there, not here.

1. App-selected capture library: `~/Library/Application Support/Transcripted/mcp-directories.json` or the saved `transcriptSaveLocation` preference.
2. `~/Library/Application Support/Transcripted/captures/{meetings,dictations,writing}`. Index in `~/Library/Application Support/Transcripted/cache`.
3. Legacy: `~/Library/Application Support/Draft/{meetings,dictations}/transcripts`, then `~/Documents/Transcripted`.

Overrides: `TRANSCRIPTED_DATA_DIR`, `TRANSCRIPTED_MEETINGS_DIR`, `TRANSCRIPTED_DICTATIONS_DIR`, `TRANSCRIPTED_WRITING_DIR`, `TRANSCRIPTED_INDEX_DIR`.

- A `TRANSCRIPTED_DATA_DIR` with `meetings/`, `dictations/`, or `writing/` subfolders uses them. Otherwise every kind reads the root, kinds are told apart by filename prefix and `capture_type` (a `Writing_` file is never a meeting), and the index defaults to that root unless `TRANSCRIPTED_INDEX_DIR` is set.
- With a meetings or dictations override and no writing override, no writing folder is read, so per-kind test harnesses cannot reach the real one.
- Startup creates missing meeting, dictation, and index dirs, never the writing dir (the app creates it).
- A running server follows a library move or switch: `MCPLiveDirectories` (`DataDirectories.swift`) stats the app's library record files (`CaptureLibraryResolver.appLibraryRecordFiles`) on every tool call and watcher tick, and on a change `MCPLibraryWatchers` (`Main.swift`) re-points the watchers and reconciles before answering. The index folder never changes.

## Tools

Ten tools are read-only; `add_dictionary_words` is the one that writes anything (a request file). Names, titles, descriptions, schemas and annotations live in `ToolCatalog.swift`; `ToolHandlers.swift` registers them and dispatches calls; bodies live in `ToolHandlers+*.swift`. `initialize` sends `ServerInstructions.text` (keep it under 1,500 characters, key words first, nothing the tools don't do).

| Family | Tools |
|--------|-------|
| Meetings | `list_meetings`, `read_meeting` (`section` full/transcript/speakers, `offset`/`limit`) |
| Dictations | `list_dictations`, `read_dictation` (day, `entry_id`, or `offset`/`limit`) |
| Writing | `list_writing`, `read_writing` (same shape as dictations) |
| Search | `search` (one ranked list across `all`/meetings/dictations/writing; `mode` is `hybrid` default (meaning plus words when vectors exist, else words), `lexical`, or `semantic`; `speaker` keeps only that person's own turns), `recent_context`, `who_is` (named meeting speakers only) |
| Dictionary | `add_dictionary_words` (`words`: 1-20 `{term, heard?}`): stages a request the app asks the user about |
| Diagnostics | `status`: `now`, `time_zone`, `today`, `newest_meeting`/`newest_dictation`/`newest_writing`, `semantic_search` (`ready`/`indexing`/`model_not_installed`/`unavailable`) with `semantic_search_detail` and `semantic_progress`, version, resolved dirs and which rule chose them, index location, counts |

Common shapes:

- latest meeting: `list_meetings {"count":3}` or `recent_context {"kind":"meeting","count":3}`. `recent_context` is a mixed feed by default.
- a person: `who_is {"speaker":"Name"}` for the meetings with them, then `read_meeting`; or `search {"query":"Name topic"}`. `search {"query":"topic","speaker":"Name"}` returns only what that person said (`"You"` is the user's own words).
- dictations by day: `list_dictations {"date":"2026-04-29"}`, then `read_dictation` with the returned filename
- by time: `recent_context {"date":"today"}`, `list_meetings {"date":"last week"}`

Every tool shares these argument rules (`ToolArguments.swift`, `DateExpressions.swift`):

- Every tool's annotations say idempotent, not destructive, closed world, and read-only except `add_dictionary_words` (`readOnlyHint: false`, `Spec.readOnly`). Schemas carry `enum` for `kind`/`mode`/`section`, `minimum`/`maximum` for `count`/`offset`/`limit`, and `additionalProperties: false`.
- An unknown argument name, an unknown enum value (or a list where one value goes), `count` or `limit` below 1, a negative `offset`, an unreadable date, `date` together with `date_from`/`date_to`, `date_from` after `date_to`, and a `speaker` over 200 characters are input errors (through `invalidAgentCaptureQueryInputResult`) that say what to send instead. Case, surrounding spaces, plurals (`meetings`) and numbers as strings (`"10"`) are accepted; `null` and an empty or blank string both mean "not given". `count` above 50 and `limit` above 1,000 are capped; object replies say so in `notices`.
- Keys hosts add on their own are ignored: any name starting with `_` (`_meta`) and `random_string`. `status` ignores every argument. On `search`, `recent_context` and the list tools `limit` is another name for `count` (both given and different is an error); the read tools keep their own `limit`.
- `date`, `date_from`, `date_to` (all list tools, `search`, `recent_context`) take `YYYY-MM-DD`, an ISO date-time (its local day, except that a time of exactly midnight in any zone means the day as written, since clients send plain dates as midnight UTC), `today`, `yesterday`, a weekday name or its three-letter form (the most recent such day, today included), `N days ago`, `last N days`, `this week`/`last week` (Monday to Sunday), `this month`/`last month`. An expression is a day range: `date_from` takes its start, `date_to` its end, `date` both. `recent_context` and empty-result payloads echo the resolved `date_range`.
- Read tools accept a trailing `.md`; a missing file suggests up to three real filenames (same day, or a filename or meeting title containing the text). A `Dictations_` or `Writing_` name sent to another read tool, or an existing meeting sent to `read_dictation`/`read_writing`, is an input error that names the right tool.
- JSON replies do not escape slashes (`JSONEncoder.pretty` uses `.withoutEscapingSlashes`).
- Names removed in 1.1.78 (`RemovedTools.swift`) answer with what to use now, as errors. `search_meetings` runs as `search` with `kind: "meeting"` (its old `range` becomes date arguments), like the hidden `search_context` alias.

## The dictionary request

`add_dictionary_words` (`ToolHandlers+Dictionary.swift`) exists because agents reading transcripts spot misheard names and company words. It never writes the dictionary. Keep it that way:

- `CustomDictionaryStore.requestApproval` (Tools/TranscriptedCaptureKit) checks the words (`CustomDictionaryValidation`), compares them with the dictionary as saved (re-read from cfprefsd) using transcription's own matching (`CustomDictionaryFormat.isEquivalentHeard`, so case folding like "Groß"/"GROSS" counts), and stages only new rules as one request file in `dictionary-requests/` (`CustomDictionaryRequests.swift`). Each word comes back `pending_approval`, `already_present` or `conflict`. A conflict never echoes the saved fix (it can be a private name, and the host may be in the cloud).
- The app shows the request ("Add N words from your AI assistant?", Add / Ignore; `Sources/UI/Overlay/DictionaryRequestPrompt.swift`). Only Add writes, through the shared `CustomDictionaryTransaction` (lock, fresh read, append, read back) that Settings and the CLI also use. Ignore deletes the request; unanswered ones expire after 7 days; at most 10 wait at once; the same rules again return the waiting request (idempotent). Staging is locked (`dictionary-requests/.stage.lock`), refuses a symlinked inbox and anything over the reader's 64 KB limit, and the reader only ever touches `<UUID>.json` files (a newer helper's version is left for a newer app). The prompt lists every rule in full before Add, checks the request is still waiting when Add is pressed, and says when words were left out because they already have a different fix. `already_present` / `conflict` reveal whether named words are in the dictionary; `docs/threat-model.md` records why that's accepted.
- Why approval lives in the app, not the host: hosts can auto-approve tools, and text in a transcript can steer an assistant. `docs/threat-model.md` has the boundary. Don't add a path that writes without the user's Add.
- Telemetry skips it (no `AgentCaptureQueryDescriptor`), and nothing logs the words.
- Harness safety: `dispatchToolCall` defaults to `noDictionaryLocation`; only `registerToolHandlers` passes `liveDictionaryLocation`. `CustomDictionaryLocation.resolve` pairs the app's domain only with the real Application Support folder and refuses it whenever any harness key is set (`TRANSCRIPTED_*_DIR`, `TRANSCRIPTED_SUPPORT_ROOT`, `TRANSCRIPTED_CONTAINER_DIR`, and the app's `AutomatedLaunchEnvironment` keys), even if `TRANSCRIPTED_APP_DEFAULTS_DOMAIN` names it; a test domain always gets a test folder (support root, container root, or temp), so a test request never reaches the user's running app. `DictionaryToolTests` use a throwaway domain and folder; `DictionaryToolProcessTests` runs the built server and checks a request was staged and no rule written.

## Agent activity log

`AgentActivityRecorder.swift` records each tool call to `<supportRoot>/agent-activity.jsonl` so the app's Agents page can show what agents asked for and read. Local only: no network, no analytics, and it never shares a path with `AgentCaptureQueryTelemetry` (which sends only coarse buckets). `docs/privacy-first-observability.md` has the rules.

- The line format, 200-line / 256 KB bound, lock and clear live in `AgentActivityLog` (`Tools/TranscriptedCaptureKit`, a byte-identical copy in `Sources/Support/`; edit both). The recorder decides what a call contributes: `tool`, the client name from `initialize` (`server.start(... initializeHook:)` calls `setClient`), a coarse `summary` built only from checked values (a `yyyy-MM-dd` day or range on list calls, "N words" for `add_dictionary_words`), and how many captures of each kind the reply held (JSON replies are walked, keys sorted, for objects with a `filename`; an object without `kind` counts as the tool's own source; a `read_*` call counts the capture named in its arguments). Search words, speaker names, titles and filenames are never written. A call to a source that's turned off is recorded as `blocked` (`dispatchToolCall` passes it), never as a read.
- Off the reply path: `dispatchToolCall` hands the params and reply to a serial utility queue and returns; parsing and the locked rewrite happen there. At most `maxPendingCalls` wait; more are dropped. `Main` calls `flush()` (bounded wait) after the client goes so the last call is kept. A failed write is logged once to stderr without detail and dropped.
- Harness safety: like the dictionary location, `dispatchToolCall`'s `activity` defaults to `NoAgentActivityRecorder`; only `registerToolHandlers` called from `Main` passes `AgentActivityRecorder.live()`. It writes under `TranscriptedMCP.supportRoot()` (`TRANSCRIPTED_SUPPORT_ROOT`, else an absolute `TRANSCRIPTED_CONTAINER_DIR` as the whole support folder, as in the app), records nothing when any `CustomDictionaryLocation.harnessEnvironmentKeys` is set and that resolves to the real folder, and records nothing for `TRANSCRIPTED_MCP_INTERNAL_CALLER=1` (set by `SearchIndexBridge`). The analytics opt-out `TRANSCRIPTED_MCP_DISABLE_ANALYTICS` doesn't touch the log.
- Logged tools: every capture tool, `status` and `add_dictionary_words`; unknown and removed names are not.

## Transport compatibility

- `CompanionTransport.swift` wraps `BlockingStdioTransport` and only rewrites the `initialize` experimental-capabilities field (SDK 0.12 expects strings, while newer MCP hosts send objects). Never rewrite tool requests or replies.

## Data flow and index

```text
captures/*.md -> TranscriptLoader (direct reads: read_meeting/read_dictation/read_writing)
              -> TranscriptIndex.reconcile() at startup -> FileWatcher incremental updates -> SQLite
```

- Index tables: meetings, speakers and utterance rows, `meeting_summary_documents` + FTS5 (summary title/attendees/decisions/action items/open questions so `search` matches summary fields alongside dialogue), dictation days and entries, `writing_days` / `writing_entries` + FTS5. All FTS tables use `porter unicode61`. Schema version is 10 (`TranscriptIndex.swift`); an older `user_version` rebuilds from disk. DDL is in `TranscriptIndex+Schema.swift`. The meaning tables (`meaning_*`, see Meaning search) have their own version and never make the word index rebuild.
- Utterance rowids are consecutive within a meeting in transcript order (one insert batch per file), so rowid distance is turn distance. Word search relies on this for passages.
- `utterances_fts` also indexes `speaker_name`. Word search reads it only for named speakers (never `You`, `Speaker N`, `Unknown`), as one extra row per meeting, so a name finds the meetings that person spoke in. Entry app names are never matched.
- One `search` runs its lookups inside one deferred read transaction on the index connection (`inReadTransaction` in `TranscriptIndex+WordSearch.swift`), so a reindex by another server process can't split a reply; the transaction ends on every path, including thrown errors.
- `FileWatcher` debounces 500ms and also scans on a 5-minute timer. A folder that could not be opened at start (often `writing/`, which the app creates later) gets its watcher on the first tick after it opens.
- A capture folder that can't be opened (an ejected drive, a lost permission; `enumerateArtifactsIfReadable` returns nil) is not an empty one: reconcile keeps that kind's rows, and with them their meaning passages, until it can be read again. A folder missing from a parent that exists counts as empty.
- A corrupt index (`PRAGMA quick_check`) is emptied in place like the schema gate; only if it is still corrupt after that is the file deleted, with its `-wal` and `-shm`.

## Word search

`search` is a word search first (`TranscriptIndex+WordSearch.swift` reads the index, `WordSearchScoring.swift` turns rows into items, rules in `SearchRanking.swift`). Ranking contract B in `docs/proposals/hybrid-search-ranking-decision.md`.

- One query builder, `SearchQuery.swift`, for every table. It drops function words and question filler (`SearchStopWords.swift`; checked on the whole word, so "can't" is filler), ORs the remaining content words as quoted FTS5 phrases (FTS syntax in user text is inert), keeps the first 16 terms, and adds spacing variants: a camel-case word also matches its split ("TideLine" finds "tide line") and two neighboring words also match their joined form. A word with inner punctuation (`'` `-` `.` `@` `:` `/` `_`) is one term: "o'clock", "follow-up", "1.1.78" match their parts in order or joined, and `query_terms` shows them as typed. Capitals keep a listed word that is a name or acronym ("Will" mid-sentence, "US", "IT"); month abbreviations and interjections never. A query that is all filler falls back to every word, and then an item must contain all of them.
- Columns matched: utterance `text`, a named speaker's label (one row per meeting; never `You`, `Speaker N`, `Unknown`), entry `text` and `title` (not the app name), every summary column. The `speaker` argument filters meeting turns by name variants (`SpeakerNameMatcher` in `NameVariants.swift`, shared with `who_is` and meaning ranking: whole words only, so "Dan" never finds "Jordan", and a full name's bare first-name variants match only a label that is exactly that name) and skips summaries, dictation and writing; with only dictation or writing in scope nothing is searched and the `note` says so.
- Weights: a term's weight is its BM25-style IDF over all four FTS tables plus the speaker rows, library-wide and unfiltered, so scores share one scale across kinds and scopes. A term absent from the scope weighs nothing (out of the denominator) and is listed in `missing_terms`.
- Common words: a term in at least 10% of the rows of the kinds searched, and in at least 50 rows, is common, in any language. It adds to a score but can't make a match alone; if every term is common the query needs every word, like filler.
- Passages: a dictation or writing entry, a meeting summary, or a window of up to 4 neighboring meeting turns. An item matches when one passage holds a term that is not common; its `score` is the weighted share of the query's terms in its best matching passage, so a long recording gains nothing from scattered lines.
- Order: `score`, then FTS relevance of the best passage, then newer first (local meeting times and UTC entry times compared as instants), then a stable key. Shares are summed in term order, so equal items tie exactly in every process. The pool is every qualifying item, so `count` only cuts it: the top never reorders and `total_items_matched` / `truncated` are real.
- `match_quality` is `strong` only when no term is missing, the query was not filler or common words only, and the best passage scores at least 0.6 while holding at least two terms (or the only one); `weak` for any other word match, with a `note` naming the absent words or what the top result lacks; `none` with no word match. Snippets come from the best passage first, then other matching turns, at most 3 per meeting; a meeting matched only by a speaker's name shows that speaker's first turns. Long snippets are cut to the stretch with the most query words, and every word that stretch was picked for is shown.
- The agent-facing text (`ServerInstructions.swift`, the `search` description in `ToolCatalog.swift`) says these rules in plain words; keep it in step with the engine.

## Meaning search

Ranking by meaning with EmbeddingGemma 2 through a shared embedding process (`EmbeddingAPI.swift` is the frozen interface, `EmbeddingBackend.shared(supportRoot:)` the real embedder; `Main.swift` calls `EmbeddingBackend.runSupervisorIfRequested(arguments:)` before anything else). The support root is `~/Library/Application Support/Transcripted` unless `TRANSCRIPTED_SUPPORT_ROOT` is set. Without the model or the program, `availability()` says so and `search` is the word search above, unchanged.

- Passages (`MeaningPassages.swift`, pure): meeting windows of neighboring turns grown until they hold 80 words, as `Speaker: text` lines with the label the transcript shows (a turn over the split limits is cut first); each meeting summary's prose; dictation and writing entries. Entries, summaries and turns split at 160 words and also at a 1,200-character budget (`MeaningPassageRules.cost`: dense scripts such as Chinese and Japanese, and runs over 40 characters with no space such as links or code, count double), so no passage passes the embedding process's 512-token limit; a word over the budget is cut by characters. A meeting's last window, or a split's last piece, under 30 characters joins the one before it; any other passage under 30 characters gets no vector (word matching still finds it). Under 80: up to 0.05 similarity penalty. A meeting's real title (frontmatter, then summary title, never a clock or placeholder title) goes in the summary passages' prompt only; entry titles never (they are derived from the text). Bump `MeaningPassageRules.version` when a rule changes (now 2).
- Store (`MeaningStore.swift`, writes then reads): its own lazily opened connection to `mcp_index.sqlite`, writing only `meaning_meta`, `meaning_files` (the word index stamp each file's passages were cut from), `meaning_passages` (what ranking needs: ids, kind, file, entry, dates, length, per-speaker word counts, content hash), `meaning_texts` + `meaning_texts_fts` (the text, read by id for returned results; same tokenizer, for the word-share bonus), `meaning_vectors` (Float32 blobs keyed by passage content hash and `EmbeddingIdentity.key`, with a write number so readers load only new ones; unchanged text keeps its vector across reindexes, a new model or prompt version re-embeds, another identity's vectors are dropped a day after their last write), and `meaning_refused` (refusals per hash and identity). Its schema version (`MeaningStore.schemaVersion`, now 2) rebuilds only these tables; a helper that finds a newer schema or rules version reads and never writes. The first pass drops the old sentence-vector tables (`utterance_vectors`, `dictation_entry_vectors`, `embedding_cache`, `embedding_meta`). `generation` bumps on every write, `passages_generation` only when passages change.
- Memory (`MeaningSnapshot` in `MeaningVectors.swift`): ids, the fields ranking needs, and the vectors, never passage text (about 3 KB a passage, nearly all vector). Vectors sit in blocks of 4,096 rows, so adding some never copies the rest. Refreshed in place, holding the only copy: new vectors by write number; the passage list (without text) only when `passages_generation` moved, keeping loaded vectors; a full reload when unused vectors fill half the matrix.
- Indexing (`MeaningSearch.swift`, the pass at its end): starts on the first semantic search (`mode != .lexical` calls `noteActivity`), never at process start or on non-search tools; then after each reconcile and on the watcher's timer when retries or refusals are pending. One background pass at a time: take `mcp_index.embed.lock` without waiting (a helper that loses retries every 15 s and meanwhile uses the winner's vectors), drop passages of files the word index no longer has (found from the passages table itself), cut new and changed files, read the pending hashes once, and embed them newest day first in batches of at most `EmbeddingLimits.documentsPerCall`, cutting again before the next batch whenever the word index's signature changed. A refused batch is retried one document at a time; when every document fails alone, a short probe text tells a refusal (counted in `meaning_refused`) from a process that is down (the pass fails). A refused passage is tried again no sooner than `retryBase` later, and after `refusalAttempts` (3) refusals is unembeddable: done for `ready`, never sent again. A failed pass backs off (30 s doubling to 10 min). Without the model or program a pass only drops the passages of deleted and changed files and their vectors (never creates the tables or copies new text), so deleted captures leave the meaning tables either way; before indexing has started, each reconcile drops the passages of deleted files without starting the embedder; the tables are kept so a returning model does not re-embed everything. Logs carry only buckets and phases.
- State (`MeaningSearch.plan()`): one answer for `status` and `search`. `model_not_installed` / `unavailable` when the model or program is missing or unusable (nothing is read from the meaning tables); `unavailable` while a query cool-down runs, or after a failed pass with no vectors; `indexing` (with `stalled` in the detail after a failed pass) while some passage is neither embedded nor given up; else `ready`. Search uses vectors exactly when the state is `ready` or `indexing`.
- Ranking (`MeaningRanking.swift`, pure): in `hybrid`, each passage scores `cosine - short penalty + 0.10 x share of query terms in it` (terms from `SearchQuery`, found through `meaning_texts_fts`); a capture scores its best passage; kinds share one list; kind and date filters apply. A passage whose file is gone from the word index or was cut from an older version of it (stamp differs) is never used; its capture competes on words until it is cut again. With a speaker filter only meeting windows where at least 90% of the words are that person's count (`speakerShare`), and snippets show only their turns, so nobody is ranked on what others said to them; their other turns are found by words. Word matches with no usable vector in scope compete on `0.55 + 0.25 x word score + 0.10 x coverage - penalty`. A meaning-only capture needs similarity 0.70 (`floor`) to be shown or counted, or 0.80 when nothing in scope holds any query word (below that the reply is `none`). `semantic` is similarity alone. Only the top `count` items are built (their text read by id); `total_items_matched` is the pool: word matches plus meaning-only captures at the floor.
- Reply (`SemanticSearchFusion.swift`): `mode_used` is what ran; `semantic_ready` is true only when vectors were used; `semantic_progress` (`"done/total"` rows) while indexing. Each meaning-ranked result has `score`, `similarity`, `match` (`words` when it also matched by words, else `meaning`), `matched_terms`. `match_quality` is never `strong` while a query term is in no capture or the query is filler or common words only; otherwise `strong` when the word rule holds for the top result, or its similarity is at least 0.78 with a 0.03 lead over the next and its passage holds two query words (or the only one); `weak` otherwise, with a "Thin evidence" note when the top similarity is under 0.70 and its passage holds fewer than two query words. The "No capture in scope contains ..." note is there whenever terms are missing. A missing model calls `noteModelWanted()` on `hybrid`/`semantic` searches and the reply is exactly the word search's; `status` explains the state.
- Queries: the embedder never gets more than `SearchQuery.maxQueryCharacters` of a query. A search waits at most 5 s (`queryTimeout`) for its vector; a failure or timeout pauses meaning for 30 s (`queryCooldown`, on the injectable clock): searches are word searches with a note, `status` says `unavailable`. When the embedder says its process is still starting (`EmbeddingClientError.stillStarting`) the pause is only 3 s (`startingCooldown`). The query given up on is cancelled, and no new query starts while one is still running.
- The shared process (`Embedding*.swift`): one `llama-server --embedding` per support root. The first helper that needs it takes the `flock` on `mcp/embedding-server/lock` and re-runs itself as `--embedding-supervisor <root>`, a detached process that checks the program's signature and the model's SHA-256 (watching both files from before the hash), starts the server on a loopback port with a random key in its environment, and publishes port, key, model hash and program stamp in owner-only `state.json`. A `--embedding-guard` process stops the server if the supervisor dies. Any helper version reuses a ready server with the same model and program file (prompts are added client-side). A query waits at most `queryStartWait` (4 s) for a start, then throws `stillStarting` while the start carries on, and `queryRequest` (3 s) for an answer; a timed-out request whose `/health` also fails gets the server replaced. The supervisor exits when idle (3 minutes after the last search query on Macs under 32 GB, 10 minutes on 32 GB+, or 60 seconds after background indexing alone; continuous time so Mac sleep counts), on macOS memory pressure (`warning`/`critical`), when its record is withdrawn or replaced, or when the model or program file changes. Non-search MCP calls (`status`, `list_*`, `read_*`, `who_is`, `recent_context`, lexical-only `search`) do not start meaning indexing, and background indexing defers while the app holds an exclusive advisory flock on `mcp/embedding-server/app-llm.lock`. "Too old to load the model" (the loader's unknown-architecture line on stderr, the only thing read from it) and a rejected signature are remembered in `failure.json` until the program file changes; any other start failure pauses starts for 15 minutes after 3 in a row; a model that fails its hash is noted in `model-failure.json` and left on disk for the app. Environment: `TRANSCRIPTED_EMBEDDING_IDLE_SECONDS` overrides the idle stop (1–600 s; power users, tests, and live checks), `TRANSCRIPTED_EMBEDDING_TEST_MODEL_PIN` (`bytes:sha256`, debug builds only) swaps the model pin, and the server's own environment holds only `LLAMA_API_KEY`, `GGML_METAL_RESIDENCY_KEEP_ALIVE_S=15`, `HOME` and `TMPDIR`. Nothing embedded, no key and no path is logged.

## Files

All under `Sources/TranscriptedMCP/`:

| File | Owns |
|------|------|
| `AgentActivityRecorder.swift` | The local agent activity log: what each call contributes, off the reply path |
| `Main.swift` | Entry point, `--help` / `--version` / `--self-test`, startup order, watchers |
| `BlockingStdioTransport.swift`, `CompanionTransport.swift` | Stdio transport and SDK 0.12 `initialize` compatibility wrapper |
| `DataDirectories.swift`, `PathSecurity.swift` | Index-dir resolution over the kit resolver; traversal/symlink guard for direct reads |
| `ToolCatalog.swift`, `ServerInstructions.swift`, `RemovedTools.swift` | What agents are told: tool list, `initialize` instructions, guidance for old tool names |
| `ToolHandlers.swift`, `ToolHandlers+*.swift` | Registration and dispatch (`dispatchToolCall`), `status`, and per-family handlers (`+Dictionary` stages dictionary requests) |
| `ToolArguments.swift`, `SearchArguments.swift`, `DateExpressions.swift`, `FileSuggestions.swift` | Argument checks and variants, date expressions, not-found suggestions |
| `CaptureTime.swift` | `MCPTimeContext` (injectable clock and zone) and the one stored-time to local-ISO-with-offset conversion |
| `TranscriptIndex.swift`, `TranscriptIndex+*.swift` | Connection lifecycle, schema gate, reconcile, per-kind queries; `+WordSearch` is the search engine, `+Context` runs one `search` |
| `SearchQuery.swift`, `SearchStopWords.swift` | Query builder (content words, safe FTS phrases, words with inner punctuation, spacing variants); the English filler list |
| `SearchRanking.swift`, `WordSearchScoring.swift`, `SearchSnippetWindow.swift` | Scoring, passages, common words, match quality, ordering; the pure row-to-item step; the snippet cap |
| `SQLiteHelpers.swift` | Plumbing shared by `TranscriptIndex` and `MeaningStore` |
| `EmbeddingAPI.swift` (frozen), `EmbeddingBackend.swift` | The embedder interface and where the helper gets one |
| `MeaningPassages.swift`, `MeaningStore.swift`, `MeaningSearch.swift`, `MeaningRanking.swift`, `MeaningVectors.swift` | Meaning index: passages; tables and reads; state, query pause and the indexing pass; ranking; vector math and the in-memory copy (`MeaningSnapshot`) |
| `SemanticSearchFusion.swift` | `SearchMode`; builds the `search` reply from word matches and meaning ranking |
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

- `Tests/TranscriptedMCPTests/` covers directory resolution, index lifecycle, tool handlers, loader and frontmatter parity, meaning search (passages, indexing, ranking, thresholds, speaker rule, freshness, failures and status; `ConceptEmbedder` in `MeaningTestSupport.swift` is the deterministic stand-in embedder, and `pinQueries()` / `pin(_:similarity:)` give chosen similarities where the real model lives), transports, telemetry, and writing. `ProcessStartupTests` launches the built executable for `initialize`, `tools/list`, and `--self-test` round trips. `TestHelpers.swift` has the fixtures.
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
- `status.semantic_search` reads the shared meaning tables, so it is right while another helper indexes: `indexing` until every passage has a vector (`semantic_progress`), `model_not_installed` (the detail says where to turn it on), `unavailable` with the reason (no backend, program missing, failed checks, a pass that keeps failing).
- Telemetry: `app_version` is the owning app version written by the installer, never `TranscriptedMCP.serverVersion`; omit it if missing rather than invent it. `source_count_bucket` counts distinct capture files, `result_count_bucket` counts returned records at the tool's natural grain.
- The index rebuilds from disk on startup, so it is disposable.
