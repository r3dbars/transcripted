import Foundation

/// A load that only finishes when the test says so: a stand-in for a
/// multi-gigabyte download.
@MainActor
private final class HeldLoad {
    private var release: CheckedContinuation<Void, Never>?
    private(set) var started = false
    private(set) var finished = false
    private(set) var task: Task<Void, Never>!

    init() {
        task = Task { @MainActor in
            await withCheckedContinuation { continuation in
                self.release = continuation
                self.started = true
            }
            self.finished = true
        }
    }

    func finish() {
        release?.resume()
        release = nil
    }
}

@MainActor
func testSharedLoadWaiter() async {
    await runSuite("A cancelled caller stops waiting for a shared load, and the load carries on") { @MainActor in
        let load = HeldLoad()
        while !load.started { await Task.yield() }

        var callerReturned = false
        let caller = Task { @MainActor in
            await SharedLoadWaiter.wait(for: load.task)
            callerReturned = true
        }
        var survivorReturned = false
        let survivor = Task { @MainActor in
            await SharedLoadWaiter.wait(for: load.task)
            survivorReturned = true
        }
        for _ in 0..<20 { await Task.yield() }
        assertFalse(callerReturned, "a caller waits while the load runs")

        caller.cancel()
        await caller.value
        assertTrue(callerReturned, "a timed-out caller returns (and drops its lease) without the load finishing")
        assertFalse(load.finished, "cancelling a waiter never cancels or finishes the shared load")
        for _ in 0..<20 { await Task.yield() }
        assertFalse(survivorReturned, "another caller on the same load keeps waiting")

        load.finish()
        await survivor.value
        assertTrue(survivorReturned, "the remaining caller returns when the load ends")
        assertTrue(load.finished)
    }

    await runSuite("A caller that is already cancelled doesn't wait at all") { @MainActor in
        let load = HeldLoad()
        while !load.started { await Task.yield() }
        let caller = Task { @MainActor in
            await SharedLoadWaiter.wait(for: load.task)
        }
        caller.cancel()
        await caller.value
        assertFalse(load.finished, "it returned without the load")
        load.finish()
        await load.task.value
    }

    await runSuite("A finished load releases its waiter") { @MainActor in
        let load = HeldLoad()
        while !load.started { await Task.yield() }
        load.finish()
        await SharedLoadWaiter.wait(for: load.task)
        assertTrue(load.finished)
    }
}
