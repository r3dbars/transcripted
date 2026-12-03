import Foundation

struct RecordedAudioSegment: Equatable {
    let sampleRate: Double
    var samples: [Float]

    var durationSeconds: Double {
        guard ParakeetAudioFormatReadinessPolicy.isUsableCaptureSampleRate(sampleRate) else { return 0 }
        return Double(samples.count) / sampleRate
    }
}

struct RecordedAudioTimeline {
    private struct BufferedSegment {
        let sampleRate: Double
        var samples: [Float]
        var headIndex: Int = 0

        var count: Int { samples.count - headIndex }

        var durationSeconds: Double {
            guard ParakeetAudioFormatReadinessPolicy.isUsableCaptureSampleRate(sampleRate) else { return 0 }
            return Double(count) / sampleRate
        }

        mutating func dropFirst(_ n: Int) {
            guard n > 0 else { return }
            let drop = min(count, n)
            headIndex += drop
            if headIndex >= samples.count {
                samples.removeAll(keepingCapacity: true)
                headIndex = 0
            } else if headIndex >= 65_536 && headIndex * 4 >= samples.count {
                // Amortized O(1) compaction: bounds dead prefix to <=25% of storage.
                samples.removeFirst(headIndex)
                headIndex = 0
            }
        }

        func materialize() -> RecordedAudioSegment {
            if headIndex == 0 {
                return RecordedAudioSegment(sampleRate: sampleRate, samples: samples)
            }
            return RecordedAudioSegment(sampleRate: sampleRate, samples: Array(samples[headIndex...]))
        }

        mutating func take() -> RecordedAudioSegment {
            if headIndex == 0 {
                let moved = samples
                samples = []
                return RecordedAudioSegment(sampleRate: sampleRate, samples: moved)
            }
            let sliced = Array(samples[headIndex...])
            samples = []
            headIndex = 0
            return RecordedAudioSegment(sampleRate: sampleRate, samples: sliced)
        }
    }

    private var storage: [BufferedSegment] = []

    var segments: [RecordedAudioSegment] {
        storage.map { $0.materialize() }
    }

    var isEmpty: Bool { totalSourceSampleCount == 0 }

    var totalSourceSampleCount: Int {
        storage.reduce(0) { $0 + $1.count }
    }

    var totalDurationSeconds: Double {
        storage.reduce(0) { $0 + $1.durationSeconds }
    }

    mutating func append(_ samples: [Float], sampleRate: Double) {
        guard !samples.isEmpty,
              ParakeetAudioFormatReadinessPolicy.isUsableCaptureSampleRate(sampleRate) else { return }

        if let lastIndex = storage.indices.last, storage[lastIndex].sampleRate == sampleRate {
            storage[lastIndex].samples.append(contentsOf: samples)
        } else {
            storage.append(BufferedSegment(sampleRate: sampleRate, samples: samples))
        }
    }

    /// Appends a drained segment at its own captured rate. Pending tap audio
    /// joins the take this way, so a route change mid-take keeps both rates.
    mutating func append(_ segment: RecordedAudioSegment) {
        append(segment.samples, sampleRate: segment.sampleRate)
    }

    /// Retain the newest audio by duration, even when Bluetooth changes rates.
    /// A sample-count limit based on the latest rate would trim the wrong amount.
    @discardableResult
    mutating func trimToLatest(durationSeconds limit: Double) -> Double {
        guard limit.isFinite, limit >= 0 else { return 0 }
        let originalDuration = totalDurationSeconds
        var excess = originalDuration - limit
        while excess > 0, let first = storage.first {
            if first.durationSeconds <= excess {
                excess -= first.durationSeconds
                storage.removeFirst()
            } else {
                let samplesToRemove = min(first.count, Int(ceil(excess * first.sampleRate)))
                storage[0].dropFirst(samplesToRemove)
                break
            }
        }
        return max(0, originalDuration - totalDurationSeconds)
    }

    mutating func drain() -> [RecordedAudioSegment] {
        var drained: [RecordedAudioSegment] = []
        drained.reserveCapacity(storage.count)
        for index in storage.indices {
            drained.append(storage[index].take())
        }
        storage.removeAll(keepingCapacity: true)
        return drained
    }

    mutating func removeAll(keepingCapacity: Bool = true) {
        if keepingCapacity {
            storage.removeAll(keepingCapacity: true)
        } else {
            storage.removeAll()
        }
    }
}

extension RecordedAudioTimeline {
    /// Converts each segment from its own captured rate and joins them in
    /// order. A route change mid-take (AirPods dropping to 24 kHz, say) leaves
    /// segments at different rates; treating them as one rate would warp the audio.
    static func speechSamples(
        from segments: [RecordedAudioSegment],
        resample: (_ samples: [Float], _ sampleRate: Double) throws -> [Float]
    ) rethrows -> [Float] {
        guard let first = segments.first else { return [] }
        if segments.count == 1 {
            return try resample(first.samples, first.sampleRate)
        }
        var combined = try resample(first.samples, first.sampleRate)
        if first.sampleRate.isFinite, first.sampleRate > 0, !first.samples.isEmpty, !combined.isEmpty {
            let ratio = Double(combined.count) / Double(first.samples.count)
            var estimatedTotal = Double(combined.count)
            for segment in segments.dropFirst() {
                guard segment.sampleRate.isFinite, segment.sampleRate > 0, !segment.samples.isEmpty else { continue }
                let segmentEstimate = (Double(segment.samples.count) * (first.sampleRate / segment.sampleRate) * ratio).rounded(.up)
                guard segmentEstimate.isFinite, segmentEstimate > 0 else { continue }
                estimatedTotal += segmentEstimate
            }
            // Cap speculative reservation to a safe ceiling so malformed rates cannot trap or OOM.
            let maxReserve = 32_000_000
            if estimatedTotal.isFinite, estimatedTotal > Double(combined.count) {
                combined.reserveCapacity(min(maxReserve, Int(min(estimatedTotal, Double(maxReserve)))))
            }
        }
        for segment in segments.dropFirst() {
            combined.append(contentsOf: try resample(segment.samples, segment.sampleRate))
        }
        return combined
    }
}
