# Support

Owns app-wide helpers that belong to no single screen or pipeline: preferences, permissions, storage paths, paste-back, model downloads, agent (MCP) setup, and launch and quit sequencing. Sources/Reliability/ and Sources/Accessibility/ are part of the same module.

## Blocking system APIs

- **`NSRunningApplication.bundleIdentifier` can block** on a synchronous LaunchServices call; it froze the app 5+ s. Read running apps through `RunningApplicationsReader` (a serial background queue).
- **`SMAppService` calls never run on main.** `LaunchAtLoginController` runs them on its status queue; a slow `status` reply froze launch.
- **After sleep, `WakeRecoveryCoordinator` never reuses a failed hotkey recovery**, so the next wake tries again; otherwise both hotkeys stay dead. Speech, Writing and the overlay keep their own wake handling; don't duplicate it here.
- `TranscriptedApp`'s init turns `NSWindow.allowsAutomaticWindowTabbing` off before any window exists, so AppKit never registers its Sidecar device cache (a crash). Keep that ordering.

## Shared files

- The app compiles shared files straight from `Tools/TranscriptedCaptureKit/Sources/TranscriptedCaptureKit/` (`scripts/entrypoints/lib/swiftc-app-args.sh`): `CaptureLibraryPathSafety`, `CustomDictionaryFormat`, `CustomDictionaryTransaction`, `CustomDictionaryRequests`, `AgentActivityLog`, and `LiveTranscriptStorage`. One copy serves the app, the MCP helper and the CLI.
- `CaptureLibraryPathSafety.swift` also exists in `Sources/TranscriptedCore/Services/` (Core is its own module). Keep the two byte-identical; it is the one save-path safety rule (system folders rejected).
- The app writes the dictionary only through `CustomDictionaryPreferences.commit`, and `CustomDictionaryCapacity.fit` keeps a save inside the limits without dropping a saved rule.
- The agent search model pin and its four paths (`AgentSearchPaths`) must match `Tools/TranscriptedMCP/Sources/TranscriptedMCP/EmbeddingConfiguration.swift`.

## Preferences

- **Write `UserDefaults` only on real changes** (`UserDefaultsChangeOnlyWrites`). Every write posts `didChangeNotification` even for the same value, so code that refreshes a flag on window activation or meeting start would loop observers.
- Keep preference keys and notification names stable across releases, or upgrades lose the user's setting.
- Dictation key logic lives in `PhysicalDictationTriggerPreferences`. Don't add keycode checks in UI or capture code.

## Data safety

- **Moving the capture library never loses files.** `CaptureLibraryMigrationPlanner` copies first, skips collisions, and trashes an original only if it's unchanged since the copy and the copy still exists.
- **Never fall back to the default library for an unavailable custom one.** `speakerReviewMeetingsDirectory` takes one configured-root snapshot and creates a missing meetings child without recreating its parent, so an unplugged drive doesn't get a fresh empty library.
- **Audio cleanup stays conservative.** `AudioStoragePreferences` stores only the choice; deletion lives in `Sources/Meeting/MeetingAudioStorageManager.swift`, and Settings asks before switching to a shorter retention.
- **Pinned model downloads are verified before install.** `PinnedModelStore` checks size, GGUF magic and sha256 before moving the file into place, deletes a partial that fails, and holds a `flock` so two app copies don't share a partial. Downloads come from huggingface.co only, and a partial is named for its pin so an older pin's bytes are never resumed.
- **Free up space never removes a model that's in use.** The agent search model goes only while no agent uses it (checked again when removal starts), the meeting titles model only while that feature is off.
- **Quit order matters.** `AppTerminationSequence` stops dictation, then flushes Writing, then the meeting, then pending speaker names and undo-window deletes, then state and the local event flush, all before AppKit hears `true`. Don't reorder it.

## Agents and MCP config

- **The MCP config merge preserves what's there.** `ClaudeDesktopIntegrationInstaller` merges into `mcpServers`: keep existing servers, and back up invalid JSON instead of overwriting it. The direct `~/.claude.json` merge is only a fallback when the `claude` CLI is missing; it writes a `0o600` temp file, checks for a concurrent change before renaming, and keeps a `0o600` backup.
- The helper's `mcp-observability.plist` gets only validated version, channel and revision values, and is removed when analytics is off.
- A new agent gets a detect / isConnected / connect triple in `AgentMCPConnector`, not its own UI logic.
- The agent search model downloads only while an agent is actually in use, never on a timer, and harness launches never count. The automatic download avoids hotspots and Low Data Mode.

## Permissions and audio choices

- Permission checks go through `TranscriptedPermissionAccess`. Meetings need only System Audio Recording and never ask for full Screen Recording; that one belongs to Writing and is deliberately not a `TranscriptedPermissionKind` case, or everyone would get a Screen Recording row.
- `PinnedMicrophoneCapturePreferences` (on by default) records the chosen mic through a Core Audio IOProc on its device ID, because an `AVAudioEngine` input node opens the macOS default input first and flips AirPods into call mode. `MeetingMicrophonePreferences` stays off by default to keep that Bluetooth isolation.
- Apple voice processing (VPIO) can duck other apps' audio, so it stays opt-in through `MicrophoneProcessingPreferences`. The Boost prompt applies it to one meeting only and never saves the mode.

## Paste-back

- `ClipboardRestoringTextPaster` borrows the clipboard, pastes, then restores it. The borrowed item carries the nspasteboard.org `TransientType` marker so clipboard managers skip it.
- A clipboard marked Concealed, Transient or AutoGenerated is never kept for later, and restored snapshots keep those markers so a restored password stays marked.
- The clipboard snapshot is bounded by `clipboardSnapshotReadTimeout`; a stalled promised item must time out, not hang delivery.
- Pending clipboard restores run from `restorePendingClipboardsBeforeQuit()` at terminate, or the user's clipboard is lost on Quit.
- Keep containers (cells, rows, tables, windows, groups, scroll areas) out of `nonTextEntryRoles`: spreadsheet cells and GPU terminals report them for real paste targets, and a wrong entry refutes a paste that landed.
- When a paste isn't confirmed, the wording stays neutral. A slow target may still paste, so never invite a second Cmd+V.
- **`AXManualAccessibility` is set only at dictation start** (`DictationTargetAccessibilityPrimer`), never at paste: a half-built tree during the confirmation wait can refute a real paste or fake a confirmation. Only Auto Enter allow-listed apps, once per pid, off the main actor. VS Code-family editors never get it; they switch to screen-reader mode.

## Launch

- **`SingleInstanceReopenPolicy` has no alert case on purpose.** An app-modal alert can hide behind other windows and block Stop during capture, so a second launch always lands on real controls.
- `AutomatedLaunchEnvironment` is the one check for "this launch is our own harness". Anything that would touch real user state (analytics, Sentry, Sparkle, setup resume, permission probes, preference migrations) checks it.
