# TranscriptedCaptureKit

The shared, dependency-free library behind the CLI, the MCP server and QA: capture-library resolution, capture Markdown parsing, the agent activity log, and the custom dictionary rules. Don't re-inline any of it in a tool; the copies drifted before.

## Rules

- **Shared files.** `CaptureLibraryPathSafety.swift`, `CustomDictionaryFormat.swift`, `CustomDictionaryTransaction.swift`, `CustomDictionaryRequests.swift`, `AgentActivityLog.swift`, and `LiveTranscriptStorage.swift` are compiled straight into the app target from here (`scripts/entrypoints/lib/swiftc-app-args.sh`), so they stay macOS-App-compatible with no `Sources/Support/` duplicates. `Sources/TranscriptedCore/Services/CaptureLibraryPathSafety.swift` is the one remaining synced copy — keep it byte-identical with `CaptureLibraryPathSafety.swift` in the same change.
- **The dictionary is append-only.** Every write in any process goes through `CustomDictionaryTransaction` (lock, fresh read, append, read back). Never edit or delete rules, never write a rule from the MCP path, and never log the words. The lock fails closed with a timeout so nothing hangs on a stuck holder.
- **Tests use a throwaway dictionary.** `CustomDictionaryLocation.resolve` only pairs the app's domain with the real Application Support folder and refuses it whenever a harness key is set; a test domain must start with `test.` and gets a temp folder. Don't weaken this.
- **Replies never include an existing rule's fix.** It can be a private name.
- **The agent activity log never leaves the Mac.** Every write is a locked read-prune-rewrite through an owner-only temp file; a failed read fails the write instead of wiping the log. Readers and `clear` refuse symlinks. The lock can wait, so callers use their own queue.
- **Parsers never write** and take content, not filesystem opinions.
- **Writing files are classified first** (`Writing_` or `capture_type: writing_day`), so a writing day file never reads as a meeting, even in a flat folder.
- **Legacy folders count only when they hold capture Markdown**, and the root is symlink-resolved before enumeration; the CLI and MCP drifted here before.
- **Guard caller filenames.** `CapturePathSecurity` blocks traversal, symlink escape and out-of-root paths; the CLI and MCP wrappers must keep using it.
- **A dictation's `Audio:` file may be gone** (retention can delete it), so never assume it exists.
- **Stay dependency-free**, and don't add this package as a SwiftPM link dependency of the app target (only the shared files above compile straight into the app).
