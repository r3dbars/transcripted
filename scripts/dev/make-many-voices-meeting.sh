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
# Check the path before anything is created: no `..`, no symlink anywhere on
# it, strictly inside build/ and never the app bundle. Prints the real path.
out=$(python3 - "${1:-build/many-voices-fixture}" <<'PYOUT'
from pathlib import Path
import sys
root = Path.cwd().resolve()
build = root / "build"
given = Path(sys.argv[1])
if ".." in given.parts:
    raise SystemExit("Output must not contain ..")
target = given if given.is_absolute() else root / given
node = target
while True:
    if node.is_symlink():
        raise SystemExit(f"Refusing a symlinked output path: {node}")
    if node == root or node.parent == node:
        break
    node = node.parent
resolved = target.resolve()
if (resolved == build or not resolved.is_relative_to(build)
        or resolved.is_relative_to(build / "Transcripted.app")):
    raise SystemExit(f"Output must be under {build}/")
print(resolved)
PYOUT
) || exit 2
mkdir -p "$out"
parts=$(mktemp -d "$out/parts.XXXXXX")
cleanup() {
    # Only the scratch folder this run made, never a redirected one.
    if [ -d "$parts" ] && [ ! -L "$parts" ] && [ "$(dirname "$parts")" = "$out" ]; then
        rm -rf "$parts"
    fi
}
trap cleanup EXIT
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
afconvert -f m4af -d aac "$parts/meeting.wav" "$out/many-voices.m4a"
echo "Wrote $out/many-voices.m4a"
