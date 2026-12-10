#!/bin/bash
# run-e2e-smoke.sh - deterministic end-to-end capture artifact smoke.

set -euo pipefail

ENTRYPOINT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$ENTRYPOINT_DIR/../.." && pwd)"
cd "$REPO_ROOT"

source "$ENTRYPOINT_DIR/lib/shared-smoke-sources.sh"

BUILD_DIR="$REPO_ROOT/build/e2e-smoke"
SMOKE_BIN="$BUILD_DIR/transcripted-e2e-smoke"
mkdir -p "$BUILD_DIR"

if [ -n "${TRANSCRIPTED_E2E_ROOT:-}" ]; then
    RUN_ROOT_PARENT="$TRANSCRIPTED_E2E_ROOT"
else
    RUN_ROOT_PARENT="$BUILD_DIR"
fi
mkdir -p "$RUN_ROOT_PARENT"
RUN_ROOT="$(mktemp -d "$RUN_ROOT_PARENT/run.XXXXXX")"

cleanup() {
    if [ "${TRANSCRIPTED_E2E_KEEP:-0}" != "1" ]; then
        rm -rf "$RUN_ROOT"
    fi
}
trap cleanup EXIT

FAKE_HOME="$RUN_ROOT/home"
WORK_ROOT="$RUN_ROOT/work"
mkdir -p "$FAKE_HOME" "$WORK_ROOT"

SWIFT_SOURCES=(
    "Tests/E2E/TranscriptedE2ESmoke.swift"
    "Sources/Support/AutomatedLaunchEnvironment.swift"
    "Sources/App/DebugControlCommand.swift"
    ${SHARED_TEST_STORAGE_SOURCES[@]+"${SHARED_TEST_STORAGE_SOURCES[@]}"}
    "Sources/Meeting/MeetingTitlesBody.swift"
    "Sources/TranscriptedCore/Models/FailedTranscription.swift"
    "Sources/TranscriptedCore/Models/TranscriptionLanguage.swift"
    "Sources/TranscriptedCore/Services/CoreStoragePaths.swift"
    "Sources/TranscriptedCore/Services/FailedTranscriptionManager.swift"
    "Sources/TranscriptedCore/Services/FailedTranscriptionManager+AudioReconciliation.swift"
    "Sources/TranscriptedCore/Services/FailedTranscriptionManager+ConfirmationIdentity.swift"
    "Sources/TranscriptedCore/Services/RelocatedCaptureAudioPolicy.swift"
    "Sources/TranscriptedCore/Audio/MeetingRecordingJournal.swift"
    "Sources/TranscriptedCore/Audio/WAVHeaderRepair.swift"
    "Sources/TranscriptedCore/Logging/AppLogger.swift"
    "Sources/TranscriptedCore/Logging/FileLogger.swift"
    "Sources/TranscriptedCore/Logging/LogTailTrimmer.swift"
    "Sources/TranscriptedCore/Logging/LogPrivacySanitizer.swift"
    "Sources/TranscriptedCore/Utilities/FilePermissions.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/CaptureTime.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/DataDirectories.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/MCPSearchSourcesConfig.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/Models.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/NameVariants.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/PathSecurity.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/TranscriptLoader.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/EmbeddingAPI.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/MeaningVectors.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/MeaningPassages.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/MeaningStore.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/MeaningSearch.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/MeaningQueryGate.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/MeaningSearch+DeletedCaptures.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/MeaningRanking.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/SQLiteHelpers.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/SemanticSearchFusion.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/SearchQuery.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/SearchStopWords.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/SearchRanking.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/WordSearchScoring.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/TranscriptTimestamp.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/SearchSnippetWindow.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/TranscriptIndex+WordSearch.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/TranscriptIndex.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/TranscriptIndex+UnreadableFolders.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/TranscriptIndex+Schema.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/TranscriptIndex+Writing.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/TranscriptIndex+MeetingQueries.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/TranscriptIndex+DictationQueries.swift"
    "Tools/TranscriptedMCP/Sources/TranscriptedMCP/TranscriptIndex+Context.swift"
)

for source in "${SWIFT_SOURCES[@]}"; do
    if [ ! -f "$source" ]; then
        echo "E2E smoke source missing: $source" >&2
        exit 1
    fi
done

CAPTURE_KIT_BUILD_DIR="$BUILD_DIR/capture-kit"
mkdir -p "$CAPTURE_KIT_BUILD_DIR"

echo "Compiling TranscriptedCaptureKit module..."
swiftc \
    Tools/TranscriptedCaptureKit/Sources/TranscriptedCaptureKit/*.swift \
    -module-name TranscriptedCaptureKit \
    -emit-module -emit-module-path "$CAPTURE_KIT_BUILD_DIR/TranscriptedCaptureKit.swiftmodule" \
    -emit-library -static -o "$CAPTURE_KIT_BUILD_DIR/libTranscriptedCaptureKit.a" \
    -target arm64-apple-macos26.0 \
    -parse-as-library

echo "Compiling deterministic E2E smoke..."
COMPILE_STDERR="$BUILD_DIR/compile-stderr.log"
if ! swiftc \
    "${SWIFT_SOURCES[@]}" \
    -I "$CAPTURE_KIT_BUILD_DIR" \
    -L "$CAPTURE_KIT_BUILD_DIR" \
    -lTranscriptedCaptureKit \
    -framework AppKit \
    -lsqlite3 \
    -parse-as-library \
    -target arm64-apple-macos26.0 \
    -o "$SMOKE_BIN" 2> >(tee "$COMPILE_STDERR" >&2); then
    missing_symbols="$(
        grep -oE "cannot find (type )?'[^']+' in scope" "$COMPILE_STDERR" 2>/dev/null \
            | grep -oE "'[^']+'" | tr -d "'" | sort -u || true
    )"
    if [ -n "$missing_symbols" ]; then
        echo "" >&2
        echo "E2E smoke compile failed with unresolved symbols. It likely needs a new source file added to SWIFT_SOURCES." >&2
        while IFS= read -r symbol; do
            [ -z "$symbol" ] && continue
            echo "  - missing symbol: $symbol" >&2
            echo "    locate it with: grep -rln \"struct/enum/class/func $symbol\" Sources Tools" >&2
        done <<< "$missing_symbols"
        echo "  Add the file that defines the symbol to the SWIFT_SOURCES array in $0." >&2
    fi
    exit 1
fi

echo "Running deterministic E2E smoke..."
CFFIXED_USER_HOME="$FAKE_HOME" \
HOME="$FAKE_HOME" \
TRANSCRIPTED_DATA_DIR="$FAKE_HOME/Library/Application Support/Transcripted/captures" \
TRANSCRIPTED_DISABLE_FILE_LOGGER=1 \
TRANSCRIPTED_E2E_ROOT="$WORK_ROOT" \
"$SMOKE_BIN"
