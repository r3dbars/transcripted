# Should TinyASR replace live Parakeet EOU?

**Keep Parakeet EOU for both English live surfaces.** TinyASR produced the first draft sooner on short takes and restored punctuation and capitalization. It also needed a smaller model download and had lower release WER on the 1.25× clips. EOU made fewer word errors on clean and noisy dictation, revised much less text, and used less CPU and memory on meetings. The three paced clips show why the first draft alone is a poor reason to switch. TinyASR gained 58 ms on median first text but lost 27 ms on the first word that stayed unchanged. This small sample does not establish a perceptible latency difference.

The comparison leaves both existing live paths in place. It says nothing about which engine should produce the final paste or saved transcript. TinyASR remains worth evaluating separately for languages EOU cannot recognize.

## Paired results on December 30, 2026

| Metric | Parakeet EOU | TinyASR | How measured |
|---|---:|---:|---|
| Clean dictation WER, release / after silence | **15.15% / 13.64%** | 20.45% / 19.70% | 8 AMI clips, 132 words |
| First text / stable first word | 1,284 / 1,284 ms | **814 / 1,161 ms** | Median, 8 clips, feed clock |
| Real-time first text / stable first word | 1,293 / 1,293 ms | 1,235 / 1,320 ms | First 3 real takes in list order, release WER tied at 32.14% |
| Noisy / fast release WER | **24.24%** / 26.52% | 34.09% / **23.48%** | 10 dB SNR / 1.25×. One empty EOU fast take and one empty Tiny noisy take |
| Rewritten suffix words | **16** | 194 | Eight clean takes, including case and punctuation |
| Pause trials, pooled WER / neighboring words preserved | **0.65% / 7 of 7** | 29.22% / 2 of 7 | One utterance with seven gap lengths. Repeated content |
| Meeting excerpt WER | **23.17%** | 35.10% | 4 AMI excerpts, 937.11 s, 2,672 words |
| Meeting commits within long word gaps | 6 of 19 | 9 of 19 | At least one commit inside a ≥1.5 s gap. Proxy only |
| Meeting updates slower than a feed | **0 of 2,956** | 12 of 9,453 | Over 320 / 100 ms. No capture queue in this test |
| Meeting CPU / elapsed seconds | **8.94 / 13.27** | 319.98 / 96.29 | Four excerpts, including model load, warmup and trace writing |
| Meeting median RSS / peak footprint | **70 / 43 MiB** | 329 / 483 MiB | Same workload, different OS counters |
| Local model cache | 427 MiB | **32.6 MiB** | EOU source + compiled vs compressed pack and VAD. Tiny expanded to 37.3 MiB |
| Continuous meeting WER | **28.95%** | 30.22% | TS3003a, 1,505.64 s, 2,525 words |
| First / last five minutes, decode time per audio second | 11.6 / 11.5 ms | 84.6 / 100.1 ms | Continuous meeting, excludes loading |
| Case accuracy / punctuation F1 | 87.0% / 0% | **93.1% / 71.1%** | Matched words on TS3003a only |
| Thermal state | Nominal | Nominal | AC power. Battery drain and ANE/GPU counters unavailable |
| Language coverage | English | 75 advertised across packs | Only English measured |

## Isolated app replay

The shared QA build used the selectable-engine branch at 67956415885016496a2e105f817799e1050b3c8d, with a test-only entry point and bundle ID local.transcripted.qa2812. Its executable SHA-256 was 9783e715720516c424e61fbfa8a4a6aa7216e98d0c05fe461da97c9b138c19f4. The app ran with its own home, preferences, capture library and model cache. The EOU process denied microphone access, outbound network and access to the owner's app data. Both app runs exited 0. The preview panels used the app's actual views inside a QA window. Audio came from [AMI Meeting Corpus](https://groups.inf.ed.ac.uk/ami/corpus/) fixtures, supplied as PCM in 100 ms steps. This exercises file-fed streams without physical capture, global hotkeys or paste-back.

- [Live dictation](live-asr-proof/dictation-live.png) produced 24 preview changes through the normal sink. After release the separate TDT v3 pass returned [166 characters](live-asr-proof/dictation-final.png).
- [Two simultaneous channels](live-asr-proof/meeting-live.png) ran for 20 seconds plus four seconds of trailing silence. The replay paused processing from seconds two to three while continuing to feed both queues. Both produced drafts and committed text. The [three grouped lines](live-asr-proof/meeting-committed.png) included both mic excerpts about the controls and going over them, and both system excerpts about teletext and RSI. RSI was misrecognized.
- **The saved meeting lost the last short mic phrase.** The independent final queue processed the same two WAV tracks. The [four saved lines](live-asr-proof/meeting-final.png) matched the Markdown, but the phrase about going over the controls was missing and RSI was still wrong. Live lines group adjacent words by channel. Their count cannot be compared directly to diarized turns. The omission happened on the final path and its cause remains unknown.
- The shared build also exercised the [TinyASR picker](live-asr-proof/tiny-download.png), [download](live-asr-proof/tiny-progress.png), [live draft](live-asr-proof/tiny-preview.png) and [final dictation](live-asr-proof/tiny-final.png) on the same take. TinyASR was selectable for final meeting transcription, while the live meeting tracks still used EOU.
- Across 72 one-second top samples after the initial reading, the EOU app process averaged 10.03% CPU and 10.03 POWER, with median POWER 3.25 and peak 117.7. This is a relative process indicator across the whole replay, including loading, idle and final decoding. It is not watts. The Mac was on AC. Unplugged battery drain and privileged GPU/ANE rail measurements were unavailable. Non-English scoring was skipped because this corpus and the EOU baseline are English-only.

## Continuous dictation stress test

A separate accelerated EOU harness replayed 1,505.35 seconds in 23.04 seconds, cycling eight AMI dictation clips with one-second silences in a single session. There were 523 edits against 3,036 reference words (17.23% WER), 2,759 hypothesis words and 165 commits. No step exceeded 320 ms and thermal state stayed nominal. Comparing the first and last five minutes of audio, mean step time rose from 3.70 to 5.14 ms and median RSS more than doubled from 70 to 143 MiB. The growth is unexplained. Mapped input and accumulated events may contribute. A single accelerated replay cannot show whether memory keeps growing over real time.

## How to read the numbers

One paired run on an Apple M5 Max with 18 CPU cores and 128 GiB RAM, macOS 27.0 (26A428), connected to AC. The gated, offline Swift CLI used the cached FluidAudio 0.17.2 EOU model and the pinned TinyASR Rust C library. Model hashes matched. Each workload ran in a fresh process, EOU first, after a 10.74 s AMI warmup. No microphone, account data, final file decoder or app window was involved.

- Each engine received the same 16 kHz mono Float32 input. EOU used 320 ms feeds, zero debounce, a 630 ms bounded flush, reset and an audio-time approximation of the app's quiet and length guards. TinyASR used English with the four-language pack, Silero, a monotonic clock, four threads, beam 4, normal CPU mode and 100 ms pushes. Its commits append and its open and tail words replace the current draft. The comparison includes these different feed schedules.
- The main run replayed audio as fast as possible. First text uses the feed's ending sample time plus call duration, including leading silence. Release uses the last update available by the clip boundary on that clock. Three additional real-time takes used elapsed wall time. Stable first word means the first token survived all later updates exactly. Neither measure includes UI scheduling. After release the harness supplied about two seconds of zeros and scored the remaining visible text including drafts. No finish-only second pass.
- WER pools word edits over reference words. Both sides use lowercase English letters and internal apostrophes, remove underscores and split on other characters. Fillers stay. Digits are discarded. The eight selected AMI takes have 132 normalized words. No synthetic takes enter these scores. Noise adds seeded Gaussian noise at 10 dB SNR. Linear resampling to 1.25× changes pitch too.
- Revisions count the old suffix discarded after the longest unchanged word prefix. One changed word early in a sentence can count many times. With case and surrounding punctuation ignored, the eight takes still lost 16 vs 101 suffix words. Both engines emitted zero words on ten seconds of silence.
- A single 10.74 s take received 0, 200, 300, 500, 800, 1,600 or 3,000 ms of extra silence at 3.62 s. EOU split at 800 ms and longer. TinyASR issued intermediate commits on 200, 500 and 3,000 ms trials, sometimes well after speech resumed. A commit can freeze a prefix without ending a turn. Both neighboring words aligned in 7/7 EOU and 2/7 TinyASR trials. TinyASR already missed one neighbor without inserted silence. These trials cannot isolate acoustic clipping or establish a general false-end rate.
- Process CPU is user plus system time. RSS comes from Mach task samples per feed and includes mapped inputs and retained trace data. The peak footprint from macOS time -l uses different accounting. Faster-than-real-time replay cannot establish battery life, sustained heat or dropped audio in the capture queue.

### Long meeting and endpoint limits

The long run decoded 25 minutes of mixed audio in 17.46 vs 118.21 seconds. Median RSS was 108 vs 384 MiB. Median RSS over each engine's first and last 100 feeds rose from 61 to 153 MiB and 272 to 489 MiB respectively. The run memory-mapped a 96 MB input and accumulated events in memory, so those deltas cannot establish a leak. Differences in speech density may explain changes in decode time. No sustained wall-time drift test ran.

Across the full meeting, 31 vs 41 of 76 internal gaps of at least 1.5 seconds contained a commit. The engines emitted 93 vs 184 commits in total. Counting gaps rewards more frequent commits and cannot score intention. On this recording 0 of 4,712 EOU feeds and 18 of 15,077 TinyASR feeds took longer than their feed interval. No sample loss was simulated.

For the formatting check, align normalized exact words to AMI XML with Levenshtein alignment. Score initial uppercase agreement and exact trailing period, comma or question mark. EOU matched case on 1,573/1,809 aligned tokens and supplied none of 277 marks. TinyASR matched case on 1,648/1,770 tokens and got 186 of 261 predicted marks right against 262 reference marks. The engines have different aligned subsets. The supplementary reader saved both sets of counts across two reads, then encountered scratch cleanup on a redundant read of the short clips. The main benchmark and scorer completed with exit 0.

### What the sizes mean

The 320 ms FluidAudio cache contains 23 files. Source packages account for 223,535,489 B, compiled models for 224,220,833 B and JSON for 17,700 B. Summing file blocks gives 447,844,352 B allocated, before any APFS sharing. This excludes the app, shared runtimes and system caches. Keeping EOU for fallback means adding TinyASR **increases** disk use on a Mac with EOU already installed. There is no demonstrated saving from deleting source packages, which may be needed for recompilation.

For [the pinned model revision](https://huggingface.co/TelegramMessenger/TinyASR/tree/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models), I checked object lengths and requested only the last four bytes of each gzip via HTTP 206. The little-endian ISIZE values describe the last member, assuming single-member files under 4 GiB. The four-language pack is 32,201,841 B compressed and 36,923,569 B expanded. Silero adds 1,936,861 B and 2,204,103 B respectively. English/Russian/Ukrainian plus Silero totals 35,337,796 B and 40,461,808 B. Optional language ID adds 3,877,996 B compressed and paragraph support adds 714,826 B. These figures exclude the Rust library, scratch space and any duplicate caches. The offline replay also verified both expanded lengths by decompression.

### Where the two paths differ

- [Dictation](../Sources/Meeting/LiveDictationCaptions.swift) pumps every 100 ms and stops feeding at key-up. The pasted result comes from a separate pass. A better sentence after calling finish cannot rescue words the user never saw. Report last-word coverage at key-up and the delay imposed on the final pass.
- [Meetings](../Sources/Meeting/LiveMeetingCaptions.swift) can have independent microphone and system tracks. Each [queue](../Sources/Meeting/LiveMeetingCaptionSampleQueue.swift) retains 30 seconds and overwrites the oldest samples on overflow. Both tracks yield to dictation. A single mixed AMI recording tests recognition, but cannot prove concurrency, speaker isolation or safe catch-up.
- [The recognizer](../Sources/Meeting/LiveMeetingCaptionRecognizer.swift) uses [FluidAudio 0.17.2](https://github.com/FluidInference/FluidAudio/blob/v0.17.2/Sources/FluidAudio/ASR/Parakeet/Streaming/EOU/StreamingEouAsrManager.swift). From an empty buffer, two 5,120-sample feeds are needed for its 10,080-sample window at 16 kHz. The [track](../Sources/Meeting/LiveMeetingCaptionTrack.swift) can poll 120 ms apart. Neither the shift nor the calculated 640 ms is observed first-word latency. Closing flushes 630 ms of zeros in bounded steps before reset. The 2.5 s guard measures time since **text changed**, even during speech. The 20 s limit counts audio starting with the first partial.
- In [TinyASR's session code](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/src/session.rs), a positive early vote can be cancelled by resumed speech. Count sentence closures separately from votes and word commits. Without a turn head the timeout is 1.6 s. The [C API](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/include/tinyasr.h) distinguishes appended commits, replaceable open/tail words and an optional whole-session replacement at finish. Never append that replacement to the live history.
- With a monotonic clock, TinyASR can stop its streaming pass if it consumes over 55% of real time across at least a second, or a full pass over at least a second takes over 45%. It can keep producing text through full-context refreshes. A null clock uses estimated timing and misses this pressure signal. Record the clock choice and measure long gaps between updates under two-track load. Two sessions sharing models can also contend for the built-in worker pool.

## Independent check of the selectable engine

A separate run on this Mac used the selectable TinyASR preview implementation on eight AMI dictations and six synthetic controls. Median first nonempty preview from clip start was 812 ms for each cohort (AMI range 510–1,503 ms). This adds the duration fed in 100 ms steps to the triggering call's elapsed time. It includes leading silence and excludes prior call backlog, UI scheduling and rendering. The run used a null model clock. Its subsequent transcript came from file transcription, so it provides no streaming WER. The separate Parakeet baseline used TDT v3. The selectable engine cached the compressed pack and VAD plus a 3,877,996 B language identifier, totaling 38,016,698 B logical.

## What the fixtures can prove

The selected lists contain 224, 2,650 and 2,518 whitespace-delimited reference tokens respectively, before normalization. Use the TSV lists because the directory also has old cuts. The separate meetings-page benchmark drives synthetic UI and playback. The repository sound effects can test false speech, but have no spoken reference for WER.

I merged overlapping AMI word intervals across speakers and counted internal gaps of at least 240 ms, 480 ms, 2.5 s and 3 s. The eight real dictations have **0 / 0 / 0 / 0**, the four excerpts **68 / 60 / 8 / 7**, and the full meeting **142 / 128 / 45 / 37**. Only 22 meeting gaps fall between 240 and 480 ms. These are annotation gaps, neither verified silence nor intent labels. A person can pause mid-thought or hand off without pausing.

Run this from the benchmark directory containing the selected lists, float PCM, references and AMI annotations. It reports aggregates only.

```sh
python3 - <<'PY'
from pathlib import Path
import json
import xml.etree.ElementTree as ET

root = Path.cwd()
clips = root / "clips"
manifest = {row["id"]: row for row in json.loads((clips / "manifest.json").read_text())}
for group in ("dict", "meet", "long"):
    ids = [line.split("\t")[0] for line in (root / "runs" / (group + ".tsv")).read_text().splitlines()]
    frames = words = real = 0
    gaps = []
    for key in ids:
        row = manifest[key]
        n = (clips / (key + ".f32")).stat().st_size
        assert n % 4 == 0 and abs(n / 64000 - row["seconds"]) < 0.01
        frames += n // 4
        words += len((clips / (key + ".ref.txt")).read_text().split())
        if row["source"] == "tts":
            continue
        real += 1
        start = row.get("t0", 0)
        spans = []
        for path in (root / "ami-ref/words").glob(row["source"] + ".*.words.xml"):
            for w in ET.parse(path).getroot().findall("w"):
                if w.get("punc") != "true" and w.get("starttime") is not None:
                    a, b = float(w.get("starttime")), float(w.get("endtime"))
                    if start <= a < start + n / 64000:
                        spans.append((a, b))
        assert spans
        end = sorted(spans)[0][1]
        for a, b in sorted(spans)[1:]:
            if a > end:
                gaps.append(round(a - end, 3))
            end = max(end, b)
    print(group, len(ids), real, frames / 16000, words,
          [sum(g >= t for g in gaps) for t in (0.24, 0.48, 2.5, 3)])
PY
```

## Follow-up protocol for replication and unmeasured conditions

1. Use the shared gate for every build, download and replay. Use isolated command-line processes, disable file logging and use only benchmark inputs and a private scratch cache. Keep raw text, traces and audio local. Alternate engine order across three paired warm runs per workload, plus separate cold starts. Record background load, power source and thermal state. Do not compare an accelerated replay to wall time.
2. Feed the same 16 kHz mono float samples against an absolute monotonic timeline, including silence. Use an independent producer so slow decoding creates backlog. Match the app's track scheduling for EOU. Start TinyASR with English, the four-language pack, Silero, four threads, beam 4, normal CPU mode and a monotonic clock. Test 100 ms pushes and repeat at 320 ms to isolate batching. Keep warmup and model load separate. Log enqueue, display, commit and release times against source sample offsets. Capture the last visible state **before** any forced flush. Record unseen takes as misses.
3. Compute corpus WER as total substitutions, deletions and insertions divided by total reference words using the same English normalization for both (lowercase, expand numbers, split hyphens, strip punctuation, normalize fillers and spelling). Keep raw scores too. Report by clip and cohort. On aligned correct words, compare punctuation and case to the six scripted controls and manually checked meeting references. Use first nonempty text and first word that survives through commit as separate onset metrics. Count words removed after the longest common prefix per 100 displayed words and any changes to committed words.
4. Hand-label turn boundaries and within-turn pauses before viewing output. Match each closure once to a reference end within 500 ms early to 1 s late, report signed offsets and review unmatched boundaries and adjacent words. Add 200, 300, 500, 800, 1,600 and 3,000 ms gaps between words of the same sentence and between distinct turns. Repeat with 1.25× pitch-preserving speech, fixed background noise at 10 dB SNR and silence. Separate endpoint errors from words lost to queue overflow.
5. Replay TS3003a continuously and concatenate the real dictations with one-second gaps for 25 minutes without resetting the session at clip boundaries. Compare first and last five minutes for lag, WER, decode time per audio second and RSS. Also replay two different synchronized tracks with known sample counts. Pause processing for 10 s and 35 s to test recovery and expected overflow. Count dropped samples per track and exclude intentional losses from normal runs.
6. Use macOS time -l for peak footprint and CPU seconds, sample RSS once a second after warmup, and report CPU seconds per wall second in core equivalents. Where permitted, capture powermetrics CPU/GPU/ANE power against matched idle windows. Report system-wide deltas separately from process CPU. Measure unplugged battery change, energy per audio minute and thermal state transitions under matched conditions. Mark unsupported counters unavailable.
7. Reconsider dictation if stable words appear sooner without worse key-up coverage, revisions or final paste delay. Reconsider meetings independently if both tracks sustain real time without worse endpoint errors, loss, drift or energy. Validate each proposed language with native references and appropriate tokenization. English fallback cannot preserve other languages.

## Rights

[NVIDIA describes EOU](https://huggingface.co/nvidia/parakeet_realtime_eou_120m-v1) as English-only. The [pinned Telegram card](https://huggingface.co/TelegramMessenger/TinyASR/blob/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/README.md) and [Rust license](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/LICENSE) declare Apache-2.0. Silero VAD is MIT. Telegram identifies YODAS v3 as the primary training source without identifying every source. Training provenance and attribution remain unresolved for shipment. No weights or library are added here.
