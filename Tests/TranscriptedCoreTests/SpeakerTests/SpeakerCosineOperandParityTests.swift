import Accelerate
import XCTest
@testable import TranscriptedCore

/// Promise: comparing a voice against many profiles with its norm computed
/// once gives exactly the cosine the three-dot-product formula gave, bit for
/// bit, so no match, merge or split decision can move.
final class SpeakerCosineOperandParityTests: XCTestCase {
    /// The formula `cosineSimilarity` used before norms were cached.
    private func referenceCosine(_ lhs: [Float], _ rhs: [Float]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        var dot: Float = 0
        var normL: Float = 0
        var normR: Float = 0
        vDSP_dotpr(lhs, 1, rhs, 1, &dot, vDSP_Length(lhs.count))
        vDSP_dotpr(lhs, 1, lhs, 1, &normL, vDSP_Length(lhs.count))
        vDSP_dotpr(rhs, 1, rhs, 1, &normR, vDSP_Length(rhs.count))
        let denominator = sqrt(normL) * sqrt(normR)
        guard denominator > 0 else { return 0 }
        return Double(dot / denominator)
    }

    private func referenceBest(candidate: [Float], average: [Float], exemplars: [[Float]]) -> Double {
        var best = candidate.count == average.count ? referenceCosine(candidate, average) : -1
        for exemplar in exemplars where exemplar.count == candidate.count {
            best = max(best, referenceCosine(candidate, exemplar))
        }
        return best
    }

    private func vector(_ generator: inout ParityRandom, count: Int) -> [Float] {
        (0..<count).map { _ in Float(Int64(generator.next() % 2_000_001) - 1_000_000) / 1_000_000 }
    }

    func testCachedNormCosineIsBitIdentical() {
        var generator = ParityRandom(seed: 0xC05)
        for dimension in [1, 3, 16, 192, 256, 257] {
            for _ in 0..<200 {
                let lhs = vector(&generator, count: dimension)
                let rhs = vector(&generator, count: dimension)
                let expected = referenceCosine(lhs, rhs)
                XCTAssertEqual(SpeakerVectorMath.cosineSimilarity(lhs, rhs).bitPattern, expected.bitPattern)
                let operands = (SpeakerVectorMath.CosineOperand(lhs), SpeakerVectorMath.CosineOperand(rhs))
                XCTAssertEqual(SpeakerVectorMath.cosineSimilarity(operands.0, operands.1).bitPattern, expected.bitPattern)
            }
        }
    }

    func testEdgeVectorsMatchTheOldFormula() {
        let cases: [([Float], [Float])] = [
            ([], []), ([0, 0, 0], [1, 2, 3]), ([0, 0], [0, 0]), ([1, 2], [1, 2, 3]),
            ([1e-30, 0], [1e-30, 0]), ([1e30, 1e30], [1e30, -1e30]), ([.nan, 1], [1, 1]),
            ([.infinity, 0], [1, 0]),
        ]
        for (lhs, rhs) in cases {
            let expected = referenceCosine(lhs, rhs)
            let actual = SpeakerVectorMath.cosineSimilarity(lhs, rhs)
            XCTAssertTrue(
                actual.bitPattern == expected.bitPattern || (actual.isNaN && expected.isNaN),
                "\(lhs) vs \(rhs): \(actual) != \(expected)")
        }
    }

    func testBestAndAverageScoresMatchTheirSeparateComputations() {
        var generator = ParityRandom(seed: 0xBE57)
        for _ in 0..<300 {
            let candidate = vector(&generator, count: 192)
            let average = generator.next() % 5 == 0 ? vector(&generator, count: 128) : vector(&generator, count: 192)
            let exemplars = (0..<Int(generator.next() % 6)).map { _ in
                generator.next() % 4 == 0 ? vector(&generator, count: 64) : vector(&generator, count: 192)
            }
            let scores = SpeakerVectorMath.bestAndAverageSimilarity(
                candidate: SpeakerVectorMath.CosineOperand(candidate), average: average, exemplars: exemplars)
            let expectedAverage = candidate.count == average.count ? referenceCosine(candidate, average) : -1
            XCTAssertEqual(scores.average.bitPattern, expectedAverage.bitPattern)
            let expectedBest = referenceBest(candidate: candidate, average: average, exemplars: exemplars)
            XCTAssertEqual(scores.best.bitPattern, expectedBest.bitPattern)
            XCTAssertEqual(
                SpeakerVectorMath.bestSimilarity(candidate: candidate, average: average, exemplars: exemplars).bitPattern,
                expectedBest.bitPattern)
        }
    }
}
