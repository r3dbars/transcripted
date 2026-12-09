import Foundation
import TranscriptedCaptureKit

struct TranscriptValidator {
    let directory: URL
    private let validTranscriptionEngines: Set<String> = [
        "parakeet_local",
        "parakeet_v2_local",
        "whisper_large_v3_turbo_local",
        "whisper_large_v3_local",
        "apple_speech_local",
        "parakeet_ultra_local",
        "cohere_nano_local",
        "cohere_transcribe_2b_local",
    ]

    /// `pyannote_offline` is every file saved before 2026-09-29 and a Nemotron
    /// load fallback; `none` is a meeting no diarizer ran on.
    private let validDiarizationEngines: Set<String> = [
        "pyannote_offline",
        "nemotron_offline",
        "none",
    ]

    func validate() -> [ValidationResult] {
        var results: [ValidationResult] = []
        let fm = FileManager.default
        let ignoredFilenames = Set(["AGENT.md", "CLAUDE.md", "README.md"])

        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter({
                $0.pathExtension == "md"
                    && !ignoredFilenames.contains($0.lastPathComponent)
                    && !isSummarySidecarFilename($0.lastPathComponent)
            }) else {
            return [.fail("transcript/dir-readable", target: directory.path, detail: "Cannot read directory")]
        }

        if files.isEmpty {
            return [.warn("transcript/files-exist", target: directory.path, detail: "No transcript files found")]
        }

        for file in files {
            let name = file.lastPathComponent
            guard let content = try? String(contentsOf: file, encoding: .utf8) else {
                results.append(.fail("transcript/readable", target: name, detail: "Cannot read file"))
                continue
            }

            let yaml = YAMLParser(content: content)

            // Sidecars and day files share the flat legacy folder with meetings.
            // Their dedicated validators cover day files, including renamed ones.
            if CaptureMarkdown.captureKind(of: file) == .dictationDay
                || yaml.value(for: "capture_type") == "meeting_summary"
                || yaml.value(for: "capture_type") == "writing_day" {
                continue
            }

            // YAML present
            if yaml.hasFrontmatter {
                results.append(.pass("transcript/yaml-present", target: name))
            } else {
                results.append(.fail("transcript/yaml-present", target: name, detail: "No YAML frontmatter found"))
                continue
            }

            // format_version 2 moves pipeline keys to `.meta/<capture_id>.json`;
            // the frontmatter wins when both have a key.
            let sidecar = CaptureMeetingMetadataSidecar.values(forMeetingAt: file, content: content)
            func value(for key: String) -> String? { yaml.value(for: key) ?? sidecar[key] }
            func hasKey(_ key: String) -> Bool { yaml.hasKey(key) || sidecar[key] != nil }

            // Required keys
            let requiredKeys = ["date", "time", "duration", "transcription_engine", "diarization_engine"]
            let missingKeys = requiredKeys.filter { !hasKey($0) }
            if missingKeys.isEmpty {
                results.append(.pass("transcript/yaml-required-keys", target: name))
            } else {
                results.append(.fail("transcript/yaml-required-keys", target: name, detail: "Missing: \(missingKeys.joined(separator: ", "))"))
            }

            // Engine values
            if let transcriptionEngine = value(for: "transcription_engine"),
               validTranscriptionEngines.contains(transcriptionEngine) {
                results.append(.pass("transcript/yaml-engine-stt", target: name))
            } else {
                results.append(.fail("transcript/yaml-engine-stt", target: name, detail: "Expected supported local STT engine, got \(value(for: "transcription_engine") ?? "nil")"))
            }

            if let diarizationEngine = value(for: "diarization_engine"),
               validDiarizationEngines.contains(diarizationEngine) {
                results.append(.pass("transcript/yaml-engine-diarize", target: name))
            } else {
                results.append(.fail("transcript/yaml-engine-diarize", target: name, detail: "Expected supported diarization engine, got \(value(for: "diarization_engine") ?? "nil")"))
            }

            // Sources
            if let sources = value(for: "sources") {
                let sourceList = sources.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                let validValues: Set<String> = ["mic", "system_audio"]
                let allValid = !sourceList.isEmpty && sourceList.allSatisfy { validValues.contains($0) }
                if allValid {
                    results.append(.pass("transcript/yaml-sources", target: name))
                } else {
                    results.append(.fail("transcript/yaml-sources", target: name, detail: "Invalid sources: \(sources)"))
                }
            } else {
                results.append(.warn("transcript/yaml-sources", target: name, detail: "sources key not present — check skipped"))
            }

            // Capture quality
            if let quality = value(for: "capture_quality") {
                let validQualities = ["excellent", "good", "fair", "degraded"]
                if validQualities.contains(quality) {
                    results.append(.pass("transcript/yaml-capture-quality", target: name))
                } else {
                    results.append(.fail("transcript/yaml-capture-quality", target: name, detail: "Invalid quality: \(quality)"))
                }
            } else {
                results.append(.warn("transcript/yaml-capture-quality", target: name, detail: "capture_quality key not present — check skipped"))
            }

            // Non-negative counts
            for key in ["mic_utterances", "system_utterances", "total_word_count"] {
                if let val = value(for: key), let num = Int(val), num >= 0 {
                    results.append(.pass("transcript/yaml-count-\(key)", target: name))
                } else if hasKey(key) {
                    results.append(.fail("transcript/yaml-count-\(key)", target: name, detail: "Invalid or negative value"))
                } else {
                    results.append(.warn("transcript/yaml-count-\(key)", target: name, detail: "\(key) not present — check skipped"))
                }
            }

            // Body has content
            let bodyHasContent = yaml.body.contains("## Full Transcript")
                || yaml.body.contains("## Transcript")
                || yaml.body.contains("## Summary")
            if bodyHasContent {
                results.append(.pass("transcript/body-has-sections", target: name))
            } else {
                results.append(.fail("transcript/body-has-sections", target: name, detail: "Missing expected document sections"))
            }

            // Legacy sidecar (optional)
            let jsonName = file.deletingPathExtension().appendingPathExtension("json")
            if fm.fileExists(atPath: jsonName.path) {
                results.append(.warn("transcript/legacy-sidecar-present", target: name, detail: "Legacy .json artifact is present"))
            } else {
                results.append(.pass("transcript/legacy-sidecar-optional", target: name))
            }

            // File permissions
            if let attrs = try? fm.attributesOfItem(atPath: file.path),
               let perms = attrs[.posixPermissions] as? Int {
                let worldReadable = perms & 0o004 != 0
                if !worldReadable {
                    results.append(.pass("transcript/permissions", target: name))
                } else {
                    results.append(.warn("transcript/permissions", target: name, detail: "File is world-readable (permissions: \(String(perms, radix: 8)))"))
                }
            }
        }

        return results
    }

    private func isSummarySidecarFilename(_ filename: String) -> Bool {
        filename.hasSuffix(".summary.md")
    }
}
