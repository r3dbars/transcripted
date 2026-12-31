#!/bin/bash
# Grok Build GitHub Actions runner helper.
#
# GitHub cannot boot Grok Build VMs. When a throwaway Grok Build Mac is
# already up, this script marks it for launch smokes and (with a registration
# token) can attach it as an ephemeral runner labelled grok-build-mac.
# scripts/ci/pick-ci-runner.py sends checks, spm-tests and app-build there
# only while vars.GROK_BUILD_HEARTBEAT is a fresh Unix timestamp; otherwise
# it falls back to the owner's Mac or hosted macos-26.
#
# Usage:
#   bash scripts/ci/grok-build-runner.sh --self-test
#   bash scripts/ci/grok-build-runner.sh --ensure-marker
#   GROK_BUILD_RUNNER_TOKEN=... bash scripts/ci/grok-build-runner.sh --register
set -euo pipefail

LABEL="grok-build-mac"
MARKER=/Library/TranscriptedCI/throwaway-ci-vm
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

usage() {
    sed -n '2,16p' "$0"
}

ensure_virtual_mac() {
    [ "$(/usr/sbin/sysctl -n hw.model 2>/dev/null || true)" = "VirtualMac2,1" ]
}

self_test() {
    local failures=0
    expect() {
        if [ "$1" != "$2" ]; then
            echo "FAIL: $3 -> '$1', want '$2'" >&2
            failures=$((failures + 1))
        fi
    }
    expect "$LABEL" "grok-build-mac" "runner label"
    expect "$MARKER" "/Library/TranscriptedCI/throwaway-ci-vm" "marker path"
    [ -x "$SCRIPT_DIR/../ops/native-smoke-isolation.py" ] || {
        echo "FAIL: isolation script missing" >&2
        failures=$((failures + 1))
    }
    python3 "$SCRIPT_DIR/../ops/native-smoke-isolation.py" --self-test || failures=$((failures + 1))
    if [ "$failures" -ne 0 ]; then
        echo "grok-build-runner self-test: $failures failure(s)" >&2
        return 1
    fi
    echo "grok-build-runner self-test: ok"
    return 0
}

ensure_marker() {
    if ! ensure_virtual_mac; then
        echo "grok-build-runner: refusing to write the CI marker off VirtualMac2,1" >&2
        return 1
    fi
    bash "$SCRIPT_DIR/grok-build-base-install.sh"
}

register_runner() {
    local token="${GROK_BUILD_RUNNER_TOKEN:-}"
    local repo="${GROK_BUILD_RUNNER_REPO:-r3dbars/transcripted}"
    local name="${GROK_BUILD_RUNNER_NAME:-grok-build-${HOSTNAME:-mac}-$$}"
    if [ -z "$token" ]; then
        echo "grok-build-runner: set GROK_BUILD_RUNNER_TOKEN to a repo runner registration token" >&2
        echo "This script never mints that token. Create it on a trusted host, not from PR CI." >&2
        return 2
    fi
    ensure_marker
    local dest="${GROK_BUILD_RUNNER_DIR:-$HOME/actions-runner}"
    mkdir -p "$dest"
    if [ ! -x "$dest/config.sh" ]; then
        echo "grok-build-runner: unpack GitHub's osx-arm64 runner into $dest first (see docs/grok-build-ci.md)" >&2
        return 2
    fi
    (cd "$dest" && ./config.sh --unattended --ephemeral --replace \
        --url "https://github.com/$repo" \
        --token "$token" \
        --name "$name" \
        --labels "$LABEL")
    (cd "$dest" && ./run.sh)
}

case "${1:-}" in
    --self-test) self_test ;;
    --ensure-marker) ensure_marker ;;
    --register) register_runner ;;
    -h|--help|"") usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
esac
