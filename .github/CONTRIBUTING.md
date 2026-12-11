# Contributing to Transcripted

Transcripted is a local Mac app that turns meetings, dictation, and (if you
turn it on) your writing into plain Markdown files people and AI tools can both use.

- Coding agents start with `AGENTS.md`.
- Questions or ideas? Start a thread in [GitHub Discussions](https://github.com/r3dbars/transcripted/discussions).

In public docs and user-facing copy, prefer concrete present-tense claims about
what the product does today.

## Setup

You need macOS 26+, Apple Silicon, and Xcode 26 or later (`build.sh` compiles
the app icon with `actool`, which the command line tools alone don't include).

```bash
git clone https://github.com/YOUR_USERNAME/transcripted.git
cd transcripted
bash build-deps.sh        # prebuilt audio libraries, once
bash build.sh --no-open   # the app
bash check.sh             # the app build plus the tests
```

On first launch, models may download from Hugging Face if they are not already
cached locally. `build.sh` is the real app build (raw `swiftc`); `Package.swift`
exists for the `TranscriptedCore` and Writing package tests.

## Where things live

| Area | Directory |
|------|-----------|
| App shell and state | `Sources/App/` |
| Dictation | `Sources/Speech/`, `Sources/Dictation/`, `Sources/Capture/` |
| Meetings | `Sources/Meeting/`, and the meeting library `Sources/TranscriptedCore/` |
| Writing | `Sources/Writing/`, `Sources/TranscriptedWriting/`, `Sources/TranscriptedKeyboard/` |
| UI | `Sources/UI/` (`Overlay/`, `MenuBar/`, `Settings/`, `Shared/`) |
| Paths, permissions, preferences, paste | `Sources/Support/`, `Sources/Accessibility/` |
| Logs, crash reports, analytics, updates | `Sources/Observability/` |
| MCP server, CLI, capture parsing (bundled in the app) | `Tools/TranscriptedMCP/`, `Tools/TranscriptedCLI/`, `Tools/TranscriptedCaptureKit/` |
| Build and release scripts | `scripts/` |

## Rules worth knowing

- Saved artifacts are a contract: keep the Markdown, frontmatter, storage paths
  and the `mcp-directories.json` manifest stable (`docs/capture-format.md`,
  `docs/storage-paths.md`).
- CoreAudio I/O callbacks run on real-time threads: no I/O, locks, allocations
  or ObjC calls there, and deep-copy buffers before any async hop. Session
  controllers and UI state are `@MainActor`.
- Nothing personal leaves the Mac: no transcripts, titles, names, paths or
  tokens in analytics, crash reports or logs.
- Tests check a promise through inputs and outputs. A new `Tests/FooTests.swift`
  exposes exactly one top-level `testFoo()` entry; files it needs from
  `Sources/` go in the runner's source list.

## Pull requests

1. Branch from `main` (`feat/`, `fix/`, `docs/`, `refactor/`).
2. Build without warnings and run `bash check.sh`.
3. Keep PRs focused, and explain what changed and why.
4. Call out privacy, storage-path, or migration implications.

## Reporting bugs

Open a GitHub issue with your macOS version, steps to reproduce, expected vs
actual behavior, whether it affects dictation, meetings or agent artifacts, and
relevant lines from `~/Library/Application Support/Transcripted/logs/debug.log`.
