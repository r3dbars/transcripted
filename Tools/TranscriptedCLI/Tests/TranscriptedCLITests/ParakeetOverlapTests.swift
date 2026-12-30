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
        XCTAssertFalse(match.confirmed(by: "considering the quantity, the quantity, the velocity"))
        XCTAssertFalse(match.confirmed(by: "measuring the quantity, the velocity"))
        XCTAssertTrue(match.confirmed(by: "attentively considering the quantity, the velocity and color"))
        input.removeSubrange(match.drop)
        XCTAssertEqual(input.map(\.token).joined(), " considering the quantity, the velocity")
        XCTAssertEqual(input.map(\.tokenId), [0, 1, 2, 3, 4, 5, 9, 10])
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
