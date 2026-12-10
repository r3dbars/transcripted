# Dictation persistence

Owns what happens to a dictation after recording stops: the recovery WAV, the Markdown day files, kept audio, Transcribe again, and the stop and finalize policies. It records no audio; its only STT call is Transcribe again over a saved file, with no `AVAudioEngine` or input node, so AirPods are never opened.

## Rules

- **The only copy of a take must survive.** If checkpoint conversion or writing fails while native audio remains, inference and new capture must not consume or overwrite it. Retry Saving re-enters the stop flow for the same session without starting the mic or pasting. A second Stop must not cancel or overwrite the first checkpoint. Quit waits for finalization and declines visibly when it isn't safe.
- **A failed save always leaves the WAV in recovery.** `saveTranscriptAndRetire` is the one path for a finished take.
- **Text success is not audio success.** Audio may be deleted or repaired only after a synced marker says the text committed. Failed archival keeps the WAV out of the short-take purge and offers Retry Saving Audio, which archives audio only and never appends the transcript again. Launch, Off and expiry must not convert or erase an uncommitted take, and don't guess commitment from a UUID. Sync files and directories before any destructive audio handoff.
- **Write the recovery WAV off the main actor**, and Escape detaches its checkpoint cleanup instead of blocking the main actor on a slow archive.
- **Pending-audio warnings never replace the Copy/Paste recovery controls** or the cap's Paste It action; the text is what the user needs first.
- A failed write-ahead receipt refuses the text commit.
- Deleting a committed pending entry after the Undo window erases its pending audio too, so a retry can't bring it back.
- **A pending-audio receipt targets the original library.** Never loosen it to UUID-only deletion or a silent fallback to a new root.
- **Retention reads the live preference under the one storage-mutation owner**, so a queued old Forever value can't undo Off, and pruning rechecks the window after slow reads so a stale shorter window can't delete audio.
- **Day files are append-only by day**, and every write goes through `DictationTranscriptMutationLock`. Never assume one file per session. A text rewrite changes only the title, counts and body; everything else stays byte for byte. An unknown entry ID or empty text throws and leaves the file alone, and Transcribe again with no words keeps the old text.
- **Always start the save before the Auto Enter keystroke.** The save-after-Auto-Enter order exists only for benchmarking.
- **Empty ASR output is not silence.** After a focused retry, audio with speech-like activity needs recovery, not "No speech heard". Quiet or too-short audio keeps the no-speech flow.
- **A model that never loaded after the stop always offers Transcribe It**, whatever the length, because the wait told the user the recording was safe.
- **The launch purge deletes only unclaimed short WAVs from earlier runs.** Never delete one with retention ownership or an archive intent, one of 30 s or more, or one whose length can't be read. Skip the purge when the single-instance guard is off, since a second copy could delete a file the first is offering.
- Archive code checks names and refuses symlinks and unrelated paths. A same-named different file is never replaced, and the WAV is deleted only after a checked M4A is in place.
- Kept audio may have aged out: resolve through `DictationAudioArchive.resolveURL` and treat nil as normal.
- A Markdown layout change also updates the parser in `Tools/TranscriptedCaptureKit` (standalone tools read these files) and `docs/capture-format.md`. Keep frontmatter keys flat.
