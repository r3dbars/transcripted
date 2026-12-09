import Foundation

// MARK: - Transcript Formatting

extension TranscriptSaver {

    /// Escape special characters for safe YAML string interpolation.
    static func escapeYAML(_ s: String) -> String {
        TranscriptFrontmatter.escapeYAML(s)
    }

    /// Format local transcript as markdown with YAML frontmatter
    @available(macOS 14.0, *)
    public static func formatTranscriptMarkdown(
        result: TranscriptionResult,
        transcriptId: UUID,
        speakerMappings: [String: SpeakerMapping] = [:],
        speakerSources: [String: String] = [:],
        speakerDbIds: [String: UUID] = [:],
        date: Date,
        meetingTitle: String? = nil,
        healthInfo: RecordingHealthInfo? = nil,
        transcriptionEngine: SpeechTranscriptionEngineDescriptor = .parakeetLocal,
        formatOptions: TranscriptFormatOptions = .default
    ) -> String {
        let dateString = DateFormattingHelper.formatDisplay(date)

        let minutes = Int(result.duration) / 60
        let seconds = Int(result.duration) % 60
        let durationString = String(format: "%d:%02d", minutes, seconds)

        // `date:` and `time:` are re-parsed by TranscriptFrontmatter's
        // POSIX-pinned formatters, so they must be written POSIX-pinned too.
        let timeString = DateFormattingHelper.formatTimeOfDay(date)
        let isoDate = DateFormattingHelper.formatDayStamp(date)

        // Aggregate metadata
        let totalWordCount = result.micWordCount + result.systemWordCount
        let totalUtterances = result.micUtteranceCount + result.systemUtteranceCount

        // Build YAML frontmatter.
        // `format_version` / `transcript_style` are the capture-format contract
        // documented in docs/capture-format.md. `format_version: 1` marks the
        // current versioned format (absent means pre-versioning; parse as 1) and
        // `transcript_style: raw` marks the save-time body grammar — the async
        // restyle in MeetingTranscriptStyler rewrites it to `styled`. Keep both
        // flat: TranscriptFrontmatter.values(from:) skips indented lines.
        var yaml = """
        ---
        capture_id: "\(transcriptId.uuidString)"
        capture_type: meeting
        format_version: 1
        transcript_style: raw
        transcript_id: "\(transcriptId.uuidString)"
        \(formatOptions.recordingTimeLines["date"] ?? "date: \(isoDate)")
        \(formatOptions.recordingTimeLines["time"] ?? "time: \(timeString)")
        duration: "\(durationString)"
        processing_time: "\(String(format: "%.1f", result.processingTime))s"
        transcription_engine: \(transcriptionEngine.identifier)
        diarization_engine: \(result.diarization?.backend.transcriptEngineIdentifier ?? "none")
        sources: [\(formatOptions.yamlSourcesList)]
        mic_utterances: \(result.micUtteranceCount)
        system_utterances: \(result.systemUtteranceCount)
        mic_speakers: \(result.micSpeakerCount)
        system_speakers: \(result.systemSpeakerCount)
        total_word_count: \(totalWordCount)
        """

        if let recordedAtLine = formatOptions.recordingTimeLines["recorded_at"] {
            yaml += "\n" + recordedAtLine
        }

        if let voiceprintModel = result.diarization?.voiceprintModel, !voiceprintModel.isEmpty {
            yaml += "\nvoiceprint_model: \"\(Self.escapeYAML(voiceprintModel))\""
        }

        if let importedAt = formatOptions.importedAt {
            yaml += "\nimported_at: \(TranscriptFrontmatter.formatImportedAt(importedAt))"
        }

        if let sourceApp = TranscriptFrontmatter.validSourceApp(formatOptions.sourceApp) {
            yaml += "\n\(TranscriptFrontmatter.sourceAppKey): \"\(sourceApp)\""
        }

        if formatOptions.starred {
            yaml += "\n\(TranscriptFrontmatter.starredKey): true"
        }

        if let language = result.languageContext {
            yaml += "\ntranscription_language: \"\(Self.escapeYAML(language.selection.rawValue))\""
            yaml += "\ntranscription_language_resolution: \(language.resolution.rawValue)"
            if let code = language.languageCode {
                yaml += "\ntranscription_language_resolved: \"\(Self.escapeYAML(code))\""
            }
        }

        // Add meeting title if available
        if let title = meetingTitle, !title.isEmpty {
            yaml += "\ntitle: \"\(Self.escapeYAML(title))\""
            if formatOptions.titleSetByUser {
                yaml += "\n\(TranscriptFrontmatter.titleSetByUserKey): true"
            }
        }

        // Add recording health metadata (Phase 3: Post-hoc transparency)
        if let health = healthInfo {
            if health.captureGradeUnmeasured != true {
                yaml += "\ncapture_quality: \(health.captureQuality.rawValue)"
                yaml += "\naudio_gaps: \(health.audioGaps)"
                yaml += "\ndevice_switches: \(health.deviceSwitches)"
            }
            if let verified = health.systemAudioSignalVerified {
                yaml += "\nsystem_audio_signal_verified: \(verified)"
            }

            if !health.gapDescriptions.isEmpty {
                yaml += "\ngap_events:"
                for gap in health.gapDescriptions {
                    yaml += "\n  - \"\(Self.escapeYAML(gap))\""
                }
            }

            // Issue #500: keep these keys flat — TranscriptFrontmatter.values(from:)
            // skips indented lines, so nested YAML would be invisible to the
            // Home scanner. Omitted entirely for healthy meetings.
            if health.micAttenuatedByCallApp == true {
                yaml += "\naudio_health: mic_attenuated_by_call_app"
                if let prompt = health.micBoostPrompt, !prompt.isEmpty {
                    yaml += "\nmic_boost_prompt: \"\(Self.escapeYAML(prompt))\""
                }
            }
            if health.systemAudioMissing == true {
                yaml += "\nsystem_audio_missing: true"
            }
            // "Record Just My Mic": only the user's side was recorded, on
            // purpose. Uses the app's "Mic only" wording.
            if health.systemAudioSkippedByChoice == true {
                yaml += "\nmic_only: true"
            }
            if health.microphoneAudioUnusable == true {
                yaml += "\nmicrophone_audio_unusable: true"
            }
        }

        // Add speaker identification metadata.
        // Keys are channel-qualified ("mic_0" / "system_0") so mic and system speakers
        // with the same diarizer index don't collide when looking up db_id and source.
        let sortedSpeakerKeys = speakerMappings.keys.sorted()
        if !sortedSpeakerKeys.isEmpty {
            yaml += "\nspeakers:"
            for key in sortedSpeakerKeys {
                guard let mapping = speakerMappings[key] else { continue }
                let name = mapping.displayName
                let confidence = mapping.confidence?.rawValue ?? "unknown"
                let source = speakerSources[key] ?? speakerSources[mapping.speakerId] ?? "unknown"
                let channel = key.hasPrefix("mic_") ? "mic" : "system"
                yaml += "\n  - id: \"\(Self.escapeYAML(mapping.speakerId))\""
                yaml += "\n    channel: \(channel)"
                if let dbId = speakerDbIds[key] ?? speakerDbIds[mapping.speakerId] {
                    yaml += "\n    db_id: \"\(dbId.uuidString)\""
                }
                yaml += "\n    name: \"\(Self.escapeYAML(name))\""
                yaml += "\n    confidence: \(confidence)"
                yaml += "\n    source: \(source)"
                // Call-app evidence is context next to the row, never the
                // name above it (`CallAppSpeakerEvidence`).
                if channel == "system", let evidence = mapping.callAppEvidence {
                    for line in evidence.frontmatterLines(escape: Self.escapeYAML) {
                        yaml += "\n" + line
                    }
                }
            }
        }

        // Obsidian-compatible metadata (tags, aliases, cssclasses)
        let obsidianEnabled = formatOptions.includeObsidianMetadata
        if obsidianEnabled {
            yaml += "\ntags:"
            yaml += "\n  - transcripted"
            yaml += "\n  - meeting"
            // Add speaker tags for named participants
            for key in sortedSpeakerKeys {
                guard let mapping = speakerMappings[key],
                      mapping.isConfirmedIdentity,
                      let name = mapping.identifiedName,
                      !name.isEmpty else { continue }
                let sanitized = name.replacingOccurrences(of: " ", with: "-").lowercased()
                yaml += "\n  - speaker/\(sanitized)"
            }
            yaml += "\naliases:"
            yaml += "\n  - \"Meeting \(isoDate) \(timeString)\""
            yaml += "\ncssclasses:"
            yaml += "\n  - transcripted"
        }

        yaml += "\n---\n"

        // Build document
        var doc = yaml
        doc += "\n# Meeting Recording - \(dateString)\n\n"
        doc += "**Duration:** \(durationString) | **Words:** \(totalWordCount) | **Utterances:** \(totalUtterances)\n\n"

        if healthInfo?.microphoneAudioUnusable == true {
            doc += "> **Recording note:** The microphone track was missing or could not be transcribed, so this meeting contains system audio only.\n\n"
        }

        doc += "---\n\n"

        // SECTION 1: Channel & Speaker Analytics
        doc += "---\n\n"
        doc += "## Channel & Speaker Analytics\n\n"

        if formatOptions.includesMicrophone {
            // Mic channel stats
            let micTimeSeconds = result.micUtterances.reduce(0.0) { $0 + ($1.end - $1.start) }
            let micTimeStr = DateFormattingHelper.formatDuration(micTimeSeconds)
            let micHasMultipleSpeakers = result.micSpeakerCount > 1
            let micSectionTitle = micHasMultipleSpeakers ? "Microphone (People in the Room)" : "Microphone (You)"
            doc += "### \(micSectionTitle)\n"
            doc += "- **Utterances:** \(result.micUtteranceCount)\n"
            doc += "- **Words:** ~\(result.micWordCount)\n"
            doc += "- **Speaking Time:** \(micTimeStr)\n"
            if micHasMultipleSpeakers {
                doc += "- **Speakers Detected:** \(result.micSpeakerCount)\n"
            }
            doc += "\n"

            // Local speaker breakdown (only when mic diarization found multiple speakers)
            if micHasMultipleSpeakers {
                doc += "#### Local Speaker Breakdown\n\n"
                let micSpeakerGroups = Dictionary(grouping: result.micUtterances, by: { $0.speakerId })
                for speaker in micSpeakerGroups.keys.sorted() {
                    let utterances = micSpeakerGroups[speaker] ?? []
                    let wordCount = utterances.reduce(0) { $0 + TranscriptWordCount.count($1.transcript) }
                    let speakingTime = utterances.reduce(0.0) { $0 + ($1.end - $1.start) }
                    let speakingTimeStr = DateFormattingHelper.formatDuration(speakingTime)

                    let speakerKey = "mic_\(speaker)"
                    let speakerName = speakerMappings[speakerKey]?.displayName ?? "Speaker \(speaker)"

                    doc += "- **\(speakerName):** \(utterances.count) utterances, ~\(wordCount) words, \(speakingTimeStr)\n"
                }
                doc += "\n"
            }
        }

        // System channel stats with speaker breakdown
        let sysTimeSeconds = result.systemUtterances.reduce(0.0) { $0 + ($1.end - $1.start) }
        let sysTimeStr = DateFormattingHelper.formatDuration(sysTimeSeconds)
        doc += "### Meeting Audio (Remote Participants)\n"
        doc += "- **Utterances:** \(result.systemUtteranceCount)\n"
        doc += "- **Words:** ~\(result.systemWordCount)\n"
        doc += "- **Speaking Time:** \(sysTimeStr)\n"
        doc += "- **Speakers Detected:** \(result.systemSpeakerCount)\n\n"

        // Speaker breakdown within system audio
        if result.systemSpeakerCount > 0 {
            doc += "#### Remote Speaker Breakdown\n\n"
            let speakerGroups = Dictionary(grouping: result.systemUtterances, by: { $0.speakerId })
            for speaker in speakerGroups.keys.sorted() {
                let utterances = speakerGroups[speaker] ?? []
                let wordCount = utterances.reduce(0) { $0 + TranscriptWordCount.count($1.transcript) }
                let speakingTime = utterances.reduce(0.0) { $0 + ($1.end - $1.start) }
                let speakingTimeStr = DateFormattingHelper.formatDuration(speakingTime)

                let speakerKey = "system_\(speaker)"
                let speakerName = speakerMappings[speakerKey]?.displayName ?? "Speaker \(speaker)"

                doc += "- **\(speakerName):** \(utterances.count) utterances, ~\(wordCount) words, \(speakingTimeStr)\n"
            }
            doc += "\n"
        }

        // SECTION 2: Full Transcript
        doc += "---\n\n"
        doc += "## Full Transcript\n\n"

        // Merge all utterances sorted by timestamp
        for utterance in result.allUtterances {
            let timestampStr = DateFormattingHelper.formatTranscriptTimestamp(utterance.start)

            let source = utterance.channel == 0 ? "Mic" : "System"

            let mapping: SpeakerMapping?
            let speakerLabel: String
            if utterance.channel == 0 {
                mapping = speakerMappings["mic_\(utterance.speakerId)"]
                speakerLabel = mapping?.displayName ?? "You"
            } else {
                mapping = speakerMappings["system_\(utterance.speakerId)"]
                speakerLabel = mapping?.displayName ?? "Speaker \(utterance.speakerId)"
            }

            // Obsidian: wrap confirmed names in [[wiki links]]. Likely /
            // unconfirmed names stay plain text so they cannot create person
            // pages or tags.
            let displayLabel: String
            if obsidianEnabled,
               mapping?.isConfirmedIdentity == true,
               speakerLabel != "You",
               !speakerLabel.hasPrefix("Speaker ") {
                displayLabel = "[[\(speakerLabel)]]"
            } else {
                displayLabel = speakerLabel
            }

            doc += "[\(timestampStr)] [\(source)/\(displayLabel)] \(utterance.transcript)\n\n"
        }

        // Obsidian: participants section with wiki links
        if obsidianEnabled {
            let namedSpeakers = speakerMappings.values
                .filter { $0.isConfirmedIdentity }
                .compactMap { $0.identifiedName }
                .filter { !$0.isEmpty }
            if !namedSpeakers.isEmpty {
                doc += "---\n\n"
                doc += "**Participants:** "
                doc += namedSpeakers.sorted().map { "[[\($0)]]" }.joined(separator: ", ")
                doc += "\n\n"
            }
        }

        // Footer
        doc += "---\n\n"
        let totalSpeakers = result.micSpeakerCount + result.systemSpeakerCount
        let footerEngines = result.diarization.map { "\(transcriptionEngine.displayName) + \($0.backend.footerDisplayName)" }
            ?? transcriptionEngine.displayName
        doc += "*Generated by Transcripted with \(footerEngines) (local) | Duration: \(durationString) | \(totalWordCount) words | \(totalSpeakers) speakers*\n"

        return doc
    }
}
