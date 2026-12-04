# Meeting transcription language

Settings → Advanced → Transcription includes a **Meeting language** picker, under the
model picker, for meetings and imported recordings. Dictation is unchanged.

- **Auto** is the default. With Whisper, the pipeline checks up to three
  non-overlapping, speech-candidate windows from across the available recording
  tracks before transcribing speaker segments. If there are at least two
  windows and every sampled window confidently agrees, every segment uses
  that language. Weak, conflicting, or
  insufficient evidence keeps Whisper's automatic decoding behavior.
- An explicit language, such as **Finnish**, tells Whisper to use that language
  for every segment. It does not translate speech and does not eliminate every
  possible recognition error or hallucination.
- Parakeet V3 retains its built-in multilingual decoding and cannot enforce an
  exact spoken-language choice, so explicit choices require selecting Whisper
  Large V3 Turbo. The picker does not silently change models or download one.

The choice is captured when recording or import begins. Changing Settings
affects subsequent jobs, not existing captures or queued work. Import journals,
recording journals, and failed jobs preserve that choice across relaunch and
retry. Older records without the field retain Auto. Saved retranscription
preserves the original requested choice; Auto is evaluated again rather than
promoting an earlier automatic guess into an explicit instruction.

## Per-meeting choices

Two places set a language for one meeting without touching the Settings
default. Both appear only while Whisper is the selected model.

- **Recording island globe.** Hover a recording and press the globe (next to
  Mute). Auto-detect or any language applies to that recording's saved
  transcript: the Stop snapshot and a failed-queue row from that recording use
  it. Live meeting words keep the language they started with, and crash
  recovery uses the language the recording started with (Core fixes it in the
  recording journal at start); use Transcribe again in… for either.
- **Transcribe again in…** in a saved meeting's ⋯ menu re-runs its audio in
  Auto-detect or the language picked. Plain **Transcribe again** keeps the
  language the transcript was saved with.

Either way the transcript's frontmatter records the choice as
`transcription_language` (an explicit code, or no key for Auto), so later
re-runs and agents see it.

Retry and saved retranscription use the currently selected model, as before.
If a capture has an explicit language but you have since selected Parakeet,
select a Whisper model before retrying. The app preserves the language and
shows an actionable error instead of silently ignoring it, switching models,
or downloading a model. Restoring Auto in Settings only affects new captures;
it does not erase a saved explicit choice.

The detected result describes bounded acoustic evidence, not proof that every
speaker in a long recording uses the same language. Recordings with language
switches outside the sampled regions still need representative multilingual
evaluation. No audio or recognized text is sent to a language-detection service.

## Implementation and verification

The app owns the preference and picker. Core owns immutable
`TranscriptionLanguageSelection` / `TranscriptionLanguageContext` values, sample
selection, and job/persistence plumbing. `MeetingSTTAdapter` and `STTRouter`
pass context per call; there is no shared mutable language on the speech engine.
Whisper's pinned detector returns log probabilities; the confidence policy
requires a finite probability of at least 0.80 and agreement across all sampled
windows. This is a conservative starting policy, not a calibrated accuracy claim.

Automated coverage includes sampling bounds, silence/short audio, disagreement,
invalid probabilities, per-job isolation, explicit segment options, legacy
decoding, journals, retry retention, and additive Markdown metadata. Real
Finnish, English-introduction, and multilingual accuracy comparisons are a
separate acceptance gate; passing fake-engine tests is not model-quality proof.
