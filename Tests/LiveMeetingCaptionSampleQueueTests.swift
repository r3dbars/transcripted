import Foundation

func testLiveMeetingCaptionSampleQueue() {
    runSuite("LiveMeetingCaptionSampleQueue hands audio back in arrival order") {
        let queue = LiveMeetingCaptionSampleQueue(capacity: 8)
        queue.append([1, 2, 3])
        queue.append([4, 5])
        let first = queue.take(limit: 4)
        assertEqual(first.samples, [1, 2, 3, 4])
        assertFalse(first.overflowed)
        queue.append([6, 7, 8, 9, 10, 11])
        assertEqual(queue.take(limit: 100).samples, [5, 6, 7, 8, 9, 10, 11], "reads wrap around the ring in order")
        assertEqual(queue.count, 0)
    }

    runSuite("LiveMeetingCaptionSampleQueue keeps the newest audio when full and says so") {
        let queue = LiveMeetingCaptionSampleQueue(capacity: 4)
        queue.append([1, 2, 3])
        queue.append([4, 5, 6])
        let taken = queue.take(limit: 10)
        assertEqual(taken.samples, [3, 4, 5, 6], "the oldest audio goes first")
        assertTrue(taken.overflowed, "the track learns audio was lost")
        assertFalse(queue.take(limit: 10).overflowed, "the loss is reported once")

        queue.append([7, 8, 9, 10, 11, 12])
        assertEqual(queue.take(limit: 10).samples, [9, 10, 11, 12], "one oversized append keeps its newest samples")
    }

    runSuite("LiveMeetingCaptionSampleQueue empties on removeAll and allocates lazily") {
        let queue = LiveMeetingCaptionSampleQueue(capacity: 4)
        assertEqual(queue.allocatedCapacity, 0, "idle queue allocates no backing ring before first audio")
        assertEqual(queue.take(limit: 10).samples, [])
        assertEqual(queue.allocatedCapacity, 0, "taking from an empty queue does not allocate")

        queue.append([1, 2, 3, 4, 5])
        assertEqual(queue.allocatedCapacity, 4, "first append allocates the fixed ring")
        queue.removeAll()
        assertEqual(queue.allocatedCapacity, 0, "removeAll releases the backing ring")
        let taken = queue.take(limit: 10)
        assertEqual(taken.samples, [])
        assertFalse(taken.overflowed)

        queue.append([7, 8])
        assertEqual(queue.allocatedCapacity, 4, "subsequent append reallocates cleanly")
        assertEqual(queue.take(limit: 10).samples, [7, 8])
    }
}
