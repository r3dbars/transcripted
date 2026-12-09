#!/bin/bash
# Makes a synthetic 52-person "meeting" (about 12 minutes, macOS `say` voices
# taking turns) for testing Who spoke? with many speakers, without recording
# a real call. Import it into a debug build with an isolated library:
#
#   bash scripts/dev/make-many-voices-meeting.sh build/many-voices-fixture
#   python3 scripts/dev/transcripted-debug.py launch --app build/Transcripted.app \
#     --dir "$PWD/build/many-voices-fixture/control" --container "$PWD/build/many-voices-fixture/container"
#   python3 scripts/dev/transcripted-debug.py import "$PWD/build/many-voices-fixture/many-voices.m4a" \
#     --dir "$PWD/build/many-voices-fixture/control" --timeout 120
#
# Similar voices still merge, so the diarizer finds fewer people than that. Writes only under the
# output directory it is given, which must be under build/.
set -euo pipefail
cd "$(dirname "$0")/../.."
command -v sox >/dev/null || { echo "Needs sox (brew install sox)" >&2; exit 2; }
# The output folder is made by this guard, after the path is checked: no
# control characters or newlines, no `..`, strictly inside build/ (exact
# match), never an app bundle, and no symlink anywhere on it (each folder is
# opened from the repo with O_NOFOLLOW, so a swapped-in symlink fails too).
# The audio parts are built in a private temp folder outside the repo, and
# only the finished m4a is moved into the output folder. Nothing under build/
# is ever deleted.
path_guard() {
    python3 - "$@" <<'PYGUARD'
import os, secrets, shutil, sys, tempfile, unicodedata
root = os.path.realpath(os.getcwd())
build = os.path.join(root, "build")
SCRATCH_PREFIX = "many-voices-parts."
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW

def fail(message):
    raise SystemExit(message)

def plain(text):
    if any(ord(c) < 32 or ord(c) == 127 for c in text):
        fail("Refusing a path with a control character or newline")

def parts_under_build(raw):
    plain(raw)
    if ".." in raw.split("/"):
        fail("Output must not contain ..")
    target = os.path.normpath(raw if os.path.isabs(raw) else os.path.join(root, raw))
    real = os.path.realpath(target)
    plain(real)
    if not real.startswith(build + os.sep):
        fail(f"Output must be inside {build}/")
    parts = real[len(build) + 1:].split(os.sep)
    for part in parts:
        if part in ("", ".", ".."):
            fail(f"Output must be inside {build}/")
        if unicodedata.normalize("NFKD", part).casefold().endswith(".app"):
            fail("Refusing an app bundle under build/")
    if target.split(os.sep)[-len(parts) - 1:] != ["build"] + parts:
        fail(f"Refusing a symlinked output path: {target}")
    return real, parts

def open_out(raw, create):
    real, parts = parts_under_build(raw)
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        for name in ["build"] + parts:
            if create:
                try:
                    os.mkdir(name, 0o755, dir_fd=fd)
                except FileExistsError:
                    pass
            try:
                child = os.open(name, DIR_FLAGS, dir_fd=fd)
            except OSError:
                fail(f"Refusing a symlinked or missing output path: {real}")
            os.close(fd)
            fd = child
    except BaseException:
        os.close(fd)
        raise
    return real, fd

def temp_dir():
    temp = os.path.realpath(tempfile.gettempdir())
    folded = temp.casefold()
    if folded == root.casefold() or folded.startswith(root.casefold() + os.sep):
        fail("Refusing a temp folder inside the repo; unset TMPDIR")
    return temp

def owned_scratch(parts):
    temp = temp_dir()
    if (os.path.islink(parts) or os.path.realpath(parts) != parts
            or os.path.dirname(parts) != temp
            or not os.path.basename(parts).startswith(SCRATCH_PREFIX)
            or not os.path.isdir(parts)):
        fail("Refusing a scratch folder this run didn't make")
    return parts

mode = sys.argv[1]
if mode == "check":
    real, fd = open_out(sys.argv[2], create=True)
    os.close(fd)
    sys.stdout.write(real + "\n")
elif mode == "scratch":
    parts = tempfile.mkdtemp(prefix=SCRATCH_PREFIX, dir=temp_dir())
    owned_scratch(parts)
    sys.stdout.write(parts + "\n")
elif mode == "install":
    raw, parts = sys.argv[2:4]
    owned_scratch(parts)
    source = os.open(os.path.join(parts, "many-voices.m4a"), os.O_RDONLY | os.O_NOFOLLOW)
    real, out_fd = open_out(raw, create=False)
    staged = f".many-voices.{secrets.token_hex(8)}.tmp"
    try:
        dest = os.open(staged, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=out_fd)
        try:
            while True:
                chunk = os.read(source, 1 << 20)
                if not chunk:
                    break
                os.write(dest, chunk)
        finally:
            os.close(dest)
        os.replace(staged, "many-voices.m4a", src_dir_fd=out_fd, dst_dir_fd=out_fd)
    except BaseException:
        try:
            os.unlink(staged, dir_fd=out_fd)
        except OSError:
            pass
        raise
    finally:
        os.close(out_fd)
        os.close(source)
elif mode == "cleanup":
    parts = sys.argv[2]
    if parts and os.path.lexists(parts):
        shutil.rmtree(owned_scratch(parts))
else:
    fail("Unknown guard mode")
PYGUARD
}
out_arg="${1:-build/many-voices-fixture}"
out=$(path_guard check "$out_arg") || exit 2
[ -n "$out" ] || { echo "Output guard gave no path" >&2; exit 2; }
parts=$(path_guard scratch) || exit 2
[ -n "$parts" ] || { echo "Scratch guard gave no path" >&2; exit 2; }
trap 'path_guard cleanup "$parts"' EXIT
voices=("Samantha" "Daniel" "Karen" "Moira" "Rishi" "Tessa" "Aman" "Tara"
    "Eddy (English (US))" "Flo (English (US))" "Grandma (English (US))" "Grandpa (English (US))"
    "Reed (English (US))" "Rocko (English (US))" "Sandy (English (US))" "Shelley (English (US))"
    "Albert" "Fred" "Kathy" "Ralph" "Junior" "Alice" "Anna" "Thomas" "Kyoko" "Yuna" "Tingting"
    "Milena" "Xander" "Ellen" "Luciana" "Montse" "Jacques" "Majed" "Zosia" "Satu")
lines=("Okay, let's get started. I want to go over the budget for next quarter and see where we stand on hiring."
"Thanks. From the finance side, we're about four percent under plan, mostly because two roles opened late."
"On the design team we shipped the new onboarding flow last week, and early numbers look pretty encouraging."
"Support tickets dropped after that release. People mostly ask about exporting transcripts now, not setup."
"Engineering is still chasing the audio glitch on Bluetooth headsets. We have a fix in review this afternoon."
"Marketing wants a date for the launch email. Can we commit to the second week of January or is that too soon?"
"Sales closed three new accounts this month. Two of them asked specifically about speaker naming in meetings."
"From legal, the new privacy page is approved. We just need the final wording for the data retention section."
"I'll take the action item on the partner integration. I can have a draft spec ready by Friday morning."
"Quick note from operations. The office move is set for the fifteenth, so expect some downtime that afternoon."
"Research finished the interview round. The big theme was that people want summaries they can trust."
"Recruiting has eleven candidates in the pipeline for the two engineering roles, and four are at final stage."
"Data team here. The dashboard is live, and I'll share the link in the channel right after this call."
"Security review is done for the new sign in page. Two small findings, both fixed, nothing blocking release."
"Customer success has a renewal at risk. They want better exports before they sign for another year."
"The mobile team is about a week behind. We found a crash on older phones and want to fix it first."
"Infrastructure costs went up this month because of the new search index. We're looking at cheaper storage."
"Partnerships signed a pilot with a university. They want to try it in twenty classrooms next term."
"I can help with the launch email copy if someone sends me the feature list by Wednesday."
"Last thing from me. Let's keep these updates short next week so we have time for the planning discussion.")
# TTS voices share a lot, so the voiceprint model merges similar ones. Each
# "person" is a voice plus its own pitch shift (cents), which keeps them apart;
# the first 16 voices come back a second time shifted well up.
people=(); shifts=()
for ((k = 0; k < ${#voices[@]}; k++)); do
    people+=("${voices[$k]}"); shifts+=($(( (k % 5 - 2) * 250 )))
done
for ((k = 0; k < 16; k++)); do
    people+=("${voices[$k]}"); shifts+=(700)
done
count=${#people[@]}
sox -n -r 16000 -c 1 -b 16 "$parts/gap.wav" trim 0.0 0.5
files=()
for round in 1 2; do
    for ((k = 0; k < count; k++)); do
        raw="$parts/raw_r${round}_$k.wav"
        clip="$parts/r${round}_$k.wav"
        say -v "${people[$k]}" -o "$raw" --file-format=WAVE --data-format=LEI16@16000 \
            "${lines[$(( (k + round * 7) % ${#lines[@]} ))]}"
        sox "$raw" -r 16000 -c 1 -b 16 "$clip" pitch "${shifts[$k]}"
        files+=("$clip" "$parts/gap.wav")
    done
done
sox "${files[@]}" "$parts/meeting.wav"
afconvert -f m4af -d aac "$parts/meeting.wav" "$parts/many-voices.m4a"
path_guard install "$out_arg" "$parts" || exit 2
echo "Wrote $out/many-voices.m4a"
