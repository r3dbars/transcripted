#!/bin/bash
# run-tests.sh — Compile and run Transcripted's fast utility test suite
# Root Tests/*Tests.swift files are discovered by convention. FooTests.swift
# must expose exactly one top-level entry function named testFoo().

set -euo pipefail

ENTRYPOINT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$ENTRYPOINT_DIR/../.." && pwd)"
cd "$REPO_ROOT"

# Several fast tests build fixed -0500 instants and assert locally formatted
# headings and filenames, so they assume America/Chicago. CI sets it; default it
# here too so a run anywhere matches CI instead of failing on the clock. An
# explicit TZ still wins.
export TZ="${TZ:-America/Chicago}"

source "$ENTRYPOINT_DIR/lib/shared-smoke-sources.sh"

BUILD_DIR="build"
# PID-suffixed so two concurrent invocations cannot clobber each other's
# generated runner source. Trade-off: this one generated file is never
# incremental-compile-warm across invocations; the (much larger) APP_SOURCES
# set is what the persistent cache below keeps warm.
GENERATED_RUNNER="$BUILD_DIR/FastTestRunner.$$.swift"
CACHE_ROOT="$REPO_ROOT/.build/fast-tests-cache"
CACHE_INPUT="$REPO_ROOT/$BUILD_DIR/.fast-tests-cache-input.$$"
CACHE_OUTPUT_MAP=""
TEST_OBJECT_DIR=""
COVERAGE_DIR="$BUILD_DIR/coverage/fast-tests"
COVERAGE_PROFDATA="$COVERAGE_DIR/coverage.profdata"
COVERAGE_SUMMARY="$COVERAGE_DIR/summary.txt"
COVERAGE_LCOV="$COVERAGE_DIR/report.lcov"
COVERAGE_IGNORE_REGEX='(^|/)Tests/|(^|/)build/'

coverage_requested=false
coverage_env="${FAST_TEST_COVERAGE:-${TRANSCRIPTED_FAST_TEST_COVERAGE:-0}}"
case "$coverage_env" in
    1|true|TRUE|yes|YES)
        coverage_requested=true
        ;;
esac

USAGE="Usage: bash run-tests.sh [--coverage] [--filter <entryFn|File>] [--list]"

filter_selector=""
list_only=false
expect_filter_value=false
cache_enabled=true

case "${TRANSCRIPTED_FAST_TESTS_NO_CACHE:-0}" in
    1|true|TRUE|yes|YES)
        cache_enabled=false
        ;;
esac

for arg in "$@"; do
    # Two-token form: the previous iteration set this sentinel so the value is
    # consumed here instead of falling through to the unknown-option arm.
    if [ "$expect_filter_value" = true ]; then
        filter_selector="$arg"
        expect_filter_value=false
        continue
    fi
    case "$arg" in
        --coverage)
            coverage_requested=true
            ;;
        --filter|--only)
            expect_filter_value=true
            ;;
        --filter=*|--only=*)
            filter_selector="${arg#*=}"
            ;;
        --list)
            list_only=true
            ;;
        -h|--help)
            echo "$USAGE"
            echo ""
            echo "Set FAST_TEST_COVERAGE=1 or pass --coverage to write LLVM coverage artifacts to $COVERAGE_DIR."
            echo "Pass --filter <selector> (or --only <selector>) to run a single suite by entry function or file name."
            echo "Pass --list to print the known fast-test entry functions and exit."
            echo "Set TRANSCRIPTED_FAST_TESTS_NO_CACHE=1 to disable the persistent app-source compile cache."
            echo "The cache keeps the 5 most recently used app-source keys; override with TRANSCRIPTED_FAST_TESTS_CACHE_ENTRIES."
            exit 0
            ;;
        *)
            echo "Unknown option: $arg"
            echo "$USAGE"
            exit 2
            ;;
    esac
done

if [ "$expect_filter_value" = true ]; then
    echo "Missing value for --filter"
    echo "$USAGE"
    exit 2
fi

# Redirect the entire app-owned Transcripted container (Home meeting cache,
# speakers/stats SQLite, logs, and tmp) into a throwaway dir for the run so
# tests can never write fixture rows into ~/Library/Application Support/
# Transcripted. Exported before the test binary launches because
# RecentMeetingMetadataCache.shared is a `static let` that captures its DB path at
# first access — the redirect has to be in the environment from the start.
TRANSCRIPTED_CONTAINER_DIR="$(mktemp -d "${TMPDIR:-/tmp}/transcripted-test-container.XXXXXX")"
export TRANSCRIPTED_CONTAINER_DIR

# UserDefaults.standard is keyed by the executable's file name. Every worktree's
# binary is `build/tests`, so overlapping runs shared one preferences domain and
# clobbered each other's keys (RecentCaptureScannersTests points the capture
# library key at its fixtures). Each run executes a copy with its own name, so
# it gets its own domain, which cleanup deletes.
TEST_DEFAULTS_DOMAIN="transcripted-fast-tests.${TRANSCRIPTED_CONTAINER_DIR##*.}"

# The shared app-object cache is mutated and compiled into in place, so two
# overlapping run-tests.sh invocations in one worktree must not interleave.
# mkdir is the portable atomic lock on macOS (no flock(1)); locks older than
# 60 minutes are treated as crashed holders and stolen.
# One full object directory (one object per APP_SOURCES file) per distinct APP_SOURCES content hash.
# The cache lives under `.build/fast-tests-cache` so `build.sh`'s `rm -rf build`
# does not wipe warm fast-test objects on every app build; `CACHE_MAX_ENTRIES`
# keeps only the most recently used entries so disk growth stays bounded.
CACHE_MAX_ENTRIES="${TRANSCRIPTED_FAST_TESTS_CACHE_ENTRIES:-5}"

# Must run while the cache lock is held: a concurrent run could otherwise have its
# object directory deleted out from under an in-flight compile.
prune_cache_entries() {
    local -a entries=()
    local entry
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        entries+=("$entry")
    done < <(ls -1dt "$CACHE_ROOT"/*/ 2>/dev/null || true)

    local count=${#entries[@]}
    if [ "$count" -le "$CACHE_MAX_ENTRIES" ]; then
        return
    fi

    local i
    for (( i = CACHE_MAX_ENTRIES; i < count; i++ )); do
        # Only ever remove a path we know sits under CACHE_ROOT, so an empty or
        # unexpected value can never widen this into a destructive rm.
        case "${entries[$i]}" in
            "$CACHE_ROOT"/*) rm -rf "${entries[$i]}" ;;
        esac
    done
    echo "Fast-test app-source cache: pruned $(( count - CACHE_MAX_ENTRIES )) stale entries (cap $CACHE_MAX_ENTRIES)"
}

CACHE_LOCK_DIR=""
acquire_cache_lock() {
    # CACHE_LOCK_DIR doubles as the "we own the lock" flag consumed by
    # release_cache_lock (and the EXIT trap). It must only be assigned AFTER
    # mkdir succeeds — a process killed while still *waiting* must not rmdir
    # the lock another process is actively holding.
    local lock_dir="$CACHE_ROOT/.lock"
    local announced=0
    while ! mkdir "$lock_dir" 2>/dev/null; do
        # Stale-steal heuristic for crashed holders. There is no heartbeat, so
        # a legitimately-running holder longer than this window could have its
        # lock stolen — 60 minutes is far above any observed full run
        # (~2 min) or cold coverage build, trading that residual risk against
        # an unrecoverable deadlock after a crash.
        if [ -n "$(find "$lock_dir" -maxdepth 0 -mmin +60 2>/dev/null)" ]; then
            rm -rf "$lock_dir"
            continue
        fi
        if [ "$announced" -eq 0 ]; then
            echo "Fast-test app-source cache: waiting for a concurrent run to release the cache lock..."
            announced=1
        fi
        sleep 2
    done
    CACHE_LOCK_DIR="$lock_dir"
}
release_cache_lock() {
    if [ -n "$CACHE_LOCK_DIR" ]; then
        rmdir "$CACHE_LOCK_DIR" 2>/dev/null || true
        CACHE_LOCK_DIR=""
    fi
}

cleanup_generated_runner() {
    release_cache_lock
    rm -f "$GENERATED_RUNNER"
    if [ -n "$CACHE_OUTPUT_MAP" ]; then
        rm -f "$CACHE_OUTPUT_MAP"
    fi
    rm -f "$CACHE_INPUT"
    if [ -n "$TEST_OBJECT_DIR" ]; then
        rm -rf "$TEST_OBJECT_DIR"
    fi
    rm -rf "$TRANSCRIPTED_CONTAINER_DIR"
    if command -v defaults >/dev/null 2>&1; then
        defaults delete "$TEST_DEFAULTS_DOMAIN" >/dev/null 2>&1 || true
    fi
    rm -f "$HOME/Library/Preferences/$TEST_DEFAULTS_DOMAIN.plist"
}
trap cleanup_generated_runner EXIT

actual_files=$(
    find Tests -maxdepth 1 -name '*Tests.swift' -exec basename {} \; | \
    sort
)

if [ -z "$actual_files" ]; then
    echo "No root fast tests found at Tests/*Tests.swift"
    exit 1
fi

# Catch root test-shaped files the *Tests.swift glob cannot see (FooTest.swift,
# FooSmoke.swift): they would neither run nor trip the sync check above.
# Shared non-test sources are fine when the runner compiles them explicitly.
stray_root_swift=$(
    find Tests -maxdepth 1 -name '*.swift' ! -name '*Tests.swift' -exec basename {} \; | \
    while IFS= read -r stray; do
        grep -qF "Tests/$stray" "$0" || printf '%s\n' "$stray"
    done
)
if [ -n "$stray_root_swift" ]; then
    echo "Root Tests/*.swift files invisible to the fast-test runner:"
    printf '%s\n' "$stray_root_swift" | sed 's/^/  - /'
    echo "Rename to <Name>Tests.swift with a test<Name>() entry, or add the shared file to this runner's compile list."
    exit 1
fi

# Derive deterministic file:function rows and fail with a precise convention
# error before swiftc sees the generated runner. The per-file count catches a
# missing or duplicated entry function; filenames make cross-file entry names
# unique by construction.
test_entries=""
known_entry_functions=""
while IFS= read -r test_file; do
    [ -z "$test_file" ] && continue
    base_name="${test_file%Tests.swift}"
    if [ -z "$base_name" ] || [ "$base_name" = "$test_file" ]; then
        echo "Invalid fast test filename: Tests/$test_file"
        echo "Expected <Name>Tests.swift."
        exit 1
    fi
    entry_function="test${base_name}"
    definition_count="$(
        grep -Ec "func[[:space:]]+${entry_function}[[:space:]]*\\(" "Tests/$test_file" || true
    )"
    if [ "$definition_count" -eq 0 ]; then
        echo "Fast test entry function not found: $entry_function (expected in Tests/$test_file)"
        exit 1
    fi
    if [ "$definition_count" -ne 1 ]; then
        echo "Fast test entry function is duplicated: $entry_function ($definition_count declarations in Tests/$test_file)"
        exit 1
    fi
    if [ -n "$test_entries" ]; then
        test_entries="${test_entries}
${test_file}:${entry_function}"
        known_entry_functions="${known_entry_functions}
${entry_function}"
    else
        test_entries="${test_file}:${entry_function}"
        known_entry_functions="$entry_function"
    fi
done <<EOF
$actual_files
EOF

if [ "$list_only" = true ]; then
    printf '%s\n' "$known_entry_functions"
    exit 0
fi

if [ -n "$filter_selector" ]; then
    selector_lower=$(printf '%s' "$filter_selector" | tr '[:upper:]' '[:lower:]')
    filtered_entries=$(
        printf '%s\n' "$test_entries" | \
        while IFS=':' read -r test_file entry_function; do
            [ -z "$test_file" ] && continue
            file_no_ext="${test_file%.swift}"
            file_lower=$(printf '%s' "$test_file" | tr '[:upper:]' '[:lower:]')
            func_lower=$(printf '%s' "$entry_function" | tr '[:upper:]' '[:lower:]')
            match=false
            if [ "$filter_selector" = "$entry_function" ] || \
               [ "$filter_selector" = "$test_file" ] || \
               [ "$filter_selector" = "$file_no_ext" ]; then
                match=true
            fi
            # Substring match (case-insensitive) without a case/esac block, which
            # confuses the bash 3.2 parser inside this $() substitution.
            if [ "${file_lower#*"$selector_lower"}" != "$file_lower" ] || \
               [ "${func_lower#*"$selector_lower"}" != "$func_lower" ]; then
                match=true
            fi
            if [ "$match" = true ]; then
                printf '%s:%s\n' "$test_file" "$entry_function"
            fi
        done
    )

    if [ -z "$filtered_entries" ]; then
        echo "No fast test matches: $filter_selector"
        echo ""
        echo "Known entry functions:"
        printf '%s\n' "$known_entry_functions"
        exit 2
    fi

    test_entries="$filtered_entries"
fi

mkdir -p "$BUILD_DIR"

selected_function_count="$(printf '%s\n' "$test_entries" | awk 'NF { count++ } END { print count + 0 }')"
selection_digest="$(printf '%s\n' "$test_entries" | shasum -a 256 | awk '{print $1}')"

cat > "$GENERATED_RUNNER" <<'EOF'
// Generated by run-tests.sh from root Tests/*Tests.swift naming conventions.

import Foundation

@main
struct FastTestRunner {
    @MainActor
    static func main() {
        FastTestApplicationHost.run { await runSelectedTests() }
    }

    @MainActor
    static func runSelectedTests() async {
        print("Transcripted Fast Test Suite\n")
        var executedFunctions = 0
EOF

# A @MainActor entry must run on the main actor. Passed to the nonisolated
# runEntry, a synchronous one loses its isolation and runs on a pool thread,
# where the main-actor Tasks it schedules race its own body. The attribute is
# on the entry's line or the line above it.
main_actor_entry() {
    awk -v fn="$2" '
        $0 ~ ("func[[:space:]]+" fn "[[:space:]]*\\(") {
            if ((prev " " $0) ~ /@MainActor/) found = 1
            exit
        }
        $0 !~ /^[[:space:]]*$/ { prev = $0 }
        END { exit found ? 0 : 1 }
    ' "Tests/$1"
}

while IFS=':' read -r test_file entry_function; do
    if main_actor_entry "$test_file" "$entry_function"; then
        printf '        await runMainActorEntry(%s)\n' "$entry_function" >> "$GENERATED_RUNNER"
    else
        printf '        await runEntry(%s)\n' "$entry_function" >> "$GENERATED_RUNNER"
    fi
    printf '        executedFunctions += 1\n' >> "$GENERATED_RUNNER"
done <<EOF
$test_entries
EOF

printf '        let selectedFunctions = %s\n' "$selected_function_count" >> "$GENERATED_RUNNER"
printf '        let selectionDigest = "%s"\n' "$selection_digest" >> "$GENERATED_RUNNER"

cat >> "$GENERATED_RUNNER" <<'EOF'

        // This file is the completion signal, not a success-looking stdout line.
        // It is reached only after every selected entry function has returned.
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["TRANSCRIPTED_FAST_TEST_COMPLETION_PATH"],
              let runID = environment["TRANSCRIPTED_FAST_TEST_COMPLETION_RUN_ID"] else {
            print("Fast-test completion contract is missing.")
            exit(1)
        }
        let receipt: [String: Any] = [
            "version": 1, "run_id": runID, "selection_digest": selectionDigest,
            "selected_functions": selectedFunctions, "executed_functions": executedFunctions,
            "assertions": totalTests, "passed_assertions": passedTests,
            "failed_assertions": failedTests, "quarantined_suites": quarantinedSuiteCount,
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            print("Fast-test completion receipt could not be written.")
            exit(1)
        }

        // One print, so the count and the FAIL lines behind it land together
        // even if something else writes to the same log.
        var summary = "\n\(totalTests) tests, \(passedTests) passed, \(failedTests) failed\n"
        if quarantinedSuiteCount > 0 {
            summary += "\(quarantinedSuiteCount) quarantined suite(s) skipped; see Tests/quarantine.txt\n"
        }
        if failedTests > 0 {
            summary += "Failures:\n"
            for line in failureLines { summary += line + "\n" }
            summary += "FAILED"
            print(summary)
            exit(1)
        } else {
            summary += "ALL TESTS PASSED"
            print(summary)
        }
    }

    static func runEntry(_ entry: () -> Void) async {
        entry()
    }

    static func runEntry(_ entry: () async -> Void) async {
        await entry()
    }

    @MainActor
    static func runMainActorEntry(_ entry: @MainActor () -> Void) async {
        entry()
    }

    @MainActor
    static func runMainActorEntry(_ entry: @MainActor () async -> Void) async {
        await entry()
    }
}
EOF

FAST_TEST_SOURCES=(
    "Tests/UI/SpeakersScrollDiagnostics.swift"
    "Tests/UI/CaptureListScrollDiagnostics.swift"
    "Tests/FastTestApplicationHost.swift"
    "Tests/TestHelpers.swift"
    "Tests/MeetingSplitSessionFixture.swift"
    "Tests/ImportedTranscriptionQueueJournalFixture.swift"
    "Tests/MeetingTitlesTestSupport.swift"
    "Tests/UI/CallAppHintHarnessIsolation.swift"
    "$GENERATED_RUNNER"
)

while IFS=':' read -r test_file entry_function; do
    FAST_TEST_SOURCES+=("Tests/$test_file")
done <<EOF
$test_entries
EOF

APP_SOURCES=(
    "Sources/UI/Settings/MeetingSourceAppIcon.swift"
    ${SHARED_TEST_STORAGE_SOURCES[@]+"${SHARED_TEST_STORAGE_SOURCES[@]}"}
    ${SHARED_PASTEBACK_SUPPORT_SOURCES[@]+"${SHARED_PASTEBACK_SUPPORT_SOURCES[@]}"}
    "Sources/Support/ActivationPolicyController.swift"
    "Sources/Support/TranscriptedPermissionKind.swift"
    "Sources/Support/TranscriptedPermissionAccess.swift"
    "Sources/Support/CalendarAccessStatusCache.swift"
    "Sources/Support/SystemAudioCaptureTCC.swift"
    "Sources/Support/SystemAudioPermissionRequester.swift"
    "Sources/Support/SystemAudioPermissionProbeClassifier.swift"
    "Sources/Support/UserDefaultsChangeOnlyWrites.swift"
    "Sources/Support/ClaudeDesktopIntegrationInstaller.swift"
    "Sources/Support/AgentMCPConnector.swift"
    "Sources/Support/AgentMCPConnector+ClaudeCode.swift"
    "Sources/Support/PinnedModelStore.swift"
    "Sources/Support/GemmaInstructModelAsset.swift"
    "Sources/Support/AgentSearchModel.swift"
    "Sources/Support/AgentSearchProgramSync.swift"
    "Sources/Support/AgentSearchModelController.swift"
    "Sources/Support/MCPSearchSourcesStore.swift"
    "Sources/Support/AgentActivityLog.swift"
    "Sources/Support/SearchIndexBridge.swift"
    "Sources/Support/LaunchAtLoginPreferences.swift"
    "Sources/Support/LaunchAtLoginController.swift"
    "Sources/Support/PermissionsOnboardingPreferences.swift"
    "Sources/Support/AutomatedLaunchEnvironment.swift"
    "Sources/Support/HotkeyPreferences.swift"
    "Sources/Support/OnboardingDictationShortcutPolicy.swift"
    "Sources/Support/PhysicalDictationTriggerPreferences.swift"
    "Sources/Support/DictationShortcutUpgrade.swift"
    "Sources/Support/CustomDictionaryFormat.swift"
    "Sources/Support/CustomDictionaryTransaction.swift"
    "Sources/Support/CustomDictionaryRequests.swift"
    "Sources/Support/CustomDictionaryPreferences.swift"
    "Sources/Support/SpeakerEmbedderPreferences.swift"
    "Sources/Meeting/SpeakerEmbedderLoadFailureMemory.swift"
    "Sources/Meeting/SpeakerEmbedderChoiceResolution.swift"
    "Sources/TranscriptedCore/Speaker/SpeakerVoiceprintSelection.swift"
    "Sources/TranscriptedCore/Speaker/SpeakerConfirmationMeetingID.swift"
    "Sources/Support/DiarizationBackendPreferences.swift"
    "Sources/Support/DockVisibilityPreferences.swift"
    "Sources/Support/MicrophoneProcessingPreferences.swift"
    "Sources/Support/CallAppMicrophoneSharingMonitor.swift"
    "Sources/Support/RunningApplicationsReader.swift"
    "Sources/Support/MeetingMicrophonePreferences.swift"
    "Sources/Support/PinnedMicrophoneCapturePreferences.swift"
    "Sources/Support/QuitConfirmationPreferences.swift"
    "Sources/Support/AutoCallDetectionPreferences.swift"
    "Sources/Support/AutoRecordDetectedCallsPreferences.swift"
    "Sources/Support/AudioStoragePreferences.swift"
    "Sources/Support/CaptureLibraryChangeBroadcaster.swift"
    "Sources/Support/CaptureLibrarySize.swift"
    "Sources/Support/CaptureLibraryMigrationPlanner.swift"
    "Sources/Support/AudioImportQueue.swift"
    "Sources/Support/TranscriptionModelPreferences.swift"
    "Sources/Support/TranscriptionLanguagePreferences.swift"
    "Sources/Speech/MeetingLanguageDetectionPolicy.swift"
    "Sources/Support/ExistingInstallModelPrefetchPolicy.swift"
    "Sources/Support/ModelCacheInventory.swift"
    "Sources/Support/ModelCacheInventory+Cohere.swift"
    "Sources/Support/ModelCacheSnapshot.swift"
    "Sources/Support/SingleInstanceGuard.swift"
    "Sources/Support/SingleInstanceReopenPolicy.swift"
    "Sources/Support/AppLaunchSteps.swift"
    "Sources/Support/AppLaunchWindowPolicy.swift"
    "Sources/Support/DictationAutoSendPreferences.swift"
    "Sources/Support/DictationTargetAccessibilityPrimer.swift"
    "Sources/Support/StaleAccessibilityGrantPolicy.swift"
    "Sources/Support/DictationPersistentInputPreferences.swift"
    "Sources/Support/MicrophoneChoicePreferences.swift"
    "Sources/Support/DictationCleanupPreferences.swift"
    "Sources/Support/DictationMufflePreferences.swift"
    "Sources/Support/MeetingLowSpeechPreferences.swift"
    "Sources/Support/NotchIslandPreferences.swift"
    "Sources/Support/DictationFillerCleanupPolicy.swift"
    "Sources/Support/DictationSpokenCleanupRules.swift"
    "Sources/Support/DictationSpokenCleanupRules+Patterns.swift"
    "Sources/Support/DictationSmartCleanupRouter.swift"
    "Sources/Support/DictationSmartCleanupPrompt.swift"
    "Sources/Support/DictationSmartCleanupMergeGuard.swift"
    "Sources/Support/DictationSmartCleanupAdmission.swift"
    "Sources/Accessibility/AccessibilityBridge.swift"
    "Sources/TranscriptedWriting/Core/ScreenMemory/DefaultExcludedApps.swift"
    "Sources/TranscriptedWriting/Core/Text/SecretRules.swift"
    "Sources/TranscriptedWriting/Core/Text/WritingScrubberTokenIdentity.swift"
    "Sources/TranscriptedWriting/Core/Text/WritingSecretScrubber.swift"
    "Sources/TranscriptedWriting/Core/Text/WritingSecretScrubber+InlineRules.swift"
    "Sources/TranscriptedWriting/Core/Text/WritingSecretScrubber+Prompts.swift"
    "Sources/Dictation/DictationSessionTimeout.swift"
    "Sources/Dictation/DictationStoppedAudioRecovery.swift"
    "Sources/Dictation/DictationAudioArchive.swift"
    "Sources/Dictation/DictationStopCheckpoint.swift"
    "Sources/Dictation/DictationPostStopModelWait.swift"
    "Sources/Dictation/DictationEmptyTranscriptPolicy.swift"
    "Sources/Dictation/DictationSessionCapTimer.swift"
    "Sources/Dictation/DictationStoppedAudioCheckpointSignal.swift"
    "Sources/Dictation/DictationTerminationAdmissionPolicy.swift"
    "Sources/Dictation/DictationStopFinalizationPolicy.swift"
    "Sources/Dictation/DictationTranscriptPersistence.swift"
    "Sources/Dictation/DictationEntryTextRewrite.swift"
    "Sources/Dictation/DictationRetranscription.swift"
    "Sources/Dictation/DictationSmartCleanupServer.swift"
    "Sources/Dictation/DictationSmartCleanupService.swift"
    "Sources/UI/Settings/DictationCardPresentation.swift"
    "Sources/UI/Settings/DictationPlaybackController.swift"
    "Sources/UI/Settings/DictationSearchModel.swift"
    "Sources/Speech/DictationInputDeviceSelectionPolicy.swift"
    "Sources/Support/DictationInputDeviceSelectionReason.swift"
    "Sources/Speech/PinnedDictationSpeedPath.swift"
    "Sources/Speech/DictationReadinessWaitPolicy.swift"
    "Sources/Speech/DictationStartReadiness.swift"
    "Sources/Speech/DictationProcessActivity.swift"
    "Sources/Speech/DictationMufflePolicy.swift"
    "Sources/Speech/DictationMuffleFilter.swift"
    "Sources/Speech/DictationMuffleMachine.swift"
    "Sources/Speech/DictationSessionTypes.swift"
    "Sources/Speech/SpeechTimedToken.swift"
    "Sources/Meeting/MeetingTimedTokenBridge.swift"
    "Sources/TranscriptedCore/Pipeline/SpeechSegmentPacking.swift"
    "Sources/Speech/ParakeetModelInitDiagnostics.swift"
    "Sources/Speech/ParakeetModelState.swift"
    "Sources/Speech/WhisperModelStatePolicy.swift"
    "Sources/Speech/WhisperCachedModelPolicy.swift"
    "Sources/Speech/WhisperVoicedSpeechGate.swift"
    "Sources/Speech/WhisperHallucinationFilter.swift"
    "Sources/Speech/WhisperMeetingBatchPolicy.swift"
    "Sources/Speech/WhisperOperationGate.swift"
    "Sources/Speech/ModelLoadProgressWaiter.swift"
    "Sources/Speech/SharedLoadWaiter.swift"
    "Sources/Speech/CohereUseEpochs.swift"
    "Sources/Speech/ASRInferenceWaiterQueue.swift"
    "Sources/Speech/ParakeetASRInferenceGate.swift"
    "Sources/Speech/ParakeetPrewarmPolicy.swift"
    "Sources/Speech/ParakeetAudioGraphOwnership.swift"
    "Sources/Speech/ParakeetDecoderLayerCountCache.swift"
    "Sources/Speech/ParakeetAudioGraph.swift"
    "Sources/Speech/ParakeetConfigurationNativeWork.swift"
    "Sources/Speech/ParakeetAudioGraphSequences.swift"
    "Sources/Speech/ParakeetDeviceRecoverySequence.swift"
    # AudioInputTapTeardownPolicy, the shared tap teardown order the
    # sequences' native teardown follows.
    "Sources/TranscriptedCore/Audio/AudioCaptureTypes.swift"
    "Sources/Speech/ParakeetTimedAudioEngineWorkLimiter.swift"
    "Sources/Speech/ParakeetRecoveryState.swift"
    "Sources/Speech/ParakeetConfigChangeAdmission.swift"
    "Sources/Speech/ParakeetRecordingContinuityPolicy.swift"
    "Sources/Speech/ParakeetZombieEngineRecoverySequence.swift"
    "Sources/Speech/ParakeetStartRecordingFailurePolicy.swift"
    "Sources/Speech/ParakeetShortAudioGate.swift"
    "Sources/Speech/ParakeetInterruptionTerminal.swift"
    "Sources/Speech/PreparedRecordingConsumer.swift"
    "Sources/Speech/ExternalEngineTranscription.swift"
    "Sources/Speech/DictationLanguageScriptPolicy.swift"
    "Sources/Speech/ParakeetSystemWakePolicy.swift"
    "Sources/Speech/DictationAudioRecovery.swift"
    "Sources/Speech/RecordedAudioTimeline.swift"
    "Sources/Speech/SharedMeetingMicRecorder.swift"
    "Sources/TranscriptedCore/Audio/MicrophoneDownmix.swift"
    "Sources/Speech/SharedMeetingMicLevelMeter.swift"
    "Sources/Speech/SharedMeetingMicClaim.swift"
    "Sources/Speech/DictationAudioLevelMeter.swift"
    "Sources/Speech/DictationAudioLevels.swift"
    "Sources/Speech/DictationPreviewSampleSink.swift"
    # SupersessionEpoch.swift now arrives via SHARED_PASTEBACK_SUPPORT_SOURCES
    "Sources/Speech/TranscriptionModelWarmupOwnership.swift"
    "Sources/Speech/DefaultInputDeviceMonitorSupport.swift"
    "Sources/Speech/PersistentDictationInputController.swift"
    "Sources/Support/AppTerminationSequence.swift"
    "Sources/Meeting/MeetingSessionState.swift"
    "Sources/App/LabControlCommand.swift"
    "Sources/App/DebugControlCommand.swift"
    "Sources/App/DetectedMeetingPromptWiring.swift"
    "Sources/Meeting/MeetingSessionStateMachine.swift"
    "Sources/Meeting/MeetingPipelinePhaseCadence.swift"
    "Sources/Meeting/LiveTranscriptPrewarmPolicy.swift"
    "Sources/Meeting/LiveDictationIdleBackstop.swift"
    "Sources/Meeting/MeetingRecordingStartGate.swift"
    "Sources/Meeting/MeetingRecordingStartAdmission.swift"
    "Sources/Meeting/MeetingCallAudioAsk.swift"
    "Sources/Meeting/MeetingMicOnlyNotice.swift"
    "Sources/Meeting/MeetingCaptureSupport.swift"
    "Sources/Meeting/MeetingStopSequence.swift"
    "Sources/Meeting/MeetingSessionController+CallEnd.swift"
    "Sources/Meeting/MeetingSessionController+MeetingSplit.swift"
    "Sources/Meeting/MeetingSplitOffer.swift"
    "Sources/Meeting/MeetingMicPCMRelay.swift"
    "Sources/Meeting/MeetingCaptureHealthTelemetry.swift"
    "Sources/Meeting/MeetingFailureCopy.swift"
    "Sources/Meeting/MeetingFailureKind.swift"
    "Sources/Meeting/FailedMeetingUsableAudio.swift"
    "Sources/Meeting/FailedMeetingItem.swift"
    "Sources/Meeting/MeetingTranscriptionRequestBuilder.swift"
    "Sources/Meeting/MeetingStoppedAudioCheckpointPolicy.swift"
    "Sources/Support/LocalSpeakerPreferences.swift"
    "Sources/Meeting/FailedMeetingPresentation.swift"
    "Sources/Meeting/MeetingPromptDetector.swift"
    "Sources/Meeting/MeetingPromptDetector+Backoff.swift"
    "Sources/Meeting/MeetingPromptDetector+CalendarRuntime.swift"
    "Sources/Meeting/MeetingPromptDetector+AdHocCalls.swift"
    "Sources/Meeting/MeetingPromptDetector+BrowserEvidence.swift"
    "Sources/Meeting/MeetingPromptCalendarReader.swift"
    "Sources/Meeting/MeetingPromptRecordAction.swift"
    "Sources/Meeting/MeetingPromptHeuristics.swift"
    "Sources/Meeting/MeetingPromptSnapshots.swift"
    "Sources/Meeting/MeetingPromptCalendarScoring.swift"
    "Sources/Meeting/MeetingPromptTelemetry.swift"
    "Sources/Meeting/MicActivityMonitor.swift"
    "Sources/Meeting/MeetingEndDetectionPolicy.swift"
    "Sources/Meeting/MeetingHotkeyTogglePolicy.swift"
    "Sources/Meeting/MeetingAutoRecordPolicy.swift"
    "Sources/Meeting/CameraActivityMonitor.swift"
    "Sources/Meeting/SustainedActivityConfirmer.swift"
    "Sources/Meeting/BrowserCallEvidence.swift"
    "Sources/Meeting/BrowserShortcutLookupCache.swift"
    "Sources/Meeting/BrowserWindowTitleReader.swift"
    "Sources/TranscriptedCore/Speaker/CallSpeakerActivity.swift"
    "Sources/TranscriptedCore/Audio/RecordedSystemAudioTimeline.swift"
    "Sources/TranscriptedCore/Pipeline/RetainedAudioInputSnapshot.swift"
    "Sources/TranscriptedCore/Storage/TranscriptReplacementExpectation.swift"
    "Sources/TranscriptedCore/Speaker/CallSpeakerAttributionPolicy.swift"
    "Sources/TranscriptedCore/Speaker/CallAppSpeakerEvidence.swift"
    "Sources/Meeting/CallSpeaker/CallSpeakerAXNode.swift"
    "Sources/Meeting/CallSpeaker/CallSpeakerAXTreeReader.swift"
    "Sources/Meeting/CallSpeaker/CallSpeakerApp.swift"
    "Sources/Meeting/CallSpeaker/CallSpeakerReadPlan.swift"
    "Sources/Meeting/CallSpeaker/CallSpeakerTileParser.swift"
    "Sources/Meeting/CallSpeaker/CallSpeakerActivityAccumulator.swift"
    "Sources/Meeting/CallSpeaker/CallSpeakerObservedActivity.swift"
    "Sources/Meeting/CallSpeaker/CallSpeakerActivityStore.swift"
    "Sources/Meeting/CallSpeaker/CallSpeakerActivityRecorder.swift"
    "Sources/Meeting/CallSpeaker/CallSpeakerReaderTelemetry.swift"
    "Sources/Meeting/CallSpeaker/CallRosterCue.swift"
    "Sources/Meeting/MeetingPromptLearnedBackoff.swift"
    "Sources/Meeting/MeetingAudioInactivityDetector.swift"
    "Sources/Meeting/MeetingAudioLevels.swift"
    "Sources/Meeting/MeetingAudioStorageManager.swift"
    "Sources/Meeting/MeetingAudioStorageManager+TranscriptScan.swift"
    "Sources/Meeting/MeetingAudioStorageManager+DontKeep.swift"
    "Sources/Meeting/MeetingAudioDontKeepPolicy.swift"
    "Sources/Meeting/MeetingDontKeepAudioSweeper.swift"
    "Sources/Meeting/MeetingAudioFileServices.swift"
    "Sources/Meeting/ImportedTranscriptionQueueJournalState.swift"
    "Sources/Meeting/MeetingImportedAudioPreparer.swift"
    "Sources/Meeting/ImportedTranscriptionQueueJournal.swift"
    "Sources/Meeting/ImportedAudioContentKey.swift"
    "Sources/TranscriptedCore/Storage/ImportedRecordingDate.swift"
    "Sources/Meeting/MeetingImportPreparationFailureCopy.swift"
    "Sources/Meeting/MeetingSessionUIPolicy.swift"
    "Sources/Meeting/MeetingMicBoostPromptPolicy.swift"
    "Sources/Meeting/MeetingMicCapturePlan.swift"
    "Sources/Meeting/MeetingWarmupStatusPolicy.swift"
    "Sources/Meeting/LiveMeetingTranscriptState.swift"
    "Sources/Meeting/LiveDictationPreview.swift"
    "Sources/Meeting/LiveMeetingCaptionLog.swift"
    "Sources/Meeting/LiveMeetingCaptionSampleQueue.swift"
    "Sources/Meeting/LiveMeetingCaptionTrackSet.swift"
    "Sources/Meeting/LiveMeetingCaptionTrack.swift"
    "Sources/Meeting/LiveMeetingAudioDownmix.swift"
    "Sources/Meeting/MeetingQuickSummaryExtractor.swift"
    "Sources/Meeting/MeetingQuickSummaryWriter.swift"
    "Sources/Meeting/MeetingTitlesPrompt.swift"
    "Sources/Meeting/MeetingTitlesSummaryOptions.swift"
    "Sources/Meeting/MeetingTitlesGuards.swift"
    "Sources/Meeting/MeetingTitlesFrontmatterWriter.swift"
    "Sources/Meeting/MeetingTitlesBody.swift"
    "Sources/Meeting/MeetingTitlesLabeler.swift"
    "Sources/Meeting/MeetingTitlesQueue.swift"
    "Sources/Meeting/MeetingTitlesJob.swift"
    "Sources/Meeting/MeetingTitlesModelStore.swift"
    "Sources/Meeting/MeetingTitlesServer.swift"
    "Sources/Meeting/MeetingTitlesLocalEndpoint.swift"
    "Sources/Meeting/MeetingTitlesDefault.swift"
    "Sources/Meeting/MeetingTitlesController.swift"
    "Sources/Meeting/MeetingTitlesController+Memory.swift"
    "Sources/UI/MenuBar/MenuBarHeaderLayoutPolicy.swift"
    "Sources/UI/MenuBar/MenuBarMeetingCapturePhase.swift"
    "Sources/UI/MenuBar/MenuBarHeaderStatusPresentation.swift"
    "Sources/UI/MenuBar/MenuBarShortcutWarningPresentation.swift"
    "Sources/UI/MenuBar/MenuBarPrimaryButtonTitle.swift"
    "Sources/UI/MenuBar/MenuBarGlyph.swift"
    "Sources/UI/Shared/MenuTokens.swift"
    "Sources/UI/MenuBar/StatusItemPresentation.swift"
    "Sources/UI/MenuBar/MenuBarAutomationID.swift"
    "Sources/UI/MenuBar/MenuBarActionRowView.swift"
    "Sources/UI/MenuBar/MenuBarPrimaryActionsView.swift"
    "Sources/UI/MenuBar/MenuBarUtilityActionsView.swift"
    "Sources/UI/MenuBar/MenuBarKeyViewLoop.swift"
    "Sources/UI/MenuBar/MenuBarPopoverPresentation.swift"
    "Sources/UI/Shared/AccessibilityDisplayPolicy.swift"
    "Sources/UI/Settings/TranscriptedSettingsSidebar.swift"
    "Sources/UI/Settings/TranscriptedOnboardingWindow.swift"
    "Sources/UI/Settings/TranscriptedSettingsWindow.swift"
    "Sources/UI/Settings/SettingsWindowContentHost.swift"
    "Sources/UI/Settings/SettingsFocusRequestLatch.swift"
    "Sources/UI/Shared/MeetingPillFinishPresentation.swift"
    "Sources/UI/MenuBar/PasteLastDictationFeedback.swift"
    "Sources/UI/Overlay/DictionaryRequestPromptPolicy.swift"
    "Sources/UI/Overlay/DictionaryRequestPrompt.swift"
    "Sources/Observability/UsageHealthStore.swift"
    "Sources/Observability/TelemetryContext.swift"
    "Sources/Observability/TelemetryPermissionSnapshot.swift"
    "Sources/Observability/InstallIdentity.swift"
    "Sources/Observability/AnalyticsReporter.swift"
    "Sources/Observability/LaunchNetworkQuietPeriod.swift"
    "Sources/Observability/AnalyticsDeliveryBufferStore.swift"
    "Sources/Observability/AnalyticsRuntimeConfiguration.swift"
    "Sources/Observability/AnalyticsActiveDay.swift"
    "Sources/Observability/AnalyticsDailyTasks.swift"
    "Sources/Observability/AnalyticsFirstLaunch.swift"
    "Sources/Observability/MachineClassTelemetry.swift"
    "Sources/Observability/LaunchTimingTelemetry.swift"
    "Sources/Meeting/MeetingProcessingTelemetry.swift"
    "Sources/Meeting/MeetingTranscriptSavedPolicy.swift"
    "Sources/Observability/WorkflowRecoveryTelemetry.swift"
    "Sources/Observability/CrashReporterPrivacyOptions.swift"
    "Sources/Observability/SentrySDKOptionsBuilder.swift"
    "Sources/Observability/SpeakerRecognitionTelemetry.swift"
    "Sources/Observability/ActivationTelemetry.swift"
    "Sources/Observability/RetentionTelemetry.swift"
    "Sources/Observability/ProductUsageTelemetry.swift"
    "Sources/Observability/AgentSetupLifecycleTelemetry.swift"
    "Sources/Observability/FeatureDiscoveryTelemetry.swift"
    "Sources/Observability/LockedFileAppender.swift"
    "Sources/Observability/AnalyticsEventPolicy.swift"
    "Sources/Observability/UpdateActionSafetyPolicy.swift"
    "Sources/Observability/ObservabilityLogRotation.swift"
    "Sources/Support/AnalyticsPreferences.swift"
    "Sources/Observability/CrashReportingPreferences.swift"
    "Sources/Observability/EventFileWritePolicy.swift"
    "Sources/Observability/LocalObservabilityPayloadSanitizer.swift"
    "Sources/Observability/ObservabilityEvent.swift"
    "Sources/Observability/ReliabilityPacketRecorder.swift"
    "Sources/Observability/ObservabilityEventCapturePlan.swift"
    "Sources/Observability/EventFileWriter.swift"
    "Sources/Observability/LocalEventShutdownFlush.swift"
    "Sources/Observability/AppLogSink.swift"
    "Sources/TranscriptedCore/Logging/LogTailTrimmer.swift"
    "Sources/TranscriptedCore/Utilities/FilePermissions.swift"
    "Sources/Observability/RuntimeDiagnosticsStore.swift"
    "Sources/Observability/RuntimeDiagnosticsContextWriter.swift"
    "Sources/Observability/RuntimeDiagnosticsMarkerWriter.swift"
    "Sources/Observability/UpdateFailureKind.swift"
    "Sources/Observability/UpdateInstallDetection.swift"
    "Sources/Observability/SentryRuntimeConfiguration.swift"
    "Sources/Observability/SentryEventPolicy.swift"
    "Sources/Observability/SentryPayloadSanitizer.swift"
    "Sources/Observability/StoppedAudioPersistCause.swift"
    "Sources/Observability/OpenScreenDiagnostics.swift"
    "Sources/Observability/UnrecognizedSelectorReason.swift"
    "Sources/Observability/AppHangReportPolicy.swift"
    "Sources/Observability/SentrySessionRotationPolicy.swift"
    "Sources/Observability/SentrySessionRotator.swift"
    "Sources/Reliability/WakeRecoveryCoordinator.swift"
    "Sources/TranscriptedCore/Models/SpeakerMapping.swift"
    "Sources/TranscriptedCore/Models/FailedTranscription.swift"
    "Sources/TranscriptedCore/Models/TranscriptionLanguage.swift"
    "Sources/TranscriptedCore/Models/TranscriptSaveOrigin.swift"
    "Sources/TranscriptedCore/Pipeline/PipelineFailureDisplayCopy.swift"
    "Sources/TranscriptedCore/Speaker/SpeakerFinalizationFailure.swift"
    "Sources/TranscriptedCore/Speaker/SpeakerMatchOutcome.swift"
    "Sources/TranscriptedCore/Speaker/SpeakerVectorMath.swift"
    "Sources/TranscriptedCore/Speaker/SpeakerClipSidecar.swift"
    "Sources/TranscriptedCore/Speaker/SpeakerNamingPolicy.swift"
    "Sources/TranscriptedCore/Speaker/SpeakerNamingBlocker.swift"
    "Sources/UI/Shared/SpeakerNamingTierPresentation.swift"
    "Sources/UI/Shared/VoicePrintStyle.swift"
    "Sources/UI/Shared/VoicePrintGeometry.swift"
    "Sources/UI/Shared/VoicePrintCascadePlan.swift"
    "Sources/UI/Settings/SpeakerPrintDirectory.swift"
    "Sources/UI/Settings/SpeakerPeopleQuietList.swift"
    "Sources/UI/Settings/SpeakerReviewCardProgress.swift"
    "Sources/Meeting/SpeakerNamingStanding.swift"
    "Sources/Meeting/SpeakerSilentNameCorrectionTelemetry.swift"
    "Sources/Meeting/SpeakerReviewScorecard.swift"
    "Sources/Meeting/SpeakerLibraryEditTelemetry.swift"
    "Sources/Meeting/SpeakerLibrarySnapshotTelemetry.swift"
    "Sources/TranscriptedCore/Speaker/SpeakerEmbeddingThresholds.swift"
    "Sources/TranscriptedCore/Speaker/SpeakerAutoNamingPreference.swift"
    "Sources/TranscriptedCore/Utilities/LabKnobOverrides.swift"
    "Sources/Meeting/SpeakerPeopleReviewPolicy.swift"
    "Sources/TranscriptedCore/Storage/TranscriptFormatOptions.swift"
    "Sources/Support/SpeakerNameSelectionPolicy.swift"
    "Sources/Support/SpeakerNameTypingSuggestionPolicy.swift"
    "Sources/Support/SpeakerReviewUpdate.swift"
    "Sources/Meeting/SpeakerReviewBridge.swift"
    "Sources/TranscriptedCore/Speaker/SpeakerReviewPrioritizer.swift"
    "Sources/Meeting/MeetingInviteeSuggestionPolicy.swift"
    "Sources/Meeting/MeetingSpeakerSeparationProvider.swift"
    "Sources/UI/Shared/AgentConnectionGuide.swift"
    "Sources/UI/Shared/FeedbackIssueBuilder.swift"
    "Sources/UI/Shared/FeedbackSubmissionClient.swift"
    "Sources/UI/Shared/FeedbackAttachment.swift"
    "Sources/Support/TranscriptedAppVersion.swift"
    "Sources/UI/Settings/FeedbackComposerModel.swift"
    "Sources/UI/Shared/SupportEmailDispatcher.swift"
    "Sources/UI/Shared/FirstRunExperience.swift"
    "Sources/Support/AppSoundPlayer.swift"
    "Sources/UI/Shared/FocusOrderContract.swift"
    "Sources/UI/Settings/TranscriptedSettingsPage.swift"
    "Sources/UI/Settings/TranscriptedSettingsNavigationModel.swift"
    "Sources/UI/Settings/TranscriptedMenuCommandCatalog.swift"
    "Sources/UI/Settings/TranscriptedSettingsFallbackView.swift"
    "Sources/UI/Settings/HomeMeetingActionTelemetry.swift"
    "Sources/UI/Settings/OnboardingNavigation.swift"
    "Sources/UI/Settings/OnboardingPracticePresentation.swift"
    "Sources/UI/Shared/UpdateStatusWords.swift"
    "Sources/UI/Settings/SettingsFooterVersionCheck.swift"
    "Sources/UI/Settings/AgentSetupFailureCopy.swift"
    "Sources/UI/Settings/SpeakerNameAutocompleteField.swift"
    "Sources/UI/Settings/SettingsRecentCaptureRefreshPolicy.swift"
    "Sources/UI/Settings/ShortcutRecordingEventPolicy.swift"
    "Sources/UI/Settings/HomeDeleteConfirmationPolicy.swift"
    "Sources/UI/Settings/HomeHitTarget.swift"
    "Sources/UI/Settings/HomeMeetingCardPresentation.swift"
    "Sources/UI/Settings/HomeMeetingRailPresentation.swift"
    "Sources/UI/Settings/MeetingPagePresentation.swift"
    "Sources/UI/Settings/HomeMeetingPreview.swift"
    "Sources/UI/Settings/HomeMeetingPreviewCache.swift"
    "Sources/UI/Settings/HomeRowMenuPolicy.swift"
    "Sources/UI/Settings/SpeakerPeopleSettingsConstants.swift"
    "Sources/UI/Settings/SettingsActionFailureCopy.swift"
    "Sources/UI/Settings/OnboardingAbandonmentReasonPolicy.swift"
    "Sources/UI/Settings/OnboardingPermissionLifecyclePolicy.swift"
    "Sources/UI/Settings/HomeRootAlertPolicy.swift"
    "Sources/UI/Settings/StorageConfirmationPolicy.swift"
    "Sources/UI/Settings/MeetingTitlesSettingsCopy.swift"
    "Sources/UI/Settings/AgentSearchSettingsCopy.swift"
    "Sources/UI/Settings/AgentActivityPresentation.swift"
    "Sources/UI/Settings/AgentSourcePresentation.swift"
    "Sources/UI/Settings/SearchSettingsCopy.swift"
    "Sources/UI/Settings/MicrophoneSettingsPolicy.swift"
    "Sources/UI/Settings/HomeScanWarningPolicy.swift"
    "Sources/UI/Shared/OwnFileResolver.swift"
    "Sources/UI/Shared/HomeMeetingRowActionTargets.swift"
    "Sources/UI/Shared/HomeMeetingRename.swift"
    "Sources/UI/Shared/HomeCopyMeetingReader.swift"
    "Sources/UI/Shared/HomeActivityIndicatorPolicy.swift"
    "Sources/UI/Shared/DictionaryPastMeetingFix.swift"
    "Sources/UI/Shared/MisheardWordFix.swift"
    "Sources/UI/Shared/DictionaryPastMeetingBackupStore.swift"
    "Sources/UI/Settings/SpeakerVoiceRowPresentation.swift"
    "Sources/UI/Settings/SpeakerMergeTargets.swift"
    "Sources/UI/Settings/SpeakerDuplicateNameMatching.swift"
    "Sources/UI/Settings/HomeFailedMeetingInlinePresentation.swift"
    "Sources/UI/Settings/SpeakerReviewPresentationGate.swift"
    "Sources/UI/Settings/FailedMeetingRecoveryPresentation.swift"
    "Sources/UI/Settings/HomeTranscriptionActivityCopy.swift"
    "Sources/UI/Overlay/CapturePillController.swift"
    "Sources/UI/Overlay/NotchIslandPresentation.swift"
    "Sources/UI/Overlay/NotchIslandPresentation+Notes.swift"
    "Sources/UI/Overlay/NotchIslandDropButtons.swift"
    "Sources/UI/Shared/MeetingLanguageMenu.swift"
    "Sources/UI/Overlay/MeetingDiscardConfirmation.swift"
    "Sources/UI/Overlay/MeetingAutoRecordNoteCopy.swift"
    "Sources/UI/Overlay/RecentDictationPasteAction.swift"
    "Sources/UI/Overlay/NotchIslandSpeakerReviewPolicy.swift"
    "Sources/UI/Overlay/NotchIslandSpeakerReviewPolicy+CallAppHint.swift"
    "Sources/UI/Overlay/NotchIslandGeometry.swift"
    "Sources/UI/Overlay/NotchIslandLevelScroller.swift"
    "Sources/UI/Overlay/NotchIslandMeetingLevelRow.swift"
    "Sources/UI/Overlay/NotchIslandAppIconCache.swift"
    "Sources/UI/Overlay/NotchIslandPanel.swift"
    "Sources/UI/Overlay/DictationOverlayPlacementPolicy.swift"
    "Sources/UI/Overlay/DictationMeterPolicy.swift"
    "Sources/UI/Overlay/MeetingPromptPriority.swift"
    "Sources/UI/Overlay/DictationEscapeCancelPolicy.swift"
    "Sources/UI/Overlay/DictationManualPasteKeystroke.swift"
    "Sources/UI/Overlay/DictationMessageActionFollowUp.swift"
    "Sources/Dictation/DictationSessionCapWarningPolicy.swift"
    "Sources/UI/Overlay/DictationQueuedStartPolicy.swift"
    "Sources/Speech/DictationTrigger.swift"
    "Sources/UI/Overlay/DictationStartAdmission.swift"
    "Sources/UI/Overlay/DictationNoSpeechPresentationPolicy.swift"
    "Sources/UI/Overlay/DictationMicrophoneLoadingPresentationPolicy.swift"
    "Sources/UI/Overlay/DictationWarmupPresentationPolicy.swift"
    "Sources/Speech/DictationRecordingStartOverlayPolicy.swift"
    "Sources/UI/Overlay/DictationStartCuePolicy.swift"
    "Sources/UI/Overlay/DictationStartActivation.swift"
    "Sources/UI/Overlay/DictationSessionPipeline.swift"
    "Sources/UI/Shared/MeetingAudioPlayback.swift"
    "Sources/UI/Shared/MeetingAudioPlaybackLoadingPolicy.swift"
    "Sources/UI/Shared/MeetingAudioPlaybackClock.swift"
    "Sources/UI/Shared/MeetingAudioSourceMenu.swift"
    "Sources/UI/Shared/HomeCaptureRefreshObserver.swift"
    "Sources/Meeting/SpeakerReviewChannel.swift"
    "Sources/Support/SpeakerReviewSkippedCalls.swift"
    "Sources/UI/Shared/SpeakerReviewQueueScanner.swift"
    "Sources/UI/Settings/SpeakerReviewStack.swift"
    "Sources/UI/Settings/SpeakerMeetingReviewPolicy.swift"
    "Sources/UI/Settings/SpeakerTranscriptWhoSpokePolicy.swift"
    "Sources/UI/Settings/SpeakerWhoSpokeCardMeasurement.swift"
    "Sources/UI/Settings/SpeakerDuplicateDetection.swift"
    "Sources/UI/Shared/SpeakerClipPlayback.swift"
    "Sources/UI/Settings/AutoEnterDisplayNameResolver.swift"
    "Sources/UI/Settings/HomeBackgroundTapCatcher.swift"
    "Sources/UI/Settings/HomeMeetingOutsideClickMonitor.swift"
    "Sources/UI/Settings/HomeMeetingSelectableText.swift"
    "Sources/UI/Overlay/MeetingDurationFormatter.swift"
    "Sources/Meeting/MeetingStartFailureClassifier.swift"
    "Sources/Meeting/MeetingSystemAudioStatusCopy.swift"
    "Sources/UI/Settings/HomePresentation.swift"
    "Sources/UI/Settings/HomeViewModel.swift"
    "Sources/UI/Settings/TodayPresentation.swift"
    "Sources/UI/Settings/StatsPresentation.swift"
    "Sources/UI/Settings/SettingsMeetingRenderGate.swift"
    "Sources/UI/Settings/SettingsRecordingClock.swift"
    "Sources/UI/Settings/SettingsClosedWindowPolicy.swift"
    "Sources/UI/Settings/MainWindowFramePolicy.swift"
    "Sources/UI/Settings/TodayWritingDayFileCache.swift"
    "Sources/UI/Settings/TodayFirstDay.swift"
    "Sources/UI/Settings/PageScaffoldPresentation.swift"
    "Sources/UI/Settings/LibraryTotalsModel.swift"
    "Sources/UI/Settings/LibraryFolderWatcher.swift"
    "Sources/UI/Settings/LibraryOutsideChangeFilter.swift"
    "Sources/UI/Settings/TodayLiveAndReveal.swift"
    "Sources/UI/Settings/HomeSearchMatching.swift"
    "Sources/UI/Settings/HomeMeetingSearchIndex.swift"
    "Sources/Capture/PhysicalShortcutMatcher.swift"
    "Sources/Capture/PhysicalShortcutTapPolicy.swift"
    "Sources/Capture/PhysicalShortcutTapRecovery.swift"
    "Sources/Capture/PhysicalShortcutTapRunLoopStop.swift"
    "Sources/Capture/SecureEventInputSource.swift"
    "Sources/Capture/SecureKeyboardEntryMonitor.swift"
    "Sources/Capture/SecureKeyboardEntryWarningPolicy.swift"
    "Sources/TranscriptedWriting/Core/Runtime/WritingKeyboardSetupState.swift"
    "Sources/Writing/WritingAnalytics.swift"
    "Sources/Writing/WritingSetupState.swift"
    "Sources/Support/CoalescedRefreshState.swift"
    "Sources/Writing/WritingDayFileReader.swift"
    "Sources/Writing/WritingStorageUsage.swift"
    "Sources/Writing/LegacyWritingDataCleanup.swift"
)

# Fail early on a stale APP_SOURCES entry (renamed or deleted source) so the
# error names the missing path instead of a raw swiftc 'no such file' dump.
missing_app_sources=()
for app_source in "${APP_SOURCES[@]}"; do
    if [ ! -f "$app_source" ]; then
        missing_app_sources+=("$app_source")
    fi
done
if [ "${#missing_app_sources[@]}" -gt 0 ]; then
    echo "APP_SOURCES lists files that no longer exist on disk:"
    printf '  - %s\n' "${missing_app_sources[@]}"
    echo "Update the APP_SOURCES list in $0 to match the current tree."
    exit 1
fi

# Match the app deployment target; newer hosts can otherwise make availability
# checks assume an OS version newer than the one actually running.
CACHE_SWIFTC_FLAGS=(
    -parse-as-library
    -target arm64-apple-macos26.0
    -framework AppKit
    -framework AVFoundation
    -framework ApplicationServices
    -framework Carbon
    -framework CoreMedia
    -framework CoreMediaIO
    -framework IOKit
    -framework EventKit
    -framework FoundationModels
    -framework Network
    -framework ScreenCaptureKit
    -lsqlite3
)

if [ "$coverage_requested" = true ]; then
    CACHE_SWIFTC_FLAGS+=(
        -profile-generate
        -profile-coverage-mapping
    )
fi

write_output_file_map() {
    local output_map="$1"
    local app_object_dir="$2"
    local test_object_dir="$3"
    local test_index=0
    local app_index=0
    local first_entry=true
    local source
    local object_stem
    local object_dir

    mkdir -p "$app_object_dir" "$test_object_dir"
    {
        echo "{"
        for source in "${FAST_TEST_SOURCES[@]}"; do
            if [ "$first_entry" = false ]; then
                echo ","
            fi
            first_entry=false
            object_dir="$test_object_dir"
            object_stem="test-$test_index"
            printf '  "%s": {"dependencies": "%s/%s~partial.swiftdeps", "object": "%s/%s.o", "swift-dependencies": "%s/%s.swiftdeps"}' \
                "$source" "$object_dir" "$object_stem" "$object_dir" "$object_stem" "$object_dir" "$object_stem"
            test_index=$((test_index + 1))
        done
        for source in "${APP_SOURCES[@]}"; do
            if [ "$first_entry" = false ]; then
                echo ","
            fi
            first_entry=false
            object_dir="$app_object_dir"
            object_stem="app-$app_index"
            printf '  "%s": {"dependencies": "%s/%s~partial.swiftdeps", "object": "%s/%s.o", "swift-dependencies": "%s/%s.swiftdeps"}' \
                "$source" "$object_dir" "$object_stem" "$object_dir" "$object_stem" "$object_dir" "$object_stem"
            app_index=$((app_index + 1))
        done
        echo ","
        printf '  "": {"diagnostics": "%s/master.dia", "swift-dependencies": "%s/master.swiftdeps"}\n' \
            "$app_object_dir" "$app_object_dir"
        echo "}"
    } > "$output_map"
}

if [ "$cache_enabled" = true ]; then
    mkdir -p "$CACHE_ROOT"
    acquire_cache_lock
    {
        printf 'cache-format-v2\n'
        printf 'swiftc-version\n%s\n' "$(swiftc -version)"
        printf 'swiftc-flags\n'
        printf '%s\n' -incremental
        printf '%s\n' "${CACHE_SWIFTC_FLAGS[@]}"
        printf 'app-source-list\n'
        printf '%s\n' "${APP_SOURCES[@]}" | sort
        printf 'app-source-content\n'
        while IFS= read -r app_source; do
            printf '%s\t' "$app_source"
            shasum -a 256 "$app_source" | awk '{print $1}'
        done < <(printf '%s\n' "${APP_SOURCES[@]}" | sort)
    } > "$CACHE_INPUT"
    cache_key="$(shasum -a 256 "$CACHE_INPUT" | awk '{print $1}')"
    cache_dir="$CACHE_ROOT/$cache_key"
    cache_complete="$cache_dir/complete"
    if [ -f "$cache_complete" ]; then
        cache_status="hit"
        # Refresh mtime so prune_cache_entries treats "used" as recent, not just
        # "created" — otherwise a repeatedly-reused entry ages out behind one-offs.
        touch "$cache_dir"
    else
        cache_status="miss"
        if [ -d "$cache_dir" ]; then
            rm -rf "$cache_dir"
        fi
        mkdir -p "$cache_dir"
    fi
    # After this entry is the most recent, so it is never its own prune victim.
    prune_cache_entries
    TEST_OBJECT_DIR="$REPO_ROOT/$BUILD_DIR/fast-tests-run.$$"
    CACHE_OUTPUT_MAP="$cache_dir/output-file-map.json"
    write_output_file_map "$CACHE_OUTPUT_MAP" "$cache_dir/app-objects" "$TEST_OBJECT_DIR"
    echo "Fast-test app-source cache: $cache_status ($cache_dir)"
else
    cache_status="disabled"
    echo "Fast-test app-source cache: disabled"
fi

TEST_BINARY="$BUILD_DIR/tests"

if [ "$coverage_requested" = true ]; then
    mkdir -p "$COVERAGE_DIR"
    rm -f "$COVERAGE_DIR"/*.profraw "$COVERAGE_PROFDATA" "$COVERAGE_SUMMARY" "$COVERAGE_LCOV"
    TEST_BINARY="$COVERAGE_DIR/tests"
fi

echo "Compiling tests..."
SWIFTC_ARGS=(
    swiftc
)

if [ "$cache_enabled" = true ]; then
    SWIFTC_ARGS+=(
        -incremental
        -output-file-map "$CACHE_OUTPUT_MAP"
    )
fi

SWIFTC_ARGS+=(
    "${FAST_TEST_SOURCES[@]}"
    "${APP_SOURCES[@]}"
    "${CACHE_SWIFTC_FLAGS[@]}"
    -o "$TEST_BINARY"
)

compile_status=0
compile_log="$BUILD_DIR/fast-test-compile.log"
set +e
"${SWIFTC_ARGS[@]}" 2>&1 | tee "$compile_log"
compile_status=${PIPESTATUS[0]}
set -e
if [ "$compile_status" -ne 0 ]; then
    echo ""
    python3 "$REPO_ROOT/scripts/dev/explain-missing-sources.py" \
        --log "$compile_log" \
        --list "the APP_SOURCES list in scripts/entrypoints/run-tests.sh" || true
    echo ""
    echo "+------------------------------------------------------------------+"
    echo "| Fast-test compile failed.                                        |"
    echo "| A 'cannot find ... in scope' usually means a convention-derived |"
    echo "| test entry or APP_SOURCES file is missing or out of date.       |"
    echo "| Check <Name>Tests.swift -> test<Name>() and the APP_SOURCES     |"
    echo "| list in this runner before chasing the swiftc output above.     |"
    echo "+------------------------------------------------------------------+"
    exit "$compile_status"
fi

if [ "$cache_enabled" = true ] && [ "$cache_status" = "miss" ]; then
    touch "$cache_complete"
fi
# A copy, not a link: an overlapping run may relink build/tests while this one
# runs. Copy before releasing the lock so that relink can't start mid-copy.
RUN_BINARY="$TRANSCRIPTED_CONTAINER_DIR/$TEST_DEFAULTS_DOMAIN"
cp "$TEST_BINARY" "$RUN_BINARY"
release_cache_lock

echo "Running tests..."
echo ""

print_failure_rerun_hint() {
    echo ""
    echo "Re-run one suite with: bash run-tests.sh --filter <entryFn>"
}

run_with_completion_guard() {
    TRANSCRIPTED_DISABLE_FILE_LOGGER=1 python3 "$ENTRYPOINT_DIR/lib/fast-test-completion.py" \
        --run-root "$TRANSCRIPTED_CONTAINER_DIR" \
        --expected-functions "$selected_function_count" \
        --selection-digest "$selection_digest" \
        -- "$RUN_BINARY"
}

if [ "$coverage_requested" = true ]; then
    run_status=0
    LLVM_PROFILE_FILE="$COVERAGE_DIR/default-%p.profraw" run_with_completion_guard || run_status=$?
    if [ "$run_status" -ne 0 ]; then
        print_failure_rerun_hint
        exit "$run_status"
    fi

    profraw_files=("$COVERAGE_DIR"/*.profraw)
    if [ ! -e "${profraw_files[0]}" ]; then
        echo "No LLVM profile data was written under $COVERAGE_DIR"
        exit 1
    fi

    llvm_profdata="${LLVM_PROFDATA:-}"
    if [ -z "$llvm_profdata" ]; then
        llvm_profdata="$(xcrun --find llvm-profdata)"
    fi

    llvm_cov="${LLVM_COV:-}"
    if [ -z "$llvm_cov" ]; then
        llvm_cov="$(xcrun --find llvm-cov)"
    fi

    echo ""
    echo "Writing coverage artifacts..."
    "$llvm_profdata" merge -sparse "${profraw_files[@]}" -o "$COVERAGE_PROFDATA"
    "$llvm_cov" report "$RUN_BINARY" \
        -instr-profile="$COVERAGE_PROFDATA" \
        -ignore-filename-regex="$COVERAGE_IGNORE_REGEX" \
        > "$COVERAGE_SUMMARY"
    "$llvm_cov" export "$RUN_BINARY" \
        -instr-profile="$COVERAGE_PROFDATA" \
        -format=lcov \
        -ignore-filename-regex="$COVERAGE_IGNORE_REGEX" \
        > "$COVERAGE_LCOV"

    echo "Coverage summary: $COVERAGE_SUMMARY"
    echo "Coverage LCOV: $COVERAGE_LCOV"
else
    run_status=0
    run_with_completion_guard || run_status=$?
    if [ "$run_status" -ne 0 ]; then
        print_failure_rerun_hint
        exit "$run_status"
    fi
fi
