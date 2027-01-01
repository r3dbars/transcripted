#!/bin/bash
# Pack or unpack Transcripted.app for GitHub Actions artifacts.
#
# upload-artifact of a directory uploads the *contents*, so a download into
# `build/` becomes `build/Contents/...` instead of `build/Transcripted.app`.
# ditto --keepParent keeps the bundle name, execute bits, and resources.
#
# Usage:
#   bash scripts/ci/stage-ci-app.sh pack <Transcripted.app> <out.zip>
#   bash scripts/ci/stage-ci-app.sh unpack <in.zip> <dest-dir>
#   bash scripts/ci/stage-ci-app.sh --self-test
set -euo pipefail

usage() {
    sed -n '2,12p' "$0"
}

require_ditto() {
    if ! command -v ditto >/dev/null 2>&1; then
        echo "stage-ci-app: ditto is required (macOS)" >&2
        return 1
    fi
}

pack() {
    local app="$1"
    local zip="$2"
    if [ ! -d "$app" ]; then
        echo "stage-ci-app: missing app bundle $app" >&2
        return 1
    fi
    require_ditto || return 1
    mkdir -p "$(dirname "$zip")"
    rm -f "$zip"
    ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
    test -s "$zip"
}

unpack() {
    local zip="$1"
    local dest="$2"
    if [ ! -f "$zip" ]; then
        echo "stage-ci-app: missing zip $zip" >&2
        ls -la "$(dirname "$zip")" >&2 || true
        return 1
    fi
    require_ditto || return 1
    mkdir -p "$dest"
    ditto -x -k "$zip" "$dest"
    if [ ! -d "$dest/Transcripted.app" ]; then
        echo "stage-ci-app: zip did not contain Transcripted.app" >&2
        ls -la "$dest" >&2 || true
        return 1
    fi
    if [ ! -x "$dest/Transcripted.app/Contents/MacOS/Transcripted" ]; then
        echo "stage-ci-app: unpacked binary is missing or not executable" >&2
        return 1
    fi
}

self_test() {
    local tmp
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/stage-ci-app.XXXXXX")"
    mkdir -p "$tmp/src/Transcripted.app/Contents/MacOS"
    printf 'fake\n' > "$tmp/src/Transcripted.app/Contents/MacOS/Transcripted"
    chmod 755 "$tmp/src/Transcripted.app/Contents/MacOS/Transcripted"

    if ! pack "$tmp/missing.app" "$tmp/missing.zip" 2>/dev/null; then
        :
    else
        echo "stage-ci-app self-test: missing app should fail" >&2
        rm -rf "$tmp"
        exit 1
    fi

    if ! command -v ditto >/dev/null 2>&1; then
        if pack "$tmp/src/Transcripted.app" "$tmp/Transcripted-ci-app.zip"; then
            echo "stage-ci-app self-test: pack should refuse without ditto" >&2
            rm -rf "$tmp"
            exit 1
        fi
        rm -rf "$tmp"
        echo "stage-ci-app self-test: ok (ditto is macOS-only)"
        return 0
    fi

    pack "$tmp/src/Transcripted.app" "$tmp/Transcripted-ci-app.zip"
    unpack "$tmp/Transcripted-ci-app.zip" "$tmp/out"
    test -x "$tmp/out/Transcripted.app/Contents/MacOS/Transcripted"
    grep -qx fake "$tmp/out/Transcripted.app/Contents/MacOS/Transcripted"
    rm -rf "$tmp"
    echo "stage-ci-app self-test: ok"
}

case "${1:-}" in
    pack)
        pack "${2:?app}" "${3:?zip}"
        ;;
    unpack)
        unpack "${2:?zip}" "${3:?dest}"
        ;;
    --self-test)
        self_test
        ;;
    -h|--help|"")
        usage
        exit 0
        ;;
    *)
        echo "Unknown command: $1" >&2
        usage >&2
        exit 2
        ;;
esac
