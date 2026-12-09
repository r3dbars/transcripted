import Foundation

func testMisheardWordFix() {
    runSuite("Fix spelling offers the whole selected word, trimmed of sentence punctuation") {
        let line = "We use Kubernetes, and Cuban eighties for staging. Also C++ and .NET (Rust)."
        func heard(_ selection: String) -> String? {
            let range = (line as NSString).range(of: selection)
            return MisheardWordFix.heardWord(inLine: line, selectedRange: range)
        }
        assertEqual(heard("Kubernetes,"), "Kubernetes", "a trailing comma is trimmed")
        assertEqual(heard(" staging. "), "staging", "spaces and the full stop are trimmed")
        assertEqual(heard("C++"), "C++", "symbols that are part of a name stay")
        assertEqual(heard(".NET"), ".NET", "a leading dot that is part of a name stays")
        assertEqual(heard("(Rust)."), "Rust", "brackets and the full stop are trimmed")
        assertEqual(heard("Cuban eighties"), "Cuban eighties", "a short phrase is offered")
        assertTrue(heard("ubernetes") == nil, "a drag that starts inside a word offers nothing")
        assertTrue(heard("Kuber") == nil, "a drag that stops inside a word offers nothing")
        assertTrue(heard(", and") == "and", "a word after a comma is offered on its own")
        assertTrue(MisheardWordFix.heardWord(inLine: line, selectedRange: NSRange(location: 3, length: 0)) == nil, "no selection offers nothing")
        assertTrue(MisheardWordFix.heardWord(inLine: line, selectedRange: NSRange(location: NSNotFound, length: 0)) == nil, "a missing selection offers nothing")
        assertTrue(MisheardWordFix.heardWord(inLine: line, selectedRange: NSRange(location: 70, length: 40)) == nil, "a range past the line offers nothing")
        assertTrue(heard(" (") == nil, "punctuation alone offers nothing")

        let spaced = "Cuban  eighties again"
        assertEqual(
            MisheardWordFix.heardWord(inLine: spaced, selectedRange: NSRange(location: 0, length: 15)),
            "Cuban eighties",
            "runs of spaces fold to one, the way Corrections stores phrases"
        )
        let twoLines = "first line\nsecond line"
        assertTrue(
            MisheardWordFix.heardWord(inLine: twoLines, selectedRange: NSRange(location: 6, length: 11)) == nil,
            "a selection across lines offers nothing"
        )
        let long = String(repeating: "word ", count: 20) + "end"
        assertTrue(
            MisheardWordFix.heardWord(inLine: long, selectedRange: NSRange(location: 0, length: (long as NSString).length)) == nil,
            "a long run of words offers nothing"
        )
    }

    runSuite("Fix spelling refuses rules that would damage ordinary text, and says why") {
        assertEqual(
            MisheardWordFix.plan(heard: "cloud", correct: " Claude "),
            .success(.init(rule: .init(spoken: "cloud", replacement: "Claude"), rewrite: .init(spoken: "cloud", replacement: "Claude"))),
            "a real misspelling saves heard -> correct"
        )
        assertEqual(
            MisheardWordFix.plan(heard: "posthog", correct: "PostHog"),
            .success(.init(rule: .init(spoken: "PostHog", replacement: "PostHog"), rewrite: .init(spoken: "posthog", replacement: "PostHog"))),
            "a capitals-only fix stores the bare term and still rewrites the lowercase spelling"
        )
        assertEqual(MisheardWordFix.plan(heard: "Cloud", correct: "cloud"), .failure(.lowercaseOnly), "a lowercase-only rule is refused")
        assertEqual(MisheardWordFix.plan(heard: "right", correct: "Rite"), .failure(.commonWords), "a common heard word is refused")
        assertEqual(MisheardWordFix.plan(heard: "cloud", correct: "cloud"), .failure(.unchanged), "an unchanged spelling is refused")
        assertEqual(MisheardWordFix.plan(heard: "cloud", correct: "  "), .failure(.unchanged), "an empty spelling is refused")
        assertEqual(MisheardWordFix.plan(heard: "cloud", correct: "a -> b"), .failure(.notStorable), "a spelling Corrections can't store is refused")

        assertTrue(MisheardWordFixCopy.refusal(.lowercaseOnly, heard: "Cloud")?.contains("lowercase") == true, "the lowercase refusal says why")
        assertTrue(MisheardWordFixCopy.refusal(.commonWords, heard: "right")?.contains("\u{201C}right\u{201D}") == true, "the common-word refusal names the word")
        assertTrue(MisheardWordFixCopy.everyOccurrence("cloud").contains("Every \u{201C}cloud\u{201D}"), "the popover says every occurrence changes")
    }

    runSuite("Fix spelling saves the rule, fixes this meeting, and only the others when asked") {
        withTemporaryMisheardFixDirectory { root in
            let meetings = root.appendingPathComponent("meetings", isDirectory: true)
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            let backups = DictionaryPastMeetingBackupStore(root: root.appendingPathComponent("backups", isDirectory: true))
            let current = meetings.appendingPathComponent("2026-09-20 Planning.md")
            let other = meetings.appendingPathComponent("2026-09-21 Standup.md")
            try misheardMeeting("Maple said the wiki is cloud based.").write(to: current, atomically: true, encoding: .utf8)
            try misheardMeeting("Birch likes the cloud.").write(to: other, atomically: true, encoding: .utf8)
            let corrections = InMemoryCorrections()
            guard case .success(let plan) = MisheardWordFix.plan(heard: "cloud", correct: "Claude") else {
                return assertTrue(false, "the plan should be accepted")
            }

            let onlyThis = MisheardWordFix.save(
                plan, fixingMeetingAt: current, alsoPastMeetings: false,
                meetingsDirectory: meetings, backups: backups,
                addRule: corrections.add, storedRules: corrections.entries
            )
            assertEqual(corrections.entries(), [CustomDictionaryEntry(spoken: "cloud", replacement: "Claude")], "the rule goes to Corrections")
            if case .saved(let receipt, let openUpdated) = onlyThis {
                assertTrue(openUpdated, "the open meeting is reported as updated")
                assertEqual(receipt?.changes.map(\.filename), ["2026-09-20 Planning.md"], "only the open meeting is rewritten")
            } else {
                assertTrue(false, "the save should succeed")
            }
            assertTrue(try String(contentsOf: current, encoding: .utf8).contains("Claude based"), "the open meeting reads right")
            assertTrue(try String(contentsOf: other, encoding: .utf8).contains("the cloud."), "other meetings stay as they were")

            let preview = MisheardWordFix.preview(plan, meetingsDirectory: meetings, storedRules: corrections.entries)
            assertEqual(preview?.meetingURLs.map(\.lastPathComponent), ["2026-09-21 Standup.md"], "the preview lists the meetings still to change")
            assertEqual(preview?.spotCount, 1, "and counts their spots")
            var cancelChecks = 0
            let cancelled = MisheardWordFix.preview(
                plan, meetingsDirectory: meetings, storedRules: corrections.entries,
                isCancelled: { cancelChecks += 1; return true }
            )
            assertTrue(cancelled == nil, "a cancelled count finds nothing, so a closed popover saves nothing")
            assertTrue(cancelChecks > 0, "the count asks whether it was cancelled")

            let both = MisheardWordFix.save(
                plan, fixingMeetingAt: current, alsoPastMeetings: true,
                meetingsDirectory: meetings, backups: backups,
                addRule: corrections.add, storedRules: corrections.entries
            )
            guard case .saved(let receipt?, _) = both else {
                return assertTrue(false, "the second save should rewrite the past meeting")
            }
            assertEqual(receipt.changes.map(\.filename), ["2026-09-21 Standup.md"], "past meetings are fixed when asked")
            assertTrue(try String(contentsOf: other, encoding: .utf8).contains("the Claude."), "the other meeting is fixed")

            let undo = DictionaryPastMeetingFix.undo(receipt, meetingsDirectory: meetings, backups: backups)
            assertEqual(undo.restoredURLs.map(\.lastPathComponent), ["2026-09-21 Standup.md"], "Undo puts the fixed meetings back")
            assertTrue(try String(contentsOf: other, encoding: .utf8).contains("the cloud."), "the past meeting reads as before")
        }
    }

    runSuite("Fix spelling rewrites a capitals-only fix even when Corrections already has the bare term") {
        withTemporaryMisheardFixDirectory { root in
            let meetings = root.appendingPathComponent("meetings", isDirectory: true)
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            let backups = DictionaryPastMeetingBackupStore(root: root.appendingPathComponent("backups", isDirectory: true))
            let current = meetings.appendingPathComponent("2026-09-20 Analytics.md")
            try misheardMeeting("We checked posthog for the funnel.").write(to: current, atomically: true, encoding: .utf8)
            let corrections = InMemoryCorrections(raw: "PostHog")
            guard case .success(let plan) = MisheardWordFix.plan(heard: "posthog", correct: "PostHog") else {
                return assertTrue(false, "the plan should be accepted")
            }

            let outcome = MisheardWordFix.save(
                plan, fixingMeetingAt: current, alsoPastMeetings: false,
                meetingsDirectory: meetings, backups: backups,
                addRule: corrections.add, storedRules: corrections.entries
            )
            guard case .saved(_, let openUpdated) = outcome else {
                return assertTrue(false, "an existing bare term is not a conflict")
            }
            assertTrue(openUpdated, "the open meeting is updated")
            assertEqual(corrections.raw, "PostHog", "Corrections is unchanged")
            assertTrue(try String(contentsOf: current, encoding: .utf8).contains("checked PostHog for"), "the meeting reads right")
        }
    }

    runSuite("Fix spelling never writes a transcript outside the meetings folder or after a refused rule") {
        withTemporaryMisheardFixDirectory { root in
            let meetings = root.appendingPathComponent("meetings", isDirectory: true)
            let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
            let backups = DictionaryPastMeetingBackupStore(root: root.appendingPathComponent("backups", isDirectory: true))
            let outside = elsewhere.appendingPathComponent("2026-09-20 Outside.md")
            let original = misheardMeeting("The cloud is up.")
            try original.write(to: outside, atomically: true, encoding: .utf8)
            guard case .success(let plan) = MisheardWordFix.plan(heard: "cloud", correct: "Claude") else {
                return assertTrue(false, "the plan should be accepted")
            }

            let corrections = InMemoryCorrections()
            let outcome = MisheardWordFix.save(
                plan, fixingMeetingAt: outside, alsoPastMeetings: true,
                meetingsDirectory: meetings, backups: backups,
                addRule: corrections.add, storedRules: corrections.entries
            )
            assertEqual(outcome, .saved(receipt: nil, openMeetingUpdated: false), "a file outside the meetings folder is not a target, and that is reported")
            assertEqual(try String(contentsOf: outside, encoding: .utf8), original, "and it is left alone")

            let inside = meetings.appendingPathComponent("2026-09-20 Inside.md")
            try original.write(to: inside, atomically: true, encoding: .utf8)
            let conflicting = InMemoryCorrections(raw: "cloud -> Clawed")
            let conflict = MisheardWordFix.save(
                plan, fixingMeetingAt: inside, alsoPastMeetings: true,
                meetingsDirectory: meetings, backups: backups,
                addRule: conflicting.add, storedRules: conflicting.entries
            )
            assertEqual(conflict, .differentSpellingExists, "an existing different spelling is reported")
            assertEqual(conflicting.raw, "cloud -> Clawed", "and Corrections keeps it")
            assertEqual(try String(contentsOf: inside, encoding: .utf8), original, "no transcript changes when the rule isn't saved")

            let codeOnly = meetings.appendingPathComponent("2026-09-22 Code.md")
            try misheardMeeting("Run `cloud deploy` now.").write(to: codeOnly, atomically: true, encoding: .utf8)
            let untouched = MisheardWordFix.save(
                plan, fixingMeetingAt: codeOnly, alsoPastMeetings: false,
                meetingsDirectory: meetings, backups: backups,
                addRule: corrections.add, storedRules: corrections.entries
            )
            assertEqual(untouched, .saved(receipt: nil, openMeetingUpdated: false), "an open meeting that couldn't change is reported, not passed off as fixed")

            let full = MisheardWordFix.save(
                plan, fixingMeetingAt: inside, alsoPastMeetings: false,
                meetingsDirectory: meetings, backups: backups,
                addRule: { _ in .full("Corrections is full.") }, storedRules: { [] }
            )
            assertEqual(full, .full("Corrections is full."), "a full Corrections list says so")
            assertEqual(try String(contentsOf: inside, encoding: .utf8), original, "and changes no transcript")
        }
    }

    runSuite("One correction's scan counts only its own spots, and longer rules still win") {
        withTemporaryMisheardFixDirectory { root in
            let meetings = root.appendingPathComponent("meetings", isDirectory: true)
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            let first = meetings.appendingPathComponent("2026-09-20 First.md")
            let second = meetings.appendingPathComponent("2026-09-21 Second.md")
            try misheardMeeting("Use cloud code and the cloud.").write(to: first, atomically: true, encoding: .utf8)
            try misheardMeeting("Nothing to see.").write(to: second, atomically: true, encoding: .utf8)
            let entry = CustomDictionaryEntry(spoken: "cloud", replacement: "Claude")
            let longer = CustomDictionaryEntry(spoken: "cloud code", replacement: "Claude Code")

            let withLonger = DictionaryPastMeetingFix.scan(entry: entry, allEntries: [entry, longer], in: meetings)
            assertEqual(withLonger?.meetingURLs.map(\.lastPathComponent), [first.lastPathComponent], "only the meeting with the word is listed")
            assertEqual(withLonger?.spotCount, 1, "the longer phrase keeps its words, so one spot is counted")
            let alone = DictionaryPastMeetingFix.scan(entry: entry, allEntries: [entry], in: meetings)
            assertEqual(alone?.spotCount, 2, "without it both spots count")
            assertTrue(
                DictionaryPastMeetingFix.scan(entry: CustomDictionaryEntry(spoken: "zebra", replacement: "Zebra"), allEntries: [], in: meetings) == nil,
                "a correction with no spots finds nothing"
            )
        }
    }
}

/// Corrections held in a string, written through the real locked-add
/// transaction (`CustomDictionaryApproval.add`) so conflicts and bare terms
/// behave as they do in the app.
private final class InMemoryCorrections {
    var raw: String

    init(raw: String = "") { self.raw = raw }

    func add(_ entries: [CustomDictionaryEntry]) -> CustomDictionaryApproval.Outcome {
        CustomDictionaryApproval.add(entries) { transform in
            if let updated = try transform(self.raw) { self.raw = updated }
            return self.raw
        }
    }

    func entries() -> [CustomDictionaryEntry] {
        CustomDictionaryFormat.entries(from: raw)
    }
}

private func misheardMeeting(_ line: String) -> String {
    "---\ncapture_type: meeting\n---\n\n## Transcript\n\n**00:01**  [Mic/You]\n\(line)\n"
}

private func withTemporaryMisheardFixDirectory(_ body: (URL) throws -> Void) {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent("build/misheard-word-fix-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try body(root)
    } catch {
        assertTrue(false, "misheard word fix fixture failed: \(error)")
    }
    try? fm.removeItem(at: root)
}
