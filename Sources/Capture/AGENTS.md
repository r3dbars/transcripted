# Capture

Owns the global physical triggers (the dictation key and the meeting key) from a CGEvent tap, and their routing. Also the wireless mic button (`MicButton*.swift`). Not the capture library, which is `Sources/Support/CaptureLibrary*.swift`.

## Rules

- **Decide tap vs hold on the tap thread** (`PushToTalkTapTracker`), not the main actor. A busy main thread must not stretch a tap into a hold. A release while a delayed modifier press is still pending is timed from the press, for the same reason.
- **Never gate combo tracking on `CGEventSource.keyState(.combinedSessionState, ...)`.** The tap consumes the modifier's `flagsChanged`, so that state never sees it go down. It left a stray dictation running after every Option+M. `HandsFreeModifierComboTracker` trusts only the tap's own events.
- **A shared modifier fires on press**, so no start waits for a release. It waits out the short chord delay only if a key was typed in the last second or the press would stop a running take, since a stop can't be undone. Option always counts as shared (it composes é).
- **A key down inside the chord window drops the start** with no sound. A key later in the hold is typing and never drops the take.
- **A bare-modifier meeting key fires on a clean release** (any keyDown cancels it), so Option+arrow or Fn+arrow can't toggle a meeting. Caps Lock latches: it sends one `flagsChanged` per press, so the next Caps Lock event ends a hold.
- **Media-key events always pass through** and never fire dictation or swallow play/pause. A saved F1–F20 dictation key ignores the Fn flag when matching; Cmd, Ctrl, Opt and Shift still must match. Arrow keys still need an exact Fn match.
- **Keep tap callbacks tiny** and hop to `@MainActor`. Keep meeting routing separate from dictation routing.
- Hotkey diagnostics (modifier mismatch, F-key arriving as a media key, tap install and disable) are local logs only, never PostHog or Sentry.
- The app's command menus are additive and fire only while the app is active. They never replace these global triggers.
- **Never hold the detector's state lock across WindowServer re-enable or query calls.** Removing a tap invalidates queued recovery, so an old result can't report against its replacement. A failed re-enable reinstalls the tap at most twice with backoff; an install failure surfaces as `hotkeyError`.
- **Secure Keyboard Entry:** non-modifier keys go silent while another app holds it, since the tap can't see their keyDown. Warn only for affected shortcuts, once per owner, and clear on release. Never name a modifier binding as blocked; never treat our own PID as the owner. Log `secure_input_state_changed` locally only, never to PostHog or Sentry. Don't shell out to `ioreg`. Queued work after stop must not restart the poll.
- Recording a shortcut in Settings passes presses through to the recorder, but releases still end a take.
- **The mic button** is a HID volume or play key on its own seized device, never the event tap. DJI sends press and release together, so there's no hold gesture; count taps from the device's timestamps. A tap starts dictation through the hands-free path, so a press during the first model load behaves like that key. It opens no audio device, so it can't flip AirPods into call mode. Never offer a keyboard or mouse: seizing one takes it away from the Mac. Shortcuts and app names it's set to never go in logs or analytics.
- Matching and storage use key codes; only labels come from the keyboard layout.
