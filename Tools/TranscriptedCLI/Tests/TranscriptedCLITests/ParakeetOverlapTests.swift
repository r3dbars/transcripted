#if canImport(FluidAudio)
import FluidAudio
import XCTest
@testable import transcripted_cli

final class ParakeetOverlapTests: XCTestCase {
    private func tokens(_ pieces: [String], start: Double = 36, step: Double = 0.1, confidence: Float = 0.8) -> [TokenTiming] {
        pieces.enumerated().map { i, piece in
            TokenTiming(token: piece, tokenId: i, startTime: start + Double(i) * step,
                        endTime: start + Double(i + 1) * step, confidence: confidence)
        }
    }

    func testInteriorOverlapNeedsSingleWindowConfirmation() throws {
        var input = tokens([" considering", " the", " qu", "ant", "ity", ",",
                            " The", " quantity", ",", " the", " velocity"])
        let matches = ParakeetOverlap.find(in: input, primary: input.indices)
        XCTAssertEqual(matches.count, 1)
        let match = try XCTUnwrap(matches.first)
        let single = "attentively considering the quantity, the velocity and color"
        XCTAssertFalse(match.confirmed(by: [(single, 1), ("measuring the quantity, the velocity", 1)]))
        XCTAssertTrue(match.confirmed(by: [(single, 1), ("considering the quantity, the velocity", 1)]))
        input.removeSubrange(match.drop)
        XCTAssertEqual(input.map(\.token).joined(), " considering the quantity, the velocity")
        XCTAssertEqual(input.map(\.tokenId), [0, 1, 2, 3, 4, 5, 9, 10])
    }

    func testLibriSpeech1320TokenTrace() throws {
        // Rounded times and probabilities from the stock v3 long decode.
        let pieces: [(String, Double, Float)] = [
            (" at", 35.28, 0.999), ("ten", 35.44, 1), ("tiv", 35.60, 1), ("ely", 35.76, 1),
            (" consider", 35.84, 1), ("ing", 36.16, 0.999),
            (" the", 36.24, 0.995), (" qu", 36.40, 0.995), ("ant", 36.48, 1),
            ("ity", 36.64, 0.998), (",", 36.80, 0.779),
            (" the", 36.88, 0.805), (" qu", 36.96, 0.691), ("ant", 37.12, 0.922),
            ("ity", 37.20, 0.993), (",", 37.36, 0.972),
            (" the", 37.44, 0.999), (" vel", 37.60, 0.996), ("oc", 37.84, 1), ("ity", 38, 1),
        ]
        let input = pieces.map { piece, time, confidence in
            TokenTiming(token: piece, tokenId: 0, startTime: time, endTime: time + 0.08, confidence: confidence)
        }
        let match = try XCTUnwrap(ParakeetOverlap.find(in: input, primary: input.indices).first)
        XCTAssertEqual(match.drop, 11..<16)
        // Actual 6, 10 and 14 second probes. The 10 second decode
        // skipped straight to the next sentence at 0.967 confidence.
        let short = "without attentively considering the quantity, the velocity, and the color"
        let skipped = "Distrusting his own judgment"
        let long = "a rivulet " + short + " of its waters. " + skipped
        XCTAssertFalse(match.confirmed(by: [(short, 0.97), (skipped, 0.967)]))
        XCTAssertFalse(match.confirmed(by: [(short, 0.97), (long, 0.5)]))
        XCTAssertTrue(match.confirmed(by: [(short, 0.97), (skipped, 0.967), (long, 0.98)]))
    }

    func testSpokenRepetitionsSurviveConfirmation() throws {
        for phrase in [[" I", " think"], [" no", " way"], [" yes", " sir"]] {
            let input = tokens([" before"] + phrase + phrase + [" after"])
            let match = try XCTUnwrap(ParakeetOverlap.find(in: input, primary: input.indices).first)
            let single = ([" before"] + phrase + [" after"]).joined()
            let repeated = input.map(\.token).joined()
            XCTAssertFalse(match.confirmed(by: [(single, 1), (repeated, 0.69), (single, 1)]))
        }
    }

    func testEdgeJoinsRetainPrimaryTokens() throws {
        let input = tokens([" before", " we", " start", " we", " start", " to", " read", " read", " aloud"])
        let matches = ParakeetOverlap.find(in: input, primary: 3..<7)
        XCTAssertEqual(matches.map(\.drop), [1..<3, 7..<8])
    }

    func testPreservesRepetitionsBeforeFirstJoinAndHighConfidenceSpeech() {
        let pieces = [" I", " think", " I", " think", " we", " should"]
        for input in [tokens(pieces, start: 2), tokens(pieces, confidence: 0.99)] {
            XCTAssertTrue(ParakeetOverlap.find(in: input, primary: input.indices).isEmpty)
        }
    }

    func testRepetitionsWithinARecoveredWindowAreNotJoins() {
        let input = tokens([" yes", " sir", " yes", " sir", " we", " heard", " no", " more", " no", " more"])
        XCTAssertTrue(ParakeetOverlap.find(in: input, primary: 4..<6).isEmpty)
    }

    func testLeaveSeparatedPhrasesAndSingleWordHesitationsAlone() {
        let input = tokens([" wait", " wait", " we", " could", " we", " could"], step: 1.5)
        XCTAssertTrue(ParakeetOverlap.find(in: input, primary: input.indices).isEmpty)
    }
}
#endif
