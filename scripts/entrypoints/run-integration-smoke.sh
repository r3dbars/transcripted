#!/bin/bash
# run-integration-smoke.sh — imported-audio integration smoke
#
# Compiles Tests/Integration/ImportedAudioArtifactSmoke.swift against the
# prebuilt TranscriptedCore (deps-libs/libDraftDeps.a) and runs the real
# import -> transcribe -> save -> retain-audio pipeline with synthetic speech
# and diarization engines. The smoke owns a fresh root under build/ and checks
# the saved meeting's frontmatter, its utterance, and that the retained audio
# is byte-identical to the imported source.
#
# Kept separate from scripts/entrypoints/run-tests.sh: this pays the full Core + FluidAudio link cost.

set -euo pipefail

ENTRYPOINT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$ENTRYPOINT_DIR/../.." && pwd)"
cd "$REPO_ROOT"

SMOKE_BIN="$REPO_ROOT/build/app-core-integration-smoke"
WAKE_SMOKE_BIN="$REPO_ROOT/build/wake-recovery-integration-smoke"
DEPS_FRAMEWORK_ROOT="$REPO_ROOT/deps-frameworks"
DEPS_ARCHIVE="$REPO_ROOT/deps-libs/libDraftDeps.a"
DEPS_BUILD_STAMP="$REPO_ROOT/deps-libs/.build-deps-stamp"
DEPS_MODULE_ROOT="$REPO_ROOT/deps-modules"
TRANSCRIPTED_CORE_MODULE="$DEPS_MODULE_ROOT/TranscriptedCore.swiftmodule/arm64-apple-macos.swiftmodule"
ARGMAX_CORE_MODULE="$DEPS_MODULE_ROOT/ArgmaxCore.swiftmodule/arm64-apple-macos.swiftmodule"
WHISPERKIT_MODULE="$DEPS_MODULE_ROOT/WhisperKit.swiftmodule/arm64-apple-macos.swiftmodule"

source "$ENTRYPOINT_DIR/lib/deps-staleness.sh"

if [ ! -f "$DEPS_ARCHIVE" ] || [ ! -f "$DEPS_BUILD_STAMP" ] || [ ! -d "$DEPS_MODULE_ROOT" ] || [ ! -f "$TRANSCRIPTED_CORE_MODULE" ] || [ ! -f "$ARGMAX_CORE_MODULE" ] || [ ! -f "$WHISPERKIT_MODULE" ]; then
    echo "Dependencies not found — run build-deps.sh first."
    exit 1
fi

if ! deps_toolchain_matches_stamp; then
    echo "Dependencies are stale for the current Swift toolchain."
    echo "Run: bash build-deps.sh --force"
    exit 1
fi
if ! dependency_inputs_match_stamp; then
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

OUT_DIR="$REPO_ROOT/build/imported-audio-integration"
SMOKE_BIN="$OUT_DIR/imported-audio-smoke"
for directory in "$REPO_ROOT/build" "$OUT_DIR"; do
    if [ -L "$directory" ] || { [ -e "$directory" ] && [ ! -d "$directory" ]; }; then
        echo "BLOCKED: smoke output must be real directories under this checkout." >&2
        exit 3
    fi
done
mkdir -p "$OUT_DIR"
# Unlink a previous build artifact before the compiler opens the destination.
rm -f "$SMOKE_BIN"

# Build the -I flags for every module directory in deps-modules.
module_flags=(-I "$DEPS_MODULE_ROOT")
for dir in "$DEPS_MODULE_ROOT"/*/; do
    [ -d "$dir" ] || continue
    case "$(basename "$dir")" in
        *.swiftmodule) continue ;;
    esac
    module_flags+=(-I "$dir")
done

echo "Compiling imported-audio integration smoke…"
swiftc -parse-as-library -target arm64-apple-macos26.0 -O \
    "${module_flags[@]}" -F "$DEPS_FRAMEWORK_ROOT" \
    -L "$REPO_ROOT/deps-libs" -lDraftDeps -lsqlite3 -lc++ \
    -Xlinker -rpath -Xlinker "$DEPS_FRAMEWORK_ROOT" \
    -framework AppKit -framework AVFoundation -framework Combine \
    -framework CoreML -framework CoreAudio -framework Metal -framework MetalKit \
    -framework Accelerate -framework Network -framework UserNotifications \
    "$REPO_ROOT/Tests/Integration/ImportedAudioArtifactSmoke.swift" -o "$SMOKE_BIN"

echo ""
echo "Running imported-audio integration smoke…"
TRANSCRIPTED_DISABLE_FILE_LOGGER=1 TRANSCRIPTED_DISABLE_RUNTIME_DIAGNOSTICS=1 \
    "$SMOKE_BIN" --parent "$OUT_DIR"
