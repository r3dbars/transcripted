#!/bin/bash
set -euo pipefail
umask 077
export TRANSCRIPTED_DISABLE_FILE_LOGGER=1
cd "$RUNNER_TEMP"
unzip -q rc.zip -d candidate
b="$RUNNER_TEMP/candidate/build"
dmg="$b/Transcripted-1.1.90.dmg"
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
  test "$(plutil -extract "$field" raw "$plist")" = 1.1.90
done
rev=$(plutil -extract TranscriptedBuildRevision raw "$plist")
[[ ${#rev} -ge 7 && 0d8648e78da143aa7b329391e2f344c654f15a88 == "$rev"* ]]
echo "Candidate revision $rev"
shasum -a 256 "$b/Transcripted-1.1.90.dSYM.zip"
plutil -extract SUPublicEDKey raw "$plist"
plutil -extract SUFeedURL raw "$plist"
ditto -x -k "$b/Transcripted-1.1.90.dSYM.zip" "$PWD"
uuid=$(dwarfdump --uuid "$app/Contents/MacOS/Transcripted" | awk '/^UUID:/{print $2}')
test -n "$uuid"
test "$uuid" = "$(dwarfdump --uuid Transcripted.app.dSYM | awk '/^UUID:/{print $2}')"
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
curl -fsSL --retry 3 https://github.com/r3dbars/transcripted/releases/download/v1.1.89/Transcripted-1.1.89.dmg -o previous.dmg
echo "156aa4d89ffe97f6774271996466285bbfb1b44ff68661490a74d802e4b6442d  previous.dmg" | shasum -a 256 -c -
bash "$GITHUB_WORKSPACE/scripts/release/fetch-sparkle-tools.sh"
hdiutil attach -nobrowse -readonly -mountpoint "$PWD/old" previous.dmg >/dev/null
trap 'hdiutil detach "$PWD/old" -quiet' EXIT
mkdir -p client/old
cp old/Transcripted.app/Contents/Info.plist client/old/
curl -fsSL https://github.com/r3dbars/transcripted/releases/download/v1.1.89/appcast.xml -o client/prior-appcast.xml
echo "fbeddc3c06562c40252f53c02ba8ffac8c87a74dd6e32d07e118ce8da33e92e4  client/prior-appcast.xml" | shasum -a 256 -c -
(cd "$GITHUB_WORKSPACE" && R="$work/client" python3 - "$b" <<'VERIFY'
import os,sys,pathlib,hashlib,subprocess,json,plistlib,xml.etree.ElementTree as ET
r=pathlib.Path(os.environ['R'])
base=pathlib.Path(sys.argv[1])
feed=base/'appcast.xml'
p=plistlib.loads((r/'old/Info.plist').read_bytes())
assert p['CFBundleVersion']=='1.1.89' and p['SURequireSignedFeed'] and p['SUVerifyUpdateBeforeExtraction']
key=p['SUPublicEDKey']
subprocess.run(['node','scripts/release/verify-sparkle-appcast.mjs',feed,key],check=True,stdout=sys.stderr)
s='{http://www.andymatuschak.org/xml-namespaces/sparkle}'
items=ET.parse(feed).findall('channel/item')
prev=ET.parse(r/'prior-appcast.xml').findall('channel/item')
v='1.1.90'
assert [i.findtext(s+'version') for i in items]==[v]+[i.findtext(s+'version') for i in prev]
i=items[0]
assert i.findtext(s+'shortVersionString')==v and i.findtext(s+'minimumSystemVersion')==p['LSMinimumSystemVersion']=='26.0'
assert i.findtext(s+'hardwareRequirements')=='arm64' and i.find(s+'criticalUpdate').get(s+'version')=='1.1.63'
assert i.findtext(s+'fullReleaseNotesLink')=='https://github.com/r3dbars/transcripted/releases/tag/v'+v
def asset(path):
 with path.open('rb') as f:
  return dict(name=path.name,size=path.stat().st_size,sha256=hashlib.sha256(f.read()).hexdigest())
result=[asset(feed)]
for e in i.iter('enclosure'):
 old=e.get(s+'deltaFrom')
 name=f'Transcripted{v}-{old}.delta' if old else f'Transcripted-{v}.dmg'
 assert e.get('url')=='https://github.com/r3dbars/transcripted/releases/download/v'+v+'/'+name
 path=base/name
 if not path.exists() and old:path=base/'sparkle-deltas'/name
 assert path.is_file() and path.stat().st_size==int(e.get('length'))
 subprocess.run(['node','-e',"""const crypto=require("node:crypto"),fs=require("node:fs");const [file,pub,sig]=process.argv.slice(1);const key=crypto.createPublicKey({key:Buffer.concat([Buffer.from("302a300506032b6570032100","hex"),Buffer.from(pub,"base64")]),format:"der",type:"spki"});if(!crypto.verify(null,fs.readFileSync(file),key,Buffer.from(sig,"base64")))process.exit(1)""",path,key,e.get(s+'edSignature')],check=True)
 result.append({**asset(path),'url':e.get('url'),'Ed25519':'PASS'})
assert len(set(x['name'] for x in result))==len(result)
assert set(x.name for x in base.rglob('*.delta'))==set(d['name'] for d in result if d['name'].endswith('.delta'))
print(json.dumps(result,indent=2))

VERIFY
)
"$GITHUB_WORKSPACE/deps-tools/sparkle/bin/BinaryDelta" apply old/Transcripted.app Patched.app "$b/sparkle-deltas/Transcripted1.1.90-1.1.89.delta"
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
