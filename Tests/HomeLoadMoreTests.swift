import Foundation

@MainActor
func testHomeLoadMore() async {
    guard ProcessInfo.processInfo.environment["TRANSCRIPTED_DISABLE_FILE_LOGGER"] == "1" else {
        assertTrue(false, "Injected Home model fixtures require the file logger to be disabled")
        return
    }

    await runSuite("A double-click on Load more during a background refresh adds one page") {
        let loader = HomeLoadMoreLoaderGate()
        let model = HomeViewModel(
            snapshotLoader: { d, m, target in await loader.load(d, m, target) },
            activationTracker: { _, _, _, _ in false },
            notificationCenter: NotificationCenter()
        )
        defer {
            model.cancel()
            loader.close()
        }

        model.setShown(true)
        model.refresh()
        let initial = await loader.nextRequest()
        assertEqual(initial.meetingLimit, 11, "the first page asks for ten rows plus one lookahead")
        loader.finish(initial, meetingCount: 11)
        await homeLoadMoreSettle { model.canLoadMoreMeetings && !model.isLoading }
        assertTrue(model.canLoadMoreMeetings, "a lookahead row offers Load more")

        // A background refresh is reading when the person double-clicks.
        model.refreshAfterCaptureArtifactsChanged()
        let background = await loader.nextRequest()
        assertEqual(background.meetingLimit, 11, "a background refresh keeps the current page window")
        model.loadMoreMeetings()
        model.loadMoreMeetings()

        loader.finish(background, meetingCount: 11)
        let trailing = await loader.nextRequest()
        assertEqual(trailing.meetingLimit, 21, "two quick clicks during a refresh load one more page, not two")
        loader.finish(trailing, meetingCount: 21)
        await homeLoadMoreSettle { !model.isLoadingMore }
        assertEqual(model.meetingDaySections.flatMap(\.items).count, 20, "the list shows exactly one extra page")
        assertEqual(loader.issuedCount, 3, "no further load was queued")
    }
}

/// Yields to the main actor until `condition` holds, a bounded number of
/// times (no clock involved).
@MainActor
private func homeLoadMoreSettle(_ condition: () -> Bool) async {
    var turns = 0
    while !condition(), turns < 500 {
        await Task.yield()
        turns += 1
    }
}

private func homeLoadMoreRows(count: Int) -> [RecentMeetingItem] {
    guard count > 0 else { return [] }
    return (1...count).map { ordinal in
        RecentMeetingItem(title: "Fixture meeting \(ordinal)",
                          date: Date(timeIntervalSince1970: 1_700_000_000 - Double(ordinal) * 60),
                          startDate: nil, endDate: nil,
                          transcriptURL: URL(fileURLWithPath: "/synthetic-load-more/meeting-\(ordinal).md"),
                          audio: nil, speakerStatus: .ready)
    }
}

private func homeLoadMoreSnapshot(meetingCount: Int) -> RecentCaptureSnapshot {
    RecentCaptureSnapshot(meetings: homeLoadMoreRows(count: meetingCount), dictations: [],
                          dictationCounts: .init(total: 0, today: 0, totalWords: 0))
}

@MainActor
private final class HomeLoadMoreLoaderGate {
    struct Request: Sendable {
        let id: Int
        let meetingLimit: Int
    }
    private var queued: [Request] = []
    private var continuations: [Int: CheckedContinuation<RecentCaptureSnapshot, Never>] = [:]
    private var waiters: [CheckedContinuation<Request, Never>] = []
    private var closed = false
    private(set) var issuedCount = 0

    func load(_ dictationLimit: Int, _ meetingLimit: Int, _ target: URL?) async -> RecentCaptureSnapshot {
        guard !closed else { return homeLoadMoreSnapshot(meetingCount: 0) }
        return await withCheckedContinuation { continuation in
            issuedCount += 1
            let request = Request(id: issuedCount, meetingLimit: meetingLimit)
            continuations[request.id] = continuation
            if waiters.isEmpty { queued.append(request) } else { waiters.removeFirst().resume(returning: request) }
        }
    }

    func nextRequest() async -> Request {
        if !queued.isEmpty { return queued.removeFirst() }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func finish(_ request: Request, meetingCount: Int) {
        let continuation = continuations.removeValue(forKey: request.id)
        assertNotNil(continuation, "each controlled load must complete once")
        continuation?.resume(returning: homeLoadMoreSnapshot(meetingCount: meetingCount))
    }

    func close() {
        closed = true
        let pending = Array(continuations.values)
        continuations.removeAll()
        for continuation in pending { continuation.resume(returning: homeLoadMoreSnapshot(meetingCount: 0)) }
    }
}
