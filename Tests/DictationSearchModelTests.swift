import Foundation

// Promise: Find on the Dictations page reads the saved library only while the
// main window is open. A change that lands while the window is closed marks
// the search stale and reads nothing; showing the page again runs that search
// once, with the new library.

private final class DictationLibraryReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private var entries: [SavedDictationEntry]

    init(entries: [SavedDictationEntry]) {
        self.entries = entries
    }

    var readCount: Int { lock.withLock { reads } }

    func replace(_ newEntries: [SavedDictationEntry]) {
        lock.withLock { entries = newEntries }
    }

    func read(limit: Int) -> [SavedDictationEntry] {
        lock.withLock {
            reads += 1
            return Array(entries.prefix(limit))
        }
    }
}

private actor GatedDictationLibraryReader {
    private(set) var readCount = 0
    private(set) var firstReadWasCancelled = false
    /// The most reads that were ever running at once.
    private(set) var maxConcurrentReads = 0
    private var activeReads = 0
    private var firstRead: CheckedContinuation<[SavedDictationEntry], Never>?
    private var startWaiter: CheckedContinuation<Void, Never>?
    private let subsequentEntries: [SavedDictationEntry]

    init(subsequentEntries: [SavedDictationEntry]) {
        self.subsequentEntries = subsequentEntries
    }

    func read() async -> [SavedDictationEntry] {
        readCount += 1
        activeReads += 1
        maxConcurrentReads = max(maxConcurrentReads, activeReads)
        defer { activeReads -= 1 }
        guard readCount == 1 else { return subsequentEntries }
        let entries = await withCheckedContinuation { continuation in
            firstRead = continuation
            startWaiter?.resume()
            startWaiter = nil
        }
        firstReadWasCancelled = Task.isCancelled
        return entries
    }

    func waitForFirstRead() async {
        guard firstRead == nil else { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func finishFirstRead(with entries: [SavedDictationEntry]) {
        firstRead?.resume(returning: entries)
        firstRead = nil
    }
}

private func searchFixtureEntry(_ title: String, _ text: String, minutesAgo: Double) -> SavedDictationEntry {
    SavedDictationEntry(
        url: URL(fileURLWithPath: "/fixture/dictations/\(title).md"),
        entryID: title,
        title: title,
        text: text,
        createdAt: Date(timeIntervalSince1970: 1_800_000_000 - minutesAgo * 60),
        delivery: .pasted,
        sourceAppName: "Fixture Notes",
        sourceAppBundleID: "com.example.fixture-notes"
    )
}

/// Lets the model's search tasks (including the typing debounce) run to the
/// end. A wide margin for slow machines; the test asserts outcomes, never time.
@MainActor
private func settleDictationSearch(_ model: DictationSearchModel) async {
    for _ in 0..<500 where model.isSearching {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    for _ in 0..<20 { await Task.yield() }
}

@MainActor
private func searchTitles(_ model: DictationSearchModel) -> [String] {
    model.sections.flatMap(\.items).map(\.title)
}

@MainActor
func testDictationSearchModel() async {
    await runSuite("Dictations Find reads nothing while the window is closed and catches up when the page shows") {
        let counter = DictationLibraryReadCounter(entries: [
            searchFixtureEntry("standup", "ship the budget review", minutesAgo: 10),
        ])
        let model = DictationSearchModel(readLibrary: { counter.read(limit: $0) })

        model.libraryChanged()
        await settleDictationSearch(model)
        assertEqual(counter.readCount, 0, "no query, no read")

        model.update(query: "budget")
        await settleDictationSearch(model)
        assertEqual(counter.readCount, 1, "an active query reads the library once")
        assertEqual(searchTitles(model), ["standup"], "the query finds the matching dictation")

        // A new dictation lands while the window is closed.
        counter.replace([
            searchFixtureEntry("retro", "budget follow-ups", minutesAgo: 1),
            searchFixtureEntry("standup", "ship the budget review", minutesAgo: 10),
        ])
        model.libraryChangedWhileClosed()
        model.libraryChangedWhileClosed()
        await settleDictationSearch(model)
        assertEqual(counter.readCount, 1, "changes while the window is closed read nothing")
        assertFalse(model.isSearching, "a closed window starts no search")

        model.resumeIfStale()
        await settleDictationSearch(model)
        assertEqual(counter.readCount, 2, "showing the page reads the changed library once")
        assertEqual(searchTitles(model), ["retro", "standup"], "the caught-up search includes what changed while closed")

        model.resumeIfStale()
        await settleDictationSearch(model)
        assertEqual(counter.readCount, 2, "showing the page again with nothing new reads nothing")
    }

    await runSuite("A closed-window change with no active Find does nothing on reopen") {
        let counter = DictationLibraryReadCounter(entries: [
            searchFixtureEntry("standup", "ship the budget review", minutesAgo: 10),
        ])
        let model = DictationSearchModel(readLibrary: { counter.read(limit: $0) })

        model.libraryChangedWhileClosed()
        model.resumeIfStale()
        await settleDictationSearch(model)
        assertEqual(counter.readCount, 0, "no query means no read on reopen")

        model.update(query: "budget")
        await settleDictationSearch(model)
        model.libraryChangedWhileClosed()
        model.cancel()
        model.resumeIfStale()
        await settleDictationSearch(model)
        assertEqual(counter.readCount, 1, "clearing Find drops the read a closed-window change put off")
    }

    await runSuite("A newer Find query reuses the pending library read and paginates its own matches") {
        let budgetEntries = (0..<12).map {
            searchFixtureEntry("budget-\($0)", "budget review", minutesAgo: Double($0))
        }
        let reader = GatedDictationLibraryReader(subsequentEntries: [])
        let model = DictationSearchModel(readLibrary: { _ in await reader.read() })

        model.update(query: "standup")
        await reader.waitForFirstRead()
        model.update(query: "budget")
        await reader.finishFirstRead(with: [
            searchFixtureEntry("standup", "standup notes", minutesAgo: 0),
        ] + budgetEntries)
        await settleDictationSearch(model)

        let readCount = await reader.readCount
        assertEqual(readCount, 1, "changing the query shares the same library read")
        assertEqual(searchTitles(model), Array(budgetEntries.prefix(10)).map(\.title), "latest query owns the first page")
        assertTrue(model.canLoadMore, "more matches are available")
        model.loadMore()
        assertEqual(searchTitles(model), budgetEntries.map(\.title), "Load more reveals the rest in order")
        assertFalse(model.canLoadMore, "the last page clears Load more")
    }

    await runSuite("Find cancels an invalidated read and catches up once after the window reopens") {
        let reader = GatedDictationLibraryReader(subsequentEntries: [
            searchFixtureEntry("new", "budget notes", minutesAgo: 1),
        ])
        let model = DictationSearchModel(readLibrary: { _ in await reader.read() })

        model.update(query: "budget")
        await reader.waitForFirstRead()
        model.libraryChangedWhileClosed()
        model.libraryChangedWhileClosed()
        let closedReadCount = await reader.readCount
        assertEqual(closedReadCount, 1, "changes while closed start no replacement read")
        assertFalse(model.isSearching, "the closed search stops")

        model.resumeIfStale()
        await reader.finishFirstRead(with: [
            searchFixtureEntry("stale", "budget notes", minutesAgo: 10),
        ])
        await settleDictationSearch(model)

        let firstReadWasCancelled = await reader.firstReadWasCancelled
        let readCount = await reader.readCount
        assertTrue(firstReadWasCancelled, "cancellation reaches the invalidated reader")
        assertEqual(readCount, 2, "reopening coalesces the changes into one replacement read")
        assertEqual(searchTitles(model), ["new"], "only the refreshed data is published")
    }

    await runSuite("Closing the window lets go of the library read but keeps the results on screen") {
        let counter = DictationLibraryReadCounter(entries: [
            searchFixtureEntry("retro", "retro budget follow-ups", minutesAgo: 1),
            searchFixtureEntry("standup", "ship the budget review", minutesAgo: 10),
        ])
        let model = DictationSearchModel(readLibrary: { counter.read(limit: $0) })

        model.update(query: "budget")
        await settleDictationSearch(model)
        assertTrue(model.holdsLibrary, "an active search caches its library read")

        model.releaseLibraryForClosedWindow()
        assertFalse(model.holdsLibrary, "a closed window keeps no library read")
        assertEqual(searchTitles(model), ["retro", "standup"], "the results on screen stay for reopen")
        assertEqual(counter.readCount, 1, "letting go reads nothing")

        model.resumeIfStale()
        await settleDictationSearch(model)
        assertEqual(counter.readCount, 1, "reopening with nothing new reads nothing")
        assertEqual(searchTitles(model), ["retro", "standup"], "reopening shows the same results")

        model.update(query: "retro")
        await settleDictationSearch(model)
        assertEqual(counter.readCount, 2, "the next query reads the library again")
        assertEqual(searchTitles(model), ["retro"], "and finds its match")
        assertTrue(model.holdsLibrary, "an open window caches the read again")
    }

    await runSuite("Closing the window mid-typing reads nothing until the page shows again") {
        let counter = DictationLibraryReadCounter(entries: [
            searchFixtureEntry("retro", "retro budget follow-ups", minutesAgo: 1),
            searchFixtureEntry("standup", "ship the budget review", minutesAgo: 10),
        ])
        let model = DictationSearchModel(typingDebounce: .milliseconds(20), readLibrary: { counter.read(limit: $0) })

        model.update(query: "budget")
        await settleDictationSearch(model)
        assertEqual(counter.readCount, 1, "the first query reads the library")

        // The next keystroke is still inside the typing pause when the window closes.
        model.update(query: "retro")
        model.releaseLibraryForClosedWindow()
        assertFalse(model.isSearching, "closing stops the put-off keystroke's search, so it can't read while closed")
        // Wait well past the 20 ms typing pause: a search that wasn't really
        // stopped would wake up and read now.
        for _ in 0..<20 where counter.readCount == 1 {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        assertEqual(counter.readCount, 1, "closing reads nothing, even after the typing pause")
        assertEqual(searchTitles(model), ["retro", "standup"], "the results on screen stay")

        model.resumeIfStale()
        await settleDictationSearch(model)
        assertEqual(counter.readCount, 2, "showing the page runs the put-off search once")
        assertEqual(searchTitles(model), ["retro"], "and shows its results")
    }

    await runSuite("Closing the window mid-read keeps none of that read and reads fresh on reopen") {
        let reader = GatedDictationLibraryReader(subsequentEntries: [
            searchFixtureEntry("fresh", "budget notes", minutesAgo: 1),
        ])
        let model = DictationSearchModel(readLibrary: { _ in await reader.read() })

        model.update(query: "budget")
        await reader.waitForFirstRead()
        model.releaseLibraryForClosedWindow()
        assertFalse(model.isSearching, "closing stops the search mid-read")
        await reader.finishFirstRead(with: [
            searchFixtureEntry("closed", "budget notes", minutesAgo: 10),
        ])
        await settleDictationSearch(model)
        for _ in 0..<200 where model.holdsLibrary {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        assertFalse(model.holdsLibrary, "a read that lands while closed isn't kept, not even its task")
        assertTrue(searchTitles(model).isEmpty, "a read that lands while closed isn't shown")

        model.resumeIfStale()
        await settleDictationSearch(model)
        let readCount = await reader.readCount
        assertEqual(readCount, 2, "reopening reads the library once more")
        assertEqual(searchTitles(model), ["fresh"], "and shows what that read found")
    }

    await runSuite("Reopening before a stopped read ends waits for it instead of reading twice at once") {
        let reader = GatedDictationLibraryReader(subsequentEntries: [
            searchFixtureEntry("fresh", "budget notes", minutesAgo: 1),
        ])
        let model = DictationSearchModel(readLibrary: { _ in await reader.read() })

        model.update(query: "budget")
        await reader.waitForFirstRead()
        model.releaseLibraryForClosedWindow()
        assertTrue(model.holdsLibrary, "a stopped read stays tracked until it ends")
        model.resumeIfStale()
        // Give a second read every chance to start if the reopened search
        // didn't wait. The test asserts what happened, never how long it took.
        var overlappingReads = await reader.readCount
        for _ in 0..<10 where overlappingReads == 1 {
            try? await Task.sleep(nanoseconds: 5_000_000)
            overlappingReads = await reader.readCount
        }
        assertEqual(overlappingReads, 1, "the reopened search waits for the stopped read")
        assertTrue(model.isSearching, "the reopened search is still waiting")

        await reader.finishFirstRead(with: [
            searchFixtureEntry("closed", "budget notes", minutesAgo: 10),
        ])
        await settleDictationSearch(model)
        let firstReadWasCancelled = await reader.firstReadWasCancelled
        let readCount = await reader.readCount
        let maxConcurrentReads = await reader.maxConcurrentReads
        assertTrue(firstReadWasCancelled, "closing stops the read under way")
        assertEqual(readCount, 2, "then reads once, fresh")
        assertEqual(maxConcurrentReads, 1, "the two reads never ran at once")
        assertEqual(searchTitles(model), ["fresh"], "and shows only the fresh read")
    }

    await runSuite("Clearing Find mid-read lets go of that read once it ends") {
        let reader = GatedDictationLibraryReader(subsequentEntries: [])
        let model = DictationSearchModel(readLibrary: { _ in await reader.read() })

        model.update(query: "budget")
        await reader.waitForFirstRead()
        model.update(query: "")
        assertFalse(model.isSearching, "a cleared box stops the search")
        await reader.finishFirstRead(with: [
            searchFixtureEntry("standup", "ship the budget review", minutesAgo: 10),
        ])
        for _ in 0..<200 where model.holdsLibrary {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        assertFalse(model.holdsLibrary, "the stopped read and what it found aren't kept")
        assertTrue(searchTitles(model).isEmpty, "a cleared search shows no results")
    }

    await runSuite("A cleared Find box lets go of the library read after the idle wait") {
        let counter = DictationLibraryReadCounter(entries: [
            searchFixtureEntry("standup", "ship the budget review", minutesAgo: 10),
        ])
        let model = DictationSearchModel(idleLibraryRelease: .zero, readLibrary: { counter.read(limit: $0) })

        model.update(query: "budget")
        await settleDictationSearch(model)
        assertTrue(model.holdsLibrary, "an active search caches its library read")

        model.update(query: "")
        for _ in 0..<200 where model.holdsLibrary {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        assertFalse(model.holdsLibrary, "a cleared search box drops the read once idle")
        assertTrue(searchTitles(model).isEmpty, "a cleared search shows no results")

        model.update(query: "budget")
        await settleDictationSearch(model)
        assertEqual(counter.readCount, 2, "searching again reads the library again")
        assertEqual(searchTitles(model), ["standup"], "and finds the same match")
    }
}
