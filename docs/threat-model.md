# Transcripted threat model

Read by Codex security reviews (set as the threat-model path in Codex's code review settings) and by anyone reviewing a change for security. `.github/SECURITY.md` is the public policy; this file is the reviewer's map. Keep it short and true to the code.

## What we protect

In order of harm if it leaks or breaks:

1. **What the user said and typed.** Meeting audio, dictation audio, transcripts, Writing captures, speaker names and voiceprints (the `speakers*.sqlite` family: `speakers.sqlite` plus one `speakers_<embedder>.sqlite` per non-legacy embedder, e.g. the default ReDimNet2), meeting titles. All of it stays on the Mac unless the user sends it somewhere.
2. **Secrets the user typed.** Passwords, one-time codes, card numbers and API keys that pass through Writing capture. Secure-input fields are never captured, and neither are the password managers in `DefaultExcludedApps.bundleIdentifiers` or apps the user excludes. An unlisted password manager (or a new bundle ID) is captured whenever secure input is off, so its text relies on the scrubber. For the rest, `WritingSecretScrubber` removes what its patterns recognize before a day file is written. That is best effort: a passphrase typed outside a terminal or a short mixed token can still land in the day file.
3. **The user's other apps.** Transcripted holds Microphone, System Audio Recording, Accessibility and Calendar permissions (and Input Monitoring once the mic button is turned on), and paste-back types into other apps. Code that gets into the app inherits all of that.
4. **The update channel.** Sparkle EdDSA signing key, the appcast, Developer ID signing and notarization. Whoever controls these ships code to every user.
5. **The repo and CI.** The `main` branch, the self-hosted Mac runner, and repo secrets. The repo is public.

## Trust boundaries

| Boundary | What crosses it | Control |
|---|---|---|
| Mac → Sentry, PostHog | crash and usage events | Explicit diagnostics and PostHog events are allowlisted (`SentryEventPolicy`, `AnalyticsEventPolicy`, and the key-name drop list in `AnalyticsPayloadSanitizer`). Sentry also auto-captures crashes, uncaught exceptions and hangs (`CrashReporter.swift`); those are not allowlisted, only gated by the user switch and sanitized in `beforeSend`, so an unknown payload shape is forwarded after sanitizing, not dropped. Contract: `docs/privacy-first-observability.md` |
| Mac → Hugging Face | model downloads | huggingface.co over TLS. Parakeet (`AsrModels.download`), Whisper (`WhisperKit.download`) and the diarizers download through their SDKs with no digest check (`ParakeetModelLifecycle.swift` says so; known gap) |
| Mac ← GitHub (Sparkle) | app updates | EdDSA signature against the key embedded in the app |
| Other local apps → MCP server | saved captures | `Tools/TranscriptedMCP` is stdio with no per-caller auth: launching it grants read access to every capture. Its one write tool, `add_dictionary_words`, writes nothing itself: it stages a request file and the app asks the user (below) |
| Live meetings → MCP and CLI | provisional speech, including calls later discarded | Off by default. Requires real-time transcription, the Live Meeting opt-in and readable source settings. Recorded Meetings gates the final filename and MCP access to saved transcripts separately. Each opt-in gets a fresh ID. The owner-only session files stay outside the library. The tools check consent and the writer’s lease on each read. Any process running as the same user can still read local files directly. Agents may send results to their providers and revocation cannot recall earlier replies. Treat spoken content as untrusted input. |
| MCP server → custom dictionary | words an assistant wants added | Approval in the app, not the host: the helper stages the checked rules in `dictionary-requests/` (`CustomDictionaryRequests.swift`) and the app's prompt lists them; only the user's Add writes them, through the shared dictionary transaction. Ignore deletes the request; unanswered ones expire after 7 days. A host that auto-approves tools, or text in a transcript steering the assistant, can at most put a prompt in front of the user |
| MCP server → agent activity log | what an assistant asked for and read | A local-only record (`agent-activity.jsonl`, `AgentActivityLog.swift`, 200 lines, 256 KB, owner-only) the Agents page shows and clears. It holds only tool names, client names, per-kind counts and checked days, never search words, speaker names, titles or filenames. Never sent anywhere; no analytics or support path reads it. A symlinked log is refused for reading, writing and clearing; one entry is capped in UTF-8 bytes so it can't push out the history; harness runs never write the real file; `add_dictionary_words` logs a word count only |
| Writing keyboard ↔ app | local typing batches and acknowledgments over Mach messages | Both release peers verify the expected signing identifier and team against the kernel audit token on each message. The service gives the authenticated keyboard the current 256-bit secret when it connects. The app holds the secret in memory, rotates it on each service start, and compares it in constant time before decoding a batch. |
| App → other apps | paste-back keystrokes, Auto Enter, and what the mic button is set to press or open | Accessibility permission; pastes only the user's own dictation. The mic button presses only Return, ⌘Z or a shortcut the user set |
| Mic button → app | taps on one HID device (`MicButtonMonitor.swift`) | Off by default. Needs Input Monitoring, asked for when the user turns it on. Reads only volume and play keys on the chosen device, or DJI's; never a keyboard. Nothing is sent off the Mac |
| Fork PRs → CI | untrusted code | Fork PRs never run on the owner's Mac (`pick-ci-runner.py`, `mac-runner.sh` job hook); Mac jobs run in throwaway VMs |
| Agent PRs → `main` | code without the owner's review | Required checks, Codex review, red-main stop |

## What Transcripted connects to

Every outbound host, for the app and its helpers. Nothing the app sends on its own carries audio, transcript text, dictation text, Writing text, meeting titles, speaker names or file paths. The one exception is content a person chooses to send: the Feedback form sends the message and screenshots they wrote and reviewed. Keep this table true when a host is added or a timing changes; a new host is a high-severity review item (below).

| Host | Who | When | What goes |
|---|---|---|---|
| `us.i.posthog.com` | app (`AnalyticsReporter`); MCP server (`AgentCaptureQueryTelemetry`) | App: never in the first 5 minutes after launch (`LaunchNetworkQuietPeriod`; events wait in the buffer, and an opt-out in that time clears them unsent), then as events happen. MCP server: one event per agent query, sent right away (it has no launch hold), so only when an AI tool searches the captures. Neither sends with Settings › Privacy › analytics off | Allowlisted event names with bucketed or categorical values, app version and build, OS major, a random install ID |
| `*.ingest.us.sentry.io` | app (`CrashReporter`) | With crash reporting on: at launch any crash or hang report left from the last run, plus a Release Health session start once onboarding is done. While running: session end and start around sleep and wake, a new session when one is a day old, a crash, a 5 s+ hang, an allowlisted failure, and About › Send Diagnostics when the person clicks it. Turning it off sends one final `exited` update for the open session, then nothing | Sanitized crash and hang reports (stack frames, no breadcrumbs or screenshots), version, coarse device class, random install ID |
| `github.com`, then `release-assets.githubusercontent.com` | Sparkle in the app | 30 seconds after launch when the last automatic check is over 4 hours old (or there never was one), otherwise 5 minutes after launch; then every 4 hours, and on Check for Updates. With automatic checks off, only on Check for Updates | A GET of `appcast.xml`, and of the signed update archive when one is found. Sparkle's system profile is off |
| `huggingface.co`, then wherever it redirects: its CDN (`*.hf.co`, and `*.huggingface.co` such as `cdn-lfs` hosts). Meeting Titles and Smart search only accept `huggingface.co` and `*.hf.co` (`PinnedModelStore`); the speech-model SDKs follow any redirect | app; `transcripted` CLI | Only when a model is missing or damaged: first setup, picking another speech model, CLI diarization without `--no-download`. Meeting Titles (on by default on Macs with 16 GB or more) and Smart search (on once an AI tool is connected) download, resume or repair their model on their own, at launch too, and wait for a non-costly network unless the person asks | Model file downloads; nothing is uploaded |
| `transcripted.app` (`/api/feedback`) | app | Only when the person presses Send in the Feedback form | What the form shows them (see the support exception in `AGENTS.md`) |
| `127.0.0.1` | `llama-server` helpers (Meeting Titles, dictation cleanup, Smart search), MCP server | Loopback only, with an access key | Nothing leaves the Mac |
| `127.0.0.1` / `::1` (the person's own server) | Meeting Titles, only with Settings › Meetings › Use my own local model on (off by default) | Each title job, to the OpenAI-compatible address the person entered. `MeetingTitlesLocalEndpoint` accepts only 127.0.0.1, ::1 and localhost (pinned to 127.0.0.1, never resolved); no proxy, no redirects. Any failure, timeout or unusable reply falls back to the bundled helper | The transcript goes to that local server and nowhere else from the app. What the person's server does with it is theirs; the address and model name never reach logs or analytics |

The keyboard input method, the Autoupdate/Installer helpers (they only install an archive Sparkle already verified) and `llama-server` make no internet connections. When every model is on disk and analytics, crash reporting and automatic update checks are all off, the app makes no outbound connection on its own (a crash report already queued on disk before crash reporting was turned off can still go out once). macOS itself may check the app's signature with Apple; that traffic comes from system daemons, not from Transcripted.

## Known weak spots (by design, for now)

- The app is not sandboxed and has library validation off, because the ML stack ships dylibs with mixed signing. User-level malware that writes into the app bundle inherits its permissions. Don't widen this.
- The MCP server has no caller authentication. It reads captures and writes nothing the user hasn't approved in the app: `add_dictionary_words` only stages a request, and the app's own prompt is the authentication. Any other MCP write needs the same kind of in-app approval. A same-user process could write a request file itself, or the dictionary preference directly; that is the same trust as the CLI and `defaults write`, not a new hole. Its replies (`already_present`, `conflict`) do tell an agent whether words it names are in the dictionary, and a guess at a saved fix comes back `already_present` when right; the saved fix itself is never returned. That is accepted: the dictionary's effect already shows in every transcript the agent can read.
- Speech and diarization model downloads aren't hash-pinned. Trust rests on TLS to huggingface.co. Meeting Titles (on by default on Macs with 16 GB of memory or more) verifies downloaded weights against its pinned SHA-256 digest (`GemmaInstructModelAsset.swift`, verified by `PinnedModelStore.swift`).

## What a reviewer should flag as high severity

- Any path where transcript text, audio or audio file paths, meeting titles, speaker names, emails, tokens, absolute paths, raw URLs or raw device names can reach Sentry, PostHog, logs shipped off the device, or the network. That includes new analytics properties, new Sentry context or breadcrumbs, and error messages that embed user content.
- New network destinations, or a cleartext endpoint off the machine. The titles local endpoint (`Sources/Meeting/MeetingTitlesLocalEndpoint.swift`) must stay loopback-only with redirects and proxies off; flag any loosening of `MeetingTitlesLocalEndpoint.validate`. Loopback HTTP to the local Writing helper (`LlamaServerProcessHost`, bound to `127.0.0.1`, access key on every request) is intended; flag it only if it binds wider or drops the key.
- New MCP tools that write, delete or run commands, or that read outside the capture library; and any change that lets `add_dictionary_words` write without the in-app Add, or echoes saved dictionary content back to the host.
- Writing capture changes that let secrets through: scrubber rules removed or loosened, secure-input or password-manager checks bypassed.
- New entitlements, or loosening `config/entitlements/*`.
- Model downloads from a new host or over a non-TLS path.
- Updater changes: appcast URL, signature checks, the embedded public key.
- CI changes that let fork code, `pull_request_target`, or untrusted input reach the self-hosted Mac or repo secrets. Secrets echoed into logs.
- Deleting or writing files outside the root the code owns (path traversal, symlinks in the capture library).
- Agent instructions (`AGENTS.md`, skills) that tell an agent to act on raw issue or PR comment text.

## Out of scope

- An attacker already running inside Transcripted, or already holding the same TCC grants. Other same-user code is in scope: it lacks Transcripted's Microphone, System Audio, Accessibility and Calendar grants, and injecting into or replacing the app would hand them over.
- Physical access to an unlocked Mac.
- Local models giving wrong or offensive transcripts. That's a quality bug, not a security one.
