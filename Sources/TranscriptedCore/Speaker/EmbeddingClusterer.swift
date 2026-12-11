// EmbeddingClusterer.swift
// Post-processes diarization speaker segments to fix two failure modes:
//
// Operates on model-agnostic diarization segments.
//
// 1. Over-segmentation: One real voice split across several clusters that each
//    accumulate enough speech to survive small-cluster absorption. This is why
//    a one-on-one call can surface 4-7 "speakers" to name for a single person.
//    Fixed by same-voice consolidation — agglomeratively merge clusters whose
//    mean embeddings are as similar as the "same known person" auto-accept bar,
//    recomputing centroids after each merge so genuinely distinct speakers in a
//    crowded meeting do not chain-collapse.
//
// 2. Merging: Different speakers collapsed into one diarizer ID.
//    Fixed first by an unsupervised 2-means split when one ID's per-segment
//    embeddings are bimodal below the consolidation bar (no speaker DB
//    required — import and `--no-speaker-identification` still recover the
//    people). Then by DB-informed split when known profiles can name the
//    voices.

import Foundation
import Accelerate

public enum EmbeddingClusterer {

    /// Post-process diarization segments: absorb tiny orphan clusters, split a collapsed ID whose embeddings
    /// are bimodal, consolidate over-segmented same-voice clusters, then
    /// split clusters that contain multiple known DB voices.
    ///
    /// - Parameter consolidationThreshold: Cosine similarity threshold for the
    ///   same-voice consolidation pass that collapses over-segmented large
    ///   clusters of one speaker. The pipeline passes the active model's
    ///   `SpeakerEmbeddingThresholds.consolidation`.
    public static func postProcess(
        segments: [SpeakerSegment],
        existingProfiles: [SpeakerProfile],
        consolidationThreshold: Float,
        thresholds: SpeakerEmbeddingThresholds
    ) -> [SpeakerSegment] {
        guard segments.count >= 2 else { return segments }
        var result = segments
        result = absorbSmallClusters(
            segments: result,
            absorptionThreshold: thresholds.absorb,
            microAbsorptionThreshold: thresholds.microAbsorb
        )
        // Split a collapsed ID before consolidation so two real voices that
        // already share one diarizer label are pulled apart, and so a later
        // same-voice merge cannot glue them back (their centroids sit below
        // the consolidation bar by construction).
        result = splitCollapsedSpeakers(
            segments: result,
            maxBetween: consolidationThreshold
        )
        result = consolidateSameVoiceClusters(
            segments: result,
            threshold: consolidationThreshold,
            existingProfiles: existingProfiles,
            knownProfileConflictThreshold: thresholds.knownProfileConflict
        )
        result = dbInformedSplit(
            segments: result,
            profiles: existingProfiles,
            perSegmentThreshold: thresholds.perSegmentSplit
        )
        return result
    }

    // MARK: - Small Cluster Absorption

    /// Absorb tiny speaker clusters into the most similar larger cluster.
    ///
    /// Short interjections ("Mm-hmm", "Yeah") produce noisier embeddings that
    /// often don't meet the strict pairwise merge threshold (0.85). When a
    /// cluster's total speaking time is very small, it's almost certainly a
    /// fragment of a real speaker rather than a distinct person. We use a
    /// relaxed similarity threshold to merge these back.
    ///
    /// Two-tier thresholds:
    /// - Micro-clusters (< `microClusterDuration`): Threshold 0.62 — safely above the
    ///   codec-compressed voice similarity range (0.3-0.5), absorbs noise fragments
    ///   while preserving genuinely distinct speakers.
    /// - Small clusters (< `minClusterDuration`): Standard relaxed threshold
    ///   (0.72). Safety: genuinely different speakers rarely exceed 0.6 cosine
    ///   similarity, so this won't incorrectly merge distinct people.
    ///
    /// Additional safeguards:
    /// - Clusters with 3+ segments are never absorbed (multiple speaking turns = real person)
    /// - Absorption is aborted if it would reduce the total speaker count below 2
    static func absorbSmallClusters(
        segments: [SpeakerSegment],
        minClusterDuration: Double = 30.0,
        absorptionThreshold: Float = 0.72,
        microClusterDuration: Double = 10.0,
        microAbsorptionThreshold: Float = 0.62
    ) -> [SpeakerSegment] {
        // Compute total speaking duration per speaker
        var durationPerSpeaker: [Int: Double] = [:]
        var segmentCountPerSpeaker: [Int: Int] = [:]
        var rawEmbeddingsPerSpeaker: [Int: [[Float]]] = [:]
        for seg in segments {
            durationPerSpeaker[seg.speakerId, default: 0] += seg.duration
            segmentCountPerSpeaker[seg.speakerId, default: 0] += 1
            if let embedding = seg.embedding, !embedding.isEmpty {
                rawEmbeddingsPerSpeaker[seg.speakerId, default: []].append(embedding)
            }
        }

        let smallIds = Set(durationPerSpeaker.filter { $0.value < minClusterDuration }.map { $0.key })
        let largeIds = Set(durationPerSpeaker.filter { $0.value >= minClusterDuration }.map { $0.key })

        guard !smallIds.isEmpty, !largeIds.isEmpty else { return segments }

        // Quality-filtered mean embeddings for all clusters
        var embeddings = computeMeanEmbeddingsPerSpeaker(segments: segments)

        // Small clusters may have NO quality-filtered segments (all too short/quiet).
        // Fall back to unfiltered embeddings so we have something to compare.
        for smallId in smallIds where embeddings[smallId] == nil {
            let rawEmbeddings = rawEmbeddingsPerSpeaker[smallId] ?? []
            if !rawEmbeddings.isEmpty {
                embeddings[smallId] = Transcription.computeMeanEmbedding(rawEmbeddings)
            }
        }

        // Try to absorb each small cluster into the best-matching large one
        var mergeMap: [Int: Int] = [:]
        for smallId in smallIds {
            // Protect multi-utterance speakers: 3+ separate speaking turns means
            // a real participant, not noise — regardless of total duration.
            let segmentCount = segmentCountPerSpeaker[smallId] ?? 0
            if segmentCount >= 3 {
                AppLogger.transcription.info("Small cluster protected by segment count", [
                    "smallSpk": "spk\(smallId)",
                    "segments": "\(segmentCount)",
                    "duration": String(format: "%.1fs", durationPerSpeaker[smallId] ?? 0)
                ])
                continue
            }

            guard let smallEmb = embeddings[smallId] else { continue }

            var bestId: Int?
            var bestSim: Float = 0

            for largeId in largeIds {
                guard let largeEmb = embeddings[largeId] else { continue }
                let sim = Float(SpeakerVectorMath.cosineSimilarity(smallEmb, largeEmb))
                if sim > bestSim {
                    bestSim = sim
                    bestId = largeId
                }
            }

            // Two-tier threshold: micro-clusters (very short) use a much lower
            // floor since they can't plausibly be a distinct speaker.
            let duration = durationPerSpeaker[smallId] ?? 0
            let isMicro = duration < microClusterDuration
            let effectiveThreshold = isMicro ? microAbsorptionThreshold : absorptionThreshold

            if let targetId = bestId, bestSim >= effectiveThreshold {
                mergeMap[smallId] = targetId
                AppLogger.transcription.info("Absorbing \(isMicro ? "micro" : "small") cluster", [
                    "smallSpk": "spk\(smallId)",
                    "duration": String(format: "%.1fs", duration),
                    "into": "spk\(targetId)",
                    "similarity": String(format: "%.3f", bestSim),
                    "threshold": String(format: "%.2f", effectiveThreshold)
                ])
            } else {
                AppLogger.transcription.debug("Small cluster not absorbed", [
                    "smallSpk": "spk\(smallId)",
                    "duration": String(format: "%.1fs", duration),
                    "bestSim": String(format: "%.3f", bestSim),
                    "threshold": String(format: "%.2f", effectiveThreshold),
                    "isMicro": "\(isMicro)"
                ])
            }
        }

        guard !mergeMap.isEmpty else { return segments }

        // Safety: never absorb all small clusters if it would leave only 1 speaker.
        // A single system speaker is almost always a diarization failure on multi-party calls.
        let allSpeakerIds = Set(durationPerSpeaker.keys)
        let survivingIds = allSpeakerIds.subtracting(mergeMap.keys)
        if survivingIds.count < 2 {
            AppLogger.transcription.info("Safety: aborting absorptions to prevent single-speaker collapse", [
                "wouldAbsorb": "\(mergeMap.count) clusters",
                "totalSpeakers": "\(allSpeakerIds.count)"
            ])
            return segments
        }

        return segments.map { $0.withSpeakerId(mergeMap[$0.speakerId] ?? $0.speakerId) }
    }

    // MARK: - Same-Voice Consolidation

    /// Consolidate clusters that are almost certainly the same voice, even when
    /// each cluster is large enough to survive `absorbSmallClusters`.
    ///
    /// Offline VBx clustering sometimes splits one remote participant across
    /// several speaker IDs that each accumulate well over `minClusterDuration`
    /// of speech. `absorbSmallClusters` never touches them because it only folds
    /// short clusters into large ones, so a one-on-one call can surface 4-7
    /// "speakers" the user has to name for a single person.
    ///
    /// This pass compares the mean embedding of every surviving cluster pair and
    /// merges those above `threshold`. Two safeguards keep genuine
    /// multi-speaker meetings intact:
    /// - The threshold is high (the active model's `consolidation`; 0.88 for
    ///   WeSpeaker). Distinct speakers rarely exceed ~0.6 cosine
    ///   similarity, so only near-identical voices merge.
    /// - Merging is agglomerative with recomputed centroids: after A and B
    ///   merge, the combined centroid must still clear `threshold` against C
    ///   before C joins. This avoids the transitive A≈B, B≈C → A+B+C collapse
    ///   that made the broad pairwise merge unsafe on VBx output.
    static func consolidateSameVoiceClusters(
        segments: [SpeakerSegment],
        threshold: Float,
        existingProfiles: [SpeakerProfile],
        knownProfileConflictThreshold conflictThreshold: Float
    ) -> [SpeakerSegment] {
        let distinctIds = Set(segments.map { $0.speakerId })
        guard distinctIds.count >= 2 else { return segments }

        // Collect embeddings per speaker. Prefer quality-filtered samples but
        // fall back to all samples so every cluster has a centroid to compare.
        var qualityEmbeddings: [Int: [[Float]]] = [:]
        var allEmbeddings: [Int: [[Float]]] = [:]
        for segment in segments {
            guard let embedding = segment.embedding, !embedding.isEmpty else { continue }
            allEmbeddings[segment.speakerId, default: []].append(embedding)
            if segment.qualityScore >= 0.3, segment.duration >= 1.0 {
                qualityEmbeddings[segment.speakerId, default: []].append(embedding)
            }
        }

        // Live clusters: the raw embeddings backing each centroid, so we can
        // recompute the centroid after every merge.
        var clusterEmbeddings: [Int: [[Float]]] = [:]
        for id in distinctIds {
            let quality = qualityEmbeddings[id] ?? []
            let embeddings = quality.isEmpty ? (allEmbeddings[id] ?? []) : quality
            if !embeddings.isEmpty {
                clusterEmbeddings[id] = embeddings
            }
        }
        guard clusterEmbeddings.count >= 2 else { return segments }

        var centroids: [Int: [Float]] = [:]
        for (id, embeddings) in clusterEmbeddings {
            centroids[id] = Transcription.computeMeanEmbedding(embeddings)
        }

        // old speaker ID → canonical surviving ID (identity to start).
        var mergeMap: [Int: Int] = [:]
        for id in clusterEmbeddings.keys { mergeMap[id] = id }

        let eligibleProfiles = existingProfiles.filter { $0.disputeCount == 0 }
        var knownMatchesByCluster: [Int: Set<UUID>] = [:]
        func cachedKnownMatches(for clusterId: Int, embedding: [Float]) -> Set<UUID> {
            if let cached = knownMatchesByCluster[clusterId] { return cached }
            let matches = knownProfileMatches(
                for: embedding,
                profiles: eligibleProfiles,
                conflictThreshold: conflictThreshold
            )
            knownMatchesByCluster[clusterId] = matches
            return matches
        }

        // Repeatedly merge the single most-similar pair above threshold,
        // recomputing the merged centroid each round until nothing qualifies.
        while centroids.count >= 2 {
            let liveIds = centroids.keys.sorted()
            var bestSim = threshold
            var bestPair: (keep: Int, drop: Int)?
            for i in 0..<liveIds.count {
                let a = liveIds[i]
                guard let ea = centroids[a] else { continue }
                for j in (i + 1)..<liveIds.count {
                    let b = liveIds[j]
                    guard let eb = centroids[b] else { continue }
                    let sim = Float(SpeakerVectorMath.cosineSimilarity(ea, eb))
                    guard sim > bestSim else { continue }
                    if !eligibleProfiles.isEmpty {
                        let lhsMatches = cachedKnownMatches(for: a, embedding: ea)
                        if !lhsMatches.isEmpty {
                            let rhsMatches = cachedKnownMatches(for: b, embedding: eb)
                            if !rhsMatches.isEmpty, lhsMatches.union(rhsMatches).count > 1 {
                                continue
                            }
                        }
                    }
                    bestSim = sim
                    bestPair = (keep: a, drop: b)  // liveIds sorted, so a < b
                }
            }

            guard let pair = bestPair else { break }
            clusterEmbeddings[pair.keep, default: []].append(contentsOf: clusterEmbeddings[pair.drop] ?? [])
            clusterEmbeddings[pair.drop] = nil
            centroids[pair.keep] = Transcription.computeMeanEmbedding(clusterEmbeddings[pair.keep] ?? [])
            centroids[pair.drop] = nil
            knownMatchesByCluster[pair.keep] = nil
            knownMatchesByCluster[pair.drop] = nil
            for (old, canonical) in mergeMap where canonical == pair.drop {
                mergeMap[old] = pair.keep
            }
            AppLogger.transcription.info("Consolidated same-voice clusters", [
                "merged": "spk\(pair.drop)",
                "into": "spk\(pair.keep)",
                "similarity": String(format: "%.3f", bestSim)
            ])
        }

        guard mergeMap.contains(where: { $0.key != $0.value }) else { return segments }

        return segments.map { $0.withSpeakerId(mergeMap[$0.speakerId] ?? $0.speakerId) }
    }

    private static func knownProfileMatches(
        for embedding: [Float],
        profiles: [SpeakerProfile],
        conflictThreshold: Float
    ) -> Set<UUID> {
        var matches: Set<UUID> = []
        let dim = embedding.count
        for profile in profiles {
            guard profile.disputeCount == 0,
                  profile.embedding.count == dim else {
                continue
            }
            let similarity = Float(SpeakerVectorMath.cosineSimilarity(embedding, profile.embedding))
            if similarity >= conflictThreshold {
                matches.insert(profile.id)
            }
        }
        return matches
    }

    // MARK: - DB-Informed Split

    /// Split clusters that contain 2+ known DB voices.
    ///
    /// When a diarizer merges different speakers into one cluster,
    /// the per-segment embeddings still differ. We match each segment
    /// against known DB profiles to detect and separate mixed clusters.
    static func dbInformedSplit(
        segments: [SpeakerSegment],
        profiles: [SpeakerProfile],
        perSegmentThreshold: Float = 0.62,
        minSegmentsPerProfile: Int = 8
    ) -> [SpeakerSegment] {
        guard !profiles.isEmpty else { return segments }

        // Group segments by speaker ID
        var segmentsBySpkId: [Int: [(index: Int, segment: SpeakerSegment)]] = [:]
        for (i, seg) in segments.enumerated() {
            segmentsBySpkId[seg.speakerId, default: []].append((i, seg))
        }

        // We'll need new speaker IDs for split-off groups.
        // Start above the max existing speaker ID.
        var nextSpeakerId = (segments.map { $0.speakerId }.max() ?? 0) + 1
        var result = segments
        // Profile norms are reused for every segment; each pair then costs one
        // dot product. Same arithmetic as `cosineSimilarity`, same results.
        let profileOperands = profiles.map { SpeakerVectorMath.CosineOperand($0.embedding) }

        for (speakerId, indexedSegments) in segmentsBySpkId {
            // Only attempt split on clusters with enough segments
            guard indexedSegments.count >= minSegmentsPerProfile * 2 else { continue }

            // Score each segment against each profile
            // profileId → list of segment indices that match
            var matchesByProfile: [UUID: [Int]] = [:]

            for (idx, seg) in indexedSegments {
                guard let embedding = seg.embedding, !embedding.isEmpty else { continue }
                // Skip very short/low-quality segments — too noisy for per-segment matching
                guard seg.duration >= 0.5, seg.qualityScore >= 0.2 else { continue }

                var bestProfileId: UUID?
                var bestSim: Float = 0
                let segmentOperand = SpeakerVectorMath.CosineOperand(embedding)

                for (profile, profileOperand) in zip(profiles, profileOperands) {
                    guard profile.embedding.count == embedding.count else { continue }
                    let sim = Float(SpeakerVectorMath.cosineSimilarity(segmentOperand, profileOperand))
                    if sim >= perSegmentThreshold && sim > bestSim {
                        bestSim = sim
                        bestProfileId = profile.id
                    }
                }

                if let profileId = bestProfileId {
                    matchesByProfile[profileId, default: []].append(idx)
                }
            }

            // Check if 2+ profiles each have enough matching segments
            let significantProfiles = matchesByProfile.filter { $0.value.count >= minSegmentsPerProfile }
            guard significantProfiles.count >= 2 else { continue }

            // Split! Assign each significant profile's segments to a new speaker ID.
            // The first profile keeps the original speaker ID; others get new IDs.
            let sortedProfiles = significantProfiles.sorted { $0.value.count > $1.value.count }

            for (profileIdx, (profileId, segmentIndices)) in sortedProfiles.enumerated() {
                let assignedSpkId: Int
                if profileIdx == 0 {
                    // Largest group keeps original speaker ID
                    assignedSpkId = speakerId
                } else {
                    assignedSpkId = nextSpeakerId
                    nextSpeakerId += 1
                }

                for idx in segmentIndices {
                    result[idx] = result[idx].withSpeakerId(assignedSpkId)
                }

                let profileName = profiles.first(where: { $0.id == profileId })?.displayName ?? profileId.uuidString.prefix(8).description
                AppLogger.transcription.info("DB-informed split", [
                    "originalSpkId": "spk\(speakerId)",
                    "profile": profileName,
                    "assignedSpkId": "spk\(assignedSpkId)",
                    "segments": "\(segmentIndices.count)"
                ])
            }

            // Unmatched segments stay on the original speaker ID (no change needed)
            let allMatchedIndices = Set(significantProfiles.values.flatMap { $0 })
            let unmatchedCount = indexedSegments.count - allMatchedIndices.count
            if unmatchedCount > 0 {
                AppLogger.transcription.info("DB-informed split unmatched segments remain on spk\(speakerId)", [
                    "count": "\(unmatchedCount)"
                ])
            }
        }

        return result
    }

    // MARK: - Helpers

    /// Compute quality-filtered mean embedding per speaker ID.
    /// Filters out low-quality (< 0.3) and short (< 1.0s) segments.
    private static func computeMeanEmbeddingsPerSpeaker(
        segments: [SpeakerSegment]
    ) -> [Int: [Float]] {
        var embeddingsPerSpeaker: [Int: [[Float]]] = [:]

        for segment in segments {
            guard let embedding = segment.embedding, !embedding.isEmpty else { continue }
            guard segment.qualityScore >= 0.3, segment.duration >= 1.0 else { continue }
            embeddingsPerSpeaker[segment.speakerId, default: []].append(embedding)
        }

        var result: [Int: [Float]] = [:]
        for (speakerId, embeddings) in embeddingsPerSpeaker {
            result[speakerId] = Transcription.computeMeanEmbedding(embeddings)
        }
        return result
    }
}
