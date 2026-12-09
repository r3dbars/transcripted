// LiveDictationIdleBackstopTests.swift
// Promises: while the dictation preview waits for the dictation model and a
// lease is held (which isn't published), it re-checks on its own at least
// every 10 s, so a lease let go minutes in is still seen. Once nothing is
// held it stops re-checking, so an unloaded model sitting idle costs no
// wakeups. It also stops as soon as the waiter is done. Runs on virtual
// time.

import Foundation

func testLiveDictationIdleBackstop() async {
    typealias Backstop = LiveDictationIdleBackstop

    struct Run {
        var checks: [Duration] = []
        var seenAt: Duration?
        var endedAt: Duration = .zero
    }

    /// Drives the backstop on a virtual clock. A lease is held until
    /// `releaseAt`; the waiter is done at the first check at or after
    /// `freeAt`.
    func drive(
        releaseAt: Duration,
        freeAt: Duration? = nil,
        giveUpAt: Duration = .seconds(3600)
    ) async -> Run {
        var clock: Duration = .zero
        var run = Run()
        await Backstop.run(
            sleep: { clock += $0 },
            isCancelled: { run.seenAt != nil || clock >= giveUpAt },
            isHolding: { clock < releaseAt },
            wake: {
                run.checks.append(clock)
                if let freeAt, clock >= freeAt { run.seenAt = clock }
            }
        )
        run.endedAt = clock
        return run
    }

    await runSuite("The preview sees a model lease released after the post-stop model wait") {
        // The post-stop model wait can hold a lease for 120 s; nothing is
        // published when it lets go.
        let run = await drive(releaseAt: .seconds(120), freeAt: .seconds(120))
        assertNotNil(run.seenAt, "the wait still ends after a 120 s lease")
        if let seenAt = run.seenAt {
            assertTrue(seenAt >= .seconds(120), "it doesn't end before the model is free")
            assertTrue(seenAt <= .seconds(120) + Backstop.steadyInterval,
                       "it notices within one steady interval")
        }
    }

    await runSuite("The preview keeps re-checking for as long as a lease is held") {
        let run = await drive(releaseAt: .seconds(1800))
        var previous: Duration = .zero
        for check in run.checks {
            assertTrue(check - previous <= .seconds(10), "no gap longer than 10 s between re-checks")
            previous = check
        }
        assertTrue(previous >= .seconds(1790), "still re-checking half an hour in")
    }

    await runSuite("An idle preview with nothing held never wakes on its own") {
        // Offline, a failed load, or a lazy warmup: the model stays unloaded
        // and no lease is held. Every change that matters is published.
        let idle = await drive(releaseAt: .zero)
        assertEqual(idle.checks, [.zero], "only the one final wake when nothing is held")
        assertEqual(idle.endedAt, .zero, "and it doesn't even sleep")

        let released = await drive(releaseAt: .seconds(30))
        assertTrue(released.endedAt <= .seconds(30) + Backstop.steadyInterval,
                   "re-checks stop within one interval of the lease being let go")
        assertTrue(released.checks.count <= 6, "and don't go on after that")
    }

    await runSuite("The preview's first re-checks come quickly, and stop once it's done") {
        let run = await drive(releaseAt: .seconds(3600), freeAt: .seconds(2))
        assertEqual(run.seenAt, .seconds(2), "the first re-check is 2 s in")
        assertEqual(run.checks.count, 1, "no more re-checks after the waiter is done")
    }

    await runSuite("A lease let go before the backstop's first turn still wakes the waiter") {
        // The waiter parks, then the lease is released before the backstop
        // task first runs. Nothing was published, so the backstop's final
        // wake is the only thing that makes the waiter look again.
        var woke = 0
        await Backstop.run(
            sleep: { _ in },
            isCancelled: { false },
            isHolding: { false },
            wake: { woke += 1 }
        )
        assertEqual(woke, 1, "it wakes the waiter once on the way out")

        var wokeCancelled = 0
        await Backstop.run(
            sleep: { _ in },
            isCancelled: { true },
            isHolding: { false },
            wake: { wokeCancelled += 1 }
        )
        assertEqual(wokeCancelled, 0, "a cancelled backstop doesn't wake anyone")
    }
}
