#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_DIR="$ROOT_DIR/build/benchmarks"
BINARY="$BUILD_DIR/home-recent-captures-benchmark"

mkdir -p "$BUILD_DIR"

swiftc \
  "$ROOT_DIR/Tests/Benchmarks/HomeRecentCaptureBenchmark.swift" \
  "$ROOT_DIR/Sources/Support/TranscriptedStoragePaths.swift" \
  "$ROOT_DIR/Sources/Support/CaptureLibraryPathSafety.swift" \
  "$ROOT_DIR/Sources/Dictation/DictationStoragePaths.swift" \
  "$ROOT_DIR/Sources/Dictation/DictationTranscriptWriter.swift" \
  "$ROOT_DIR/Sources/TranscriptedCore/Utilities/DateFormattingHelper.swift" \
  "$ROOT_DIR/Sources/Dictation/DictationTranscriptStore.swift" \
  "$ROOT_DIR/Sources/Meeting/MeetingArtifactRecoveryStore.swift" \
  "$ROOT_DIR/Sources/Meeting/MeetingArtifactRenameTransaction.swift" \
  "$ROOT_DIR/Sources/Meeting/MeetingArtifactRenamer.swift" \
  "$ROOT_DIR/Sources/Meeting/MeetingStarFrontmatter.swift" \
  "$ROOT_DIR/Sources/Meeting/MeetingTitlesDisplay.swift" \
  "$ROOT_DIR/Sources/Meeting/MeetingTitlesBody.swift" \
  "$ROOT_DIR/Sources/Meeting/MeetingStoragePaths.swift" \
  "$ROOT_DIR/Sources/Meeting/MeetingTranscriptStyler.swift" \
  "$ROOT_DIR/Sources/Meeting/MeetingRuleTitleMemory.swift" \
  "$ROOT_DIR/Sources/Meeting/MeetingTranscriptDialogue.swift" \
  "$ROOT_DIR/Sources/Meeting/MeetingTranscriptV2Frontmatter.swift" \
  "$ROOT_DIR/Sources/Meeting/MeetingMetadataSidecar.swift" \
  "$ROOT_DIR/Sources/TranscriptedCore/Speaker/SpeakerProfile.swift" \
  "$ROOT_DIR/Sources/TranscriptedCore/Speaker/SpeakerNamingTier.swift" \
  "$ROOT_DIR/Sources/TranscriptedCore/Protocols/ImportedTranscriptionRecoverySession.swift" \
  "$ROOT_DIR/Sources/TranscriptedCore/Models/TranscriptionLanguage.swift" \
  "$ROOT_DIR/Sources/TranscriptedCore/Models/TranscriptionTypes.swift" \
  "$ROOT_DIR/Sources/TranscriptedCore/Utilities/TranscriptWordCount.swift" \
  "$ROOT_DIR/Sources/TranscriptedCore/Services/DiarizationBackend.swift" \
  "$ROOT_DIR/Sources/TranscriptedCore/Storage/TranscriptFrontmatter.swift" \
  "$ROOT_DIR/Sources/TranscriptedCore/Storage/TranscriptFrontmatterDialogue.swift" \
  "$ROOT_DIR/Sources/TranscriptedCore/Storage/TranscriptFileRewrite.swift" \
  "$ROOT_DIR/Sources/UI/Shared/MeetingAudioArchiveResolver.swift" \
  "$ROOT_DIR/Sources/UI/Shared/RecentCaptureScanners.swift" \
  "$ROOT_DIR/Sources/UI/Shared/RecentMeetingsScanner.swift" \
  "$ROOT_DIR/Sources/UI/Shared/RecentMeetingMetadataCache.swift" \
  "$ROOT_DIR/Sources/UI/Settings/HomePresentation.swift" \
  "$ROOT_DIR/Sources/UI/Shared/VoicePrintStyle.swift" \
  "$ROOT_DIR/Sources/UI/Settings/HomeSearchMatching.swift" \
  "$ROOT_DIR/Sources/UI/Settings/HomeMeetingSearchIndex.swift" \
  -framework AppKit \
  -parse-as-library \
  -O \
  -o "$BINARY"

echo "| captures | meetings | dictations | reps | raw load ms | avg load ms | best load ms | cancel ms |"
echo "|---:|---:|---:|---:|---|---:|---:|---:|"
"$BINARY" --captures 1000 --repetitions "${REPETITIONS:-3}" "$@"
"$BINARY" --captures 10000 --repetitions "${REPETITIONS:-3}" "$@"
