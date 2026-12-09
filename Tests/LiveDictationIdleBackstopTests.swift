// LiveDictationIdleBackstopTests.swift
// Promise: while the dictation preview waits for the dictation model to be
// free, it re-checks on its own at least every 10 s for as long as the wait
// lasts, so a lease released minutes in, with nothing published, is still
// seen. It stops as soon as the waiter is done. Runs on virtual time.

import Foundation

func testLiveDictationIdleBackstop() async {
    typealias Backstop = LiveDictationIdleBackstop

    /// Drives the backstop on a virtual clock. The waiter is done at the
    /// first re-check at or after `freeAt`; returns when it saw that.
    func drive(freeAt: Duration, giveUpAt: Duration = .seconds(3600)) async -> (seenAt: Duration?, checks: [Duration]) {
        var clock: Duration = .zero
        var checks: [Duration] = []
        var seenAt: Duration?
        await Backstop.run(
            sleep: { clock += $0 },
            isCancelled: { seenAt != nil || clock >= giveUpAt },
            wake: {
                checks.append(clock)
                if clock >= freeAt { seenAt = clock }
            }
        )
        return (seenAt, checks)
    }

    await runSuite("The preview sees a model lease released after the post-stop model wait") {
        // The post-stop model wait can hold a lease for 120 s; nothing is
        // published when it lets go.
        let result = await drive(freeAt: .seconds(120))
        assertNotNil(result.seenAt, "the wait still ends after a 120 s lease")
        if let seenAt = result.seenAt {
            assertTrue(seenAt >= .seconds(120), "it doesn't end before the model is free")
            assertTrue(seenAt <= .seconds(120) + Backstop.steadyInterval,
                       "it notices within one steady interval")
        }
    }

    await runSuite("The preview keeps re-checking for as long as it waits") {
        let result = await drive(freeAt: .seconds(100_000), giveUpAt: .seconds(1800))
        assertNil(result.seenAt)
        var previous: Duration = .zero
        for check in result.checks {
            assertTrue(check - previous <= .seconds(10), "no gap longer than 10 s between re-checks")
            previous = check
        }
        assertTrue(previous >= .seconds(1790), "still re-checking half an hour in")
        assertTrue(result.checks.count < 200, "slow enough to cost nothing (one check per 10 s)")
    }

    await runSuite("The preview's first re-checks come quickly, and stop once it's done") {
        let result = await drive(freeAt: .seconds(2))
        assertEqual(result.seenAt, .seconds(2), "the first re-check is 2 s in")
        assertEqual(result.checks.count, 1, "no more re-checks after the waiter is done")
    }
}
