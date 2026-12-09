import Foundation
@preconcurrency import AVFoundation
import Accelerate
import FluidAudio

// MARK: - Mic Channel Diarization

extension Transcription {


    /// Result of running diarization + classification on the mic channel.
    struct MicChannelResult {
        let utterances: [TranscriptionUtterance]
        let speakerContexts: [String: ChannelSpeakerContext]
        let newlyCreatedProfileIds: Set<UUID>
    }

    /// Pure, read-only match + clustering plan for split-mic diarization.
    /// Holds everything needed to commit `speakerDB` writes AFTER all STT stages,
    /// any last-chance sweep, and final cancellation checks succeed — matching
    /// `SystemSpeakerIdentityPlan` so a failed or cancelled transcription stage
    /// never mutates the speaker database.
    struct MicChannelPlan {
        struct NewProfileSpec {
            let speakerId: Int
            let meanEmbedding: [Float]
        }

        let speakerSegments: [SpeakerSegment]
        let transcribedSegments: [(segment: SpeakerSegment, text: String)]
        let embeddingsPerSpeaker: [Int: [[Float]]]
        let nonGhostMeans: [Int: [Float]]
        let matchResults: [Int: SystemSpeakerMatch]
        let idRemap: [Int: Int]
        let newProfileSpecs: [NewProfileSpec]
        let speakerThresholds: SpeakerEmbeddingThresholds

        var isEmpty: Bool { transcribedSegments.isEmpty }

        static let empty = MicChannelPlan(
            speakerSegments: [],
            transcribedSegments: [],
            embeddingsPerSpeaker: [:],
            nonGhostMeans: [:],
            matchResults: [:],
            idRemap: [:],
            newProfileSpecs: [],
            speakerThresholds: .weSpeaker
        )
    }

    struct GhostSpeakerMergeCandidate: Equatable {
        let speakerId: Int
        let similarity: Double
    }

    /// Collapse `a → b → c` remap chains so every key maps directly to its
    /// terminal target.
    ///
    /// Both diarization paths build their remap in two passes — ghost merge
    /// first, cross-cluster link second — and the second can retarget a key the
    /// first already pointed at. Every consumer resolves with a single
    /// dictionary lookup, so the chain has to be flattened here rather than at
    /// each read site. The chain is provably two hops today; the visited set is
    /// there so a future third pass cannot turn a cycle into a hang.
    nonisolated static func resolvingRemapChains(_ remap: [Int: Int]) -> [Int: Int] {
        var resolved: [Int: Int] = [:]
        resolved.reserveCapacity(remap.count)
        for (source, firstTarget) in remap {
            var target = firstTarget
            var visited: Set<Int> = [source]
            while let next = remap[target], !visited.contains(target) {
                visited.insert(target)
                target = next
            }
            resolved[source] = target
        }
        return resolved
    }

    /// Ghost speakers only have a best-effort embedding from segments that were
    /// too short, low-quality, or contaminated for normal profile matching. Keep
    /// the auto-merge floor high enough that uncertain voices survive to review:
    /// callers compare against the active model's
    /// `SpeakerEmbeddingThresholds.ghostMergeFloor`.
    nonisolated static func bestGhostSpeakerMergeCandidate(
        for meanEmbedding: [Float],
        nonGhostMeans: [Int: [Float]]
    ) -> GhostSpeakerMergeCandidate? {
        var bestCandidate: GhostSpeakerMergeCandidate?
        for (otherId, otherMean) in nonGhostMeans {
            let similarity = cosineSimilarityStatic(meanEmbedding, otherMean)
            guard bestCandidate == nil || similarity > bestCandidate!.similarity else { continue }
            bestCandidate = GhostSpeakerMergeCandidate(speakerId: otherId, similarity: similarity)
        }
        return bestCandidate
    }

    /// Diarize, transcribe, and plan speaker identity resolution for the mic channel
    /// when local-speaker split is on — WITHOUT mutating `speakerDB`.
    /// Mirrors `planSystemSpeakerIdentities` so callers can defer all speaker-store
    /// writes until every throwing/cancellable stage (including last-chance sweeps)
    /// has completed.
    nonisolated static func planMicChannelWithDiarization(
        samples: [Float],
        diarization: any DiarizationEngine,
        parakeet: any SpeechToTextEngine,
        existingProfiles: [SpeakerProfile],
        negativeExemplarsByProfile: [UUID: [[Float]]],
        droppedSegments: inout Int,
        unrecognizedSpeechSegments: inout Int,
        language: TranscriptionLanguageContext = .init(selection: .automatic, languageCode: nil, resolution: .unsupported),
        onProgress: ((Double) -> Void)?
    ) async throws -> MicChannelPlan {

        AppLogger.transcription.info("Running offline diarization on mic audio")
        let rawSegments = try await diarization.diarizeOffline(samples: samples, sampleRate: 16000)

        let speakerThresholds = diarization.activeSpeakerThresholds
        let speakerSegments = EmbeddingClusterer.postProcess(
            segments: rawSegments,
            existingProfiles: existingProfiles,
            pairwiseMergeThreshold: nil,
            consolidationThreshold: speakerThresholds.consolidation,
            thresholds: speakerThresholds
        )

        let rawSpeakerCount = Set(rawSegments.map { $0.speakerId }).count
        let postProcessedSpeakerCount = Set(speakerSegments.map { $0.speakerId }).count
        AppLogger.transcription.info("Post-processed mic speaker segments", [
            "diarizer": "\(rawSpeakerCount)",
            "after": "\(postProcessedSpeakerCount)",
            "segments": "\(speakerSegments.count)"
        ])

        // Finish every throwing/cancellable mic operation before planning identities.
        // All `speakerDB` writes happen later in `commitMicChannelPlan`, after the
        // pipeline's final cancellation check.
        struct PendingDiarizedMicSegment {
            let index: Int
            let segment: SpeakerSegment
            let prepared: PreparedMicSegment
        }

        var transcribedSegments: [(segment: SpeakerSegment, text: String)] = []
        let totalSegments = speakerSegments.count
        func appendTranscribedMicSegment(_ pending: PendingDiarizedMicSegment, text: String) {
            guard !text.isEmpty else {
                // The diarizer heard a voice here; a second or more of it with
                // no words might be a missed word, so the meeting is kept.
                if pending.segment.endTime - pending.segment.startTime >= 1 { unrecognizedSpeechSegments += 1 }
                var context = pending.prepared.analysis.context
                context["segment_index"] = "\(pending.index)"
                context["gain"] = String(format: "%.2f", pending.prepared.gain)
                context["padded_samples"] = "\(pending.prepared.paddedSampleCount)"
                AppLogger.transcription.warning("Mic diarization segment returned empty transcription", context)
                return
            }
            transcribedSegments.append((segment: pending.segment, text: text))
        }

        var micBatcher = SpeechSegmentBatcher<PendingDiarizedMicSegment>(
            windowSamples: await parakeet.packedSegmentWindowSamples ?? 0
        )
        for (index, segment) in speakerSegments.enumerated() {
            try Task.checkCancellation()

            let segmentSamples = AudioResampler.extractSlice(
                from: samples,
                sampleRate: 16000,
                startTime: segment.startTime,
                endTime: segment.endTime
            )
            guard let preparedSegment = Self.prepareMicSegmentForTranscription(
                samples: segmentSamples,
                sampleRate: 16000
            ) else {
                droppedSegments += 1
                continue
            }

            let pending = PendingDiarizedMicSegment(
                index: index,
                segment: segment,
                prepared: preparedSegment
            )
            for batch in micBatcher.add(pending, samples: preparedSegment.samples) {
                try Task.checkCancellation()
                let texts = try await Self.transcribeSegmentBatch(
                    batch.map(\.samples),
                    engine: parakeet,
                    source: .microphone,
                    language: language
                )
                for (entry, text) in zip(batch, texts) {
                    appendTranscribedMicSegment(entry.item, text: text)
                }
            }

            let progress = 0.65 + (Double(index + 1) / Double(max(1, totalSegments))) * 0.25
            onProgress?(progress)
        }
        for batch in micBatcher.finish() {
            try Task.checkCancellation()
            let texts = try await Self.transcribeSegmentBatch(
                batch.map(\.samples),
                engine: parakeet,
                source: .microphone,
                language: language
            )
            for (entry, text) in zip(batch, texts) {
                appendTranscribedMicSegment(entry.item, text: text)
            }
        }
        try Task.checkCancellation()
        guard !transcribedSegments.isEmpty else {
            return .empty
        }

        // Aggregate embeddings per diarizer speaker ID. Same quality gates as the system
        // path (>=0.3 quality, >=1.0s duration). No cross-channel contamination gate —
        // codex review flagged symmetric weighting as a recall killer for normal cross-talk.
        var embeddingsPerSpeaker: [Int: [[Float]]] = [:]
        var filteredSegmentCount = 0
        for segment in speakerSegments {
            if let embedding = segment.embedding, !embedding.isEmpty {
                if segment.qualityScore < 0.3 { filteredSegmentCount += 1; continue }
                if segment.duration < 1.0 { filteredSegmentCount += 1; continue }
                embeddingsPerSpeaker[segment.speakerId, default: []].append(embedding)
            }
        }
        if filteredSegmentCount > 0 {
            AppLogger.transcription.info("Filtered low-quality mic segments", [
                "filtered": "\(filteredSegmentCount)",
                "total": "\(speakerSegments.count)"
            ])
        }

        // Ghost speaker fix: same as system path.
        let allSpeakerIds = Set(speakerSegments.map { $0.speakerId })
        let ghostSpeakerIds = allSpeakerIds.subtracting(embeddingsPerSpeaker.keys)
        var ghostSpeakerIdSet = Set<Int>()
        for ghostId in ghostSpeakerIds.sorted() {
            let bestSegment = speakerSegments
                .filter { segment in
                    guard segment.speakerId == ghostId, let embedding = segment.embedding else { return false }
                    return !embedding.isEmpty
                }
                .max(by: { $0.qualityScore < $1.qualityScore })
            if let segment = bestSegment, let embedding = segment.embedding {
                embeddingsPerSpeaker[ghostId] = [embedding]
                ghostSpeakerIdSet.insert(ghostId)
            }
        }

        var speakerMatchResults: [Int: SystemSpeakerMatch] = [:]
        var speakerIdRemap: [Int: Int] = [:]
        var newProfileSpecs: [MicChannelPlan.NewProfileSpec] = []

        // Pre-compute unweighted means for non-ghost speakers so the ghost merge inner
        // loop doesn't recompute the same means once per ghost (O(G×N) → O(N)).
        let nonGhostMeans: [Int: [Float]] = embeddingsPerSpeaker
            .filter { !ghostSpeakerIdSet.contains($0.key) }
            .reduce(into: [:]) { $0[$1.key] = Self.computeMeanEmbedding($1.value) }

        for speakerId in embeddingsPerSpeaker.keys.sorted() {
            guard let embeddings = embeddingsPerSpeaker[speakerId] else { continue }
            let meanEmbedding = Self.computeMeanEmbedding(embeddings)
            let isGhost = ghostSpeakerIdSet.contains(speakerId)

            if isGhost {
                let mergeCandidate = Self.bestGhostSpeakerMergeCandidate(
                    for: meanEmbedding,
                    nonGhostMeans: nonGhostMeans
                )
                if let candidate = mergeCandidate, candidate.similarity >= speakerThresholds.ghostMergeFloor {
                    speakerIdRemap[speakerId] = candidate.speakerId
                } else {
                    newProfileSpecs.append(MicChannelPlan.NewProfileSpec(
                        speakerId: speakerId,
                        meanEmbedding: meanEmbedding
                    ))
                }
                continue
            }

            let adaptiveThreshold = speakerThresholds.adaptiveMatch(forSegmentCount: embeddings.count)

            // Write-back is DEFERRED until `commitMicChannelPlan` (#6/#8 — same
            // rationale as the system path: matching reads only the existingProfiles snapshot, so
            // deferring the blend changes no match decision, and a spun-off distinct voice never
            // contaminates the shared profile).
            if let matchResult = Self.matchAgainstProfiles(meanEmbedding, profiles: existingProfiles, threshold: adaptiveThreshold, negativeExemplarsByProfile: negativeExemplarsByProfile, thresholds: speakerThresholds) {
                speakerMatchResults[speakerId] = (matchResult.profileId, matchResult.similarity, matchResult.secondBestSimilarity, matchResult.averageSimilarity, matchResult.secondBestAverageSimilarity)
            } else {
                newProfileSpecs.append(MicChannelPlan.NewProfileSpec(
                    speakerId: speakerId,
                    meanEmbedding: meanEmbedding
                ))
            }
        }

        // Cross-cluster link/merge (#8): only fuse same-profile clusters that are directly similar
        // to each other; spin distinct voices off to their own profile (see system path for the
        // full rationale). `nonGhostMeans` holds the matched mean per non-ghost speaker.
        let micLinkPlan = Self.planCrossClusterLinks(
            matchedProfileBySpeaker: speakerMatchResults.mapValues { $0.persistentId },
            matchSimilarityBySpeaker: speakerMatchResults.mapValues { $0.similarity },
            meanBySpeaker: nonGhostMeans,
            segmentCountBySpeaker: embeddingsPerSpeaker.mapValues { $0.count },
            thresholds: speakerThresholds
        )
        for rep in micLinkPlan.spinOffs {
            let repMean = nonGhostMeans[rep]
                ?? Self.computeMeanEmbedding(embeddingsPerSpeaker[rep] ?? [])
            speakerMatchResults.removeValue(forKey: rep)
            newProfileSpecs.append(MicChannelPlan.NewProfileSpec(
                speakerId: rep,
                meanEmbedding: repMean
            ))
        }
        for (other, rep) in micLinkPlan.remaps {
            speakerIdRemap[other] = rep
            speakerMatchResults.removeValue(forKey: other)
        }
        // Collapse chains before anything reads this map — see the matching
        // comment on the system-audio path above.
        speakerIdRemap = Self.resolvingRemapChains(speakerIdRemap)

        return MicChannelPlan(
            speakerSegments: speakerSegments,
            transcribedSegments: transcribedSegments,
            embeddingsPerSpeaker: embeddingsPerSpeaker,
            nonGhostMeans: nonGhostMeans,
            matchResults: speakerMatchResults,
            idRemap: speakerIdRemap,
            newProfileSpecs: newProfileSpecs,
            speakerThresholds: speakerThresholds
        )
    }

    /// Commit a planned split-mic identity resolution to `speakerDB`.
    /// Call ONLY after all STT stages, last-chance sweeps, and cancellation checks
    /// have succeeded.
    nonisolated static func commitMicChannelPlan(
        _ plan: MicChannelPlan,
        existingProfiles: [SpeakerProfile],
        speakerDB: any SpeakerStore
    ) -> MicChannelResult {
        guard !plan.isEmpty else {
            return MicChannelResult(utterances: [], speakerContexts: [:], newlyCreatedProfileIds: [])
        }

        var speakerNewProfiles: [Int: UUID] = [:]
        var newlyCreatedProfileIds: Set<UUID> = []

        for spec in plan.newProfileSpecs {
            let newProfile = speakerDB.addOrUpdateSpeaker(embedding: spec.meanEmbedding, existingId: nil)
            speakerNewProfiles[spec.speakerId] = newProfile.id
            newlyCreatedProfileIds.insert(newProfile.id)
        }

        // Deferred write-back (#6): blend each surviving matched cluster under the contamination
        // gate. Spun-off clusters were removed during planning and never write into the shared profile.
        for speakerId in plan.matchResults.keys.sorted() {
            guard let match = plan.matchResults[speakerId],
                  let meanEmbedding = plan.nonGhostMeans[speakerId] else { continue }
            let writeAlpha = SpeakerWritePathPolicy.voiceprintBlendAlpha(
                similarity: match.similarity,
                secondBestSimilarity: match.secondSimilarity,
                thresholds: plan.speakerThresholds
            )
            _ = speakerDB.addOrUpdateSpeaker(
                embedding: meanEmbedding,
                existingId: match.persistentId,
                blendAlpha: writeAlpha
            )
        }

        // Build speaker contexts keyed by effective speakerId (post-remap).
        var speakerContexts: [String: ChannelSpeakerContext] = [:]
        let effectiveSpeakerIds = Set(plan.speakerSegments.map { plan.idRemap[$0.speakerId] ?? $0.speakerId })
        for effectiveSpeakerId in effectiveSpeakerIds {
            let persistentId = plan.matchResults[effectiveSpeakerId]?.persistentId
                ?? speakerNewProfiles[effectiveSpeakerId]
            guard let persistentId else { continue }

            let sessionEmbedding: [Float]?
            if let embeddings = plan.embeddingsPerSpeaker[effectiveSpeakerId], !embeddings.isEmpty {
                sessionEmbedding = Self.computeMeanEmbedding(embeddings)
            } else {
                sessionEmbedding = nil
            }
            let matchedProfileSnapshot = plan.matchResults[effectiveSpeakerId]
                .flatMap { match in existingProfiles.first(where: { $0.id == match.persistentId }) }

            var context = ChannelSpeakerContext(
                persistentSpeakerId: persistentId,
                sessionEmbedding: sessionEmbedding,
                matchedProfileSnapshot: matchedProfileSnapshot,
                matchSimilarity: plan.matchResults[effectiveSpeakerId]?.similarity,
                matchSecondSimilarity: plan.matchResults[effectiveSpeakerId]?.secondSimilarity,
                matchAverageSimilarity: plan.matchResults[effectiveSpeakerId]?.averageSimilarity,
                matchSecondBestAverageSimilarity: plan.matchResults[effectiveSpeakerId]?.secondAverageSimilarity
            )
            // Analytics only (see the system path): never read by a decision.
            if let top = Self.bestNamedCandidate(
                plan.nonGhostMeans[effectiveSpeakerId] ?? sessionEmbedding ?? [],
                profiles: existingProfiles
            ) {
                context.topNamedProfileId = top.profileId
                context.topNamedSimilarity = top.similarity
            }
            speakerContexts[String(effectiveSpeakerId)] = context
        }

        var utterances: [TranscriptionUtterance] = []
        utterances.reserveCapacity(plan.transcribedSegments.count)
        for transcribed in plan.transcribedSegments {
            let segment = transcribed.segment
            let effectiveSpeakerId = plan.idRemap[segment.speakerId] ?? segment.speakerId
            let persistentId: UUID?
            let similarity: Double?
            if let match = plan.matchResults[effectiveSpeakerId] {
                persistentId = match.persistentId
                similarity = match.similarity
            } else {
                persistentId = speakerNewProfiles[effectiveSpeakerId]
                similarity = nil
            }

            utterances.append(TranscriptionUtterance(
                start: segment.startTime,
                end: segment.endTime,
                channel: 0,  // mic
                speakerId: effectiveSpeakerId,
                persistentSpeakerId: persistentId,
                matchSimilarity: similarity,
                transcript: transcribed.text
            ))
        }

        return MicChannelResult(
            utterances: utterances,
            speakerContexts: speakerContexts,
            newlyCreatedProfileIds: newlyCreatedProfileIds
        )
    }

    /// Convenience wrapper that plans and commits mic-channel diarization in one call.
    /// Mirrors `resolveSystemSpeakerIdentities`.
    nonisolated static func processMicChannelWithDiarization(
        samples: [Float],
        diarization: any DiarizationEngine,
        parakeet: any SpeechToTextEngine,
        speakerDB: any SpeakerStore,
        existingProfiles: [SpeakerProfile],
        droppedSegments: inout Int,
        language: TranscriptionLanguageContext = .init(selection: .automatic, languageCode: nil, resolution: .unsupported),
        onProgress: ((Double) -> Void)?
    ) async throws -> MicChannelResult {
        var unrecognizedSpeechSegments = 0
        let plan = try await Self.planMicChannelWithDiarization(
            samples: samples,
            diarization: diarization,
            parakeet: parakeet,
            existingProfiles: existingProfiles,
            negativeExemplarsByProfile: speakerDB.negativeExemplarsByProfile(),
            droppedSegments: &droppedSegments,
            unrecognizedSpeechSegments: &unrecognizedSpeechSegments,
            language: language,
            onProgress: onProgress
        )
        return Self.commitMicChannelPlan(
            plan,
            existingProfiles: existingProfiles,
            speakerDB: speakerDB
        )
    }

    // MARK: - Embedding Quality

    /// Calculate embedding weight based on mic activity fraction during a system audio segment.
    /// Returns nil if the segment should be excluded entirely (>80% mic overlap).
    /// Uses a 4-tier gradient to avoid sharp threshold cliffs:
    ///   - >80%: excluded (mic voice dominates system audio)
    ///   - 50-80%: weight 0.2 (heavily contaminated)
    ///   - 30-50%: weight 0.5 (moderately contaminated)
    ///   - <30%: weight 1.0 (clean)
    nonisolated static func embeddingWeight(forMicFraction micFraction: Double) -> Float? {
        if micFraction > 0.8 { return nil }
        switch micFraction {
        case 0.5...: return 0.2
        case 0.3...: return 0.5
        default: return 1.0
        }
    }
}
