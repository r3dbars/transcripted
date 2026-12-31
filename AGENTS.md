# Transcripted agent guide

The one set of rules for every coding agent (Claude, Codex, or other). Agent docs are `AGENTS.md` only, here and in a few folders that carry rules of their own; Claude Code reads them natively. Don't add a `CLAUDE.md` or `CLAUDE.local.md`: Claude Code would read it instead of this file.

Transcripted is a macOS 26+, Apple Silicon menubar app: dictation with paste-back, meeting capture (mic + system audio) with local transcription, imported audio and video, and Writing. Everything it captures is saved as agent-readable Markdown on disk.

## Build and check

```bash
bash build-deps.sh        # prebuilt audio libraries; once per worktree, --force after touching Sources/TranscriptedCore/
bash build.sh --no-open   # the app, as you'd run it
bash check.sh             # the app build plus every kept test; `fast`, `packages` or `app` runs one part
bash build-beta.sh '' <name>   # distribution build (see Releases)
```

- Reuse deps before rebuilding them (`build-deps.sh` takes 10+ minutes). Another worktree's deps match when its `deps-libs/.build-deps-stamp` `dependency_inputs_sha256=` equals `bash -c 'source scripts/entrypoints/lib/deps-staleness.sh; dependency_input_digest'` here. Then copy all four `deps-*` folders and `touch deps-libs/.build-deps-stamp`.
- Don't rebuild a running app: `build.sh` and `build-beta.sh` delete `build/Transcripted.app` first, and the owner often runs the app from a worktree's `build/`. Both refuse while it runs.
- The fast tests and the two smokes compile hand-kept source lists (`APP_SOURCES` in `scripts/entrypoints/run-tests.sh`, `scripts/entrypoints/lib/shared-smoke-sources.sh`, `SWIFT_SOURCES` in `scripts/entrypoints/run-e2e-smoke.sh`). A new file a test needs goes there; the app build finds its own sources.
- Tests check a promise through inputs and outputs: never read `Sources/` as text, never assert wall-clock time. Fix a flaky test the same day; never retry until green.
- Shell is zsh on macOS: quote globs, and there's no `timeout`. macOS `/bin/bash` is 3.2.
- No Swift toolchain (Linux, cloud): never say a Swift change was built or tested until CI ran on that exact head.
- Turn on the git hooks once per clone: `git config core.hooksPath .githooks` (commit credit and the private denylist guard).
- Grok Build / throwaway CI: pin Xcode 27.2 (`.xcode-version`), Rust 1.99.0, and the root-owned `/Library/TranscriptedCI/throwaway-ci-vm` marker so launch smoke can run. SwiftPM must not pop the GitHub keychain prompt (`scripts/ci/prepare-macos-ci.sh`). See `docs/grok-build-ci.md`.

## Rules that always apply

Owner-approved support exception (2026-10-25): the Feedback form may send the message a person writes, their optional reply address, screenshots they explicitly select and review, and optional version/OS/build diagnostics plus up to three sanitized failure-log categories to the fixed Transcripted support endpoint. Nothing is captured or attached without selection/consent. Keep this payload out of analytics and logs; never include capture-library content or raw logs. A Send action is required after review.

- **Keep the product surface.** Simplification must not delete, hide, or bury: automatic meeting detection and its record / dismiss / remind flow; the Speakers directory with review, rename, merge, and delete; per-app dictation Auto Enter; model-cache inspection and cleanup; right-clicking the status item (it opens the same popover as a left-click); retained meeting-audio playback (clicking a row's time plays from there; the transcript follows playback and pauses auto-follow when the reader scrolls). Changing any of these needs the owner's approval.
- **Local-first and private.** Never send or log raw transcript text, audio references, meeting titles, speaker names, emails, tokens, absolute paths, or raw device names off the device. Opt-in writing capture (`Sources/Writing/`) stays strictly on this Mac in secret-scrubbed Markdown day files, never in analytics or logs.
- **Telemetry keys are dropped by substring.** The sanitizers silently drop any key containing `audio`, `error`, `file`, `name`, `path`, `speaker`, `text`, `title`, `token`, `url` and more, so `start_profile` never arrives. A new analytics event changes `Resources/analytics-events.psv` and the policy and sanitizer together; see `Sources/Observability/AGENTS.md`.
- **`Sources/TranscriptedCore/` is a library.** `build.sh` links it from the prebuilt archive, never compiling it into the app target. `Sources/Meeting/` is the only module that may use all of it; other folders use only its logging, frontmatter, language and speaker value types (Speech also its mic primitives). `Sources/Speech/` owns dictation STT; meetings reuse it through `Sources/Meeting/MeetingSTTAdapter.swift`.
- **CoreAudio real-time callbacks:** no I/O, locks, allocations, or ObjC calls inside them. Deep-copy buffers before any async hop. Session controllers and UI state are `@MainActor`; capture internals use `DispatchQueue` + `NSLock`. The riskiest code is meeting stop ordering and the AirPods-sensitive engine touch in `Sources/TranscriptedCore/Audio/Audio+CaptureLifecycle.swift` and `Audio+MeetingInputGraph.swift`: read the whole file and its folder's `AGENTS.md` first.
- **AirPods.** A fresh `AVAudioEngine`'s `inputNode` binds the macOS default input before you can pin a device; if that's AirPods, they flip into call mode and the audio garbles. Every AirPods garble bug so far came from this. Any code that builds an engine or touches `inputNode` must say what happens with a Bluetooth headset as the default input. Read `Sources/Speech/AGENTS.md` first.
- **Never block the main thread** with disk, network, model work, `NSRunningApplication.bundleIdentifier`, `SMAppService` or EventKit calls; each one has frozen launch or Settings before. See `Sources/Support/AGENTS.md`.
- **Harnesses never touch real user state.** Automated launches go through `AutomatedLaunchEnvironment`. Scripts and tests don't write to the real capture library or prefs. Anything that deletes checks the path is under the root it owns first. Use `TRANSCRIPTED_DISABLE_FILE_LOGGER=1` when running binaries directly.
- **Owner's commit credit.** When an agent commits work for Justin, use `r3dbars <r3dbars@users.noreply.github.com>` as the Git author and committer. Do not add AI `Co-authored-by` trailers (`.githooks/commit-msg` and `pre-push` reject them). Keep independent human contributors' credit intact.

## Landing work

Work done for Justin lands straight on main: `git fetch origin main`, rebase onto `origin/main`, `bash check.sh`, then `git push origin HEAD:main`. If the push is rejected because main moved, rebase and run `check.sh` again; never force-push. Outside contributors still need a PR with green `build-and-test` and `repo-hygiene`. CI checks main after the push, so a red main is everyone's top priority: the session that broke it fixes it forward or reverts its own commit. Meaningful code still gets an independent review of the diff before the push.

A clean text merge isn't a working merge: a new enum case missing from another branch's `switch` or a renamed helper still compiles in neither. When two branches touch the same file, let CI build the merged result.

## Review guidelines

Report as high severity: anything that can send or log off the device what "Local-first and private" forbids (new analytics properties, Sentry context, error strings with user content; the security map is `docs/threat-model.md`); I/O, locks, allocations or ObjC calls in CoreAudio real-time callbacks, a buffer used after an async hop without a deep copy, or a new engine or `inputNode` use that doesn't say what happens with AirPods; slow work moved onto the main actor; a hidden behavior change in a change titled as cleanup; removed product surface; a test or script that can write to real user data or delete outside its own root. Don't report naming or formatting preferences, comment wording, or speculative refactors.

## Releases

Read `docs/release-packaging.md` and `docs/sparkle-updates.md` before changing the release flow. Don't publish, tag, notarize for shipment, or update the appcast, Homebrew or the website unless Justin says to do that exact thing. Shipping builds come from the Release Candidate workflow (`.github/workflows/release-candidate.yml`): an unsigned build job with no secrets, a `release`-environment job that only signs, notarizes and builds the feed, then a verify job. A local `build-beta.sh` makes un-notarized test DMGs only. Use `build-beta.sh`, not `build.sh`, for builds that go to other machines. Tag the workflow's `source_ref`.

- The Sparkle feed is the latest release's `appcast.xml` asset. `docs/appcast.xml` is the frozen legacy feed that installs older than the new feed still read from main: never change it (`repo-hygiene` checks its hash).
- After publishing, `bash scripts/release/update-cask.sh <version>` and commit `Casks/transcripted.rb` for Homebrew. Keep `SUFeedURL` and `SUPublicEDKey` in `Info.plist` matching the real feed.
- `Resources/THIRD_PARTY_LICENSES.md` is the only notice file the app ships: anything newly bundled needs its entry there.
- The transcripted.app website is a separate repo, `r3dbars/transcripted-webapp` (clone at `~/transcripted-webapp`).

## Storage

App state lives under `~/Library/Application Support/Transcripted/`, with saved meetings and dictations in `captures/`. Users can move the capture library (`transcriptSaveLocation`); state, cache, logs, and temp files stay put. Full map: `docs/storage-paths.md`. The saved Markdown format is `docs/capture-format.md`.

## Voice

Write like a real person texting a friend, not a presentation. Short, direct sentences; vary the rhythm. Casual connectors ("so", "anyway", "also") are fine. Say plainly when something is unclear. No marketing speak, no "dive into" or "let's explore", no piles of adjectives. Normal capitalization. Relaxed but clear.
