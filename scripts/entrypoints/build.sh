#!/bin/bash
# Build Transcripted - local dictation + meeting transcription app

set -euo pipefail

ENTRYPOINT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$ENTRYPOINT_DIR/../.." && pwd)"
cd "$REPO_ROOT"

APP_NAME="Transcripted"
BUILD_DIR="build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/$APP_NAME"
STAGED_APP_BINARY="$BUILD_DIR/$APP_NAME-bin"
LOCAL_ENTITLEMENTS="config/entitlements/local.plist"
SIGN_IDENTITY="${SIGN_IDENTITY:-${SIGNING_IDENTITY:-}}"
OPEN_APP_AFTER_BUILD="${OPEN_APP_AFTER_BUILD:-1}"
# The ReDimNet2 voiceprint model (15 MB) is bundled when it is in the local cache.
# BUNDLE_VOICEPRINT_MODEL=0 leaves it out to try the app's fallback model.
BUNDLE_VOICEPRINT_MODEL="${BUNDLE_VOICEPRINT_MODEL:-1}"
SWIFTC_NUM_THREADS="${SWIFTC_NUM_THREADS:-$(sysctl -n hw.ncpu 2>/dev/null || printf '8')}"
MCP_PACKAGE_DIR="Tools/TranscriptedMCP"
MCP_BINARY="$MCP_PACKAGE_DIR/.build/release/transcripted-mcp"
BUNDLED_MCP_BINARY="$APP_BUNDLE/Contents/Helpers/transcripted-mcp"
# Pinned by build-deps.sh: the llama-server helper for Meeting Titles and agent search, signature removed.
LLAMA_SERVER_BINARY="deps-tools/llama-server"
BUNDLED_LLAMA_SERVER="$APP_BUNDLE/Contents/Helpers/llama-server"
KEYBOARD_ENTITLEMENTS="config/entitlements/keyboard.plist"
DEPS_ARCHIVE="deps-libs/libDraftDeps.a"
DEPS_BUILD_STAMP="deps-libs/.build-deps-stamp"
DEPS_MODULE_ROOT="deps-modules"
DEPS_FRAMEWORK_ROOT="deps-frameworks"
SENTRY_FRAMEWORK="$DEPS_FRAMEWORK_ROOT/Sentry.framework"
SPARKLE_FRAMEWORK="$DEPS_FRAMEWORK_ROOT/Sparkle.framework"
TRANSCRIPTED_CORE_MODULE="$DEPS_MODULE_ROOT/TranscriptedCore.swiftmodule/arm64-apple-macos.swiftmodule"
ARGMAX_CORE_MODULE="$DEPS_MODULE_ROOT/ArgmaxCore.swiftmodule/arm64-apple-macos.swiftmodule"
WHISPERKIT_MODULE="$DEPS_MODULE_ROOT/WhisperKit.swiftmodule/arm64-apple-macos.swiftmodule"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --no-open)
            OPEN_APP_AFTER_BUILD=0
            ;;
        --open)
            OPEN_APP_AFTER_BUILD=1
            ;;
        *)
            echo "Unknown option: $1"
            echo "Usage: bash build.sh [--no-open|--open]"
            exit 1
            ;;
    esac
    shift
done

source "$ENTRYPOINT_DIR/lib/deps-staleness.sh"
source "$ENTRYPOINT_DIR/lib/running-bundle-guard.sh"

ensure_build_prerequisites() {
    if [ ! -f "$LOCAL_ENTITLEMENTS" ]; then
        echo "Missing entitlements file: $LOCAL_ENTITLEMENTS"
        exit 1
    fi
}

ensure_deps_ready() {
    local newest_input
    local build_stamp
    local newest_input_mtime
    local newest_input_path
    local build_stamp_mtime
    local build_stamp_path

    if [ -f "$DEPS_ARCHIVE" ] && [ -f "$DEPS_BUILD_STAMP" ] && [ -d "$DEPS_MODULE_ROOT" ] && [ -f "$TRANSCRIPTED_CORE_MODULE" ] && [ -f "$ARGMAX_CORE_MODULE" ] && [ -f "$WHISPERKIT_MODULE" ] && [ -d "$SENTRY_FRAMEWORK" ] && [ -d "$SPARKLE_FRAMEWORK" ] && [ -x "$LLAMA_SERVER_BINARY" ]; then
        if ! deps_toolchain_matches_stamp; then
            echo "Dependencies are stale for the current Swift toolchain."
            echo "Run: bash build-deps.sh --force"
            exit 1
        fi
        if dependency_inputs_match_stamp; then
            return 0
        fi
        newest_input="$(newest_dependency_input)"
        build_stamp="$(deps_build_stamp_info)"

        IFS=$'\t' read -r newest_input_mtime newest_input_path <<< "$newest_input"
        IFS=$'\t' read -r build_stamp_mtime build_stamp_path <<< "$build_stamp"

        if [ -n "$newest_input_mtime" ] && [ -n "$build_stamp_mtime" ] && [ "$newest_input_mtime" -gt "$build_stamp_mtime" ]; then
            echo "Dependencies are stale for TranscriptedCore."
            echo "Newest input:"
            echo "  $newest_input_path"
            echo "Built deps stamp:"
            echo "  $build_stamp_path"
            echo ""
            echo "Run: bash build-deps.sh --force"
            exit 1
        fi

        echo "Dependencies are stale for TranscriptedCore."
        echo "Dependency input digest is missing, invalid, unreadable, or changed."
        echo ""
        echo "Run: bash build-deps.sh --force"
        exit 1
    fi

    echo "Dependencies missing or stale for TranscriptedCore."
    echo "Expected:"
    echo "  $DEPS_ARCHIVE"
    echo "  $DEPS_BUILD_STAMP"
    echo "  $DEPS_MODULE_ROOT/"
    echo "  $TRANSCRIPTED_CORE_MODULE"
    echo "  $ARGMAX_CORE_MODULE"
    echo "  $WHISPERKIT_MODULE"
    echo "  $SENTRY_FRAMEWORK"
    echo "  $SPARKLE_FRAMEWORK"
    echo "  $LLAMA_SERVER_BINARY"
    echo ""
    echo "Run: bash build-deps.sh --force"
    exit 1
}

resolve_sign_identity() {
    local requested_identity="$1"
    local found_line

    if [ -n "$requested_identity" ]; then
        found_line="$(security find-identity -v -p codesigning 2>/dev/null | grep -F "$requested_identity" | head -1 || true)"
        if [ -z "$found_line" ]; then
            echo "Requested signing identity not found: $requested_identity"
            echo "Available identities:"
            security find-identity -v -p codesigning || true
            exit 1
        fi
        printf '%s\n' "$found_line"
        return 0
    fi

    found_line="$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application" | head -1 || true)"
    if [ -n "$found_line" ]; then
        printf '%s\n' "$found_line"
        return 0
    fi

    printf '%s\n' ""
}

verify_signature() {
    codesign --verify --deep --strict --verbose=4 "$APP_BUNDLE"
    codesign -dvvv --entitlements - "$APP_BUNDLE"
}

verify_launch_smoke() {
    if ! /usr/bin/python3 "$REPO_ROOT/scripts/ops/native-smoke-isolation.py"; then
        echo "Launch smoke skipped because account isolation could not be proven." >&2
        return 3
    fi
    local smoke_log="$REPO_ROOT/$BUILD_DIR/launch-smoke.log"
    local ui_report="$REPO_ROOT/$BUILD_DIR/launch-ui-smoke.json"
    local open_pid=""
    local pre_launch_app_pids=""
    local launch_smoke_dir=""
    local launch_app_bundle=""
    local launch_app_binary=""
    local launch_smoke_log=""
    local launch_smoke_home=""
    local launch_ui_report=""
    rm -f "$smoke_log"
    rm -f "$ui_report"

    cleanup_launch_smoke_app_bundle() {
        [ -n "$launch_smoke_dir" ] && rm -rf "$launch_smoke_dir"
    }

    persist_launch_smoke_artifacts() {
        [ -n "$launch_smoke_log" ] && [ -f "$launch_smoke_log" ] && cp "$launch_smoke_log" "$smoke_log"
        [ -n "$launch_ui_report" ] && [ -f "$launch_ui_report" ] && cp "$launch_ui_report" "$ui_report"
    }

    launch_smoke_dir="$(mktemp -d "/tmp/transcripted-launch-smoke.XXXXXX")"
    launch_app_bundle="$launch_smoke_dir/$APP_NAME.app"
    launch_app_binary="$launch_app_bundle/Contents/MacOS/$APP_NAME"
    launch_smoke_log="$launch_smoke_dir/launch-smoke.log"
    launch_smoke_home="$launch_smoke_dir/home"
    launch_ui_report="$launch_smoke_dir/launch-ui-smoke.json"
    mkdir -p "$launch_smoke_home"
    cp -R "$APP_BUNDLE" "$launch_app_bundle"

    snapshot_launch_smoke_app_pids() {
        pgrep -f "$launch_app_binary" || true
    }

    is_pre_launch_app_pid() {
        local candidate_pid="$1"
        printf '%s\n' "$pre_launch_app_pids" | grep -qx "$candidate_pid"
    }

    terminate_launch_smoke_app() {
        local app_pids
        local pid
        app_pids="$(snapshot_launch_smoke_app_pids)"
        for pid in $app_pids; do
            if ! is_pre_launch_app_pid "$pid"; then
                kill -TERM "$pid" 2>/dev/null || true
            fi
        done
        sleep 0.5
        app_pids="$(snapshot_launch_smoke_app_pids)"
        for pid in $app_pids; do
            if ! is_pre_launch_app_pid "$pid"; then
                kill -KILL "$pid" 2>/dev/null || true
            fi
        done
    }

    pre_launch_app_pids="$(snapshot_launch_smoke_app_pids)"

    /usr/bin/open -n -g -F -W \
        --stdout "$launch_smoke_log" \
        --stderr "$launch_smoke_log" \
        --env "CFFIXED_USER_HOME=$launch_smoke_home" \
        --env "HOME=$launch_smoke_home" \
        --env "TRANSCRIPTED_DISABLE_FILE_LOGGER=1" \
        --env "TRANSCRIPTED_DISABLE_RUNTIME_DIAGNOSTICS=1" \
        --env "TRANSCRIPTED_DISABLE_SINGLE_INSTANCE_GUARD=1" \
        --env "TRANSCRIPTED_LAUNCH_UI_SMOKE_REPORT=$launch_ui_report" \
        --env "TRANSCRIPTED_LAUNCH_UI_SMOKE_TERMINATE_AFTER_REPORT=1" \
        "$launch_app_bundle" >>"$launch_smoke_log" 2>&1 &
    open_pid=$!

    # Wait at least as long as the launch-to-interactive budget scored below
    # (plus 2s to write the report), so a slow-but-in-budget launch reaches
    # the budget check instead of failing here. Never less than the old 5s.
    local launch_wait_ms="${TRANSCRIPTED_MAX_LAUNCH_INTERACTIVE_MS:-3000}"
    case "$launch_wait_ms" in ''|*[!0-9]*) launch_wait_ms=3000 ;; esac
    local launch_wait_ticks=$(( (launch_wait_ms + 2000) / 100 ))
    [ "$launch_wait_ticks" -ge 50 ] || launch_wait_ticks=50

    for _ in $(seq 1 "$launch_wait_ticks"); do
        if [ -s "$launch_ui_report" ]; then
            break
        fi
        if ! kill -0 "$open_pid" 2>/dev/null; then
            break
        fi
        sleep 0.1
    done

    if ! kill -0 "$open_pid" 2>/dev/null && [ ! -s "$launch_ui_report" ]; then
        wait "$open_pid" || true
        persist_launch_smoke_artifacts
        echo "Transcripted exited during launch smoke."
        echo "Smoke log:"
        cat "$smoke_log"
        cleanup_launch_smoke_app_bundle
        return 1
    fi

    if [ ! -s "$launch_ui_report" ]; then
        persist_launch_smoke_artifacts
        echo "Transcripted launch UI smoke report was not written."
        echo "Smoke log:"
        cat "$smoke_log"
        terminate_launch_smoke_app
        kill "$open_pid" 2>/dev/null || true
        wait "$open_pid" 2>/dev/null || true
        cleanup_launch_smoke_app_bundle
        return 1
    fi

    if ! /usr/bin/python3 - "$launch_ui_report" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as handle:
    report = json.load(handle)

errors = report.get("meetingOverlayActionFailures", ["Missing overlay action smoke result"])
if report.get("meetingOverlayDurationUpdates") != [0, 1, 2, 5]:
    errors.append("meeting overlay did not collapse recording-duration refreshes to whole seconds")
if not report.get("appLaunched"):
    errors.append("appLaunched was false")
if not report.get("statusItemExists"):
    errors.append("status item was missing")
if not report.get("popoverConfigured"):
    errors.append("popover was not configured")
if not report.get("onboardingCompleted"):
    errors.append("onboarding was not completed for smoke")

actions = report.get("content", {}).get("primaryActions", {})
for key, expected in {
    "startDictation": ("Start Dictation", "transcripted.menubar.primary.start-dictation"),
    "startMeeting": ("Record Meeting", "transcripted.menubar.primary.start-meeting"),
}.items():
    expected_title, expected_identifier = expected
    row = actions.get(key) or {}
    if row.get("title") != expected_title:
        errors.append(f"{key} title was {row.get('title')!r}")
    if row.get("automationIdentifier") != expected_identifier:
        errors.append(f"{key} automation identifier was {row.get('automationIdentifier')!r}")
    if not row.get("isVisible"):
        errors.append(f"{key} row was hidden")
for key in ("startDictation", "startMeeting"):
    row = actions.get(key) or {}
    if not row.get("isEnabled"):
        errors.append(f"{key} row was disabled")
# The two buttons show short titles; check what is on screen too.
for key, expected_display in {"startMeeting": "Record", "startDictation": "Dictate"}.items():
    row = actions.get(key) or {}
    if row.get("displayTitle") != expected_display:
        errors.append(f"{key} shows {row.get('displayTitle')!r}, expected {expected_display!r}")

utility_actions = report.get("content", {}).get("utilityActions", {})
# The update row shows only while an update is downloading; the manual check
# lives in About. A launch with nothing to update keeps it hidden.
update_row = utility_actions.get("checkUpdates") or {}
if update_row.get("automationIdentifier") != "transcripted.menubar.utility.check-updates":
    errors.append(f"checkUpdates automation identifier was {update_row.get('automationIdentifier')!r}")
if update_row.get("isVisible"):
    errors.append("checkUpdates row was visible with no update to show")
for key, expected in {
    "openTranscripted": ("Open Transcripted", "transcripted.menubar.utility.open-transcripted"),
    "quit": ("Quit", "transcripted.menubar.utility.quit"),
}.items():
    expected_title, expected_identifier = expected
    row = utility_actions.get(key) or {}
    if row.get("title") != expected_title:
        errors.append(f"{key} title was {row.get('title')!r}")
    if row.get("automationIdentifier") != expected_identifier:
        errors.append(f"{key} automation identifier was {row.get('automationIdentifier')!r}")
    if not row.get("isVisible"):
        errors.append(f"{key} row was hidden")
for key in ("openTranscripted", "quit"):
    row = utility_actions.get(key) or {}
    if not row.get("isEnabled"):
        errors.append(f"{key} row was disabled")

header = report.get("content", {}).get("header", {})
if header.get("statusText") not in ("Ready", "On demand", "Cached"):
    errors.append(f"unexpected header status {header.get('statusText')!r}")

if errors:
    print("Launch UI smoke failed:")
    for error in errors:
        print(f"- {error}")
    sys.exit(1)
PY
    then
        persist_launch_smoke_artifacts
        terminate_launch_smoke_app
        kill "$open_pid" 2>/dev/null || true
        wait "$open_pid" 2>/dev/null || true
        cleanup_launch_smoke_app_bundle
        return 1
    fi

    if ! wait "$open_pid"; then
        persist_launch_smoke_artifacts
        echo "Transcripted exited with an error during launch smoke."
        echo "Smoke log:"
        cat "$smoke_log"
        cleanup_launch_smoke_app_bundle
        return 1
    fi

    persist_launch_smoke_artifacts
    cleanup_launch_smoke_app_bundle
}

sign_embedded_code() {
    local sign_hash="$1"
    local framework_path
    local nested_code_path
    local helper_path
    local input_method_path

    while IFS= read -r -d '' nested_code_path; do
        codesign --force --sign "$sign_hash" "$nested_code_path"
    done < <(
        find "$APP_BUNDLE/Contents/Frameworks" \
            \( -path "*/Sparkle.framework/Versions/*/Updater.app" \
            -o -path "*/Sparkle.framework/Versions/*/XPCServices/*.xpc" \
            -o -path "*/Sparkle.framework/Versions/*/Autoupdate" \) \
            -print0 | sort -z
    )

    for framework_path in "$APP_BUNDLE"/Contents/Frameworks/*.framework; do
        [ -d "$framework_path" ] || continue
        codesign --force --sign "$sign_hash" "$framework_path"
    done

    for helper_path in "$APP_BUNDLE"/Contents/Helpers/*; do
        [ -f "$helper_path" ] || continue
        codesign --force --sign "$sign_hash" "$helper_path"
    done

    # The Writing keyboard is a nested input-method bundle with no nested code
    # of its own. Signing is inside-out, so it's signed here, before the outer
    # app. With no keyboard bundle this loop does nothing.
    for input_method_path in "$APP_BUNDLE/Contents/Library/Input Methods"/*.app; do
        [ -d "$input_method_path" ] || continue
        codesign --force --sign "$sign_hash" \
            --entitlements "$KEYBOARD_ENTITLEMENTS" \
            "$input_method_path"
    done
}

bundle_mcp_server() {
    echo "Building Transcripted MCP server..."
    swift build -c release --package-path "$MCP_PACKAGE_DIR"

    if [ ! -x "$MCP_BINARY" ]; then
        echo "MCP build finished without a runnable binary: $MCP_BINARY"
        exit 1
    fi

    cp "$MCP_BINARY" "$BUNDLED_MCP_BINARY"
    chmod 755 "$BUNDLED_MCP_BINARY"
}

# The local inference helper for Meeting Titles and agent search. sign_embedded_code's Helpers loop signs it.
bundle_llama_server() {
    cp "$LLAMA_SERVER_BINARY" "$BUNDLED_LLAMA_SERVER"
    chmod 755 "$BUNDLED_LLAMA_SERVER"
}

echo "Building Transcripted..."

refuse_if_bundle_running "$APP_BUNDLE"
ensure_build_prerequisites
ensure_deps_ready

# Clean
rm -rf "$BUILD_DIR"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"
mkdir -p "$APP_BUNDLE/Contents/Frameworks"
mkdir -p "$APP_BUNDLE/Contents/Helpers"

echo "Bundling Cohere Nano’s local dictation runtime..."
bash scripts/models/cohere-nano/bundle.sh "$APP_BUNDLE" "$BUILD_DIR/cohere-nano"

# Parakeet downloads at first launch on local builds; build-beta.sh bundles it.

# Bundle the ReDimNet2 b4 voiceprint model, the default speaker voiceprint.
# Best effort here: without it the app falls back to its previous voiceprint
# model. build-beta.sh requires it. MIT weights trained on VoxCeleb2; the
# notice ships in Resources/THIRD_PARTY_LICENSES.md.
source "$ENTRYPOINT_DIR/lib/voiceprint-model.sh"
VOICEPRINT_MODEL_DEST="$APP_BUNDLE/Contents/Resources/$VOICEPRINT_MODEL_BUNDLE_DIR"
if [ "$BUNDLE_VOICEPRINT_MODEL" = "0" ]; then
    echo "Skipping bundled ReDimNet2 voiceprint model (BUNDLE_VOICEPRINT_MODEL=0); the app uses its fallback voiceprint model."
elif voiceprint_problems="$(voiceprint_model_problems "$VOICEPRINT_MODEL_CACHE")"; then
    echo "Bundling ReDimNet2 voiceprint model from $VOICEPRINT_MODEL_CACHE..."
    rm -rf "$VOICEPRINT_MODEL_DEST"
    mkdir -p "$VOICEPRINT_MODEL_DEST"
    ditto "$VOICEPRINT_MODEL_CACHE" "$VOICEPRINT_MODEL_DEST/Model.mlmodelc"
else
    echo "ReDimNet2 voiceprint model not bundled — the app falls back to its previous voiceprint model."
    printf '%s\n' "$voiceprint_problems" | sed 's/^/  /'
    echo "  Install it with: bash scripts/models/redimnet2/install.sh (see scripts/models/redimnet2/README.md)"
fi

# Copy Info.plist
cp Info.plist "$APP_BUNDLE/Contents/"
/usr/libexec/PlistBuddy -c "Set :TranscriptedBuildChannel local" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :TranscriptedBuildChannel string local" "$APP_BUNDLE/Contents/Info.plist"
BUILD_REVISION="$(git rev-parse --short=12 HEAD 2>/dev/null || printf 'unknown')"
/usr/libexec/PlistBuddy -c "Set :TranscriptedBuildRevision $BUILD_REVISION" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :TranscriptedBuildRevision string $BUILD_REVISION" "$APP_BUNDLE/Contents/Info.plist"

# Copy bundled app resources: sounds, skills, analytics tables, and
# Resources/THIRD_PARTY_LICENSES.md (the notices the bundled components require)
if [ -d "Resources" ]; then
    cp -R Resources/. "$APP_BUNDLE/Contents/Resources/"
fi

# Light + dark app icon for macOS 26 (Assets.car); Transcripted.icns stays the fallback
source "$ENTRYPOINT_DIR/lib/compile-app-icon.sh"
compile_app_icon "$APP_BUNDLE"

bundle_mcp_server
bundle_llama_server

# Shared frameworks/linker/source arguments — single source of truth with
# build-beta.sh so dev and shipped builds cannot diverge.
source "$ENTRYPOINT_DIR/lib/swiftc-app-args.sh"
build_app_swiftc_args
# Local/debug builds compile the agent test control surface. Release
# builds (build-beta.sh) never set this flag and fail if the compiled
# binary contains the channel's env-var name.

cp -R "$SENTRY_FRAMEWORK" "$APP_BUNDLE/Contents/Frameworks/"
cp -R "$SPARKLE_FRAMEWORK" "$APP_BUNDLE/Contents/Frameworks/"

source "$ENTRYPOINT_DIR/lib/bundle-cli.sh"
bundle_transcripted_cli "$REPO_ROOT" "$APP_BUNDLE"

# Writing keyboard (IMKit input method). Built before the nested-code signing
# step so it is signed inside-out with the rest of the app.
source "$ENTRYPOINT_DIR/lib/bundle-input-method.sh"
bundle_transcripted_input_method "$REPO_ROOT" "$APP_BUNDLE"

# Compile
echo "Compiling..."
echo "Swift compiler threads: $SWIFTC_NUM_THREADS"
rm -f "$STAGED_APP_BINARY"
swiftc \
    -O \
    -whole-module-optimization \
    -num-threads "$SWIFTC_NUM_THREADS" \
    -o "$STAGED_APP_BINARY" \
    "${APP_SWIFTC_LINK_ARGS[@]}" \
    -D TRANSCRIPTED_OVERLAY_SMOKE Tests/Integration/MeetingOverlayActionSmoke.swift Tests/Integration/LongMeetingPageBench.swift \
    "${APP_SOURCE_FILES[@]}" \
    "${APP_SWIFTC_TAIL_ARGS[@]}" \
    2>&1

mv "$STAGED_APP_BINARY" "$APP_BINARY"

if [ ! -x "$APP_BINARY" ]; then
    echo "Build finished without a runnable app binary: $APP_BINARY"
    exit 1
fi

SIGN_MATCH="$(resolve_sign_identity "$SIGN_IDENTITY")"
SIGN_HASH=""
SIGN_NAME=""
if [ -n "$SIGN_MATCH" ]; then
    SIGN_HASH="$(echo "$SIGN_MATCH" | awk '{print $2}')"
    SIGN_NAME="$(echo "$SIGN_MATCH" | sed 's/.*"\(.*\)"/\1/')"
fi

if [ -n "$SIGN_HASH" ]; then
    echo "Signing with: ${SIGN_NAME:-$SIGN_HASH} ($SIGN_HASH)"
    sign_embedded_code "$SIGN_HASH"
    codesign --force --sign "$SIGN_HASH" \
        --entitlements "$LOCAL_ENTITLEMENTS" \
        "$APP_BUNDLE"
else
    echo "No Developer ID found — signing ad-hoc (permissions may not persist)"
    sign_embedded_code "-"
    codesign --force --sign - \
        --entitlements "$LOCAL_ENTITLEMENTS" \
        "$APP_BUNDLE"
fi

echo "Verifying signature..."
verify_signature

if [ -n "$SIGN_HASH" ] && codesign -dv "$APP_BUNDLE" 2>&1 | grep -q "Signature=adhoc"; then
    echo "Expected Developer ID signature but binary is ad-hoc."
    exit 1
fi

LAUNCH_SMOKE_RAN=0
if [ "${TRANSCRIPTED_SKIP_LAUNCH_SMOKE:-0}" = "1" ]; then
    echo "⚠️  Skipping launch smoke (TRANSCRIPTED_SKIP_LAUNCH_SMOKE=1) — app launch is UNVERIFIED in this build"
elif ! /usr/bin/python3 "$REPO_ROOT/scripts/ops/native-smoke-isolation.py"; then
    echo "⚠️  Skipping launch smoke on this macOS account — app launch is UNVERIFIED in this build"
else
    echo "Running launch smoke check..."
    verify_launch_smoke
    LAUNCH_SMOKE_RAN=1
fi

echo "Checking performance budget..."
PERFORMANCE_BUDGET_ARGS=(--app "$APP_BUNDLE" --allow-missing-parakeet-model --max-app-mb 220 --max-resources-mb 80)
# The launch smoke (above) writes the interactive-readiness report; score its
# launch-to-interactive latency when it ran. Skipped smoke → no report → skip
# the budget rather than fail on a file that was intentionally not produced.
LAUNCH_UI_SMOKE_REPORT="$REPO_ROOT/$BUILD_DIR/launch-ui-smoke.json"
if [ "$LAUNCH_SMOKE_RAN" = "1" ] && [ -s "$LAUNCH_UI_SMOKE_REPORT" ]; then
    # CI sets TRANSCRIPTED_MAX_LAUNCH_INTERACTIVE_MS (more headroom in the
    # owner's Mac's job VM); everywhere else it stays 3000.
    PERFORMANCE_BUDGET_ARGS+=(--launch-ui-smoke "$LAUNCH_UI_SMOKE_REPORT" --max-launch-interactive-ms "${TRANSCRIPTED_MAX_LAUNCH_INTERACTIVE_MS:-3000}")
fi

scripts/ops/performance-budget.rb "${PERFORMANCE_BUDGET_ARGS[@]}"

echo "Long meeting page timing (throwaway branch)..."
if /usr/bin/python3 "$REPO_ROOT/scripts/ops/native-smoke-isolation.py"; then
    bench_home="$(mktemp -d /tmp/transcripted-page-bench.XXXXXX)"
    run_page_bench() {
        local pid waited=0
        env HOME="$bench_home" CFFIXED_USER_HOME="$bench_home" TRANSCRIPTED_AUTOMATED_HARNESS=1 \
            TRANSCRIPTED_DISABLE_FILE_LOGGER=1 TRANSCRIPTED_DISABLE_RUNTIME_DIAGNOSTICS=1 \
            TRANSCRIPTED_PAGE_BENCH_LINES="$1" TRANSCRIPTED_PAGE_BENCH_LIMIT="$2" \
            TRANSCRIPTED_PAGE_BENCH_AX="$3" TRANSCRIPTED_PAGE_BENCH_SAMPLE="${4:-0}" \
            "$APP_BINARY" 2>/dev/null | grep '^BENCH' &
        pid=$!
        while kill -0 "$pid" 2>/dev/null; do
            sleep 1
            waited=$((waited + 1))
            if [ "$waited" -ge 240 ]; then
                echo "BENCH lines=$1 limit=$2 ax=$3 stopped after 240 seconds"
                pkill -KILL -f "$APP_BINARY" || true
                break
            fi
        done
        wait "$pid" 2>/dev/null || true
    }
    read_window_like_an_assistive_app() {
        for _ in $(seq 1 30); do
            osascript -e 'tell application "System Events" to tell process "Transcripted" to get count of (entire contents of window 1)' 2>&1 | cut -c1-160 | sed 's/^/BENCH assistive read: /'
            sleep 1
        done
    }
    for limit in 700 80; do
        export TRANSCRIPTED_PAGE_BENCH_FOLLOW=1
        run_page_bench 700 "$limit" 0
        run_page_bench 120 "$limit" 0
        unset TRANSCRIPTED_PAGE_BENCH_FOLLOW
    done
    for round in 1 2; do
        for limit in 700 80; do
            read_window_like_an_assistive_app &
            reader=$!
            run_page_bench 700 "$limit" 1 1
            kill "$reader" 2>/dev/null || true
            if [ "$limit" = 700 ] && [ -s /tmp/page-bench-sample.txt ]; then
                sudo -n cat /tmp/page-bench-sample.txt | grep -oE "(updateFocusResponder|focusResponder|MultiViewResponder[.]visit|StackLayout|sizeThatFits|usedSize)" | sort | uniq -c | sort -rn | head | sed 's/^/BENCH frames /' || true
            fi
        done
    done
    burn() { for _ in 1 2 3 4 5 6; do yes >/dev/null & done; }
    unburn() { pkill -x yes || true; }
    run_memory_bench() {
        env HOME="$bench_home" CFFIXED_USER_HOME="$bench_home" TRANSCRIPTED_AUTOMATED_HARNESS=1 \
            TRANSCRIPTED_DISABLE_RUNTIME_DIAGNOSTICS=1 \
            TRANSCRIPTED_MEMORY_BENCH_SECONDS=75 TRANSCRIPTED_MEMORY_BENCH_OLD="$1" \
            "$APP_BINARY" 2>/dev/null | grep '^BENCH' &
        local app_pid=$!
        sleep 5
        python3 /tmp/hog.py &
        local hog=$!
        burn
        sleep 25
        echo "BENCH swap $(sysctl -n vm.swapusage)"
        for level in warn critical warn critical warn critical; do
            sudo -n memory_pressure -S -l "$level" -s 1 >/dev/null 2>&1 || echo "BENCH simulate failed"
            sleep 3
        done
        kill -KILL "$hog" 2>/dev/null || true
        unburn
        wait "$app_pid" || true
        sleep 10
    }
    echo "BENCH page on a busy Mac"
    burn
    run_page_bench 700 700 0
    run_page_bench 700 80 0
    unburn

    cat > /tmp/hog.py <<'PY'
import os, subprocess, time
total = int(subprocess.check_output(["sysctl", "-n", "hw.memsize"]))
block = 64 * 1024 * 1024
blocks = []
end = time.time() + 60
while time.time() < end:
    if len(blocks) * block < total * 1.25:
        blocks.append(bytearray(os.urandom(block)))
    for b in blocks:
        for i in range(0, block, 1048576 * 4):
            b[i] = (b[i] + 1) & 255
PY
    run_memory_bench 1
    run_memory_bench 0
    run_memory_bench 1
    run_memory_bench 0

    run_launch_bench() {
        local tag="$1" report="/tmp/launch-bench-$1.json" sample_file="/tmp/launch-bench-$1.txt"
        rm -f "$report"
        sudo -n sample Transcripted 14 1 -wait -mayDie -file "$sample_file" >/dev/null 2>&1 &
        local sample_pid=$!
        sleep 3
        env HOME="$bench_home" CFFIXED_USER_HOME="$bench_home" TRANSCRIPTED_DISABLE_FILE_LOGGER=1 \
            TRANSCRIPTED_DISABLE_RUNTIME_DIAGNOSTICS=1 TRANSCRIPTED_DISABLE_SINGLE_INSTANCE_GUARD=1 \
            TRANSCRIPTED_LAUNCH_HOLD=1 TRANSCRIPTED_LAUNCH_UI_SMOKE_REPORT="$report" "$APP_BINARY" >"/tmp/launch-out-$1.txt" 2>/dev/null &
        local app_pid=$!
        wait "$sample_pid" || true
        kill "$app_pid" 2>/dev/null || true
        wait "$app_pid" 2>/dev/null || true
        grep '^BENCH' "/tmp/launch-out-$tag.txt" | sed "s/$/ launch=$tag/" || true
        echo "BENCH launch $tag $(grep -i 'launchToInteractiveMs' "$report" 2>/dev/null || echo no-report)"
        sudo -n cat "$sample_file" 2>/dev/null | awk '/com.apple.main-thread/{on=1} on&&/^    [0-9]+ Thread_/&&!/main-thread/{exit} on' \
            | grep -E "in Transcripted\)|applicationDidFinish|mach_msg|TCC" | awk '{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+$/){n=$i;break} if(n>=8) print}' | cut -c1-230 | head -150 | sed "s/^/LAUNCH $tag /" || true
    }
    run_launch_bench calm1
    run_launch_bench calm2
    burn
    run_launch_bench busy1
    python3 /tmp/hog.py &
    sleep 25
    run_launch_bench starved1
    python3 /tmp/hog.py &
    sleep 5
    run_launch_bench starved2
    unburn
else
    echo "Page timing skipped on this macOS account."
fi

echo "Build complete!"
if [ "$OPEN_APP_AFTER_BUILD" = "1" ]; then
    # Deliberately no native-smoke-isolation guard: that protects automated
    # smokes from the owner's preferences, while this open is the owner asking
    # to run their build on their own account. Under `set -e` the guard made a
    # plain `bash build.sh` exit non-zero after a successful build.
    echo "Opening Transcripted..."
    open "$APP_BUNDLE"
else
    echo "Skipping app open (--no-open)."
fi
