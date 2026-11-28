# Transcripted MCP

Read-only local tools for Transcripted meetings, dictations, and writing.

For Claude Desktop users, the best setup is inside the app:

1. Open Transcripted.
2. Open Settings.
3. Go to `Agent`.
4. Click `Connect` on the Claude Desktop row.
5. Restart Claude Desktop.

That path installs the bundled helper, updates Claude Desktop's config, and
runs a local self-test.

## Tools

The server exposes 10 read-only tools:

- Meetings: `list_meetings`, `read_meeting`
- Dictations: `list_dictations`, `read_dictation`
- Writing (opt-in): `list_writing`, `read_writing`
- Cross-capture & lookup: `search` (meetings, dictations, and writing in one ranked list; plain questions or key words, matching any content word with rarer words counting more; `match_quality`, `score` and `missing_terms` tell a real match from a partial one; `mode: "semantic"` for on-device meaning matches), `recent_context`, `who_is`, `status`

## Source Build

Use this only when developing the MCP server directly:

```bash
swift build -c release
swift test
```

Binary:

```text
.build/release/transcripted-mcp
```

Self-test:

```bash
.build/release/transcripted-mcp --self-test
```

The server reads the app-selected capture library first when Transcripted has
written its local directory manifest or `transcriptSaveLocation` preference.
Without a custom library, it reads:

```text
~/Library/Application Support/Transcripted/captures/meetings
~/Library/Application Support/Transcripted/captures/dictations
~/Library/Application Support/Transcripted/captures/writing
```

Override paths with `TRANSCRIPTED_DATA_DIR`, `TRANSCRIPTED_MEETINGS_DIR`,
`TRANSCRIPTED_DICTATIONS_DIR`, `TRANSCRIPTED_WRITING_DIR`, or
`TRANSCRIPTED_INDEX_DIR`.
If `TRANSCRIPTED_DATA_DIR` points at a shared root with `meetings/`,
`dictations/`, or `writing/` subfolders, `transcripted-mcp` uses those
subfolders automatically and stores its SQLite index in that shared root unless
`TRANSCRIPTED_INDEX_DIR` is also set. With per-kind meeting or dictation
overrides, writing is read only when `TRANSCRIPTED_WRITING_DIR` is set too.

## Writing

`list_writing` and `read_writing` mirror `list_dictations` and
`read_dictation` for `Writing_<date>.md` day files (what the user typed with
the Transcripted keyboard). `search` and `recent_context` take
`kind: "writing"` and include writing in `all`. Writing is found by words
only; the on-device embeddings cover meetings and dictations, so a semantic
search of writing runs as a word search and says so in its `note`.

## Telemetry

The server can emit one anonymous PostHog event when each tracked capture query
finishes (`agent_capture_query_observed`, see
`AgentCaptureQueryTelemetry.swift`). `result` is one of `success`,
`empty_not_found`, `invalid_input`, or `internal_error`. The payload is limited
to coarse allowlisted metadata: client, tool, and capture kinds; latency and
source- and result-count buckets; the result; and the owning app's validated
`app_version`, build channel, and revision when available. Build identity is
omitted when the app did not install it; the helper's own server version is
never used as an app-version fallback. `source_count_bucket` means distinct
capture files contributing to the response. `result_count_bucket` means
returned records at that tool's natural response grain. Transcript text, query strings, capture IDs,
titles, names, file paths, audio, and user identifiers are never properties.

It is gated twice:

- it honors the app's anonymous analytics toggle
  (`observability-anonymous-analytics-enabled`; off means nothing is sent)
- it no-ops entirely unless a PostHog API key and HTTPS host are configured via
  `POSTHOG_API_KEY`/`POSTHOG_HOST`, a local override, or the bundle's
  `TranscriptedPostHogAPIKey`; source builds have none by default

Transcripts and audio never leave the Mac in any mode.

## MCP Bundle and Registry

Each release can also ship the helper as an MCP Bundle
(`transcripted-mcp.mcpb`) for clients that install bundles directly, and list
it in the official MCP Registry as `io.github.r3dbars/transcripted`.

The `Publish MCP Bundle` workflow does both. It copies the signed helper out of
the release DMG, packs it with [`mcpb/manifest.json`](mcpb/manifest.json),
attaches the bundle to the release, then fills in and publishes the root
`server.json`. It runs when a release is published. There is no manual dispatch (it could run from any branch); to retry, re-run the job.
Nothing is rebuilt, so the bundle keeps the notarized app's signature.

The helper compiles the app's source version from `Info.plist` into its binary,
so `--version` and MCP `initialize` keep that version when the signed helper is
copied into a bundle. `scripts/release/bump-release-version.py` generates
`Sources/TranscriptedMCP/BuildVersion.swift` in this package during a version
bump; its required `--check` catches a missing or stale generated value. No
installed app, current directory, or environment override supplies the version.

`glama.json` at the repo root claims the Glama listing for the maintainer.
