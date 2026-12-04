import Foundation

// MARK: - Mic words that are the call heard through the speakers

extension Transcription {

    /// Mic lines and split-mic plan with the call's echo removed
    /// (`MicSpeakerEchoFilter`).
    struct MicSpeakerEchoRemoval {
        let micUtterances: [TranscriptionUtterance]
        let micPlan: MicChannelPlan?
        /// Mic lines trimmed or dropped.
        let changedLineCount: Int
        /// Time spans of the removed words. The mic was the call there, not
        /// the local user, so remote voiceprints taken then aren't down-weighted.
        let echoSpans: [ClosedRange<Double>]
    }

    /// Runs before any speaker-database write, so an echo-only split-mic
    /// cluster never becomes a profile or blends into one.
    /// Kept words and where they were said.
    struct KeptMicWords {
        let start: Double
        let end: Double
        let text: String
    }

    nonisolated static func removingMicSpeakerEcho(
        micUtterances: [TranscriptionUtterance],
        micPlan: MicChannelPlan?,
        systemLines: [MicSpeakerEchoFilter.Line],
        callReachedMic: (ClosedRange<Double>) -> Bool = { _ in true },
        micLeadsCall: (ClosedRange<Double>) -> Bool = { _ in false }
    ) -> MicSpeakerEchoRemoval {
        var changed = 0
        var echoSpans: [ClosedRange<Double>] = []
        func apply(_ outcome: MicSpeakerEchoFilter.Outcome, start: Double, end: Double, text: String) -> KeptMicWords? {
            switch outcome {
            case .unchanged:
                return KeptMicWords(start: start, end: end, text: text)
            case .trimmed(let trimmed, let keptStart, let keptEnd, let removed):
                changed += 1
                echoSpans += removed
                return KeptMicWords(start: keptStart, end: keptEnd, text: trimmed)
            case .dropped:
                changed += 1
                echoSpans.append(min(start, end)...max(start, end))
                return nil
            }
        }

        let utteranceOutcomes = MicSpeakerEchoFilter.outcomes(
            mic: micUtterances.map { MicSpeakerEchoFilter.Line(start: $0.start, end: $0.end, text: $0.transcript) },
            system: systemLines,
            callReachedMic: callReachedMic,
            micLeadsCall: micLeadsCall
        )
        let keptUtterances = zip(micUtterances, utteranceOutcomes).compactMap { utterance, outcome in
            apply(outcome, start: utterance.start, end: utterance.end, text: utterance.transcript)
                .map { utterance.keeping($0) }
        }

        var keptPlan = micPlan
        if let micPlan {
            let segmentOutcomes = MicSpeakerEchoFilter.outcomes(
                mic: micPlan.transcribedSegments.map {
                    MicSpeakerEchoFilter.Line(start: $0.segment.startTime, end: $0.segment.endTime, text: $0.text)
                },
                system: systemLines,
                callReachedMic: callReachedMic,
                micLeadsCall: micLeadsCall
            )
            var kept: [(segment: SpeakerSegment, text: String)] = []
            var trimmed = Set<Int>()
            for (entry, outcome) in zip(micPlan.transcribedSegments, segmentOutcomes) {
                guard let words = apply(outcome, start: entry.segment.startTime, end: entry.segment.endTime, text: entry.text) else {
                    continue
                }
                if case .trimmed = outcome { trimmed.insert(kept.count) }
                kept.append((segment: entry.segment.keeping(words), text: words.text))
            }
            let filtered = micPlan.keepingTranscribedSegments(kept, echoTrimmed: trimmed)
            keptPlan = filtered.isEmpty ? nil : filtered
        }
        return MicSpeakerEchoRemoval(
            micUtterances: keptUtterances,
            micPlan: keptPlan,
            changedLineCount: changed,
            echoSpans: echoSpans
        )
    }
}

private extension TranscriptionUtterance {
    /// The same line with only the kept words, at their times, so the row's
    /// timestamp and playback start at the speech it shows.
    func keeping(_ kept: Transcription.KeptMicWords) -> TranscriptionUtterance {
        guard kept.text != transcript || kept.start != start || kept.end != end else { return self }
        return TranscriptionUtterance(
            start: kept.start,
            end: kept.end,
            channel: channel,
            speakerId: speakerId,
            persistentSpeakerId: persistentSpeakerId,
            matchSimilarity: matchSimilarity,
            transcript: kept.text
        )
    }
}

private extension SpeakerSegment {
    func keeping(_ kept: Transcription.KeptMicWords) -> SpeakerSegment {
        guard kept.start != startTime || kept.end != endTime else { return self }
        return SpeakerSegment(
            speakerId: speakerId,
            startTime: kept.start,
            endTime: kept.end,
            embedding: embedding,
            qualityScore: qualityScore
        )
    }
}

extension Transcription.MicChannelPlan {
    /// The plan with only `kept` as its transcribed segments.
    /// - A speaker left with no words loses its new profile and its voiceprint
    ///   write-back, so a cluster made only of the call's echo never reaches
    ///   the speaker database.
    /// - A speaker that lost some segments or words to echo gets its
    ///   voiceprint from its untouched segments only (a new profile from
    ///   those, or none when there are none): `echoTrimmed` indexes the kept
    ///   segments that still had echo cut out, so their audio, and the
    ///   voiceprint taken from it, holds the call too. Such a speaker never
    ///   blends into a saved profile: its match was made with echo mixed in,
    ///   so it keeps the name but writes nothing.
    func keepingTranscribedSegments(
        _ kept: [(segment: SpeakerSegment, text: String)],
        echoTrimmed: Set<Int> = []
    ) -> Self {
        func effective(_ id: Int) -> Int { idRemap[id] ?? id }
        var keptCount: [Int: Int] = [:]
        for entry in kept { keptCount[effective(entry.segment.speakerId), default: 0] += 1 }
        var originalCount: [Int: Int] = [:]
        for entry in transcribedSegments { originalCount[effective(entry.segment.speakerId), default: 0] += 1 }
        let speaking = Set(keptCount.keys)
        let trimmedSpeakers = Set(echoTrimmed.map { effective(kept[$0].segment.speakerId) })
        let mixed = speaking.filter { (keptCount[$0] ?? 0) < (originalCount[$0] ?? 0) || trimmedSpeakers.contains($0) }

        var cleanEmbeddings: [Int: [[Float]]] = [:]
        for (index, entry) in kept.enumerated() where mixed.contains(effective(entry.segment.speakerId)) {
            guard !echoTrimmed.contains(index) else { continue }
            let segment = entry.segment
            // Same quality bars as the planner's own embedding aggregation.
            guard let embedding = segment.embedding, !embedding.isEmpty,
                  segment.qualityScore >= 0.3, segment.duration >= 1.0 else { continue }
            cleanEmbeddings[effective(segment.speakerId), default: []].append(embedding)
        }

        var embeddings = embeddingsPerSpeaker.filter { speaking.contains(effective($0.key)) }
        for id in embeddings.keys where mixed.contains(effective(id)) {
            embeddings[id] = nil
        }
        for (id, clean) in cleanEmbeddings { embeddings[id] = clean }

        let specs: [NewProfileSpec] = newProfileSpecs.compactMap { spec in
            guard speaking.contains(spec.speakerId) else { return nil }
            guard mixed.contains(spec.speakerId) else { return spec }
            guard let clean = cleanEmbeddings[spec.speakerId], !clean.isEmpty else { return nil }
            return NewProfileSpec(speakerId: spec.speakerId, meanEmbedding: Transcription.computeMeanEmbedding(clean))
        }
        return Self(
            speakerSegments: speakerSegments,
            transcribedSegments: kept,
            embeddingsPerSpeaker: embeddings,
            // No mean, no write-back blend (see commitMicChannelPlan).
            nonGhostMeans: nonGhostMeans.filter { speaking.contains($0.key) && !mixed.contains($0.key) },
            matchResults: matchResults.filter { speaking.contains($0.key) },
            idRemap: idRemap,
            newProfileSpecs: specs,
            speakerThresholds: speakerThresholds
        )
    }
}
