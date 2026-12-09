import Foundation
import Accelerate

// MARK: - In-Memory Speaker Matching

extension Transcription {

    /// Result of matching against an in-memory snapshot of profiles.
    /// Public so the offline speaker-eval harness replays the exact matcher
    /// the app ships instead of a simplified mirror.
    public struct SnapshotMatchResult {
        public let profileId: UUID
        public let similarity: Double
        /// Similarity of the next-closest non-disputed profile that cleared the floor, or -1
        /// if there was no runner-up. Best-of-representatives (exemplar) score; still used for
        /// write-back blend gating and logging.
        public let secondBestSimilarity: Double
        /// Winner's cosine to its *blended average only* (exemplars excluded). Top of the
        /// average-based auto-accept margin (`SpeakerNamingPolicy.shouldAutoAccept`
        /// `marginSimilarities`). Equal to `similarity` for legacy single-average profiles.
        public let averageSimilarity: Double
        /// Highest average-only cosine among the OTHER candidate profiles (the runner-up on the
        /// average representation), or -1 if there was none. Bottom of the average-based margin.
        /// Decoupling the margin from the best exemplar keeps a lucky-exemplar impostor from
        /// clearing the auto-accept gate — see docs/speaker-eval-exemplar-delta-2026-07.md.
        public let secondBestAverageSimilarity: Double

        public init(
            profileId: UUID,
            similarity: Double,
            secondBestSimilarity: Double,
            averageSimilarity: Double,
            secondBestAverageSimilarity: Double
        ) {
            self.profileId = profileId
            self.similarity = similarity
            self.secondBestSimilarity = secondBestSimilarity
            self.averageSimilarity = averageSimilarity
            self.secondBestAverageSimilarity = secondBestAverageSimilarity
        }
    }

    // MARK: - Embedding Utilities

    /// Compute the L2-normalized mean of multiple embeddings.
    /// Averaging reduces per-segment noise, producing a more stable speaker fingerprint.
    nonisolated public static func computeMeanEmbedding(_ embeddings: [[Float]]) -> [Float] {
        guard let first = embeddings.first else { return [] }
        let dim = first.count
        guard dim > 0 else { return [] }

        if embeddings.count == 1 { return first }

        var sum = [Float](repeating: 0, count: dim)
        for emb in embeddings {
            for i in 0..<min(dim, emb.count) {
                sum[i] += emb[i]
            }
        }

        var mean = sum
        var scale = Float(embeddings.count)
        vDSP_vsdiv(mean, 1, &scale, &mean, 1, vDSP_Length(mean.count))
        return SpeakerVectorMath.l2Normalize(mean)
    }

    /// The NAMED profile this embedding scores highest against, and that score, with none of
    /// `matchAgainstProfiles`' gates (floor, maturity bonus, separation, dispute, veto). A read
    /// for review analytics only: it answers "did the matcher have the right person ranked
    /// first, below a bar?" and never feeds a matching, naming or enrolment decision. Scored
    /// the same way (`SpeakerVectorMath.bestSimilarity`); profiles of another dimension are
    /// skipped. Nil when no named profile qualifies or the embedding is empty.
    nonisolated public static func bestNamedCandidate(
        _ embedding: [Float],
        profiles: [SpeakerProfile]
    ) -> (profileId: UUID, similarity: Double)? {
        guard !embedding.isEmpty else { return nil }
        var best: (profileId: UUID, similarity: Double)?
        for profile in profiles {
            guard profile.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                  profile.embedding.count == embedding.count else { continue }
            let similarity = SpeakerVectorMath.bestSimilarity(
                candidate: embedding, average: profile.embedding, exemplars: profile.exemplars)
            if best.map({ similarity > $0.similarity }) ?? true {
                best = (profile.id, similarity)
            }
        }
        return best
    }

    /// Match an embedding against a frozen snapshot of speaker profiles.
    /// The single matching algorithm — `SpeakerDatabase.matchSpeaker` delegates here too, so a
    /// persistent-store lookup and an in-memory snapshot lookup (used mid-recording, so the
    /// matching loop can't see profiles created during the same recording) always score
    /// identically.
    ///
    /// Includes three safeguards against false positives, with bars from `thresholds` (the active
    /// voiceprint model's set; the WeSpeaker values are shown):
    /// - **Maturity bonus**: Immature profiles (callCount ≤ 2) require +0.08 higher similarity
    ///   (`immatureProfileMatchBonus`), callCount 3–4 +0.04 (`developingProfileMatchBonus`)
    /// - **Separation check**: Rejects match if two profiles are within 0.05 (ambiguous,
    ///   `ambiguousMatchMargin`)
    /// - **Negative-exemplar veto**: a profile is dropped from candidacy when the embedding too
    ///   closely resembles a sample the user already rejected for it (`negativeExemplarsByProfile`,
    ///   floor `negativeVetoFloor`). The map defaults empty, so callers that don't supply it — and
    ///   profiles with no rejected samples — match exactly as before.
    nonisolated public static func matchAgainstProfiles(
        _ embedding: [Float],
        profiles: [SpeakerProfile],
        threshold: Double,
        negativeExemplarsByProfile: [UUID: [[Float]]] = [:],
        thresholds: SpeakerEmbeddingThresholds = .weSpeaker
    ) -> SnapshotMatchResult? {
        guard !profiles.isEmpty, !embedding.isEmpty else { return nil }

        var bestProfile: SpeakerProfile?
        var bestSimilarity: Double = -1
        var secondBestSimilarity: Double = -1
        // Average-only cosine for every candidate profile (survives dispute/dim/veto gating),
        // used to build the average-based auto-accept margin after the winner is chosen. Kept
        // separate from `bestSimilarity` (best-of-exemplars) so the recall win from exemplar
        // scoring is untouched while the margin is computed against the blended average.
        var averageSimilarityByProfile: [UUID: Double] = [:]
        // The candidate's norm is the same for every profile: compute it once.
        let candidate = SpeakerVectorMath.CosineOperand(embedding)

        for profile in profiles {
            // A disputed profile was explicitly rejected by the user; don't
            // auto-match future recordings back into it until the user repairs it.
            guard profile.disputeCount == 0 else { continue }
            guard profile.embedding.count == embedding.count else { continue }
            // Score against the best-fitting representative: the blended average OR any stored
            // multi-exemplar voiceprint (empty for legacy profiles ⇒ identical to the old single
            // cosine). All downstream semantics — maturity bonus, separation, second-best margin —
            // operate on this per-profile best.
            let scores = SpeakerVectorMath.bestAndAverageSimilarity(
                candidate: candidate, average: profile.embedding, exemplars: profile.exemplars)
            let similarity = scores.best
            // Negative-exemplar veto: if this embedding looks at least as much like a previously
            // rejected sample for this profile as it does like the profile itself, exclude the
            // profile entirely (best AND runner-up) — the user already said "not this person".
            if let negatives = negativeExemplarsByProfile[profile.id],
               SpeakerNegativeExemplarPolicy.shouldVeto(
                   candidate: embedding,
                   positiveSimilarity: similarity,
                   negativeExemplars: negatives,
                   profileAverage: profile.embedding,
                   positiveExemplars: profile.exemplars,
                   thresholds: thresholds
               ) {
                AppLogger.transcription.info("Match vetoed: negative exemplar", [
                    "profile": profile.displayName ?? profile.id.uuidString.prefix(8).description,
                    "similarity": String(format: "%.3f", similarity)
                ])
                continue
            }
            // Record the average-only cosine for the margin computation (all non-vetoed candidates,
            // not just floor-clearers, so the runner-up on the average representation is captured
            // even when it didn't clear the exemplar floor).
            // Same value `bestAndAverageSimilarity` already computed (the
            // dimensions match, checked above).
            averageSimilarityByProfile[profile.id] = scores.average
            if similarity >= threshold {
                if similarity > bestSimilarity {
                    secondBestSimilarity = bestSimilarity
                    bestSimilarity = similarity
                    bestProfile = profile
                } else if similarity > secondBestSimilarity {
                    secondBestSimilarity = similarity
                }
            }
        }

        guard let matched = bestProfile else { return nil }

        // Maturity bonus: immature profiles need higher similarity to match.
        let maturityBonus: Double = switch matched.callCount {
            case ...2: thresholds.immatureProfileMatchBonus
            case 3...4: thresholds.developingProfileMatchBonus
            default: 0.0
        }
        let effectiveThreshold = threshold + maturityBonus

        if bestSimilarity < effectiveThreshold {
            AppLogger.transcription.info("Match rejected: immature profile", [
                "profile": matched.displayName ?? matched.id.uuidString.prefix(8).description,
                "callCount": "\(matched.callCount)",
                "similarity": String(format: "%.3f", bestSimilarity),
                "effectiveThreshold": String(format: "%.3f", effectiveThreshold)
            ])
            return nil
        }

        // Separation check: reject if two profiles are too close (ambiguous).
        if secondBestSimilarity >= threshold && (bestSimilarity - secondBestSimilarity) < thresholds.ambiguousMatchMargin {
            AppLogger.transcription.info("Match rejected: ambiguous (two profiles too close)", [
                "bestProfile": matched.displayName ?? matched.id.uuidString.prefix(8).description,
                "bestSimilarity": String(format: "%.3f", bestSimilarity),
                "secondBestSimilarity": String(format: "%.3f", secondBestSimilarity)
            ])
            return nil
        }

        // Average-based margin: the winner's cosine to its blended average vs the highest average
        // cosine among the other candidates. A genuine owner is close on both average and best
        // exemplar (margin holds); a lucky-exemplar impostor is far from the average (margin
        // collapses), so `SpeakerNamingPolicy.shouldAutoAccept` withholds the silent auto-name.
        let averageSimilarity = averageSimilarityByProfile[matched.id] ?? bestSimilarity
        var secondBestAverageSimilarity = -1.0
        for (id, avg) in averageSimilarityByProfile where id != matched.id {
            secondBestAverageSimilarity = max(secondBestAverageSimilarity, avg)
        }

        return SnapshotMatchResult(profileId: matched.id, similarity: bestSimilarity,
                                   secondBestSimilarity: secondBestSimilarity,
                                   averageSimilarity: averageSimilarity,
                                   secondBestAverageSimilarity: secondBestAverageSimilarity)
    }

    // MARK: - Cross-Cluster Link/Merge (#8)

    /// Plan for resolving multiple diarizer clusters that matched the same DB profile.
    public struct CrossClusterLinkPlan: Equatable {
        /// `member speakerId -> representative speakerId`: clusters that share one final identity
        /// (either genuine over-segmentation kept on the matched profile, or fragments of one
        /// spun-off distinct voice). The representative carries the identity for the whole group.
        public var remaps: [Int: Int] = [:]
        /// Representative speakerIds whose group should be discarded from the matched profile and
        /// given a *fresh* profile — a distinct voice (or fragments of one) that only coincidentally
        /// resembled the matched profile. Sorted for deterministic output.
        public var spinOffs: [Int] = []
        public init() {}
    }

    /// Decide, for clusters that matched the same DB profile, which are genuine over-segmentation of
    /// one voice (fuse) and which are distinct voices that merely resemble the profile (spin off).
    ///
    /// Decouples the link/merge decision from the per-utterance attach floor (#8): a cluster
    /// attaches to a profile at the loose adaptive floor (0.70), but two clusters only FUSE when
    /// they are directly similar *to each other* (cross-cluster cosine ≥ the active model's
    /// `SpeakerEmbeddingThresholds.crossClusterLink`, 0.78 for WeSpeaker).
    ///
    /// Clusters on one profile are grouped by mutual cross-cluster similarity (union-find, so three
    /// fragments of one voice all collapse even if no single pair-with-the-largest holds). The group
    /// containing the cluster that *best matches the profile* keeps the identity; every other group
    /// is a distinct voice and is spun off to its own profile. Within each group the representative
    /// is the highest-similarity-to-profile cluster (ties: more segments, then lower id), so the
    /// real returning speaker keeps the name even when a longer distinct voice also matched.
    ///
    /// Pure and deterministic so the eval harness and unit tests exercise the two-people-one-profile
    /// (and N-people / 3-fragment) cases directly without the full audio pipeline.
    nonisolated public static func planCrossClusterLinks(
        matchedProfileBySpeaker: [Int: UUID],
        matchSimilarityBySpeaker: [Int: Double],
        meanBySpeaker: [Int: [Float]],
        segmentCountBySpeaker: [Int: Int],
        thresholds: SpeakerEmbeddingThresholds = .weSpeaker
    ) -> CrossClusterLinkPlan {
        var plan = CrossClusterLinkPlan()
        let byProfile = Dictionary(grouping: matchedProfileBySpeaker.keys) { matchedProfileBySpeaker[$0] }
        for (profileId, ids) in byProfile where profileId != nil && ids.count >= 2 {
            let clusters = ids.filter { meanBySpeaker[$0] != nil }
            guard clusters.count >= 2 else { continue }

            // Union-find over the same-profile clusters: fuse any pair similar enough to be one
            // voice, transitively (A≈B, B≈C ⇒ {A,B,C}).
            var parent = Dictionary(uniqueKeysWithValues: clusters.map { ($0, $0) })
            func find(_ x: Int) -> Int {
                var r = x
                // A missing key can only mean `r` was never inserted (e.g. an id
                // outside `clusters`); treat it as its own root rather than trapping.
                while let next = parent[r], next != r { r = next }
                var n = x
                while n != r {
                    guard let nx = parent[n] else { break }
                    parent[n] = r
                    n = nx
                }
                return r
            }
            func union(_ a: Int, _ b: Int) {
                let ra = find(a), rb = find(b)
                if ra != rb { parent[rb] = ra }
            }
            for i in 0..<clusters.count {
                for j in (i + 1)..<clusters.count {
                    guard let embA = meanBySpeaker[clusters[i]], let embB = meanBySpeaker[clusters[j]] else { continue }
                    let s = cosineSimilarityStatic(embA, embB)
                    if SpeakerWritePathPolicy.shouldFuseMatchedClusters(crossClusterSimilarity: s, thresholds: thresholds) {
                        union(clusters[i], clusters[j])
                    }
                }
            }

            // Rank key: best match to the profile, then most segments, then lowest id (deterministic).
            func rank(_ c: Int) -> (Double, Int, Int) {
                (matchSimilarityBySpeaker[c] ?? -1, segmentCountBySpeaker[c] ?? 0, -c)
            }

            // The group that owns the profile = the one containing the overall best-matching cluster.
            let keeperRoot = clusters.max(by: { rank($0) < rank($1) }).map { find($0) }

            var components: [Int: [Int]] = [:]
            for c in clusters { components[find(c), default: []].append(c) }
            for (root, members) in components {
                // `members` is always non-empty (seeded from `clusters`), but guard
                // rather than force-unwrap so an empty component fails closed instead
                // of trapping.
                guard let rep = members.max(by: { rank($0) < rank($1) }) else { continue }
                for other in members where other != rep { plan.remaps[other] = rep }
                if root != keeperRoot { plan.spinOffs.append(rep) }
            }
        }
        plan.spinOffs.sort()
        return plan
    }

    /// Compute L2-normalized weighted mean of multiple embeddings.
    /// Higher-weight embeddings contribute more to the mean. Segments recorded while
    /// the local mic was active have lower weight (system audio contaminated by local voice).
    nonisolated static func computeWeightedMeanEmbedding(_ embeddings: [[Float]], weights: [Float]) -> [Float] {
        guard let first = embeddings.first else { return [] }
        let dim = first.count
        guard dim > 0, embeddings.count == weights.count else { return computeMeanEmbedding(embeddings) }

        let totalWeight = weights.reduce(0, +)
        guard totalWeight > 0 else { return computeMeanEmbedding(embeddings) }

        var sum = [Float](repeating: 0, count: dim)
        for (emb, w) in zip(embeddings, weights) {
            for i in 0..<min(dim, emb.count) {
                sum[i] += emb[i] * w
            }
        }

        var mean = sum
        var scale = totalWeight
        vDSP_vsdiv(mean, 1, &scale, &mean, 1, vDSP_Length(mean.count))
        return SpeakerVectorMath.l2Normalize(mean)
    }

    /// Static cosine similarity (no instance needed — used in nonisolated static context)
    nonisolated static func cosineSimilarityStatic(_ a: [Float], _ b: [Float]) -> Double {
        SpeakerVectorMath.cosineSimilarity(a, b)
    }
}
