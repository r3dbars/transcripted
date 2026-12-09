import Accelerate
import Foundation

public enum SpeakerVectorMath {
    /// A vector with its root norm (`sqrt(dot(v, v))`) computed once. Comparing
    /// one vector against many (a candidate against every profile, every
    /// segment against every profile, every profile pair) then costs one dot
    /// product per pair instead of three. The arithmetic is the same
    /// operations on the same values as `cosineSimilarity(_:_:)`, so results
    /// are bit-identical (pinned by `SpeakerVectorMathTests`).
    struct CosineOperand {
        let values: [Float]
        let rootNorm: Float

        init(_ values: [Float]) {
            self.values = values
            var norm: Float = 0
            if !values.isEmpty {
                vDSP_dotpr(values, 1, values, 1, &norm, vDSP_Length(values.count))
            }
            rootNorm = sqrt(norm)
        }
    }

    public static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        return cosineSimilarity(CosineOperand(lhs), CosineOperand(rhs))
    }

    static func cosineSimilarity(_ lhs: CosineOperand, _ rhs: CosineOperand) -> Double {
        guard lhs.values.count == rhs.values.count, !lhs.values.isEmpty else { return 0 }

        var dotProduct: Float = 0
        vDSP_dotpr(lhs.values, 1, rhs.values, 1, &dotProduct, vDSP_Length(lhs.values.count))

        let denominator = lhs.rootNorm * rhs.rootNorm
        guard denominator > 0 else { return 0 }

        return Double(dotProduct / denominator)
    }

    /// Best cosine of `candidate` against a profile's representative vectors: its blended `average`
    /// (`SpeakerProfile.embedding`) plus any stored multi-exemplar voiceprints. Representatives whose
    /// dimension differs from `candidate` are skipped.
    ///
    /// With an empty `exemplars` set this returns exactly `cosineSimilarity(candidate, average)`, so
    /// legacy single-average profiles match identically. With exemplars it returns the max, so a
    /// returning voice is scored against its best-fitting capture condition rather than a single
    /// blended-across-conditions centroid. Because it only ever *adds* candidate vectors, the score
    /// is monotonically non-decreasing versus the single-average path.
    public static func bestSimilarity(candidate: [Float], average: [Float], exemplars: [[Float]]) -> Double {
        bestAndAverageSimilarity(candidate: CosineOperand(candidate), average: average, exemplars: exemplars).best
    }

    /// `bestSimilarity` plus the average-only cosine it starts from (-1 when
    /// the dimensions differ), with the candidate's norm computed once.
    static func bestAndAverageSimilarity(
        candidate: CosineOperand,
        average: [Float],
        exemplars: [[Float]]
    ) -> (best: Double, average: Double) {
        let averageSimilarity = candidate.values.count == average.count
            ? cosineSimilarity(candidate, CosineOperand(average)) : -1
        var best = averageSimilarity
        for exemplar in exemplars where exemplar.count == candidate.values.count {
            best = max(best, cosineSimilarity(candidate, CosineOperand(exemplar)))
        }
        return (best, averageSimilarity)
    }

    public static func l2Normalize(_ values: [Float]) -> [Float] {
        var norm: Float = 0
        vDSP_dotpr(values, 1, values, 1, &norm, vDSP_Length(values.count))
        norm = sqrt(norm)
        guard norm > 0 else { return values }

        var result = [Float](repeating: 0, count: values.count)
        var divisor = norm
        vDSP_vsdiv(values, 1, &divisor, &result, 1, vDSP_Length(values.count))
        return result
    }
}
