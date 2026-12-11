import XCTest
@testable import TranscriptedCore

/// Promise: gap-aware mic segment merge planning converts valid recovery gaps
/// into exact silence sample counts and fails closed to zero for negative,
/// non-finite, overflowing, or out-of-range (outside 8–384 kHz) inputs.
final class MicRecordingMergePlanTests: XCTestCase {

    func testSilenceSampleCountConvertsGapDurationToSamples() {
        let segment = MicRecordingSegment(
            url: URL(fileURLWithPath: "/tmp/recovery.wav"),
            gapBeforeDuration: 0.25
        )

        XCTAssertEqual(
            MicRecordingMergePlan.silenceSampleCount(before: segment, sampleRate: 16_000),
            4_000,
            "250ms gap should become 4,000 silence samples at 16kHz"
        )
        XCTAssertEqual(
            MicRecordingMergePlan.silenceSampleCount(before: segment, sampleRate: 8_000),
            2_000,
            "8 kHz lower boundary sample rate should be accepted"
        )
        XCTAssertEqual(
            MicRecordingMergePlan.silenceSampleCount(before: segment, sampleRate: 384_000),
            96_000,
            "384 kHz upper boundary sample rate should be accepted"
        )
    }

    func testMicRecordingSegmentClampsNegativeGapDurations() {
        let segment = MicRecordingSegment(
            url: URL(fileURLWithPath: "/tmp/recovery.wav"),
            gapBeforeDuration: -1
        )

        XCTAssertEqual(segment.gapBeforeDuration, 0, "negative recovery gaps should clamp to zero")
        XCTAssertEqual(
            MicRecordingMergePlan.silenceSampleCount(before: segment, sampleRate: 16_000),
            0,
            "clamped gaps should not insert silence"
        )
    }

    func testSilenceSampleCountGuardsInvalidSampleRates() {
        let segment = MicRecordingSegment(
            url: URL(fileURLWithPath: "/tmp/recovery.wav"),
            gapBeforeDuration: 0.5
        )

        for sampleRate in [0.0, -1.0, Double.nan, Double.infinity, -Double.infinity, 7_999.0, 384_001.0] {
            XCTAssertEqual(
                MicRecordingMergePlan.silenceSampleCount(before: segment, sampleRate: sampleRate),
                0,
                "invalid sample rate \(sampleRate) should not request silence samples"
            )
        }
    }

    func testMicRecordingSegmentClampsNonFiniteGapDurations() {
        for gap in [Double.nan, Double.infinity, -Double.infinity] {
            let segment = MicRecordingSegment(
                url: URL(fileURLWithPath: "/tmp/recovery.wav"),
                gapBeforeDuration: gap
            )

            XCTAssertEqual(segment.gapBeforeDuration, 0, "non-finite recovery gaps should clamp to zero")
            XCTAssertEqual(
                MicRecordingMergePlan.silenceSampleCount(before: segment, sampleRate: 16_000),
                0,
                "non-finite gaps should not insert silence"
            )
        }
    }

    func testSilenceSampleCountRejectsUnsafeGapMath() {
        let segment = MicRecordingSegment(
            url: URL(fileURLWithPath: "/tmp/recovery.wav"),
            gapBeforeDuration: Double.greatestFiniteMagnitude
        )

        XCTAssertEqual(
            MicRecordingMergePlan.silenceSampleCount(before: segment, sampleRate: 16_000),
            0,
            "overflowing silence math should fail closed"
        )
    }
}
