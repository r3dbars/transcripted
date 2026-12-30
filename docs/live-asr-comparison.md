# Should TinyASR replace live Parakeet EOU?

**Keep Parakeet EOU for dictation previews and meeting captions for now.** No paired inference ran, so neither model has won on quality or speed. TinyASR has a compelling size advantage on paper and can restore case and punctuation. The decision turns on what someone actually sees before releasing the key and whether two caption streams can keep up for a whole meeting.

## Evidence on December 30, 2026

Apple M5 Max, 18 CPU cores, 128 GiB unified memory, macOS 27.0 (26A428). One read-only cache inventory and one corpus audit, **zero paired live runs**. The shared Mac queue held heavy work for the podcast near the 65 GiB disk floor. The paired job stopped at admission before compilation. No local app launch or paired power sampling took place. The previous local benchmark used Parakeet **TDT v3** for file transcription. Its WER and throughput cannot answer this question.

| Metric | Parakeet EOU | TinyASR | Evidence or test still needed |
|---|---|---|---|
| Dictation WER | Pending | Pending | 8 AMI takes and 6 synthetic controls, 89.54 s total. Score separately at key-up. |
| Meeting WER | Pending | Pending | 4 AMI excerpts, 937.11 s, plus TS3003a, 1,505.64 s. Score visible and committed text separately. |
| First word and lag | Earliest ordinary encoder call after 640 ms of input | 812 ms median to first nonempty preview on eight AMI takes in a separate run | EOU timing is source-derived. Tiny timing omits rendering. Measure onset to first visible and first stable word, plus p50/p95 lag. |
| Ends, cuts and pauses | EOU token, zero debounce. App also closes on stale text or length. | With turn head, checks at 240/480 ms of VAD quiet, forces closure at 3 s | Rules only. Misses, premature splits, clipped words and false pause ends pending. |
| Model storage | **447,774,022 B** local logical cache, including **224,220,833 B** compiled | English/Spanish/Italian/Portuguese + VAD **34,138,702 B** gzip, **39,127,672 B** expanded per trailers | Local file stats vs pinned asset metadata. Tiny pack and VAD occupy 34,140,160 B in allocated file blocks on this Mac. |
| Peak and steady RAM | Pending | Pending | Separate processes, peak footprint and 1 Hz RSS, one and two tracks. |
| CPU, ANE, GPU | Core ML | Rust CPU path | Process CPU and hardware counters pending. No inference from backend names. |
| Energy and heat | Pending | Pending | Host on AC. The power sampler required superuser access. No paired thermal samples. |
| Flicker, revisions, drops, fast speech and noise | Pending | Pending | Count changed prefixes, queue losses, stalls and WER by condition. |
| Punctuation and case | English model emits neither | Supports both | Capability only. Aligned punctuation F1 and case accuracy pending. |
| Long sessions | Pending | Pending | Memory growth, lag, drift and speed over continuous dictation and the full meeting. |
| Languages | English | 75 advertised across packs, one language per session | No paired language quality scores. English-only fixture set. |

### What the sizes mean

The 320 ms FluidAudio cache contains 23 files. Source packages account for 223,535,489 B, compiled models for 224,220,833 B and JSON for 17,700 B. Summing file blocks gives 447,844,352 B allocated, before any APFS sharing. This excludes the app, shared runtimes and system caches. Keeping EOU for fallback means adding TinyASR **increases** disk use on a Mac with EOU already installed. There is no demonstrated saving from deleting source packages, which may be needed for recompilation.

For [the pinned model revision](https://huggingface.co/TelegramMessenger/TinyASR/tree/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models), I checked object lengths and requested only the last four bytes of each gzip via HTTP 206. The little-endian ISIZE values describe the last member, assuming single-member files under 4 GiB. The four-language pack is 32,201,841 B compressed and 36,923,569 B expanded. Silero adds 1,936,861 B and 2,204,103 B respectively. English/Russian/Ukrainian plus Silero totals 35,337,796 B and 40,461,808 B. Optional language ID adds 3,877,996 B compressed and paragraph support adds 714,826 B. These figures exclude the Rust library, scratch space and any duplicate caches. Measure the installed delta separately.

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

## Paired run once the Mac queue admits it

1. Use the shared gate for every build, download and replay. Use isolated command-line processes, disable file logging and use only benchmark inputs and a private scratch cache. Keep raw text, traces and audio local. Alternate engine order across three paired warm runs per workload, plus separate cold starts. Record background load, power source and thermal state. Do not compare an accelerated replay to wall time.
2. Feed the same 16 kHz mono float samples against an absolute monotonic timeline, including silence. Use an independent producer so slow decoding creates backlog. Match the app's track scheduling for EOU. Start TinyASR with English, the four-language pack, Silero, four threads, beam 4, normal CPU mode and a monotonic clock. Test 100 ms pushes and repeat at 320 ms to isolate batching. Keep warmup and model load separate. Log enqueue, display, commit and release times against source sample offsets. Capture the last visible state **before** any forced flush. Record unseen takes as misses.
3. Compute corpus WER as total substitutions, deletions and insertions divided by total reference words using the same English normalization for both (lowercase, expand numbers, split hyphens, strip punctuation, normalize fillers and spelling). Keep raw scores too. Report by clip and cohort. On aligned correct words, compare punctuation and case to the six scripted controls and manually checked meeting references. Use first nonempty text and first word that survives through commit as separate onset metrics. Count words removed after the longest common prefix per 100 displayed words and any changes to committed words.
4. Hand-label turn boundaries and within-turn pauses before viewing output. Match each closure once to a reference end within 500 ms early to 1 s late, report signed offsets and review unmatched boundaries and adjacent words. Add 200, 300, 500, 800, 1,600 and 3,000 ms gaps between words of the same sentence and between distinct turns. Repeat with 1.25× pitch-preserving speech, fixed background noise at 10 dB SNR and silence. Separate endpoint errors from words lost to queue overflow.
5. Replay TS3003a continuously and concatenate the real dictations with one-second gaps for 25 minutes without resetting the session at clip boundaries. Compare first and last five minutes for lag, WER, decode time per audio second and RSS. Also replay two different synchronized tracks with known sample counts. Pause processing for 10 s and 35 s to test recovery and expected overflow. Count dropped samples per track and exclude intentional losses from normal runs.
6. Use macOS time -l for peak footprint and CPU seconds, sample RSS once a second after warmup, and report CPU seconds per wall second in core equivalents. Where permitted, capture powermetrics CPU/GPU/ANE power against matched idle windows. Report system-wide deltas separately from process CPU. Measure unplugged battery change, energy per audio minute and thermal state transitions under matched conditions. Mark unsupported counters unavailable.
7. Reconsider dictation if stable words appear sooner without worse key-up coverage, revisions or final paste delay. Reconsider meetings independently if both tracks sustain real time without worse endpoint errors, loss, drift or energy. Validate each proposed language with native references and appropriate tokenization. English fallback cannot preserve other languages.

## Rights and automated acceptance

[NVIDIA describes EOU](https://huggingface.co/nvidia/parakeet_realtime_eou_120m-v1) as English-only. The [pinned Telegram card](https://huggingface.co/TelegramMessenger/TinyASR/blob/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/README.md) and [Rust license](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/LICENSE) declare Apache-2.0. Silero VAD is MIT. Telegram identifies YODAS v3 as the primary training source without identifying every source. Justin should decide whether that provenance and attribution evidence is sufficient before shipping. No weights or library are added here.

The automated app proof must run in a disposable environment admitted by the repository's native smoke check. On this Mac the console and effective user are the same. The check returned exit 3. Screen capture preflight succeeded. A new HOME alone leaves the preferences service shared, and the standard automated launch deliberately suppresses dictation preview. Existing import and launch smokes cannot establish that either live path works.

For the isolated replay, feed distinct AMI samples to the dictation preview sink and to the microphone and system inlets. Require successive draft updates during dictation, retained words after release, and drafts and commits on both meeting channels across a yield. Capture the actual preview views and separately verify final transcription and saved playback. A test panel showing provisional words alone does not establish final output or a settings selection.
