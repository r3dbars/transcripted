"""Offline regression for Parakeet TDT v3. No downloads or captures.

Pass an audio-enabled Transcripted CLI, a stock v3 model directory and a
fixture directory with 1320.wav, 1320.txt, 7902.wav and 7902.txt. Concatenate
the first 58 test-clean/1320 and first 53 test-other/7902 LibriSpeech FLACs
in lexical order, without gaps (16 kHz mono signed 16-bit PCM). Join their
matching trans.txt lines in the same order, omitting the utterance IDs.

LibriSpeech, Panayotov et al., CC BY 4.0, https://www.openslr.org/12/
"""
import argparse
from difflib import SequenceMatcher
import hashlib
import os
from pathlib import Path
import re
import subprocess
import tempfile
import wave


# PCM hashes ignore differences in the WAV container across ffmpeg versions.
CASES = {
    "1320": ("e339756bf59ac46c099526df39f135b7846055915b40adad05d3e0036416e1cc", 1477),
    "7902": ("ec38453c08007e3c655a7873a39c6b9a90973e4b9cbffe75d1e60c8d12591029", 951),
}


def words(text):
    return re.findall("[a-z]+", text.lower())


def check_passages(speaker, reference, transcript):
    # Check for missing stretches, not punctuation, names or an exact WER.
    # Count the net loss in each unmatched block so one wrong word in place
    # of a whole sentence cannot hide a deletion.
    actual = words(transcript)
    alignment = SequenceMatcher(None, reference, actual, autojunk=False)
    losses = [(j - i) - (q - p) for _, i, j, p, q in alignment.get_opcodes()]
    failures = []
    if max(losses) >= 10:
        failures.append(f"{speaker} lost {max(losses)} words in one passage")
    if speaker == "1320":
        if len(re.findall(r"\bthe quantity\b", " ".join(actual))) != 1:
            failures.append("1320 missing or duplicated phrase at 00:36")
    if speaker == "7902":
        # Interior repair alone missed the last 26 words. A second decode
        # must recover the ending once, without duplicating the last line.
        ending = "nothing but the chimney presented itself"
        text = " ".join(actual)
        if text.count(ending) != 1 or not text.endswith(ending):
            failures.append("7902 missing or duplicated ending")
    return failures


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("cli", "models", "audio"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    failures = []
    with tempfile.TemporaryDirectory() as root:
        env = dict(os.environ, HOME=root, CFFIXED_USER_HOME=root, TMPDIR=root,
                   TRANSCRIPTED_DISABLE_FILE_LOGGER="1")
        for speaker, (digest, count) in CASES.items():
            path = args.audio / (speaker + ".wav")
            reference = words(path.with_suffix(".txt").read_text())
            with wave.open(str(path)) as wav:
                pcm_hash = hashlib.sha256(wav.readframes(wav.getnframes())).hexdigest()
                if pcm_hash != digest or len(reference) != count:
                    raise ValueError("Unexpected fixture for " + speaker)
            result = subprocess.run(
                [args.cli.resolve(), "transcribe", "--no-download", "--models-dir",
                 args.models.resolve(), path.resolve()],
                check=True, capture_output=True, text=True, env=env,
            )
            failures.extend(check_passages(speaker, reference, result.stdout))
    if failures:
        raise SystemExit("\n".join(failures))
    print("Both long recordings retained the expected passages.")


if __name__ == "__main__":
    main()
