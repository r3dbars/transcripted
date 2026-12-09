import Foundation

func testMisheardWordFix() {
    runSuite("MisheardWordFix reads the heard word from a selection") {
        let line = "We use Kubernetes, and Cuban eighties for staging."
        assertEqual(MisheardWordFix.heardWord(fromSelection: "Cuban eighties,", inLine: line), "Cuban eighties", "edge punctuation is trimmed")
        assertEqual(MisheardWordFix.heardWord(fromSelection: " staging. ", inLine: line), "staging", "spaces and the full stop are trimmed")
        assertTrue(MisheardWordFix.heardWord(fromSelection: nil, inLine: line) == nil, "no selection offers nothing")
        assertTrue(MisheardWordFix.heardWord(fromSelection: "  ,. ", inLine: line) == nil, "punctuation alone offers nothing")
        assertTrue(MisheardWordFix.heardWord(fromSelection: "Another meeting", inLine: line) == nil, "text that isn't in this line offers nothing")
        assertTrue(MisheardWordFix.heardWord(fromSelection: "use\nKubernetes", inLine: line) == nil, "a multi-line selection offers nothing")
    }

    runSuite("MisheardWordFix saves the rule, fixes this meeting, and only the others when asked") {
        withTemporaryMisheardFixDirectory { root in
            let meetings = root.appendingPathComponent("meetings", isDirectory: true)
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            let backups = DictionaryPastMeetingBackupStore(root: root.appendingPathComponent("backups", isDirectory: true))
            let current = meetings.appendingPathComponent("2026-09-20 Planning.md")
            let other = meetings.appendingPathComponent("2026-09-21 Standup.md")
            try misheardMeeting("Maple said the wiki is cloud based.").write(to: current, atomically: true, encoding: .utf8)
            try misheardMeeting("Birch likes the cloud.").write(to: other, atomically: true, encoding: .utf8)

            var stored: [CustomDictionaryEntry] = []
            let outcome = MisheardWordFix.save(
                heard: "cloud", correct: " Claude ", fixingMeetingAt: current, alsoPastMeetings: false,
                meetingsDirectory: meetings, backups: backups,
                addRule: { stored += $0; return .saved(added: $0.count, conflicts: 0) },
                storedRules: { stored }
            )
            assertEqual(stored, [CustomDictionaryEntry(spoken: "cloud", replacement: "Claude")], "the trimmed rule goes to Corrections")
            assertEqual(outcome, .saved(changedMeetings: [current]), "only the open meeting is rewritten")
            assertTrue(try String(contentsOf: current, encoding: .utf8).contains("Claude based"), "the open meeting reads right")
            assertTrue(try String(contentsOf: other, encoding: .utf8).contains("the cloud."), "other meetings stay as they were")

            stored = []
            try misheardMeeting("Maple said the wiki is cloud based.").write(to: current, atomically: true, encoding: .utf8)
            let both = MisheardWordFix.save(
                heard: "cloud", correct: "Claude", fixingMeetingAt: current, alsoPastMeetings: true,
                meetingsDirectory: meetings, backups: backups,
                addRule: { stored += $0; return .saved(added: $0.count, conflicts: 0) },
                storedRules: { stored }
            )
            if case .saved(let changed) = both {
                assertEqual(Set(changed.map(\.lastPathComponent)), ["2026-09-20 Planning.md", "2026-09-21 Standup.md"], "past meetings are fixed when asked")
            } else {
                assertTrue(false, "the second save should succeed")
            }
            assertTrue(try String(contentsOf: other, encoding: .utf8).contains("the Claude."), "the other meeting is fixed")
        }
    }

    runSuite("MisheardWordFix never writes outside the meetings folder or after a refused rule") {
        withTemporaryMisheardFixDirectory { root in
            let meetings = root.appendingPathComponent("meetings", isDirectory: true)
            let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
            let backups = DictionaryPastMeetingBackupStore(root: root.appendingPathComponent("backups", isDirectory: true))
            let outside = elsewhere.appendingPathComponent("2026-09-20 Outside.md")
            let original = misheardMeeting("The cloud is up.")
            try original.write(to: outside, atomically: true, encoding: .utf8)

            var stored: [CustomDictionaryEntry] = []
            let outcome = MisheardWordFix.save(
                heard: "cloud", correct: "Claude", fixingMeetingAt: outside, alsoPastMeetings: true,
                meetingsDirectory: meetings, backups: backups,
                addRule: { stored += $0; return .saved(added: 1, conflicts: 0) }, storedRules: { stored }
            )
            assertEqual(outcome, .saved(changedMeetings: []), "a file outside the meetings folder is not a target")
            assertEqual(try String(contentsOf: outside, encoding: .utf8), original, "and it is left alone")

            let inside = meetings.appendingPathComponent("2026-09-20 Inside.md")
            try original.write(to: inside, atomically: true, encoding: .utf8)
            let conflict = MisheardWordFix.save(
                heard: "cloud", correct: "Clawed", fixingMeetingAt: inside, alsoPastMeetings: true,
                meetingsDirectory: meetings, backups: backups,
                addRule: { _ in .saved(added: 0, conflicts: 1) }, storedRules: { [] }
            )
            assertEqual(conflict, .differentSpellingExists, "an existing different spelling is reported")
            assertEqual(try String(contentsOf: inside, encoding: .utf8), original, "no transcript changes when the rule isn't saved")

            let full = MisheardWordFix.save(
                heard: "cloud", correct: "Claude", fixingMeetingAt: inside, alsoPastMeetings: false,
                meetingsDirectory: meetings, backups: backups,
                addRule: { _ in .full("full") }, storedRules: { [] }
            )
            assertEqual(full, .notSaved, "a full Corrections list saves nothing")
            assertEqual(try String(contentsOf: inside, encoding: .utf8), original, "and changes no transcript")

            var called = false
            let same = MisheardWordFix.save(
                heard: "cloud", correct: "cloud", fixingMeetingAt: inside, alsoPastMeetings: false,
                meetingsDirectory: meetings, backups: backups,
                addRule: { _ in called = true; return .saved(added: 1, conflicts: 0) }, storedRules: { [] }
            )
            assertEqual(same, .invalidWords, "an unchanged spelling is refused")
            assertFalse(called, "before anything is written")
        }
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
