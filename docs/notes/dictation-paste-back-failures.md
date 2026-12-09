# Dictation paste-back failures, December 1–8, 2026

The active local reliability log contains 12 retryable paste-back failures from December 1 through December 8 (America/Chicago). The counts use the app version and outcome fields, plus the bounded failure tags.

| Recorded failure | Rows | App versions |
| --- | ---: | --- |
| `clipboard_snapshot_incomplete` / `changed` | 9 | 1.1.79, 1.1.80, 1.1.81 |
| `clipboard_snapshot_incomplete` / `unreadable` | 1 | 1.1.77 |
| `fallback_clipboard_recovery_unverified` | 2 | 1.1.80, 1.1.81 |

The `changed` tag means Transcripted refused to borrow a clipboard it could no longer vouch for. The tag covers a changed pasteboard generation during snapshotting, a generation change before a focus-change manual copy, and a reentrant snapshot refusal. The log does not distinguish those cases or identify the writer. A clipboard manager rewrite is plausible. The single `unreadable` row predates #2705, which lets an ordinary unreadable or timed-out representation through when the existing safety policy allows it. There were zero retryable snapshot rows tagged `timeout` in this window.

The two unverified-recovery failures happened after paste dispatch. The fallback could have encountered changed clipboard data or failed to verify its own plain-text write. The reliability packet lacks `clipboard_fallback_state`, so neither row identifies which happened.

The 11 delivery rows on 1.1.82 include nine recorded as `success` and two as `degraded_success` (copied with `target_confirmation_mode=none`). This version includes #2705. Its two copy fallbacks carry neither a snapshot refusal nor a copy reason, so they cannot establish why the warning appeared or whether the destination eventually pasted. The `success` count includes likely pastes.

There is no runtime patch. To distinguish the remaining causes, reproduce with a fictional copy in an isolated macOS session and compare the clipboard generation checks, post-dispatch read evidence, focus status, and fallback state. Those signals can be inspected without capturing clipboard contents. Retrying the paste or trusting an unverified result could overwrite a newer copy, paste twice, or send text through Auto Enter before insertion is confirmed.
