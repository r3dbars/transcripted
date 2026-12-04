import Foundation

// The sweeper never touches a capture library here: every sweep is a stub.

@MainActor
func testMeetingDontKeepAudioSweeper() async {
    await runSuite("The sweeper only runs for Don't keep, when installed and safe") {
        let window = DontKeepBox(AudioRetentionWindow.never)
        let busy = DontKeepFlag()
        let sweeps = DontKeepBox(0)
        let removedReports = DontKeepBox([Int]())
        let contextsSeen = DontKeepBox([Bool]())
        let context = DontKeepBox<MeetingDontKeepAudioContext?>(MeetingDontKeepAudioContext(waitingSavedVoices: { _ in [] }, skippedCallKeys: []))
        let sweeper = MeetingDontKeepAudioSweeper(
            windowProvider: { window.value },
            isMaintenanceRunning: { busy.isSet },
            sleep: { _ in await Task.yield() },
            onRemoved: { removedReports.value.append($0) },
            periodicInterval: nil
        )
        sweeper.requestSweep(after: 0)
        await dontKeepSettle()
        assertEqual(sweeps.value, 0, "not installed: inert")

        sweeper.install(contextProvider: { context.value }, sweep: { context in
            await MainActor.run {
                sweeps.value += 1
                contextsSeen.value.append(context != nil)
            }
            return 2
        }, notificationCenter: NotificationCenter())
        await dontKeepSettle()
        assertEqual(sweeps.value, 0, "Never: installing does nothing")

        window.value = .dontKeep
        sweeper.requestSweep(after: 0)
        await dontKeepSettle()
        assertEqual(sweeps.value, 1)
        assertEqual(removedReports.value, [2], "Home hears about removed audio")
        assertEqual(contextsSeen.value, [true])

        context.value = nil
        sweeper.requestSweep(after: 0)
        await dontKeepSettle()
        assertEqual(sweeps.value, 2, "no context (review open, work running) still sweeps")
        assertEqual(contextsSeen.value.last, false, "with the 7-day fallback only")

        context.value = MeetingDontKeepAudioContext(waitingSavedVoices: { _ in [] }, skippedCallKeys: [])
        busy.set(true)
        sweeper.requestSweep(after: 0)
        await dontKeepSettle()
        assertEqual(sweeps.value, 2, "waits while another pass mixes or recompresses")
        busy.set(false)
        await dontKeepSettle()
        assertEqual(sweeps.value, 3, "and tries again once it's done")
    }

    await runSuite("Speakers page changes wake the sweeper") {
        let center = NotificationCenter()
        let sweeps = DontKeepBox(0)
        let sweeper = MeetingDontKeepAudioSweeper(
            windowProvider: { .dontKeep },
            isMaintenanceRunning: { false },
            sleep: { _ in await Task.yield() },
            onRemoved: { _ in },
            periodicInterval: nil
        )
        sweeper.install(contextProvider: { MeetingDontKeepAudioContext(waitingSavedVoices: { _ in [] }, skippedCallKeys: []) },
                        sweep: { _ in await MainActor.run { sweeps.value += 1 }; return 0 },
                        notificationCenter: center)
        await dontKeepSettle()
        let afterInstall = sweeps.value
        center.post(name: .speakerReviewAnswersDidChange, object: nil)
        await dontKeepSettle()
        assertEqual(sweeps.value, afterInstall + 1)
    }

    await runSuite("An installed sweeper checks again on its own, for the 7-day fallback") {
        let periodicSleeps = DontKeepParking()
        let sweeps = DontKeepBox(0)
        let sweeper = MeetingDontKeepAudioSweeper(
            windowProvider: { .dontKeep },
            isMaintenanceRunning: { false },
            sleep: { seconds in
                if seconds == 3_600 { await periodicSleeps.sleep() } else { await Task.yield() }
            },
            onRemoved: { _ in },
            periodicInterval: 3_600
        )
        sweeper.install(contextProvider: { nil },
                        sweep: { _ in await MainActor.run { sweeps.value += 1 }; return 0 },
                        notificationCenter: NotificationCenter())
        await dontKeepSettle()
        assertEqual(sweeps.value, 2, "the install sweep, then one periodic sweep with no save or setting change")
        assertEqual(await periodicSleeps.count, 2, "and it waits for the next period")
    }
}

@MainActor
private final class DontKeepBox<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

private final class DontKeepFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isSet: Bool { lock.withLock { flag } }
    func set(_ value: Bool) { lock.withLock { flag = value } }
}

/// Lets queued main-actor work (the sweeper's tasks) run to completion.
@MainActor
private func dontKeepSettle() async {
    for _ in 0..<50 { await Task.yield() }
}

/// The first periodic sleep returns at once; later ones park for good.
private actor DontKeepParking {
    private(set) var count = 0
    private var parked: [AsyncStream<Void>.Continuation] = []

    func sleep() async {
        count += 1
        guard count > 1 else { return }
        let stream = AsyncStream<Void> { parked.append($0) }
        for await _ in stream {}
    }
}
