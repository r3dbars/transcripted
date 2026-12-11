#!/bin/bash
# check.sh: build what ships and run the kept tests.
#
#   bash check.sh            everything below, in order
#   bash check.sh fast       fast tests and the end-to-end smoke (no prebuilt deps needed)
#   bash check.sh packages   swift test (Core, Writing), the MCP, CaptureKit and CLI tests, the import smoke
#   bash check.sh app        the app build (bash build.sh --no-open)
#
# CI's checks, spm-tests and app-build jobs run fast, packages and app.

set -o pipefail
cd "$(dirname "$0")" || exit 1

export TZ="${TZ:-America/Chicago}"
export TRANSCRIPTED_DISABLE_FILE_LOGGER=1

tier="${1:-all}"
case "$tier" in
    all|fast|packages|app) ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "Usage: bash check.sh [fast|packages|app]" >&2; exit 2 ;;
esac

failed=""
step() {
    echo ""
    echo "==> $1"
    bash -c "$2" || failed="$failed
  $1: $2"
}

if [ "$tier" = all ] || [ "$tier" = fast ]; then
    step "Fast tests" "bash scripts/entrypoints/run-tests.sh"
    step "End-to-end smoke" "bash scripts/entrypoints/run-e2e-smoke.sh"
fi
if [ "$tier" = all ] || [ "$tier" = packages ] || [ "$tier" = app ]; then
    step "Prebuilt dependencies" "bash build-deps.sh"
fi
if [ "$tier" = all ] || [ "$tier" = packages ]; then
    step "Core and Writing package tests" "swift test"
    step "MCP package tests" "swift test --package-path Tools/TranscriptedMCP"
    step "CaptureKit package tests" "swift test --package-path Tools/TranscriptedCaptureKit"
    step "CLI package tests" "TRANSCRIPTEDCLI_ENABLE_MEETING_IMPORT=1 swift test --package-path Tools/TranscriptedCLI"
    # The release verify job runs this package; build it here so a break shows up before a release.
    step "QA package build" "swift build --package-path Tools/TranscriptedQA"
    step "Import smoke" "bash scripts/entrypoints/run-integration-smoke.sh"
fi
if [ "$tier" = all ] || [ "$tier" = app ]; then
    step "App build" "bash build.sh --no-open"
fi

echo ""
if [ -n "$failed" ]; then
    echo "FAIL:$failed"
    exit 1
fi
echo "PASS"
