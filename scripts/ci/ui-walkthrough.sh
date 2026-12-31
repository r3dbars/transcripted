#!/bin/bash
# Launch a built Transcripted.app and walk the main UI: onboarding, Settings,
# menu bar, dictation library, and (when isolation and Accessibility allow)
# the recording chrome. Writes screenshots, an optional short video, a JSON
# report, and a hardware-gaps file. Never reads the real capture library.
#
# Usage:
#   bash scripts/ci/ui-walkthrough.sh [--app PATH] [--out DIR]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO_ROOT"

APP="build/Transcripted.app"
OUT="build/ui-walkthrough"
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,12p' "$0"
            exit 0
            ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

mkdir -p "$OUT/screenshots"
export TRANSCRIPTED_DISABLE_FILE_LOGGER=1
# shellcheck source=prepare-macos-ci.sh
. "$REPO_ROOT/scripts/ci/prepare-macos-ci.sh"
_transcripted_prepare_macos_ci

if ! /usr/bin/python3 "$REPO_ROOT/scripts/ops/native-smoke-isolation.py"; then
    echo "ui-walkthrough: isolation blocked this account; refusing to launch." >&2
    exit 1
fi

if [ ! -d "$APP" ]; then
    echo "ui-walkthrough: missing app bundle $APP" >&2
    ls -la "$(dirname "$APP")" >&2 || true
    exit 1
fi
if [ ! -x "$APP/Contents/MacOS/Transcripted" ]; then
    echo "ui-walkthrough: app binary missing or not executable in $APP" >&2
    exit 1
fi

xattr -cr "$APP" >/dev/null 2>&1 || true

write_hardware_gaps() {
    local blackhole="no"
    local bluetooth="unknown"
    local ane="unproven on Apple VirtualMac"
    if system_profiler SPAudioDataType 2>/dev/null | grep -q "BlackHole"; then
        blackhole="yes (virtual device present)"
    fi
    if system_profiler SPBluetoothDataType 2>/dev/null | grep -qi "State: Off"; then
        bluetooth="off"
    elif system_profiler SPBluetoothDataType 2>/dev/null | grep -qi "Bluetooth"; then
        bluetooth="on or available (no headset exercised)"
    fi
    cat > "$OUT/hardware-gaps.md" <<EOF
# UI walkthrough: what this VM can and cannot prove

This run is a throwaway Mac (Grok Build or hosted GitHub). It must not be
read as hardware QA on the owner's desk.

## Exercised here

- App launch through the automated harness (isolated HOME, no real prefs)
- Onboarding chrome as far as the microphone ask (no TCC prompt is accepted)
- Menu bar popover (left-click path; right-click is the same popover)
- Settings: Meetings, Dictations, Speakers, Agent, Stats, General/Storage/About
- Dictation library row from a synthetic fixture (not a real capture)
- Virtual audio: BlackHole: ${blackhole}

## Not tested without hardware / host TCC

| Surface | Why it is skipped |
| --- | --- |
| DJI / wireless mic button | Needs a real HID device and Input Monitoring. No fake HID. |
| Bluetooth / AirPods | Bluetooth is ${bluetooth}. A fresh AVAudioEngine inputNode would bind the default input; this VM must not be treated as AirPods proof. |
| Built-in or USB microphone | Microphone TCC is not granted to this harness. Starting a take would prompt or record silence. |
| Neural Engine / ANE quality | VirtualMac2,1. Model download and token quality are not measured. |
| Meeting system-audio capture | ScreenCaptureKit / system-audio TCC is a user prompt. BlackHole can stand in for a loopback device but does not prove a Zoom/Meet tap. |
| Developer ID signing, notarization, Sparkle install | Out of scope for this job. |
| Writing overlay / screen recording of other apps | Needs Screen Recording TCC and a real target app. |

EOF
}

write_hardware_gaps

# Desktop snapshot even if AX later fails.
/usr/sbin/screencapture -x "$OUT/screenshots/00-desktop-before.png" >/dev/null 2>&1 || true

VIDEO="$OUT/walkthrough.mov"
REC_PID=""
start_video() {
    # screencapture -v needs Screen Recording TCC. Failure is a gap, not a
    # product failure. macOS has no timeout(1); bound the clip in the walker.
    /usr/sbin/screencapture -v "$VIDEO" >/dev/null 2>&1 &
    REC_PID=$!
    sleep 1
    if ! kill -0 "$REC_PID" 2>/dev/null; then
        REC_PID=""
        echo "ui-walkthrough: screen recording did not start (likely TCC). Continuing." >&2
        rm -f "$VIDEO"
    fi
}

stop_video() {
    if [ -n "$REC_PID" ]; then
        kill -INT "$REC_PID" 2>/dev/null || true
        perl -e 'alarm 8; waitpid($ARGV[0],0)' "$REC_PID" 2>/dev/null || true
        kill -KILL "$REC_PID" 2>/dev/null || true
        wait "$REC_PID" 2>/dev/null || true
        REC_PID=""
    fi
}
trap stop_video EXIT

start_video

echo "==> Building transcripted-qa"
swift build --package-path Tools/TranscriptedQA
QA_BIN="$(swift build --package-path Tools/TranscriptedQA --show-bin-path)/transcripted-qa"

set +e
"$QA_BIN" ui-smoke \
    --app "$APP" \
    --report "$OUT/ui-smoke.json" \
    --screenshots-dir "$OUT/screenshots" \
    --walkthrough \
    --timeout 20
SMOKE_STATUS=$?
set -e

stop_video
trap - EXIT

/usr/sbin/screencapture -x "$OUT/screenshots/99-desktop-after.png" >/dev/null 2>&1 || true

python3 - "$OUT/ui-smoke.json" "$SMOKE_STATUS" <<'PY'
import json, sys
path, status = sys.argv[1], int(sys.argv[2])
try:
    report = json.load(open(path))
except Exception:
    sys.exit(1 if status != 0 else 0)
checks = {c.get("id"): c for c in report.get("checks", [])}
isolation = checks.get("native-smoke-isolation", {})
if isolation.get("status") == "INCOMPLETE":
    sys.exit(1)
if report.get("status") == "FAIL":
    sys.exit(1)
# Incomplete AX or hardware gaps are expected on hosted runners without TCC.
sys.exit(0)
PY
