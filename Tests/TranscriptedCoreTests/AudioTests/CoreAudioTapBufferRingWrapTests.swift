import XCTest
import AVFoundation
@testable import TranscriptedCore

/// Promise: the tap ring hands back every callback's samples bit for bit and
/// in order, including callbacks that wrap around the end of its frame
/// storage, and a full frame ring latches overflow exactly like a full slot
/// queue: newest dropped, unread audio kept, nothing appended after the hole.
final class CoreAudioTapBufferRingWrapTests: XCTestCase {
    private func format(interleaved: Bool) -> AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: interleaved)!
    }

    /// Every sample is distinct across callbacks, channels and frames.
    private func sample(callback: Int, buffer: Int, index: Int) -> Float {
        Float(bitPattern: 0x3F00_0000 | UInt32(callback << 14 | buffer << 12 | index))
    }

    private func makeInput(_ format: AVAudioFormat, frames: Int, callback: Int) -> AVAudioPCMBuffer {
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        input.frameLength = AVAudioFrameCount(frames)
        for (bufferIndex, item) in UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList).enumerated() {
            let samples = item.mData!.assumingMemoryBound(to: Float.self)
            for index in 0..<(Int(item.mDataByteSize) / 4) {
                samples[index] = sample(callback: callback, buffer: bufferIndex, index: index)
            }
        }
        return input
    }

    private func samples(of buffer: AVAudioPCMBuffer) -> [[UInt32]] {
        UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList).map { item in
            let pointer = item.mData!.assumingMemoryBound(to: Float.self)
            return (0..<(Int(item.mDataByteSize) / 4)).map { pointer[$0].bitPattern }
        }
    }

    func testWrappingCallbacksComeBackBitIdenticalForPlanarAndInterleaved() {
        for interleaved in [false, true] {
            let format = format(interleaved: interleaved)
            // 37 frames of storage with 1...16-frame callbacks wraps the ring
            // at a different offset almost every lap.
            let ring = CoreAudioTapBufferRing(format: format, capacity: 4, maximumFrames: 16, frameCapacity: 37)
            var expected: [(frames: Int, data: [[UInt32]])] = []
            var popped = 0
            var generator = ParityRandom(seed: interleaved ? 7 : 3)
            for callback in 0..<400 {
                let frames = Int(generator.next() % 16) + 1
                let input = makeInput(format, frames: frames, callback: callback)
                // Drain until this callback is sure to fit in slots and frames.
                while expected.count - popped >= 2 {
                    let output = ring.pop(format: format)!
                    XCTAssertEqual(Int(output.frameLength), expected[popped].frames)
                    XCTAssertEqual(samples(of: output), expected[popped].data, "callback \(popped)")
                    popped += 1
                }
                expected.append((frames, samples(of: input)))
                withExtendedLifetime(input) { ring.push(input.audioBufferList) }
            }
            while let output = ring.pop(format: format) {
                XCTAssertEqual(samples(of: output), expected[popped].data, "callback \(popped)")
                popped += 1
            }
            XCTAssertEqual(popped, expected.count)
            XCTAssertFalse(ring.overflowed.load(ordering: .acquiring))
            XCTAssertEqual(ring.dropped.load(ordering: .relaxed), 0)
        }
    }

    func testAFullFrameRingDropsTheNewestAndLatchesOverflow() {
        let format = format(interleaved: false)
        // Plenty of slots, 24 frames of storage: the third 10-frame callback
        // does not fit.
        let ring = CoreAudioTapBufferRing(format: format, capacity: 16, maximumFrames: 10, frameCapacity: 24)
        let inputs = (0..<3).map { makeInput(format, frames: 10, callback: $0) }
        for input in inputs { withExtendedLifetime(input) { ring.push(input.audioBufferList) } }

        XCTAssertTrue(ring.overflowed.load(ordering: .acquiring))
        XCTAssertEqual(ring.dropped.load(ordering: .relaxed), 1)
        XCTAssertEqual(ring.lostFrames.load(ordering: .relaxed), 10)
        XCTAssertEqual(samples(of: ring.pop(format: format)!), samples(of: inputs[0]))
        XCTAssertEqual(samples(of: ring.pop(format: format)!), samples(of: inputs[1]))
        XCTAssertNil(ring.pop(format: format))

        // Room again, but the hole stays: nothing is appended after it.
        let later = makeInput(format, frames: 4, callback: 9)
        withExtendedLifetime(later) { ring.push(later.audioBufferList) }
        XCTAssertNil(ring.pop(format: format))
        XCTAssertEqual(ring.lostFrames.load(ordering: .relaxed), 14)
    }

    func testFramesFreedByAPopAreReusable() {
        let format = format(interleaved: false)
        let ring = CoreAudioTapBufferRing(format: format, capacity: 16, maximumFrames: 10, frameCapacity: 20)
        for callback in 0..<50 {
            let input = makeInput(format, frames: 10, callback: callback)
            withExtendedLifetime(input) { ring.push(input.audioBufferList) }
            XCTAssertEqual(samples(of: ring.pop(format: format)!), samples(of: input))
        }
        XCTAssertFalse(ring.overflowed.load(ordering: .acquiring))
    }

    func testProductionSizingHoldsEveryCallbackShapeItHeldBefore() {
        // 48 kHz, 128 slots, 8192-frame callbacks allowed: 128 typical
        // 1024-frame callbacks, which is more than 2.5 s.
        let frames = CoreAudioTapBufferRing.frameCapacity(sampleRate: 48_000, capacity: 128, maximumFrames: 8192)
        XCTAssertEqual(frames, 131_072)
        XCTAssertGreaterThanOrEqual(Double(frames) / 48_000, CoreAudioTapBufferRing.minimumBufferedSeconds)
        // 128 of today's 512-frame callbacks always fit, as with fixed slots.
        XCTAssertGreaterThanOrEqual(frames, 128 * 512)
        // High sample rates keep at least 2.5 s; one maximum callback always fits.
        XCTAssertEqual(CoreAudioTapBufferRing.frameCapacity(sampleRate: 96_000, capacity: 128, maximumFrames: 8192), 240_000)
        XCTAssertEqual(CoreAudioTapBufferRing.frameCapacity(sampleRate: 0, capacity: 1, maximumFrames: 8192), 8192)
        XCTAssertEqual(CoreAudioTapBufferRing.frameCapacity(sampleRate: .nan, capacity: 2, maximumFrames: 512), 1024)

        let ring = CoreAudioTapBufferRing(format: format(interleaved: false))
        XCTAssertEqual(ring.frameCapacity, 131_072)
        // Resident sample storage: 2 channels x 131,072 frames x 4 bytes = 1 MiB
        // (fixed 8192-frame slots took 8 MiB).
        XCTAssertEqual(ring.bufferCount * ring.frameCapacity * ring.bytesPerFrame, 1 << 20)
    }
}
