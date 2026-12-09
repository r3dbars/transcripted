// SpeakerLibraryTelemetryTests.swift
// Promise: later fixes to the speaker library each send one anonymous
// `speaker_library_edited` (what kind of fix, where, and whether it fixed a
// silent name), and at most once per local day the app sends a
// `speaker_library_snapshot` of the library's shape: bucketed people counts,
// pairs that look like one person saved twice, and the voiceprint model.
// Enums and buckets only; every key survives the analytics sanitizer.

import Foundation

func testSpeakerLibraryTelemetry() {
    typealias Edit = SpeakerLibraryEditTelemetry
    typealias Snapshot = SpeakerLibrarySnapshotTelemetry
    let sam = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

    runSuite("A meeting-card fix: You is mark_as_me, another saved person reassigns, a new label in place renames") {
        assertEqual(Edit.meetingCardKind(newName: "You", targetProfileID: sam), .markAsMe)
        assertEqual(Edit.meetingCardKind(newName: " you ", targetProfileID: nil), .markAsMe)
        assertEqual(Edit.meetingCardKind(newName: "Grace Kim", targetProfileID: sam), .reassignVoice)
        assertEqual(Edit.meetingCardKind(newName: "Gracie Kim", targetProfileID: nil), .renamePerson,
                    "relabelling a voice in place is a rename, not a move")
        assertEqual(Edit.meetingCardKind(newName: "Dana Park", targetProfileID: sam, createdBySave: [sam]), .renamePerson,
                    "an unlinked voice enrolled by this very save is renamed, not moved")
    }

    runSuite("A fixed voice was auto-labeled only when the transcript says it was named silently") {
        let silent = [Edit.AutoLabeledVoice(profileID: sam, channel: "system")]
        assertTrue(Edit.wasAutoLabeled(profileID: sam, channel: "system", autoLabeled: silent))
        assertTrue(Edit.wasAutoLabeled(profileID: sam, channel: nil, autoLabeled: silent), "an older row without a channel")
        assertFalse(Edit.wasAutoLabeled(profileID: sam, channel: "mic", autoLabeled: silent))
        assertFalse(Edit.wasAutoLabeled(profileID: nil, channel: "system", autoLabeled: silent), "no saved profile, never silent")
        assertFalse(Edit.wasAutoLabeled(profileID: UUID(), channel: "system", autoLabeled: silent))
    }

    runSuite("speaker_library_edited is one event with enum values that survive the sanitizer") {
        var sent: [(String, [String: String])] = []
        Edit.track(.reassignVoice, surface: .meetingCard, wasAutoLabeled: true) { sent.append(($0, $1)) }
        assertEqual(sent.count, 1)
        assertEqual(sent.first?.0, "speaker_library_edited")
        let props = sent.first?.1 ?? [:]
        assertEqual(props, ["edit_kind": "reassign_voice", "surface": "meeting_card", "was_auto_labeled": "true"])
        assertEqual(Edit.properties(kind: .deletePerson, surface: .speakersPage, wasAutoLabeled: nil)["was_auto_labeled"], "unknown")
        assertEqual(Edit.Kind.allCases.map(\.rawValue), [
            "rename_person", "merge_people", "unmerge_people", "delete_person", "reassign_voice", "mark_as_me", "not_a_person",
        ])
        let policy = AnalyticsEventPolicy.policy(forEvent: "speaker_library_edited")
        assertEqual(policy?.allowedProperties, Set(props.keys))
        assertEqual(AnalyticsPayloadSanitizer.sanitizeProperties(props, allowedKeys: policy?.allowedProperties ?? []), props)
    }

    runSuite("Library snapshot buckets") {
        assertEqual([0, 1, 4, 5, 9, 10, 24, 25, 49, 50, 99, 100, 900].map(Snapshot.peopleBucket),
                    ["0", "1_4", "1_4", "5_9", "5_9", "10_24", "10_24", "25_49", "25_49", "50_99", "50_99", "100_plus", "100_plus"])
        assertEqual([0, 1, 2, 4, 5, 9, 10, 60].map(Snapshot.pairsBucket),
                    ["0", "1", "2_4", "2_4", "5_9", "5_9", "10_plus", "10_plus"])
    }

    func person(named: Bool, disputed: Bool = false, confirmed: Int = 0, heard: Int = 3,
                print: [Float] = [0, 0, 1]) -> Snapshot.Person {
        Snapshot.Person(named: named, disputed: disputed, confirmedMeetings: confirmed, meetingsHeard: heard, voiceprint: print)
    }

    runSuite("Duplicates are counted at the silent-naming bar, not the looser separation bar") {
        let bar = 0.92
        // Different people often score 0.6-0.8 against each other; that is not a duplicate.
        let grace: [Float] = [1, 0, 0], graceAgain: [Float] = [0.99, 0.05, 0], lookalike: [Float] = [0.7, 0.71, 0]
        let people = [
            person(named: true, print: grace),
            person(named: true, print: graceAgain),                      // Grace saved twice
            person(named: true, print: lookalike),                       // similar, not the same
            person(named: false, print: [0.98, 0.1, 0]),                 // an unnamed voice of Grace's
            person(named: false, print: [0, 0, 1]),                      // a stranger
            person(named: false, print: [0, 1, 0]),
        ]
        assertEqual(Snapshot.duplicatePeople(people, bar: bar), 1)
        assertEqual(Snapshot.unlabeledMatchingKnown(people, bar: bar), 1, "a known person saved again as a stranger")
        assertEqual(Snapshot.duplicatePeople(people, bar: 0.6), 3, "at the old 0.6 bar lookalikes counted too")
        let offAverage = [person(named: true, print: [0.6, 0.8, 0]), person(named: false, print: [1, 0, 0])]
        assertEqual(Snapshot.unlabeledMatchingKnown(offAverage, bar: bar), 0, "average voiceprints only (plain cosine 0.6)")
        assertEqual(Snapshot.duplicatePeople([person(named: true, print: [1, 0]), person(named: true, print: [1, 0, 0])], bar: bar), 0,
                    "different voiceprint sizes never pair")
    }

    runSuite("The library snapshot: whole payload, outcome reads only for people who could be auto-ready") {
        let people = [
            person(named: true, confirmed: 6, print: [1, 0, 0]),
            person(named: true, disputed: true, confirmed: 9, print: [0.99, 0.05, 0]),
            person(named: true, confirmed: 1, print: [0, 1, 0]),
            person(named: false, heard: 1, print: [0.98, 0.1, 0]),
            person(named: false, heard: 1),
            person(named: false, heard: 4, print: [0, 0.2, 1]),
        ]
        var asked: [Int] = []
        let props = Snapshot.properties(people: people, bar: 0.92, model: "redimnet2", requiredConfirmations: 5) { index in
            asked.append(index)
            return true
        }
        assertEqual(asked, [0], "only a named, undisputed person at the confirmation count is looked up")
        assertEqual(props, [
            "people_total": "5_9",
            "people_labeled": "1_4",
            "people_auto_ready": "1_4",
            "people_disputed": "1_4",
            "people_heard_once": "1_4",
            "duplicate_people": "1",
            "unlabeled_matching_known": "1",
            "voiceprint_model": "redimnet2",
        ])
        let policy = AnalyticsEventPolicy.policy(forEvent: "speaker_library_snapshot")
        assertEqual(policy?.allowedProperties, Set((props ?? [:]).keys))
        assertEqual(AnalyticsPayloadSanitizer.sanitizeProperties(props ?? [:], allowedKeys: policy?.allowedProperties ?? []), props ?? [:])
        assertEqual(Snapshot.modelValue(nil), "unknown")
        assertEqual(Snapshot.modelValue(.weSpeaker), "wespeaker")
        for model in SpeakerVoiceprintSelection.Model.allCases {
            assertTrue(SpeakerAccuracyAnalyticsValues.voiceprintModels.contains(Snapshot.modelValue(model)),
                       "\(model.rawValue) is an allowed voiceprint_model value")
        }
    }

    runSuite("An unreadable library waits; an open empty one sends nothing and uses up the day") {
        assertEqual(Snapshot.outcome(readable: false, properties: nil), .notReady)
        assertEqual(Snapshot.outcome(readable: false, properties: ["people_total": "1_4"]), .notReady)
        assertEqual(Snapshot.outcome(readable: true, properties: nil), .nothingToday)
        assertEqual(Snapshot.outcome(readable: true, properties: ["people_total": "1_4"]), .send(["people_total": "1_4"]))
    }

    runSuite("An empty or unreadable library sends nothing; past the cap the heavy reads are skipped") {
        assertNil(Snapshot.properties(people: [], bar: 0.92, model: "unknown") { _ in true },
                  "a closed database reads empty: not a zero snapshot")
        var reads = 0
        let many = (0...Snapshot.workCap).map { _ in person(named: true, confirmed: 9, print: [1, 0, 0]) }
        let props = Snapshot.properties(people: many, bar: 0.92, model: "wespeaker") { _ in reads += 1; return true }
        assertEqual(reads, 0)
        assertEqual(props?["people_auto_ready"], "skipped")
        assertEqual(props?["duplicate_people"], "skipped")
        assertEqual(props?["unlabeled_matching_known"], "skipped")
        assertEqual(props?["people_total"], "100_plus")
    }

    runSuite("A daily task sends at most once per local day, retries when not ready, and never while analytics is off") {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var _now: Date
            private var _sent: [[String: String]] = []
            var allowed = true
            var ready = true
            var empty = false
            init(_ now: Date) { _now = now }
            var now: Date {
                get { lock.lock(); defer { lock.unlock() }; return _now }
                set { lock.lock(); _now = newValue; lock.unlock() }
            }
            var sent: [[String: String]] { lock.lock(); defer { lock.unlock() }; return _sent }
            func record(_ value: [String: String]) { lock.lock(); _sent.append(value); lock.unlock() }
        }
        let calendar = Calendar(identifier: .gregorian)
        let noon = calendar.date(from: DateComponents(timeZone: .current, year: 2026, month: 11, day: 30, hour: 12))!
        let box = Box(noon)
        let suite = "SpeakerLibraryTelemetryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let queue = DispatchQueue(label: "SpeakerLibraryTelemetryTests.daily")
        let tasks = AnalyticsDailyTasks(
            userDefaults: defaults, currentDate: { box.now }, calendar: calendar, workQueue: queue,
            isAllowed: { box.allowed }
        )
        tasks.register(AnalyticsDailyTasks.DailyTask(
            storageKey: Snapshot.storageKey,
            build: { box.empty ? .nothingToday : box.ready ? .send(["people_total": "1_4"]) : .notReady },
            send: { box.record($0) }
        ))
        func tick() { tasks.runDue(); queue.sync {} }

        tick()
        tick()
        assertEqual(box.sent.count, 1, "two ticks on one day send one snapshot")
        box.now = calendar.date(byAdding: .hour, value: 11, to: noon)!
        tick()
        assertEqual(box.sent.count, 1, "still the same local day at 23:00")

        box.now = calendar.date(byAdding: .day, value: 1, to: noon)!
        box.ready = false
        tick()
        assertEqual(box.sent.count, 1, "not ready (voices moving to a new model, or nothing to read): nothing sent")
        assertTrue(tasks.runDue(), "a not-ready task stays unsettled, so the reporter keeps ticking")
        queue.sync {}
        box.ready = true
        tick()
        assertEqual(box.sent.count, 2, "the day wasn't used up, so the next tick sends")
        assertFalse(tasks.runDue(), "sent for the day: nothing left to tick for")

        box.now = calendar.date(byAdding: .day, value: 2, to: noon)!
        box.allowed = false
        tick()
        assertEqual(box.sent.count, 2, "analytics off or no API key: nothing")
        assertFalse(tasks.runDue(), "analytics off: no reason to keep ticking")
        box.allowed = true
        tick()
        assertEqual(box.sent.count, 3)
        box.now = calendar.date(byAdding: .day, value: 3, to: noon)!
        box.empty = true
        tick()
        box.empty = false
        tick()
        assertEqual(box.sent.count, 3, "an open, empty library sends nothing and isn't read again that day")
        assertEqual(defaults.string(forKey: Snapshot.storageKey), UsageHealthStore.dayKey(box.now, calendar: calendar),
                    "only the last sent day is stored")
    }
}
