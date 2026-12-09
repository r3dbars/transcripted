import Foundation

/// Branch-free scans over Float32 PCM, 16 samples per step, with an early
/// exit per step. They compare IEEE-754 bit patterns with the sign bit
/// cleared, which orders exactly like `abs(x)` for every finite value and
/// puts infinity and NaN above all finite values, so each scan answers the
/// same question its scalar form did, sample for sample (pinned by
/// `PCMSignalScanTests`).
enum PCMSignalScan {
    private static let magnitudeMask: UInt32 = 0x7FFF_FFFF
    /// Bits of the largest finite Float magnitude.
    private static let largestFiniteBits: UInt32 = 0x7F7F_FFFF

    /// True when some sample is NaN or `abs(sample) >= floor`: the scalar
    /// `!(abs(sample) < floor)` for a positive, finite `floor`.
    static func containsSample(atOrAbove floor: Float, in samples: UnsafePointer<Float>, count: Int) -> Bool {
        let threshold = floor.bitPattern & magnitudeMask
        let raw = UnsafeRawPointer(samples)
        let mask = SIMD16<UInt32>(repeating: magnitudeMask)
        let limit = SIMD16<UInt32>(repeating: threshold)
        var index = 0
        while index + 16 <= count {
            let bits = raw.loadUnaligned(fromByteOffset: index * 4, as: SIMD16<UInt32>.self) & mask
            if any(bits .>= limit) { return true }
            index += 16
        }
        while index < count {
            if samples[index].bitPattern & magnitudeMask >= threshold { return true }
            index += 1
        }
        return false
    }

    /// True when some sample is finite and not zero (negative zero is zero).
    static func containsFiniteNonzero(_ samples: UnsafePointer<Float>, count: Int) -> Bool {
        let raw = UnsafeRawPointer(samples)
        let mask = SIMD16<UInt32>(repeating: magnitudeMask)
        let one = SIMD16<UInt32>(repeating: 1)
        // `bits - 1 < largestFiniteBits` holds exactly for 1...largestFiniteBits:
        // zero wraps to UInt32.max, infinity and NaN sit above the bound.
        let bound = SIMD16<UInt32>(repeating: largestFiniteBits)
        var index = 0
        while index + 16 <= count {
            let bits = raw.loadUnaligned(fromByteOffset: index * 4, as: SIMD16<UInt32>.self) & mask
            if any((bits &- one) .< bound) { return true }
            index += 16
        }
        while index < count {
            let bits = samples[index].bitPattern & magnitudeMask
            if bits &- 1 < largestFiniteBits { return true }
            index += 1
        }
        return false
    }

    /// True when every sample is exactly zero (negative zero included).
    static func isAllZero(_ samples: UnsafePointer<Float>, count: Int) -> Bool {
        let raw = UnsafeRawPointer(samples)
        let mask = SIMD16<UInt32>(repeating: magnitudeMask)
        let zero = SIMD16<UInt32>(repeating: 0)
        var index = 0
        while index + 16 <= count {
            let bits = raw.loadUnaligned(fromByteOffset: index * 4, as: SIMD16<UInt32>.self) & mask
            if any(bits .!= zero) { return false }
            index += 16
        }
        while index < count {
            if samples[index].bitPattern & magnitudeMask != 0 { return false }
            index += 1
        }
        return true
    }
}
