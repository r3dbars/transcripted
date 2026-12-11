# Transcripted Keyboard

This folder is the capture-only IMKit input method for "Save my writing", its own process and bundle. Writing rules live in `Sources/TranscriptedWriting/AGENTS.md`.

## Rules

- **The keyboard never writes user text to disk.** It sends events to the app, and the app owns every disk write.
- **Capture-only pass-through.** Never draw marked text and never consume keys: `handle(_:client:)` always returns `false`. Stop capturing at once under Secure Event Input, in password managers (`DefaultExcludedApps`), on modifier shortcuts, and while paused.
- **Key callbacks stay cheap.** `PersonalHistoryCapture` only snapshots consent and scope and enqueues; delivery runs async. A slow key callback lags typing in every app.
- **A stale caret doesn't break the segment chain.** Only a real caret jump does, as judged by `PersonalHistoryCaretContinuity`; otherwise saved entries split or Backspaces get lost.
- **The connection name must match.** The name `main.swift` passes to `IMKServer` must equal `InputMethodConnectionName` in `Info.plist`, or the input method never connects.
- **Core imports stay behind `#if canImport(TranscriptedWritingCore)`.** The bundle build compiles Core into the same module as these files.
