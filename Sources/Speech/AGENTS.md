# Speech

`Sources/Speech/` owns dictation speech-to-text and the dictation mic: `STTRouter`, `ParakeetEngine`, `WhisperEngine`, the pinned-mic path, default-input monitoring, the borrowed meeting mic, the dictation muffle and `DictationSession`. Meetings reuse the router through `Sources/Meeting/MeetingSTTAdapter.swift`.

## AirPods and the default input

- **Say what happens with AirPods in every change**, even if it's "unchanged, moved only". Opening a Bluetooth headset's input stream flips AirPods into call mode and the audio garbles. A passing policy test isn't proof on real AirPods.
- **Never write the Mac-wide default input per session** (`kAudioHardwarePropertyDefaultInputDevice`). Mic choice binds only the app's own AUHAL via `applyPreferredDictationInputDevice`. The old write/restore flip-flopped the AirPods route, added ~400 ms to every start, and broke `PersistentDictationInputController`. Its writes are the only legitimate ones, and they go through `DefaultInputDeviceMonitor.shared.setDefaultInputDevice(_:)` so they're recognized as self-writes.
- **Never add another direct listener on the default-input property.** Subscribe to `DefaultInputDeviceMonitor`. Its listener add runs off main: at launch it's the app's first CoreAudio call.
- **Don't touch `inputNode` until the key press.** The pinned path records through Core's `PinnedMicrophoneCapture` and never creates the engine's input node unless Apple voice processing is requested. Building or replacing an idle engine must not read `inputNode`, or a Bluetooth default input gets pulled into call mode early.
- **A Bluetooth headset that is the macOS input is skipped for dictation** unless the mic choice is "Same as macOS Sound settings". Engine prewarm and readiness recovery are skipped while it's the macOS input. The meetings-only "use system input" preference never applies to dictation: following it put dictation back on the headset mic.
- **Idle readiness must not leave `AVAudioEngine` running.** The macOS mic indicator stays lit.
- **`PersistentDictationInputController` writes only while external mic capture is idle.** Unknown activity defers the write; skipped restoration keeps its recovery marker. Its route reads and Mac-wide input write run off main on a timed worker; a timeout counts as a failed lookup.
- **Idle route changes only mark readiness stale.** Native recovery runs during a recording or at the next start, never on an idle engine.
- **Lid closed, the MacBook mic is never picked.** A pinned mic delivering only exact zeros is swapped for another input, or the take comes back empty.

## Engine and CoreAudio

- **Tap format comes from the live node** after voice processing is applied: the hardware input format for raw input, VPIO's processed output format when active. Never `format: nil`, and never assume AirPods' 24 kHz converts to a stale 48 kHz bus (that throws `-10868`). Each retained buffer keeps its own sample rate; final inference resamples each segment separately.
- **Every input selection must match the actual AUHAL binding** before readiness is published. Binding failures settle with bounded waits, not graph churn.
- **Unknown input is not readiness.** Default-input and engine-config notifications must start recovery even if the route lookup times out. Both lookups stay off the main actor, and recovery gets an explicit unknown route.
- **CoreAudio work is bounded.** Timed `AVAudioEngine` work shares a small process-wide circuit, and a lease is held until the call really returns, even past its timeout. Retired native graphs have a capped delayed-release list. When either is full, fail closed instead of replacing again. Timed-out system-input writes have their own breaker: one blocked queue may be replaced once, then route work fails fast until a worker returns.
- **While that circuit is open, `startRecording` fails fast**: no fallback, no graph rebuild, and the error is throttled. Without that, every 100 ms readiness poll became a fallback, an engine rebuild and a Sentry error.
- **Zombie-engine recovery is its own generation-gated task.** It replaces the stale engine through a timed reset and retries once. Don't fold it into the startup watchdog or reuse the zombie graph.
- **Recovery intent.** Recovery keeps recording intent across notification bursts until the current generation finishes. A terminal interruption clears restart intent but keeps captured audio for explicit recovery; retained audio alone never restarts capture or carries into a new dictation.
- **Threading.** `ParakeetEngine` state is `@MainActor`. All `AVAudioEngine` graph work runs on the serial queue in `ParakeetAudioGraph`. Keep start, stop and readiness async so the main actor never blocks on CoreAudio. Capture-queue work (levels, preview) never touches the engine or `inputNode`, and level metering of relayed meeting audio never runs on the HAL thread.
- **Don't widen CoreAudio timeouts per start through properties on `ParakeetEngine`.** A start suspends many times, so prewarm and recovery would read the widened values. A per-start timeout has to be a parameter passed down to the timed call.
- **Take the App Nap assertion and pick the start profile before any audio work** in a dictation start. Doing it after a failed background start was too late.
- **Never change a running tap's mute behavior** (muffle). coreaudiod restarts the IO and leaves a ~60 ms hole.
- **The muffle never opens an input device, `AVAudioEngine` or `inputNode`.** It builds its aggregate only on outputs with no input streams, and refuses when the count can't be read. It stops on an output rate change.
- **Muffle state read on the IO thread is one lock-free atomic snapshot** (`DictationMuffleGate`); the IO callback does at most one compare-and-swap.
- **Don't publish per-tick audio levels through `STTRouter`'s `objectWillChange`.** A `@Published` level re-rendered Settings and onboarding every tick.

## Models and output

- **Keep the Parakeet encoder on FluidAudio's default (Neural Engine).** CPU + GPU was ~5 ms faster idle but 867 ms vs 61 ms when another app kept the GPU busy, and people dictate during video calls.
- **Local-install models load through `ParakeetLocalModelLoader.swift`, never `AsrModels.load` or `download`.** FluidAudio's failed-load recovery deletes the folder and downloads stock v3 into it. A missing or broken install fails as a local warning and is never deleted.
- **`WhisperOperationGate` serializes every use of the shared WhisperKit instance** (dictation, meetings, language detection, loads, unloads). Canceling active work keeps the slot until native work returns.
- **Only the final transcription is pasted or saved.** The island's live words are preview-only. Don't revive the old provisional-text path.
- **`DictationSessionController.isDictating` is the one source of truth for dictation lifecycle.** Don't give `DictationSession` a state enum of its own.
- **Model warmup never cancels claimed work.** Switching models cancels only unclaimed background warmup (`TranscriptionModelWarmupOwnership`); a dictation, meeting or import that joins a load owns it, and a waiter finishing never cancels the shared load.
- **Never drop text the person may have said.** The Whisper silence filter drops only unvoiced windows holding stock silence lines or no words; malformed timing keeps the text. Text flagged as another script is held in `heldBackDictationText` with its audio kept for Paste Anyway, not discarded.
- **No user content in diagnostics.** Model-init failures report through `ParakeetModelInitDiagnostics`, never raw transcript or device names.
- Telemetry key is `start_plan`, not `start_profile`: the sanitizer drops keys containing `file`.
