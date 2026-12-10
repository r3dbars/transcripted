#!/usr/bin/env bash
# Put the ReDimNet2 b4 voiceprint model where Transcripted and the build
# scripts look for it.
#
#   bash scripts/models/redimnet2/install.sh                 # this checkout's bake-off build
#   bash scripts/models/redimnet2/install.sh --from <path>   # a Model.mlmodelc or model.mlpackage
#
# Installs ~/Library/Application Support/FluidAudio/Models/redimnet2-b4-slim/Model.mlmodelc
# (REDIMNET2_INSTALL_DIR names another folder). Needs macOS and, for a
# .mlpackage, the full Xcode app (xcrun coremlcompiler). See README.md here.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd)"
# shellcheck source=../../entrypoints/lib/voiceprint-model.sh
source "$REPO_ROOT/scripts/entrypoints/lib/voiceprint-model.sh"

VP="${VP_ROOT:-$REPO_ROOT/data/eval/voiceprint}"
# The voiceprint bake-off's build.
BAKEOFF_BUILD="$VP/coreml/redimnet2-b4-vox2-lm-slim"
INSTALL_DIR="${REDIMNET2_INSTALL_DIR:-$VOICEPRINT_MODEL_CACHE_DIR}"

fail() { echo "error: $*" >&2; exit 1; }

usage() {
    sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

SOURCE=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --from)
            [ "$#" -ge 2 ] || fail "--from needs a path to a .mlmodelc or .mlpackage"
            SOURCE="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
done

[ "$(uname -s)" = "Darwin" ] || fail "Core ML models only compile and run on macOS."

if [ -z "$SOURCE" ]; then
    if [ -d "$BAKEOFF_BUILD/model.mlpackage" ]; then
        SOURCE="$BAKEOFF_BUILD/model.mlpackage"
    elif [ -d "$BAKEOFF_BUILD/model.mlmodelc" ]; then
        SOURCE="$BAKEOFF_BUILD/model.mlmodelc"
    else
        fail "no converted model at $BAKEOFF_BUILD. Pass --from <path> (see README.md)."
    fi
fi

SOURCE="${SOURCE%/}"
[ -d "$SOURCE" ] || fail "not found: $SOURCE"
case "$SOURCE" in
    *.mlpackage|*.mlmodelc) ;;
    *) fail "expected a .mlmodelc or .mlpackage folder: $SOURCE" ;;
esac
if [[ "$SOURCE" == *.mlpackage ]]; then
    xcrun --find coremlcompiler >/dev/null 2>&1 \
        || fail "xcrun coremlcompiler not found. It comes with the full Xcode app: install Xcode, then run: sudo xcode-select -s /Applications/Xcode.app"
fi

mkdir -p "$INSTALL_DIR"
# Stage next to the destination so the final move is a rename on one volume.
# The trap only ever removes this fresh mktemp folder.
STAGE="$(mktemp -d "$INSTALL_DIR/.install.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

if [[ "$SOURCE" == *.mlpackage ]]; then
    echo "==> Compiling $SOURCE"
    xcrun coremlcompiler compile "$SOURCE" "$STAGE" >/dev/null
    COMPILED="$STAGE/$(basename "${SOURCE%.mlpackage}").mlmodelc"
    [ -d "$COMPILED" ] || fail "coremlcompiler didn't produce $COMPILED"
    [ "$COMPILED" = "$STAGE/Model.mlmodelc" ] || mv "$COMPILED" "$STAGE/Model.mlmodelc"
else
    echo "==> Copying $SOURCE"
    ditto "$SOURCE" "$STAGE/Model.mlmodelc"
fi

echo "==> Checking its functions ($VOICEPRINT_MODEL_FUNCTIONS)"
if ! problems="$(voiceprint_model_problems "$STAGE/Model.mlmodelc")"; then
    printf '%s\n' "$problems" | sed 's/^/  /' >&2
    fail "that isn't the ReDimNet2 voiceprint model Transcripted expects. Nothing was installed."
fi

# Swap it in. Only ever removes the one Model.mlmodelc folder in INSTALL_DIR.
rm -rf "$INSTALL_DIR/Model.mlmodelc"
mv "$STAGE/Model.mlmodelc" "$INSTALL_DIR/Model.mlmodelc"

echo
echo "Done. The ReDimNet2 voiceprint model is installed at:"
echo "  $INSTALL_DIR/Model.mlmodelc"
echo "  weights sha256 $(shasum -a 256 "$INSTALL_DIR/Model.mlmodelc/weights/weight.bin" | awk '{print $1}')"
if [ "$INSTALL_DIR" = "$VOICEPRINT_MODEL_CACHE_DIR" ]; then
    echo "Quit and reopen Transcripted to use it. bash build.sh and build-beta.sh now bundle it."
fi
