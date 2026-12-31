#!/bin/bash
set -euo pipefail
umask 077
export TRANSCRIPTED_DISABLE_FILE_LOGGER=1
cd "$RUNNER_TEMP"
unzip -q rc.zip -d candidate
b="$RUNNER_TEMP/candidate/build"
dmg="$b/Transcripted-1.1.89.dmg"
mkdir -p old new relocated home tmp container output
codesign --verify --strict "$dmg"
xcrun stapler validate "$dmg"
hdiutil attach -nobrowse -readonly -mountpoint "$PWD/new" "$dmg" >/dev/null
trap 'hdiutil detach "$PWD/new" -quiet' EXIT
app="$PWD/relocated/Transcripted.app"
ditto new/Transcripted.app "$app"
hdiutil detach "$PWD/new" -quiet
trap - EXIT
codesign --verify --deep --strict "$app"
codesign -dv --verbose=4 "$app" 2>&1 | grep -E '^CodeDirectory.*runtime'
spctl -a -t exec "$app"
plist="$app/Contents/Info.plist"
for field in CFBundleVersion CFBundleShortVersionString; do
  test "$(plutil -extract "$field" raw "$plist")" = 1.1.89
done
rev=$(plutil -extract TranscriptedBuildRevision raw "$plist")
[[ ${#rev} -ge 7 && aa718509088720dc20d01b6b2494840a8577949b == "$rev"* ]]
echo "Candidate revision $rev"
ditto -x -k "$b/Transcripted-1.1.89.dSYM.zip" "$PWD"
uuid=$(dwarfdump --uuid "$app/Contents/MacOS/Transcripted" | awk '/^UUID:/{print $2}')
test -n "$uuid" && test "$uuid" = "$(dwarfdump --uuid Transcripted.app.dSYM | awk '/^UUID:/{print $2}')"
echo "App dSYM UUID $uuid"
for tool in transcripted-cli transcripted-mcp; do
  echo "$tool UUID $(dwarfdump --uuid "$app/Contents/Helpers/$tool" | awk '/^UUID:/{print $2}')"
  shasum -a 256 "$app/Contents/Helpers/$tool" | awk '{print $1}'
done
cli="$app/Contents/Helpers/transcripted-cli"
for command in transcribe import-audio; do
  TRANSCRIPTED_AUTOMATED_HARNESS=1 TRANSCRIPTED_CONTAINER_DIR="$PWD/container" "$cli" "$command" --help > "$command-help.txt"
  grep -A5 -e '--model <model> .*Override' "$command-help.txt"
  grep -q 'cohere-nano' "$command-help.txt"
done
work="$PWD"
say -r 150 -o test.aiff 'Today we are testing the local meeting transcription workflow. The original recording must stay safe. We will save a readable transcript and check that the command reports success only after all files have been written. Tomorrow we will review the project schedule and confirm the next steps.'
afconvert -f WAVE -d LEI16 test.aiff test.wav
env -i HOME="$work/home" CFFIXED_USER_HOME="$work/home" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="$work/tmp/" TRANSCRIPTED_DISABLE_FILE_LOGGER=1 TRANSCRIPTED_AUTOMATED_HARNESS=1 TRANSCRIPTED_CONTAINER_DIR="$work/container" TRANSCRIPTED_SUPPORT_ROOT="$work/container" /usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*)' "$app/Contents/Helpers/transcripted-cli" import-audio "$work/test.wav" --output-dir "$work/output" --title 'CLI release fixture' --diarization-engine nemotron --speaker-embedder redimnet2 --no-speaker-identification --no-download --json > "$work/cli.json" 2> "$work/cli.log"
grep -F 'Speech model: Parakeet TDT V3' "$work/cli.log"
python3 - "$work" <<'PY'
import pathlib,json,sys,subprocess,re
w=pathlib.Path(sys.argv[1])
o=json.loads((w/'cli.json').read_text())
t,a=[pathlib.Path(o[k]).resolve() for k in ('transcriptPath','audioPath')]
assert all((w/'output').resolve() in f.parents and f.is_file() for f in (t,a))
s=t.read_text().lower()
assert o['captureID'].lower() in s and all(k in s for k in ['recording','transcript','schedule','parakeet_local','nemotron_offline'])
assert len(list((w/'output').rglob('*.md')))==1 and len(list((w/'output').rglob('*.wav')))==1
def duration(p):
 return float(re.search('estimated duration: ([0-9.]+)',subprocess.check_output(['afinfo',p],text=True)).group(1))
assert duration(a)>10 and abs(duration(a)-duration(w/'test.wav'))<0.1
print('Packaged CLI synthetic import PASS. Retained WAV seconds',duration(a))
PY
codesign --verify --deep --strict "$app"
curl -fsSL --retry 3 https://github.com/r3dbars/transcripted/releases/download/v1.1.88/Transcripted-1.1.88.dmg -o previous.dmg
echo "23aab79edace54e81f04647943243253cd50cbc96e21c8087ac717ae0c320850  previous.dmg" | shasum -a 256 -c -
bash "$GITHUB_WORKSPACE/scripts/release/fetch-sparkle-tools.sh"
hdiutil attach -nobrowse -readonly -mountpoint "$PWD/old" previous.dmg >/dev/null
trap 'hdiutil detach "$PWD/old" -quiet' EXIT
"$GITHUB_WORKSPACE/deps-tools/sparkle/bin/BinaryDelta" apply old/Transcripted.app Patched.app "$b/sparkle-deltas/Transcripted1.1.89-1.1.88.delta"
hdiutil detach "$PWD/old" -quiet
trap - EXIT
codesign --verify --deep --strict Patched.app
  python3 - "$app" "$work/Patched.app" <<'COMPARE'
import sys,pathlib,hashlib,os
def snapshot(root):
 out={}
 for p in root.rglob('*'):
  value=os.readlink(p) if p.is_symlink() else hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else 'directory'
  out[str(p.relative_to(root))]=value
 return out
a,b=map(snapshot,map(pathlib.Path,sys.argv[1:]))
diffs=[k for k in a.keys()|b.keys() if a.get(k)!=b.get(k)]
assert not diffs,diffs[:6]
print(len(a),'bundle entries match')
COMPARE
