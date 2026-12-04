import Foundation

func testTodayPresentation() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    calendar.firstWeekday = 1 // Sunday
    let locale = Locale(identifier: "en_US_POSIX")

    func date(_ month: Int, _ day: Int, _ hour: Int = 10, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
    }
    func sep(_ day: Int, _ hour: Int = 10, _ minute: Int = 0) -> Date {
        date(9, day, hour, minute)
    }
    let now = sep(24, 15) // Thursday, Sep 24, 2026

    runSuite("TodayRecentActivity - merge newest first and cap") {
        func item(_ kind: TodayRecentItem.Kind, _ id: String, _ at: Date) -> TodayRecentItem {
            TodayRecentItem(kind: kind, id: id, title: id, date: at, durationSeconds: nil, transcriptURL: nil)
        }
        let merged = TodayRecentActivity.merge(
            meetings: [item(.meeting, "m1", sep(24, 14)), item(.meeting, "m2", sep(23))],
            dictations: [item(.dictation, "d1", sep(24, 15)), item(.dictation, "d2", sep(24, 9))],
            limit: 3
        )
        assertEqual(merged.map(\.id), ["d1", "m1", "d2"], "interleaved by date and capped")
        assertEqual(TodayRecentActivity.merge(meetings: [], dictations: [], limit: -1).count, 0, "negative limit is safe")
    }

    runSuite("TodayRecentActivity - dictation titles") {
        assertEqual(
            TodayRecentActivity.dictationTitle(text: "  Reply to Sam\nabout the date ", fallback: "x"),
            "\u{201C}Reply to Sam about the date\u{201D}",
            "whitespace collapses and the text is quoted"
        )
        assertEqual(TodayRecentActivity.dictationTitle(text: "", fallback: " Note "), "Note", "falls back to the heading")
        assertEqual(TodayRecentActivity.dictationTitle(text: "", fallback: ""), "Dictation", "last-resort title")
        let long = TodayRecentActivity.dictationTitle(text: String(repeating: "a", count: 200), fallback: "", maxLength: 10)
        assertEqual(long, "\u{201C}aaaaaaaaaa\u{2026}\u{201D}", "long text is trimmed with an ellipsis")
    }

    runSuite("TodayCopy - durations, counts and dates") {
        assertEqual(TodayCopy.duration(minutes: 0), "0m", "zero")
        assertEqual(TodayCopy.duration(minutes: 42), "42m", "minutes only")
        assertEqual(TodayCopy.duration(minutes: 60), "1h", "whole hour")
        assertEqual(TodayCopy.duration(minutes: 108), "1h 48m", "hours and minutes")
        assertEqual(TodayCopy.duration(minutes: -5), "0m", "negative clamps")
        assertEqual(TodayCopy.count(1, singular: "meeting", plural: "meetings"), "1 meeting", "singular")
        assertEqual(TodayCopy.count(3, singular: "meeting", plural: "meetings"), "3 meetings", "plural")
        assertEqual(TodayCopy.words(1), "1 word", "one word")
        assertEqual(TodayCopy.dayNumber(for: now, calendar: calendar), "24", "day number")
        assertEqual(TodayCopy.weekdayShort(for: now, locale: locale, calendar: calendar), "Thu", "short weekday")
        assertEqual(TodayCopy.dateLine(for: now, locale: locale, calendar: calendar), "Thursday, September 24", "header date")
        assertEqual(TodayCopy.shortDate(for: now, locale: locale, calendar: calendar), "Sep 24", "short date")
    }

    runSuite("TodayWritingParser - day files and millisecond timestamps") {
        let file = """
        ---
        title: "Writing for September 24, 2026"
        capture_type: writing_day
        format_version: 1
        ---

        # Writing for September 24, 2026

        ## 10:42 AM - Pushing the launch to Thursday

        Entry ID: `writing-1`
        Captured: 2026-09-24T15:42:11.387Z
        Source app: Slack
        Bundle ID: `com.tinyspeck.slackmacgap`
        Words: 12
        Characters: 65
        Accepted words: 3

        Pushing the launch to Thursday so QA
        \\## can finish.

        ## 11:05 AM - Notes

        Entry ID: `writing-2`
        Captured: 2026-09-24T16:05:00Z
        Source app: Notes
        Words: 2
        Characters: 9
        Accepted words: 0

        two words
        """
        let entries = TodayWritingParser.entries(fromDayFile: file)
        assertEqual(entries.map(\.entryID), ["writing-1", "writing-2"], "both entries, in file order")
        assertEqual(entries.first?.appName, "Slack", "source app")
        assertEqual(entries.first?.words, 12, "words from the file")
        assertEqual(entries.first?.acceptedWords, 3, "accepted words")
        assertEqual(entries.first?.text, "Pushing the launch to Thursday so QA\n## can finish.", "body keeps lines and unescapes a heading")
        assertEqual(entries.last?.date, ISO8601DateFormatter().date(from: "2026-09-24T16:05:00Z"), "Captured without milliseconds")
    }

    runSuite("TodayClockPolicy - midnight rollover across DST") {
        assertEqual(
            TodayClockPolicy.nextMidnight(after: sep(24, 15, 30), calendar: calendar),
            sep(25, 0, 0),
            "afternoon rolls to the next local midnight"
        )
        assertFalse(
            TodayClockPolicy.needsRollover(storedDay: sep(24, 10, 1), now: sep(24, 16, 45), calendar: calendar),
            "two times of the same local day do not roll over"
        )
        assertTrue(
            TodayClockPolicy.needsRollover(storedDay: sep(24, 23, 59), now: sep(25, 0, 1), calendar: calendar),
            "midnight starts a new day"
        )
        assertTrue(
            TodayClockPolicy.needsRollover(storedDay: .distantPast, now: sep(24, 10), calendar: calendar),
            "a never-built snapshot always needs a refresh"
        )

        var la = Calendar(identifier: .gregorian)
        la.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let beforeSpring = la.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 1, minute: 30))!
        let sameSpringDay = la.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 4, minute: 0))!
        let afterSpring = TodayClockPolicy.nextMidnight(after: beforeSpring, calendar: la)
        assertEqual(la.component(.day, from: afterSpring), 9, "DST spring-forward still lands on the next calendar day")
        assertFalse(
            TodayClockPolicy.needsRollover(storedDay: beforeSpring, now: sameSpringDay, calendar: la),
            "spring-forward stays on the same calendar day"
        )
        assertTrue(
            TodayClockPolicy.needsRollover(storedDay: beforeSpring, now: afterSpring, calendar: la),
            "the next local midnight after DST still rolls over"
        )
    }

    runSuite("TodayClockPolicy - America/Santiago 2026-09-06 DST midnight skip") {
        var santiago = Calendar(identifier: .gregorian)
        santiago.timeZone = TimeZone(identifier: "America/Santiago")!

        func scl(_ day: Int, _ hour: Int = 12, _ minute: Int = 0) -> Date {
            santiago.date(from: DateComponents(year: 2026, month: 9, day: day, hour: hour, minute: minute))!
        }

        // On 2026-09-06 in America/Santiago, midnight 00:00 is skipped and startOfDay is 01:00.
        let dstDayNow = scl(6, 15)
        let dstStart = santiago.startOfDay(for: dstDayNow)
        assertEqual(santiago.component(.hour, from: dstStart), 1, "Santiago 2026-09-06 skips 00:00 and starts at 01:00")
        assertEqual(
            TodayClockPolicy.startOfDay(addingDays: -1, to: dstStart, calendar: santiago),
            santiago.startOfDay(for: scl(5, 14)),
            "stepping back one day from Sep 6 01:00 lands on Sep 5 startOfDay"
        )

        // Next midnight after Sep 6 (01:00) must be Sep 7 00:00, not 01:00.
        let sep7Midnight = TodayClockPolicy.nextMidnight(after: dstDayNow, calendar: santiago)
        assertEqual(santiago.component(.day, from: sep7Midnight), 7, "nextMidnight lands on Sep 7")
        assertEqual(santiago.component(.hour, from: sep7Midnight), 0, "nextMidnight lands at 00:00 on Sep 7")
        assertEqual(
            TodayClockPolicy.startOfDay(addingDays: -1, to: santiago.startOfDay(for: scl(7, 15)), calendar: santiago),
            dstStart,
            "stepping back one day from Sep 7 lands on Sep 6 startOfDay (01:00)"
        )
    }
}
