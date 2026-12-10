import Foundation

/// Read-side gate that turns a user's correction into a durable "this voice is NOT this person"
/// signal. `SpeakerNegativeExemplarStore` keeps rejected embeddings per profile; this policy decides
/// when a later embedding is close enough to one to drop that profile from candidacy. It only ever
/// removes candidates, so it can only make matching more conservative.
public enum SpeakerNegativeExemplarPolicy {

    /// How far to transport a rejected sample along one of a profile's observed condition shifts when
    /// deriving a cross-condition negative representation (see the transported `maxNegativeSimilarity`
    /// overload). `1.0` moves the rejected sample by one full observed shift (e.g. clean → the telephone
    /// offset the owner's own exemplars exhibit); `0.75` is a mild transport that lifts cross-condition
    /// veto coverage on real degraded audio while keeping owner-collateral flat (tuned on
    /// `SpeakerExemplarDeltaEvalTests`).
    public static let crossConditionTransportScale: Double = 0.75

    /// Highest cosine similarity between `embedding` and any of a profile's negative exemplars.
    /// Dimension-mismatched exemplars are skipped (same guard the positive matchers use), and an
    /// empty list yields `-1` (no signal), so a profile without negative exemplars never vetoes.
    public static func maxNegativeSimilarity(
        _ embedding: [Float],
        negativeExemplars: [[Float]]
    ) -> Double {
        guard !embedding.isEmpty else { return -1 }
        var best = -1.0
        for exemplar in negativeExemplars where exemplar.count == embedding.count {
            best = max(best, SpeakerVectorMath.cosineSimilarity(embedding, exemplar))
        }
        return best
    }

    /// Cross-condition negative similarity: max cosine of `embedding` against each negative exemplar
    /// and against each negative transported along the profile's own observed condition shifts
    /// (`positiveExemplar − average`), so a rejected voice returning in another audio condition is still
    /// caught. No positive exemplars ⇒ exactly `maxNegativeSimilarity`; the owner gate in `shouldVeto` is unchanged.
    public static func maxNegativeSimilarity(
        _ embedding: [Float],
        negativeExemplars: [[Float]],
        profileAverage: [Float],
        positiveExemplars: [[Float]]
    ) -> Double {
        guard !embedding.isEmpty else { return -1 }

        // Baseline: raw resemblance to any stored negative (identical to the two-arg overload).
        var best = maxNegativeSimilarity(embedding, negativeExemplars: negativeExemplars)

        // Observed condition shifts: unit(exemplar) − average, for each same-dimension positive
        // exemplar. Empty ⇒ no transport ⇒ `best` is exactly the raw negative similarity above.
        let shifts = conditionShifts(average: profileAverage, positiveExemplars: positiveExemplars)
        guard !shifts.isEmpty else { return best }

        let candidate = SpeakerVectorMath.CosineOperand(embedding)
        for exemplar in negativeExemplars where exemplar.count == embedding.count {
            let base = SpeakerVectorMath.l2Normalize(exemplar)
            for shift in shifts where shift.count == base.count {
                var transported = base
                for i in 0..<transported.count {
                    transported[i] += Float(crossConditionTransportScale) * shift[i]
                }
                best = max(best, SpeakerVectorMath.cosineSimilarity(candidate, SpeakerVectorMath.CosineOperand(transported)))
            }
        }
        return best
    }

    /// The profile's observed condition-shift directions: `unit(exemplar) − average` for each
    /// same-dimension positive exemplar. `average` is already the L2-normalized blended fingerprint;
    /// exemplars are normalized here so a shift is a pure direction between two unit representatives.
    private static func conditionShifts(
        average: [Float],
        positiveExemplars: [[Float]]
    ) -> [[Float]] {
        guard !average.isEmpty else { return [] }
        var shifts: [[Float]] = []
        for exemplar in positiveExemplars where exemplar.count == average.count {
            let unit = SpeakerVectorMath.l2Normalize(exemplar)
            var shift = unit
            for i in 0..<shift.count {
                shift[i] -= average[i]
            }
            shifts.append(shift)
        }
        return shifts
    }

    /// Whether a candidate embedding should be excluded from matching a profile because it too
    /// closely resembles a sample the user already rejected for that profile. Vetoes only when the
    /// negative similarity is (a) above the absolute floor and (b) at least the positive similarity;
    /// (b) protects the genuine returning owner, who is closer to their own fingerprint.
    ///
    /// - Parameters:
    ///   - positiveSimilarity: cosine of the candidate to the profile's fingerprint (the score the
    ///     positive floors already accepted).
    ///   - negativeSimilarity: `maxNegativeSimilarity` of the candidate against the profile's
    ///     rejected samples, or a negative value when the profile has no usable negative exemplars.
    ///   - thresholds: the voiceprint model's bars; `negativeVetoFloor` is the absolute floor.
    /// - Returns: `true` to drop the profile from candidacy entirely (best *and* runner-up).
    public static func shouldVeto(
        positiveSimilarity: Double,
        negativeSimilarity: Double,
        thresholds: SpeakerEmbeddingThresholds = .weSpeaker
    ) -> Bool {
        guard negativeSimilarity >= thresholds.negativeVetoFloor else { return false }
        return negativeSimilarity >= positiveSimilarity
    }

    /// Convenience: fetch-and-decide against a profile's raw negative exemplars in one call, used by
    /// the matchers so the veto rule lives in exactly one place.
    public static func shouldVeto(
        candidate embedding: [Float],
        positiveSimilarity: Double,
        negativeExemplars: [[Float]],
        thresholds: SpeakerEmbeddingThresholds = .weSpeaker
    ) -> Bool {
        guard !negativeExemplars.isEmpty else { return false }
        let negativeSimilarity = maxNegativeSimilarity(embedding, negativeExemplars: negativeExemplars)
        return shouldVeto(
            positiveSimilarity: positiveSimilarity,
            negativeSimilarity: negativeSimilarity,
            thresholds: thresholds
        )
    }

    /// Cross-condition-aware veto: same rule as above, but the negative similarity is computed with
    /// condition transport (see `maxNegativeSimilarity(_:negativeExemplars:profileAverage:positiveExemplars:)`),
    /// so a rejected impostor returning in a different audio condition the profile has seen is still
    /// caught. The owner gate is unchanged — the floor and the `≥ positiveSimilarity` comparison still
    /// protect the genuine returning owner — so a profile with no positive exemplars, or a candidate
    /// that resembles its own fingerprint more than any (transported) rejected sample, behaves exactly
    /// as the raw overload. Used by the matchers, which have the profile's average and exemplars in hand.
    public static func shouldVeto(
        candidate embedding: [Float],
        positiveSimilarity: Double,
        negativeExemplars: [[Float]],
        profileAverage: [Float],
        positiveExemplars: [[Float]],
        thresholds: SpeakerEmbeddingThresholds = .weSpeaker
    ) -> Bool {
        guard !negativeExemplars.isEmpty else { return false }
        let negativeSimilarity = maxNegativeSimilarity(
            embedding,
            negativeExemplars: negativeExemplars,
            profileAverage: profileAverage,
            positiveExemplars: positiveExemplars
        )
        return shouldVeto(
            positiveSimilarity: positiveSimilarity,
            negativeSimilarity: negativeSimilarity,
            thresholds: thresholds
        )
    }
}
