import XCTest
@testable import TranscriptedCore

final class QuietMicSpeechTests: XCTestCase {
    private let rate = 16_000
    private func tone(_ count: Int, amplitude: Float) -> [Float] {
        (0..<count).map { amplitude * sin(Float($0) * 2 * .pi / 100) }
    }

    private func segments(_ tail: [Float], recover: Bool = true) -> [Transcription.SpeechSegment] {
        let loud = tone(rate * 2, amplitude: 0.08)
        let gap = [Float](repeating: 0, count: rate)
        return Transcription.detectSpeechSegments(
            samples: loud + gap + tail + gap, sampleRate: Double(rate), recoverQuietMicSpeech: recover
        )
    }

    // Six voiced syllables with gaps shorter than the 400 ms split.
    private var syllables: [Float] {
        var samples = [Float]()
        for period: Float in [100, 90, 84, 94, 110, 104] {
            for i in 0..<2_400 { samples.append(0.006 * sin(Float(i) * 2 * .pi / period)) }
            samples += [Float](repeating: 0, count: 1_600)
        }
        return samples
    }

    func testQuietPhraseAfterLoudTurnIsRecoveredOnlyForMic() throws {
        let normal = segments(syllables, recover: false)
        XCTAssertEqual(normal.count, 1)
        let recovered = segments(syllables)
        XCTAssertEqual(recovered.count, 2)
        XCTAssertEqual(recovered.first?.end, normal.first?.end)
        let tail = try XCTUnwrap(recovered.last)
        XCTAssertTrue(tail.recoveredQuietSpeech)
        XCTAssertLessThan(tail.start, 3)
        XCTAssertGreaterThan(tail.end, 4.4)
    }

    func testSilenceSteadyHumAndShortSoundDoNotAddTurns() {
        XCTAssertEqual(segments([Float](repeating: 0, count: rate)).count, 1)
        XCTAssertEqual(segments(tone(rate, amplitude: 0.006)).count, 1)
        let beep = tone(2_400, amplitude: 0.006) + [Float](repeating: 0, count: 1_600)
        XCTAssertEqual(segments(Array(repeating: beep, count: 6).flatMap { $0 }).count, 1)
        XCTAssertEqual(segments(tone(3_200, amplitude: 0.006)).count, 1)
    }

    func testIntermittentNoiseWithSyllableTimingDoesNotAddTurns() {
        var seed: UInt32 = 42
        let noise = syllables.map { sample -> Float in
            seed = seed &* 1664525 &+ 1013904223
            return sample == 0 ? 0 : (Float(seed) / Float(UInt32.max) - 0.5) * 0.012
        }
        XCTAssertEqual(segments(noise).count, 1)
    }

    func testQuietRecoverySurvivesCallTurnCuts() {
        let pieces = MicCallTurnSplitter.split(
            [.init(start: 0, end: 8, recoveredQuietSpeech: true)],
            callTurns: [.init(start: 2, end: 6)],
            micHeardCall: { _ in true },
            quietestTime: { edge, _ in edge }
        )
        XCTAssertEqual(pieces.map(\.start), [0, 2, 6])
        XCTAssertTrue(pieces.allSatisfy(\.recoveredQuietSpeech))
    }

    func testRecoveredSpeechIsDecodedSeparatelyInOrder() {
        var batcher = SpeechSegmentBatcher<Int>(windowSamples: 100, gapSamples: 1)
        XCTAssertTrue(batcher.add(1, samples: [1]).isEmpty)
        XCTAssertTrue(batcher.add(2, samples: [2]).isEmpty)
        let batches = batcher.add(3, samples: [0.001], standalone: true)
        XCTAssertEqual(batches.map { $0.map(\.item) }, [[1, 2], [3]])
        XCTAssertTrue(batcher.add(4, samples: [4]).isEmpty)
        XCTAssertEqual(batcher.finish().map { $0.map(\.item) }, [[4]])
    }

    func testNormalSpeechIsNotDuplicated() {
        XCTAssertEqual(segments(syllables.map { $0 * 10 }).count, 2)
    }
}
