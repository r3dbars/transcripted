import XCTest
@testable import TranscriptedCore

/// Promise: the vector signal scans answer exactly what the per-sample loops
/// they replaced answered, for every Float including -0, denormals, the
/// floor itself, infinity and NaN, at every length and position.
final class PCMSignalScanTests: XCTestCase {
    private let floor: Float = 1e-6

    private let specials: [Float] = [
        0, -0.0, .leastNonzeroMagnitude, -.leastNonzeroMagnitude, .leastNormalMagnitude,
        9e-7, -9e-7, 1e-6, -1e-6, 1.0000001e-6, 0.5, -1, .greatestFiniteMagnitude,
        -.greatestFiniteMagnitude, .infinity, -.infinity, .nan, -.nan, .signalingNaN,
    ]

    // The loops the scans replaced, kept verbatim as the reference.
    private func referenceContainsSample(_ samples: [Float]) -> Bool {
        samples.contains { !(abs($0) < floor) }
    }
    private func referenceFiniteNonzero(_ samples: [Float]) -> Bool {
        samples.contains { $0.isFinite && $0 != 0 }
    }
    private func referenceAllZero(_ samples: [Float]) -> Bool {
        !samples.contains { $0 != 0 }
    }

    private func assertParity(_ samples: [Float], file: StaticString = #filePath, line: UInt = #line) {
        samples.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress ?? UnsafePointer(bitPattern: 16)!
            XCTAssertEqual(
                PCMSignalScan.containsSample(atOrAbove: floor, in: base, count: buffer.count),
                referenceContainsSample(samples), "containsSample \(samples.map(\.bitPattern))", file: file, line: line)
            XCTAssertEqual(
                PCMSignalScan.containsFiniteNonzero(base, count: buffer.count),
                referenceFiniteNonzero(samples), "finiteNonzero \(samples.map(\.bitPattern))", file: file, line: line)
            XCTAssertEqual(
                PCMSignalScan.isAllZero(base, count: buffer.count),
                referenceAllZero(samples), "allZero \(samples.map(\.bitPattern))", file: file, line: line)
        }
    }

    func testEverySpecialValueAloneMatchesTheScalarLoop() {
        for value in specials { assertParity([value]) }
        assertParity([])
    }

    func testOneSpecialValueAtEveryPositionInAQuietBufferMatches() {
        // Lengths straddle the 16-lane step so both the vector body and the
        // scalar tail see every value at every lane.
        for length in [1, 15, 16, 17, 31, 32, 33, 47, 512] {
            for value in specials {
                for position in Set([0, length / 2, length - 1, min(length - 1, 15), min(length - 1, 16)]) {
                    var samples = [Float](repeating: 1e-9, count: length)
                    samples[position] = value
                    assertParity(samples)
                    var zeros = [Float](repeating: -0.0, count: length)
                    zeros[position] = value
                    assertParity(zeros)
                }
            }
        }
    }

    func testRandomBuffersMatchTheScalarLoop() {
        var generator = ParityRandom(seed: 0x5CA_17)
        for _ in 0..<2_000 {
            let length = Int(generator.next() % 70)
            let samples = (0..<length).map { _ -> Float in
                switch generator.next() % 6 {
                case 0: return specials[Int(generator.next() % UInt64(specials.count))]
                case 1: return Float(bitPattern: UInt32(truncatingIfNeeded: generator.next()))
                case 2: return 0
                default: return Float(Double(generator.next() % 2_000_000) * 1e-12)
                }
            }
            assertParity(samples)
        }
    }

    func testUnalignedStartMatches() {
        let samples: [Float] = (0..<40).map { $0 == 37 ? 2e-6 : 0 }
        samples.withUnsafeBufferPointer { buffer in
            for offset in 0..<4 {
                let slice = Array(samples[offset...])
                XCTAssertEqual(
                    PCMSignalScan.containsSample(atOrAbove: floor, in: buffer.baseAddress! + offset, count: 40 - offset),
                    referenceContainsSample(slice))
                XCTAssertFalse(PCMSignalScan.isAllZero(buffer.baseAddress! + offset, count: 40 - offset))
            }
        }
    }
}

/// Deterministic generator so failures reproduce.
struct ParityRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
