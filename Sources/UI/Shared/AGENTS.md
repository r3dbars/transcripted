# UI/Shared module

Module `UIShared` in `.agents/modules.json`. Parent: `Sources/UI/AGENTS.md`.

## Owns

Presentation and library services that more than one surface uses: Home and Dictations (scanning, metadata cache, rename, deletion, Undo), meeting-audio and speaker-clip playback, the dictionary past-meeting fix, first-run state, support and feedback actions, and the shared design tokens.

## Public surface

`DesignTokens`, `TextRole`, `TranscriptedButtonStyle`, `LibraryTokens`, `MenuTokens`, `RecentMeetingsScanner`, `RecentMeetingMetadataCache`, `RecentMeetingItem`, `HomeMeetingPreviewContent` and the Home preview types in `HomeMeetingPreviewFormatter.swift`, `SpeakerReviewSamplePolicy`, `MeetingAudioPlayback`, `MeetingAudioArchiveResolver`, `SpeakerClipPlayback`, `SpeakerReviewQueueScanner`, `HomeMeetingRename`, `HomeMeetingDeletion`, `HomeMeetingRowActionTargets`, `CaptureUndoManager`, `OwnFileResolver`, `DictionaryPastMeetingFix`, `AccessibilityDisplayPolicy`, `FirstRunExperience`, `FocusOrderContract`, `MeetingPillFinishPresentation`, `FeedbackIssueBuilder`, `SupportEmailDispatcher`.

## May depend on

Meeting, Dictation, Speech, Support, Observability, and Core's `core-vocab` tier. Not AppState, UISettings, UIOverlay or UIMenuBar: those sit above this module. `.agents/modules.json` is the source of truth; `python3 scripts/dev/check-module-boundaries.py --explain <file>` prints it.

## Files

Scanning and cache:

- `RecentCaptureScanners.swift` holds the capture value types (`RecentMeetingItem`, audio health, speaker status) and the recent-captures loading. `RecentMeetingsScanner.swift` loads recent meeting transcripts plus retained audio for Home and builds the full-library rows for the Meetings search (`loadSearchIndex`). Today uses the bounded `loadTodayIndex` path; its partial rows never populate the full speaker-search cache.
- `RecentMeetingMetadataCache.swift` is a SQLite cache of derived meeting-row metadata keyed by transcript path and validated by mtime and size, so a warm refresh skips re-parsing every transcript.
- `HomeCaptureRefreshObserver.swift` turns `.meetingCaptureArtifactsDidChange` into a callback so Home reloads transcript and audio URLs after background recompression or a rename.
- `HomeMeetingPreviewFormatter.swift` builds preview content and staged speaker-correction and naming plans for the Home expansion.
- `SpeakerReviewSamplePolicy.swift` picks one transcript turn per voice and the retained-audio range that belongs to that same turn, so Home "Who is this?" quotes and Speakers retained-audio playback describe one segment. When only the mixed recording is kept, it skips turns that file cannot isolate. A saved profile clip plays instead when it exists; its quote is the sidecar next to the wav, and only when that sidecar still matches the wav.
- `SpeakerReviewQueueScanner.swift` loads queued speaker-review items for the people settings and review flows. A voice group's quote is the newest meeting's own quote, never an older meeting's line next to newer audio.

Changing saved meetings:

- `HomeMeetingDeletion.swift` is the deletion service for Home rows. Planning and reversible Trash/Undo run off-main through the transcript-update serializer so a background rewrite can't resurrect a deleted transcript. It also cleans the legacy summary sidecar and retained audio, checks for stale rows, and refuses while a retranscription is active. It does not delete a person's saved voice-sample clip; that file belongs to the profile, not the meeting.
- `HomeMeetingRename.swift` renames an app-owned meeting from the row's ⋯ menu: rewrites `title:` frontmatter and the body heading, then moves transcript, retained audio and legacy sidecar to the canonical `YYYY-MM-dd <title>` stem through `MeetingArtifactRenamer`.
- On-device meeting titles: `RecentMeetingsScanner` reads the `ai_*` keys into `RecentMeetingItem.titles` (`MeetingTitlesFields`, Meeting module), cached with the row. Show `displayTitle` (Rename wins, then the on-device title, then `title:`); keep passing `title` (the saved `title:`) to Transcribe again and rename bookkeeping. `summaryLine` and `summary` are there for a later layout. `HomeMeetingRename` marks the file `title_set_by_user: true` so the on-device title never stands in for a name the person chose.
- Starring writes `starred: true` through `MeetingStarFrontmatter` (Meeting module), under the transcript-update serializer and only for app-owned meetings. Star actions carry a stable capture UUID and resolve it uniquely inside the current authorized meetings folder; stale paths never authorize a different capture. `RecentMeetingsScanner` reads it into `RecentMeetingItem.isStarred`; the identity schema invalidates older cached rows once so mutations always carry a capture UUID.
- `CaptureUndo.swift` is "delete now, offer Undo for a few seconds" (6 s grace window), used by Home and Dictations instead of confirm dialogs. It performs and reverses the move or rewrite and keeps the grace bookkeeping. A delete's off-main finishing work (`makePermanent`: kept dictation audio, a meeting's dictionary backups) is tracked, and Quit makes any delete still in its window permanent and waits for that work (`finishPendingForTermination`, a step of `AppTerminationSequence`).
- `DictionaryPastMeetingFix.swift` applies a Settings dictionary correction to saved meetings with the live-transcription matcher (longer rules win). Only spoken turns between `## Transcript` and the next section change: never frontmatter, title, labels, timestamps, trailing notes or summaries, links, paths or code. Each original is backed up under `state/dictionary-fix-backups/` before writing (kept 3 days, pruned at launch, dropped when the meeting is deleted or goes missing); it keeps creation dates, writes through the serializer, and undoes only files nobody changed since. Meetings are found by file name in the current meetings folder, so a moved library keeps its Undo; busy meetings keep their backups so Undo can retry. The backup store and the per-file text cache are in `DictionaryPastMeetingBackupStore.swift`.
- `MisheardWordFix.swift` backs the transcript's right-click "Fix spelling…": it saves the rule through `CustomDictionaryApproval` (the locked Corrections write), then fixes the open meeting, and every other saved meeting only when asked, through `DictionaryPastMeetingFix` (backed up, serialized, meetings folder only; one-correction `scan(entry:)` for the preview). `heardWord` takes the AppKit selection range and offers only whole words; `plan` refuses lowercase-only and common-word rules and stores a capitals-only fix as the bare term while still rewriting the heard spelling. Its copy is `MisheardWordFixCopy`. It never logs or reports the words, and never touches the clipboard.
- `OwnFileResolver.swift` is the one resolver for Home and meeting own-file access. It tolerates drift after a scan (WAV to M4A recompression, rename) for reveal, open, read and play, and fails loudly instead of dead-clicking. `HomeMeetingRowActionTargets.swift` resolves the reveal-in-Finder targets for row menu actions.

Playback:

- `MeetingAudioPlayback.swift` is the `AVAudioPlayer`-backed play/pause/resume/seek-from-timestamp controller. Its playhead ticks ten times a second on `MeetingAudioPlaybackClock` (its `clock`), apart from the play/pause state every play button observes, so a tick wakes only views that follow the playhead. The playing meeting is matched by its audio folder as well as its file paths, so recompression after save doesn't drop it mid-play (`MeetingAudioPlaybackLoadingPolicy.swift` picks which kept file and source a request opens); `MeetingAudioArchiveResolver.swift` finds the retained audio that belongs to a transcript; `SpeakerClipPlayback.swift` plays persisted speaker sample clips. A profile clip is read once: the sidecar quote is checked against those bytes, then `NSSound` plays the same `Data`, so a replace mid-play cannot pair a new quote with the audio that already started. Retained-audio ranges stream through `SpeakerRetainedAudioPlayer` (`AVPlayerRetainedAudioPlayer` in production); each start or stop bumps a generation so a superseded seek or late end callback can't stop or restart the current sample, and tests drive a fake player on a virtual clock instead of a real `AVPlayer`.

Presentation, tokens and support:

- `DesignTokens.swift` is the one source for the look: paper, ink, hairline, fills, live green, attention, danger, stream colors (SwiftUI and `NS` twins), radii (6, 12, pill), the six `TextRole`s (all native SF Pro system font, no bundled fonts) and `.transcriptedRootTint()`. `DesignButtonStyles.swift` has the three buttons (`.transcriptedPrimary`, `.transcriptedSecondary`, `.transcriptedQuiet`). `LibraryTokens.swift` (main-window names) and `MenuTokens.swift` (the AppKit popover; dynamic layer colors re-resolve through `NSView.menuResolvedCGColor(_:)`) are names over those values; the island's `NotchIslandPalette` reads them too, while its geometry and motion stay in Overlay. Usage: `docs/ui-tokens.md`.
- `AccessibilityDisplayPolicy.swift` honors Reduce Motion on overlay and Settings surfaces. `FocusOrderContract.swift` is the single source for Tab order of the popover and settings sidebar.
- `MeetingPillFinishPresentation.swift` is the copy and timing for how a meeting finishes (transcribing percent, "N more waiting", saved dwell, when the error state offers Open). `FirstRunExperience.swift` is first-run menu and onboarding state and CTA copy.
- `AgentConnectionGuide.swift` is the starter prompt, folder paths, and portable meeting bundle copy for agent connect. `SystemAudioPermissionRevalidator.swift` revalidates System Audio Recording for the Settings shell, with an in-flight guard per call site; onboarding owns its own Check action.
- `FeedbackIssueBuilder.swift` builds sanitized support payloads. `SupportEmailDispatcher.swift` hands off to Mail with an explicit failure fallback; callers keep the draft on failure, and the support address is copied only on request.
- `FeedbackSubmissionClient.swift` sends an explicitly reviewed support report to the fixed HTTPS endpoint; `FeedbackAttachment.swift` bounds selected images and re-encodes them without original metadata. User-selected support content never enters telemetry or logs. See the root's owner-approved support exception.

## Tests

`bash run-tests.sh --filter HomeMeeting`, `--filter CaptureUndo`, `--filter FocusOrderContract`, `--filter RecentCaptureScanners`, `--filter OwnFileResolver`, `--filter FeedbackIssueBuilder`. Others are named for their file (`MeetingAudioArchiveResolverTests`, `MeetingPillFinishPresentationTests`, `FirstRunExperienceTests`, `AgentConnectionGuideTests`, `HomeCaptureRefreshTests`).

## Rules

- **One path to change a saved meeting.** Deletes, renames, Undo and rewrites go through `HomeMeetingDeletion`, `HomeMeetingRename`, `CaptureUndo` and the transcript-update serializer. Anything that deletes checks the path is under the capture library first.
- **Retained meeting-audio playback stays** (root `AGENTS.md`): clicking a row's time plays from there; the unified transcript follows playback and pauses auto-follow when the reader scrolls (owner-approved 2026-11-27).
- **Own files resolve through `OwnFileResolver`.** Don't cache a scanned URL past a refresh; files get recompressed and renamed in the background.
- **Nothing here sends transcript text, titles, speaker names or paths off the device.** The privacy-safe support summary is `Sources/Observability/SupportDiagnosticsBundle.swift`.
- **Swift concurrency.** Constants used off the main actor are `nonisolated static let`; off-main work goes through a continuation over GCD (see the parent's census note).
