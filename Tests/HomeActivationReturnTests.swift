import Foundation

@MainActor
func testHomeActivationReturn() async {
    guard ProcessInfo.processInfo.environment["TRANSCRIPTED_DISABLE_FILE_LOGGER"] == "1" else {
        assertTrue(false, "Injected Home model fixtures require the file logger to be disabled")
        return
    }

    await runSuite("Stats return signal never counts opt-in Writing entries") {
        var tracked: [(kind: ActivationTelemetry.ArtifactKind, date: Date, count: Int)] = []
        let model = HomeViewModel(
            snapshotLoader: { _, _, _ in
                RecentCaptureSnapshot(meetings: [], dictations: [],
                                      dictationCounts: .init(total: 0, today: 0, totalWords: 0))
            },
            activationTracker: { kind, date, _, count in
                tracked.append((kind, date, count))
                return true
            },
            notificationCenter: NotificationCenter()
        )
        defer { model.cancel() }

        let dictationDate = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let writingDate = dictationDate.addingTimeInterval(3_600)
        model.trackActivationReturnProxyIfNeeded(todayRecent: [
            homeActivationRecentItem(.dictation, id: "dictation-1", date: dictationDate),
            homeActivationRecentItem(.writing, id: "writing-1", date: writingDate),
        ])

        assertEqual(tracked.count, 1, "the return signal fires once for the dictation")
        assertEqual(tracked.first?.kind, .dictation, "the newest non-writing artifact is reported")
        assertEqual(tracked.first?.date, dictationDate, "the newer writing entry does not set the reported date")
        assertEqual(tracked.first?.count, 1, "writing entries are not counted as artifacts")
    }

    await runSuite("Stats with only Writing entries reports no return signal") {
        var trackedCount = 0
        let model = HomeViewModel(
            snapshotLoader: { _, _, _ in
                RecentCaptureSnapshot(meetings: [], dictations: [],
                                      dictationCounts: .init(total: 0, today: 0, totalWords: 0))
            },
            activationTracker: { _, _, _, _ in
                trackedCount += 1
                return true
            },
            notificationCenter: NotificationCenter()
        )
        defer { model.cancel() }

        model.trackActivationReturnProxyIfNeeded(todayRecent: [
            homeActivationRecentItem(.writing, id: "writing-only", date: Date(timeIntervalSinceReferenceDate: 800_000_000)),
        ])
        assertEqual(trackedCount, 0, "writing alone never feeds activation analytics")
    }
}

private func homeActivationRecentItem(_ kind: TodayRecentItem.Kind, id: String, date: Date) -> TodayRecentItem {
    TodayRecentItem(kind: kind, id: id, title: "Fixture \(id)", date: date, durationSeconds: nil, transcriptURL: nil)
}
