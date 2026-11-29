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
}
