import AVFoundation
import CoreAudio
import Synchronization

/// Single Core Audio producer / single serial-queue consumer. All storage is
/// allocated before installing the IOProc. The producer only validates, copies,
/// and publishes atomically; it never constructs an AVAudio object or dispatches.
///
/// Samples live in one contiguous frame ring per buffer, so a slot holds only
/// the frames its callback carried instead of a fixed `maximumFrames` stride
/// (8 MiB resident for 512-frame callbacks before). Overflow is either 128
/// queued callbacks, as before, or a full frame ring; both latch the same way.
final class CoreAudioTapBufferRing: @unchecked Sendable {
    let continuityID: UInt64
    /// About 1.4 s of 512-frame callbacks, so a consumer hiccup of a few
    /// hundred milliseconds no longer overflows (deep review M5).
    static let defaultCapacity = 128
    /// Frames each slot may use on average before the frame ring, rather
    /// than the slot count, is the limit (callbacks are 512 frames today).
    static let typicalSlotFrames = 1024
    /// The frame ring always holds at least this much audio, whatever the
    /// callback size: about 54 drain ticks at the 50 ms steady cadence.
    static let minimumBufferedSeconds: Double = 2.5
    let capacity: Int
    let maximumFrames: Int
    /// Frames each buffer's ring can hold at once.
    let frameCapacity: Int
    let bufferCount: Int
    let bytesPerFrame: Int
    let channelsPerBuffer: UInt32
    private let storage: UnsafeMutableRawPointer
    private let lengths: UnsafeMutablePointer<Int>
    private let offsets: UnsafeMutablePointer<Int>
    /// Producer-only: the frame index the next callback starts at.
    private let writeFrame: UnsafeMutablePointer<Int>
    private let timestamps: UnsafeMutablePointer<AudioTimeStamp>
    private let written = Atomic<Int>(0)
    private let read = Atomic<Int>(0)
    /// Frames pushed and not yet popped. The consumer releases a slot's
    /// frames only after copying them out, so the producer never writes
    /// over samples the consumer is still reading.
    private let pendingFrames = Atomic<Int>(0)
    let received = Atomic<Int>(0)
    let dropped = Atomic<Int>(0)
    let formatInvalidated = Atomic<Bool>(false)
    // Once a buffer is lost, never append subsequent samples across that hole.
    let overflowed = Atomic<Bool>(false)
    /// Frames the producer threw away from the overflow on, so the reconnect
    /// pad can cover the whole hole instead of just the rebuild.
    let lostFrames = Atomic<Int>(0)
    /// Host time of the first sample of the buffer `pop` last returned, or 0
    /// when the HAL gave none. Consumer-side only.
    var lastPoppedHostTime: UInt64 {
        lastPoppedTimestamp.mFlags.contains(.hostTimeValid) ? lastPoppedTimestamp.mHostTime : 0
    }
    /// Consumer-only scalar stamp copied with the exact PCM slot. Sample-time
    /// validity is needed to distinguish adjacent audio from a source gap.
    private(set) var lastPoppedTimestamp = AudioTimeStamp()

    /// `frameCapacity` is for tests; production sizes it from the format.
    init(
        format: AVAudioFormat,
        capacity: Int = CoreAudioTapBufferRing.defaultCapacity,
        maximumFrames: Int = 8192,
        frameCapacity: Int? = nil,
        continuityID: UInt64 = 0
    ) {
        self.continuityID = continuityID
        self.capacity = capacity
        self.maximumFrames = maximumFrames
        self.frameCapacity = frameCapacity.map { max($0, maximumFrames) }
            ?? Self.frameCapacity(sampleRate: format.sampleRate, capacity: capacity, maximumFrames: maximumFrames)
        bufferCount = format.isInterleaved ? 1 : Int(format.channelCount)
        bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        channelsPerBuffer = format.isInterleaved ? format.channelCount : 1
        let byteCount = bufferCount * self.frameCapacity * bytesPerFrame
        storage = .allocate(byteCount: byteCount, alignment: 16)
        // Touch every page now so the IOProc never takes a first-touch page
        // fault on the realtime thread.
        memset(storage, 0, byteCount)
        lengths = .allocate(capacity: capacity)
        lengths.initialize(repeating: 0, count: capacity)
        offsets = .allocate(capacity: capacity)
        offsets.initialize(repeating: 0, count: capacity)
        writeFrame = .allocate(capacity: 1)
        writeFrame.initialize(to: 0)
        timestamps = .allocate(capacity: capacity)
        timestamps.initialize(repeating: AudioTimeStamp(), count: capacity)
    }

    deinit {
        storage.deallocate()
        lengths.deinitialize(count: capacity); lengths.deallocate()
        offsets.deinitialize(count: capacity); offsets.deallocate()
        writeFrame.deinitialize(count: 1); writeFrame.deallocate()
        timestamps.deinitialize(count: capacity); timestamps.deallocate()
    }

    /// Never less than one maximum-size callback, `capacity` typical
    /// callbacks, or `minimumBufferedSeconds` of audio.
    static func frameCapacity(sampleRate: Double, capacity: Int, maximumFrames: Int) -> Int {
        let bySlots = capacity * min(maximumFrames, typicalSlotFrames)
        let bySeconds = sampleRate.isFinite && sampleRate > 0
            ? Int((sampleRate * minimumBufferedSeconds).rounded(.up)) : 0
        return max(maximumFrames, bySlots, bySeconds)
    }

    /// `hostTime` is the HAL's host time for the first input sample, or 0.
    func push(_ input: UnsafePointer<AudioBufferList>, hostTime: UInt64 = 0) {
        var timestamp = AudioTimeStamp()
        if hostTime > 0 {
            timestamp.mHostTime = hostTime
            timestamp.mFlags = .hostTimeValid
        }
        push(input, timestamp: timestamp)
    }

    /// Realtime-safe: the stamp is a C struct copied into preallocated storage.
    /// No allocation, I/O, locking, dispatch or Objective-C work is added.
    func push(_ input: UnsafePointer<AudioBufferList>, timestamp: AudioTimeStamp) {
        received.wrappingAdd(1, ordering: .relaxed)
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let position = written.load(ordering: .relaxed)
        guard !overflowed.load(ordering: .acquiring) else { noteLost(list); return }
        // A format change is not lost continuity: the consumer rebuilds the
        // tap and resamples. Marking it an overflow here would end system
        // audio whenever one callback lands before the next drain tick.
        guard !formatInvalidated.load(ordering: .acquiring) else {
            dropped.wrappingAdd(1, ordering: .relaxed); return
        }
        guard list.count == bufferCount,
              position - read.load(ordering: .acquiring) < capacity,
              bytesPerFrame > 0 else {
            noteLost(list)
            overflowed.store(true, ordering: .releasing)
            dropped.wrappingAdd(1, ordering: .relaxed); return
        }
        let bytes = Int(list[0].mDataByteSize)
        guard bytes > 0, bytes % bytesPerFrame == 0, bytes <= maximumFrames * bytesPerFrame else {
            noteLost(list)
            overflowed.store(true, ordering: .releasing)
            dropped.wrappingAdd(1, ordering: .relaxed); return
        }
        for index in 0..<bufferCount {
            guard list[index].mData != nil, Int(list[index].mDataByteSize) == bytes,
                  list[index].mNumberChannels == channelsPerBuffer else {
                noteLost(list)
                overflowed.store(true, ordering: .releasing)
                dropped.wrappingAdd(1, ordering: .relaxed); return
            }
        }
        let frames = bytes / bytesPerFrame
        guard pendingFrames.load(ordering: .acquiring) + frames <= frameCapacity else {
            noteLost(list)
            overflowed.store(true, ordering: .releasing)
            dropped.wrappingAdd(1, ordering: .relaxed); return
        }
        let start = writeFrame.pointee
        let head = min(frames, frameCapacity - start)
        for index in 0..<bufferCount {
            let ringBase = storage.advanced(by: index * frameCapacity * bytesPerFrame)
            let source = list[index].mData!
            memcpy(ringBase.advanced(by: start * bytesPerFrame), source, head * bytesPerFrame)
            if head < frames {
                memcpy(ringBase, source.advanced(by: head * bytesPerFrame), (frames - head) * bytesPerFrame)
            }
        }
        writeFrame.pointee = (start + frames) % frameCapacity
        let slot = position % capacity
        offsets[slot] = start
        lengths[slot] = frames
        timestamps[slot] = timestamp
        pendingFrames.wrappingAdd(frames, ordering: .releasing)
        written.store(position + 1, ordering: .releasing)
    }

    /// Realtime-safe: one relaxed atomic add.
    @inline(__always)
    private func noteLost(_ list: UnsafeMutableAudioBufferListPointer) {
        guard bytesPerFrame > 0, list.count > 0 else { return }
        lostFrames.wrappingAdd(Int(list[0].mDataByteSize) / bytesPerFrame, ordering: .relaxed)
    }

    /// Runs off the realtime thread and returns independently owned samples.
    func pop(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let position = read.load(ordering: .relaxed)
        guard position < written.load(ordering: .acquiring) else { return nil }
        let slot = position % capacity
        let frames = lengths[slot]
        let start = offsets[slot]
        lastPoppedTimestamp = timestamps[slot]
        guard let result = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            overflowed.store(true, ordering: .releasing)
            pendingFrames.wrappingSubtract(frames, ordering: .releasing)
            read.store(position + 1, ordering: .releasing)
            dropped.wrappingAdd(1, ordering: .relaxed)
            return nil
        }
        result.frameLength = AVAudioFrameCount(frames)
        let list = UnsafeMutableAudioBufferListPointer(result.mutableAudioBufferList)
        let head = min(frames, frameCapacity - start)
        for index in 0..<bufferCount {
            let ringBase = storage.advanced(by: index * frameCapacity * bytesPerFrame)
            let destination = list[index].mData!
            memcpy(destination, ringBase.advanced(by: start * bytesPerFrame), head * bytesPerFrame)
            if head < frames {
                memcpy(destination.advanced(by: head * bytesPerFrame), ringBase, (frames - head) * bytesPerFrame)
            }
        }
        pendingFrames.wrappingSubtract(frames, ordering: .releasing)
        read.store(position + 1, ordering: .releasing)
        return result
    }
}
