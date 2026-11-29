# Release Guardrails

Use this when Justin is away, offline, or has not explicitly said to publish.

Default state: **do not publish**. Agents may build, test, audit, and prepare a
draft release plan, but must not tag, notarize for shipment, publish a GitHub
release, update Sparkle/appcast, update Homebrew, deploy download pages, or
announce a release unless Justin explicitly says to do that exact action.

## Required Release Gates

A user-facing Transcripted release needs all of these gates:

- **Justin go:** a clear, current instruction from Justin naming the release or
  publish action.
- **Fresh QA:** current-branch or current-main QA from this release candidate,
  not old proof from a prior build.
- **Manual QA:** human proof for install, launch, menu bar, dictation, meeting
  capture, pasteback, update prompts, and any hardware/audio route touched by
  the release. Missing manual proof is `YELLOW` or `UNKNOWN`, never green.
- **Crash-free rate:** `scripts/ops/check-crash-free-rate.py --version <version>`
  must return green. Crash-free-sessions below the threshold (default 99.5%) is
  a hard `RED` block. If the check cannot verify the rate — credentials absent,
  the Sentry API is unreachable, or the release has no/too-little session data —
  it is `YELLOW`/`UNKNOWN`, never green, and the release is not cleared. The
  script exits non-zero for both cases (red `1`, yellow `3`), so a wrapper can
  gate on exit code. See "Crash-free-rate gate" below.
- **Notarized artifact:** a final signed, notarized
  `build/Transcripted-<version>.dmg` built from the intended source revision.
- **Packaged app smoke:** the release candidate passes packaged-app smoke with
  the matching app, DMG, and dSYM.
- **Release surface audit:** GitHub release, its `appcast.xml` asset, live appcast,
  `/download/latest.dmg`, download page, Homebrew cask, Sentry release, and
  dSYM status are checked as separate rows.

## Crash-free-rate gate

`scripts/ops/check-crash-free-rate.py` is the automated go/no-go for release
health. It queries Sentry's Release Health (Sessions) API for the crash-free
session rate and crash-free user rate of `transcripted@<version>` and maps the
result to a verdict:

- `green` (exit `0`): crash-free-sessions >= threshold on enough session data.
- `red` (exit `1`): crash-free-sessions below threshold. Hard block.
- `yellow`/`unknown` (exit `3`): cannot verify — no `SENTRY_AUTH_TOKEN`, Sentry
  unreachable, or the release has no/too-little session data. Never green.

Both `red` and `yellow` exit non-zero, so a release is not cleared to ship if
crash-free is below threshold OR unverifiable. This matches how missing manual
proof is treated: unknown is never green.

Defaults (all overridable by flag or env, see `--help`):

- `--threshold 99.5` (`CRASH_FREE_SESSION_THRESHOLD`) — crash-free-sessions
  floor. 99.5% is the common release-health ship line (Sentry's default
  release-health target; above Google Play's ~98.9% bad-behavior floor).
- `--user-threshold 99.0` (`CRASH_FREE_USER_THRESHOLD`) — crash-free-users
  floor, a looser secondary gate (one crashing user with many sessions skews it).
- `--min-sessions 25` (`CRASH_FREE_MIN_SESSIONS`) — below this the rate is not
  trusted and the verdict is `yellow`, not a false green on thin data. For a
  low-volume release, widen `--stats-period` (e.g. `14d`) rather than shipping
  on a handful of sessions.
- `--stats-period 24h` (`SENTRY_STATS_PERIOD`) — lookback window.

Release Health session tracking starts after onboarding when crash reporting is
enabled, and follows later Settings changes. `SentrySessionRotator` is the sole
owner of session starts and ends (all off the main thread: starting after
onboarding/wake, rotating daily, and ending on sleep, opt-out, and Quit); the
SDK's automatic session tracker stays off, while `SentryCrashIntegration` still
closes a crashed session on the next launch. That manual wiring has shipped in
every release since 1.1.72, yet as of 2026-11-29 Sentry shows no session data for
any release, even ones with opted-in users sending crash events. The client
creates and sends sessions (a live `session.current` exists and the envelope
queue drains), so the loss is somewhere after the client: a sessions-category
drop or rate limit, an inbound filter, or the health query. Cause unknown until
someone checks the Sessions category in Sentry Stats. Until then a live run stays
`yellow`/`unknown`. That is the correct safe posture: the gate blocks rather than
false-greening.

## After publishing: new vs previous release

For the first couple of days after a release, compare it with the version it
replaced:

```bash
python3 scripts/ops/release-watch.py --new <version> --old <previous version>
```

It measures both versions over the same window, starting at the new version's
pubDate in the active release feed (`Info.plist` `SUFeedURL`, or a local
`--appcast` snapshot; or `--since <UTC time>`), release builds only.
The pubDate is written when the candidate is built, before it is tested and
published, so pass `--since` with the GitHub release's publish time to keep
release-candidate testing out of the new column. It
puts Sentry crash-free rates, new unhandled issues and missing-dSYM checks next
to PostHog meeting, call-audio and dictation failure rates. Like the gate
above, `unknown` is never green: exit `0` only when every source answered with
enough data and nothing is worse, `1` when something is worse, `3` when a
source failed or there is too little data yet. Rates with fewer than 20 events
(or 25 Sentry sessions) on either side are shown but not judged.

Use `check-crash-free-rate.py` for the single-release ship gate, and
`release-health-card.py` for a one-version snapshot across all installed
builds. `release-watch.py --print-queries` prints the same checks for a
session that uses the Sentry and PostHog connectors instead of tokens.

## Safe While Justin Is Away

These are safe without extra approval:

- docs-only release planning
- read-only release-health checks
- `check-crash-free-rate.py` (read-only Sentry Release Health query)
- `release-watch.py` (read-only new-vs-previous release comparison, above)
- local packaging dry runs that do not publish or notarize for shipment
- draft PRs
- draft release notes clearly marked as not published
- `post-dmg-release-audit.py` in read-only mode

## Not Safe Without Explicit Go

Do not do any of these unless Justin explicitly asks:

- create, edit, publish, or un-draft a GitHub release
- create or push a release tag
- run the final notarized publish path for a user-facing artifact
- replace or upload the live DMG
- upload the signed `appcast.xml` to a public release, or run `scripts/release/freeze-legacy-appcast.py` and push the frozen legacy feed
- run `scripts/release/update-cask.sh` for a public version
- update the Homebrew tap/cask
- deploy website/download changes that point users at a new build
- rotate release, signing, Sparkle, Sentry, Cloudflare, or Homebrew secrets

## Boundary Notes

Sparkle, appcast, Homebrew, and the website are release surfaces, not cleanup
steps. A DMG can exist without being public. A GitHub release can exist without
Sparkle clients discovering it. Homebrew can still point at an older build.

Keep those boundaries explicit in closeouts:

- `artifact`: local build or published DMG
- `Sparkle/appcast`: committed and live feed state
- `Homebrew`: cask version and checksum state
- `website/download`: live route state
- `manual QA`: human/hardware proof state
