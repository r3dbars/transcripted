// ParakeetASRInferenceGateTests.swift
// The shared TDT decoder never runs two calls at once, including in the gap
// between one call finishing and the next queued caller resuming.

import Foundation

@MainActor
func testParakeetASRInferenceGate() async {
    await runSuite("Dictation arriving during a handoff waits behind the reserved caller") {
        let gate = ParakeetASRInferenceGate()
        var events: [String] = []
        var running = 0
        var maxRunning = 0
        @MainActor func enter(_ name: String) {
            running += 1
            maxRunning = max(maxRunning, running)
            events.append("\(name) start")
        }
        @MainActor func leave(_ name: String) {
            running -= 1
            events.append("\(name) end")
            gate.finish()
        }

        do {
            try await gate.begin()
            enter("A")
        } catch {
            assertTrue(false, "the first caller should start immediately")
            return
        }

        var waiterDeferred = false
        let waiter = Task { @MainActor in
            do {
                try await gate.begin(onDeferred: { waiterDeferred = true })
            } catch {
                return
            }
            enter("B")
            leave("B")
        }
        while gate.waiterCount < 1 { await Task.yield() }
        assertTrue(waiterDeferred, "a caller behind active decoder work is queued")

        running -= 1
        events.append("A end")
        assertTrue(gate.finish(), "finishing with a queued caller hands the slot over")
        assertTrue(gate.hasActiveWork, "a reserved handoff still counts as decoder work")

        // C arrives in the same MainActor turn, before B has resumed.
        var lateCallerDeferred = false
        do {
            try await gate.begin(priority: .foregroundDictation, onDeferred: { lateCallerDeferred = true })
            enter("C")
            leave("C")
        } catch {
            assertTrue(false, "the late caller should eventually be admitted")
        }
        await waiter.value

        assertTrue(lateCallerDeferred, "a reserved handoff makes a new caller queue")
        assertEqual(maxRunning, 1, "decoder calls must never overlap")
        assertEqual(
            events,
            ["A start", "A end", "B start", "B end", "C start", "C end"],
            "the resumed waiter runs before the late caller"
        )
        assertFalse(gate.hasActiveWork, "the gate is idle once every caller finished")
    }

    await runSuite("Queued dictation gets the next slot while both priorities keep FIFO and batch work makes progress") {
        let gate = ParakeetASRInferenceGate()
        do { try await gate.begin() } catch {
            assertTrue(false, "the first batch starts immediately")
            return
        }

        var admissions: [String] = []
        let requests: [(String, ASRInferenceWaiterQueue.Priority)] = [
            ("batch 1", .standard), ("batch 2", .standard), ("cancelled", .foregroundDictation),
            ("dictation 1", .foregroundDictation), ("dictation 2", .foregroundDictation)
        ]
        var callers: [Task<Void, Never>] = []
        for (index, request) in requests.enumerated() {
            let (name, priority) = request
            callers.append(Task { @MainActor in
                do { try await gate.begin(priority: priority) } catch {
                    assertEqual(name, "cancelled", "only the cancelled caller can fail admission")
                    return
                }
                defer { gate.finish() }
                guard !Task.isCancelled else { return }
                assertEqual(gate.activeCount, 1, "each admitted caller owns the only slot")
                admissions.append(name)
            })
            while gate.waiterCount <= index { await Task.yield() }
        }

        assertTrue(admissions.isEmpty, "queued dictation leaves the running batch in control")
        callers[2].cancel()
        assertTrue(gate.finish(), "the running batch hands off in the same turn that a waiter cancels")
        for caller in callers { await caller.value }
        assertEqual(admissions, ["dictation 1", "batch 1", "dictation 2", "batch 2"],
                    "dictation can pass the oldest batch once and each priority keeps its arrival order")
        assertFalse(gate.hasActiveWork, "all callers release their slots")
    }

    await runSuite("Finishing with nobody queued releases the decoder") {
        let gate = ParakeetASRInferenceGate()
        do { try await gate.begin() } catch {
            assertTrue(false, "an idle gate admits immediately")
            return
        }
        assertTrue(gate.hasActiveWork, "a running call is active work")
        assertFalse(gate.finish(), "no handoff when nobody waits, so teardown may proceed")
        assertFalse(gate.hasActiveWork, "the gate is idle after the only call finishes")
    }

    await runSuite("A cancelled queued dictation leaves no slot behind") {
        let gate = ParakeetASRInferenceGate()
        do { try await gate.begin() } catch {
            assertTrue(false, "an idle gate admits immediately")
            return
        }
        let queued = Task { @MainActor () -> Bool in
            do { try await gate.begin(priority: .foregroundDictation); return true } catch { return false }
        }
        while gate.waiterCount < 1 { await Task.yield() }
        queued.cancel()
        let admitted = await queued.value
        assertFalse(admitted, "cancellation before handoff ends the wait without admission")
        assertFalse(gate.finish(), "the cancelled caller no longer receives a handoff")
        assertFalse(gate.hasActiveWork, "nothing is left reserved after cancellation")
    }

    await runSuite("A dictation cancelled after handoff still releases its reserved slot to the batch") {
        let gate = ParakeetASRInferenceGate()
        do { try await gate.begin() } catch {
            assertTrue(false, "an idle gate admits immediately")
            return
        }
        var admissions: [String] = []
        let batch = Task { @MainActor in
            do { try await gate.begin() } catch { return }
            admissions.append("batch")
            gate.finish()
        }
        while gate.waiterCount < 1 { await Task.yield() }
        let dictation = Task { @MainActor in
            do { try await gate.begin(priority: .foregroundDictation) } catch { return }
            defer { gate.finish() }
            assertTrue(Task.isCancelled, "the owner observes its cancellation after admission")
            admissions.append("cancelled dictation")
        }
        while gate.waiterCount < 2 { await Task.yield() }

        assertTrue(gate.finish(), "going idle reserves the slot for a waiter")
        dictation.cancel()
        assertTrue(gate.hasActiveWork, "cancellation leaves the reservation visible until its owner releases it")
        await dictation.value
        await batch.value
        assertEqual(admissions, ["cancelled dictation", "batch"], "handoff ownership survives late cancellation")
        assertFalse(gate.hasActiveWork, "the batch releases the last slot")
    }
}
