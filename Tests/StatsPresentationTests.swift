import Foundation

func testStatsPresentation() {
    var la = Calendar(identifier: .gregorian)
    la.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    la.firstWeekday = 1 // Sunday
    let locale = Locale(identifier: "en_US_POSIX")

    func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 10, calendar: Calendar = la) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }
    func sep(_ day: Int, _ hour: Int = 10) -> Date { at(2026, 9, day, hour) }
    func dayKey(_ date: Date, _ calendar: Calendar = la) -> Date { calendar.startOfDay(for: date) }
    func dictation(_ date: Date, entries: Int = 1, words: Int) -> TodayDictationDayFact {
        TodayDictationDayFact(day: dayKey(date), entries: entries, words: words)
    }
    let now = sep(24, 15) // Thursday, Sep 24, 2026

    func build(
        meetings: [TodayMeetingFact] = [],
        dictation: [TodayDictationDayFact] = [],
        now: Date = now,
        calendar: Calendar = la
    ) -> StatsOverview {
        StatsBuilder.build(meetings: meetings, dictationDays: dictation, now: now, calendar: calendar, locale: locale)
    }

    runSuite("StatsBuilder - dictation and meetings never mix") {
        let overview = build(
            meetings: [
                TodayMeetingFact(date: sep(24), durationSeconds: 1800),
                TodayMeetingFact(date: sep(23), durationSeconds: 3600),
                TodayMeetingFact(date: sep(22), durationSeconds: nil),
            ],
            dictation: [
                dictation(sep(24), entries: 2, words: 100),
                dictation(sep(20), words: 50),
                dictation(at(2026, 8, 1), words: 600),
            ]
        )
        assertTrue(overview.hasAnyCapture, "a library with captures has something to show")

        let words = overview.dictation
        assertEqual(words.headline, 750, "headline is all-time words dictated, never meeting words")
        assertEqual(words.headlineUnit, "words dictated", "dictation unit")
        assertEqual(words.figures.map(\.label), ["Today", "This week", "This month", "Streak"], "figure order")
        assertEqual(words.figures.map(\.value), ["100", "150", "150", "1"], "today, Sunday-start week, September, current streak")
        assertEqual(words.figures.last?.unit, "day \u{00B7} best 1", "meeting days don't lengthen the dictation streak")
        assertEqual(words.subline.emphasis, "14 minutes", "750 words: 18.75 min typing minus 5 min speaking")
        assertEqual(words.subline.plainText, "About 14 minutes saved versus typing at 40 wpm", "time-saved line")

        let meetings = overview.meetings
        assertEqual(meetings.headline, 3, "headline is all-time meetings")
        assertEqual(meetings.streak.currentDays, 3, "Sep 22-24 meetings make a 3-day meeting streak")
        assertEqual(meetings.figures.map(\.value), ["1", "1h 30m", "1h 30m", "3"], "today count, week and month time, streak")
        assertEqual(
            meetings.subline.plainText,
            "1h 30m recorded \u{00B7} 45m on average",
            "average divides by meetings that saved a length"
        )
    }

    runSuite("StatsBuilder - short meeting averages come from seconds, not rounded minutes") {
        let twoShort = build(meetings: [
            TodayMeetingFact(date: sep(24, 9), durationSeconds: 75),
            TodayMeetingFact(date: sep(24, 11), durationSeconds: 75),
        ]).meetings
        assertEqual(twoShort.subline.plainText, "3m recorded \u{00B7} 1m on average", "two 75 s meetings average 1m, not 2m")

        let tiny = build(meetings: [TodayMeetingFact(date: sep(24), durationSeconds: 25)]).meetings
        assertEqual(tiny.subline.plainText, "< 1m recorded \u{00B7} < 1m on average", "a 25 s meeting still has a length")

        let noLengths = build(meetings: [TodayMeetingFact(date: sep(24), durationSeconds: 0)]).meetings
        assertEqual(noLengths.subline.plainText, "No recorded lengths yet", "zero-length meetings aren't averaged")
    }

    runSuite("StatsBuilder - empty library") {
        let overview = build()
        assertFalse(overview.hasAnyCapture, "nothing captured")
        assertEqual(overview.dictation.records, [], "no records")
        assertEqual(overview.dictation.heatmap.activeDays, 0, "no active days")
        assertEqual(overview.dictation.heatmap.columns.count, StatsHeatmap.weekCount, "the year still draws empty")
        assertEqual(overview.meetings.subline.plainText, "Record a call and it shows up here.", "meetings empty line")
    }

    runSuite("StatsBuilder - future-dated captures are ignored") {
        let overview = build(
            meetings: [TodayMeetingFact(date: sep(30), durationSeconds: 600)],
            dictation: [dictation(sep(24), words: 10), dictation(sep(30), words: 999)]
        )
        assertEqual(overview.dictation.headline, 10, "a day after today doesn't count")
        assertEqual(overview.meetings.headline, 0, "a meeting after today doesn't count")
    }

    runSuite("StatsBuilder.streak - yesterday grace, gaps, ties and future days") {
        let graced = StatsBuilder.streak(
            activeDays: Set([sep(23), sep(22), sep(21), sep(10), sep(11), sep(12), sep(13)].map { dayKey($0) }),
            today: now,
            calendar: la
        )
        assertEqual(graced.currentDays, 3, "nothing yet today keeps yesterday's run alive")
        assertEqual(graced.longestDays, 4, "longest run is Sep 10-13")
        assertEqual(graced.longestEndedOn, dayKey(sep(13)), "longest run ends Sep 13")

        let broken = StatsBuilder.streak(activeDays: [dayKey(sep(22))], today: now, calendar: la)
        assertEqual(broken.currentDays, 0, "a missed day breaks the streak")
        assertEqual(broken.longestDays, 1, "but the old run still counts as longest")

        let future = StatsBuilder.streak(
            activeDays: Set([sep(24), sep(25), sep(26)].map { dayKey($0) }),
            today: now,
            calendar: la
        )
        assertEqual(future.currentDays, 1, "days after today never extend the streak")
        assertEqual(future.longestDays, 1, "or the longest run")

        let tie = StatsBuilder.streak(
            activeDays: Set([sep(1), sep(2), sep(10), sep(11)].map { dayKey($0) }),
            today: now,
            calendar: la
        )
        assertEqual(tie.longestEndedOn, dayKey(sep(11)), "a tied longest run reports the most recent one")

        assertEqual(StatsBuilder.streak(activeDays: [], today: now, calendar: la), .empty, "no days, no streak")
    }

    runSuite("StatsBuilder.streak - across a year boundary") {
        let days = [at(2026, 12, 30), at(2026, 12, 31), at(2027, 1, 1), at(2027, 1, 2)].map { dayKey($0) }
        let streak = StatsBuilder.streak(activeDays: Set(days), today: at(2027, 1, 2, 20), calendar: la)
        assertEqual(streak.currentDays, 4, "Dec 30 to Jan 2 is one run")
        assertEqual(streak.longestDays, 4, "and the longest")
    }

    runSuite("StatsBuilder - streak and heatmap across Santiago's midnight-skip DST day") {
        var santiago = Calendar(identifier: .gregorian)
        santiago.timeZone = TimeZone(identifier: "America/Santiago")!
        func scl(_ day: Int, _ hour: Int = 12) -> Date { at(2026, 9, day, hour, calendar: santiago) }
        assertEqual(santiago.component(.hour, from: santiago.startOfDay(for: scl(6))), 1, "Sep 6 starts at 01:00 there")

        let overview = build(
            meetings: (4...8).map { TodayMeetingFact(date: scl($0), durationSeconds: 1800) },
            now: scl(8, 15),
            calendar: santiago
        )
        assertEqual(overview.meetings.streak.currentDays, 5, "Sep 4-8 stays one streak across the skipped midnight")

        let cells = overview.meetings.heatmap.columns.flatMap { $0 }.compactMap { $0 }
        assertEqual(Set(cells.map(\.day)).count, cells.count, "every heatmap day is distinct")
        let steps = zip(cells, cells.dropFirst()).allSatisfy { previous, next in
            TodayClockPolicy.startOfDay(addingDays: 1, to: previous.day, calendar: santiago) == next.day
        }
        assertTrue(steps, "heatmap days are consecutive calendar days, DST included")
        assertEqual(cells.first { $0.day == santiago.startOfDay(for: scl(6)) }?.count, 1, "Sep 6 has its meeting")
        assertEqual(overview.meetings.heatmap.activeDays, 5, "five active days")
    }

    runSuite("StatsBuilder - a capture lands on the local day of the calendar's time zone") {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let instant = ISO8601DateFormatter().date(from: "2026-09-24T06:00:00Z")! // LA Sep 23 23:00, Tokyo Sep 24 15:00
        let viewedAt = ISO8601DateFormatter().date(from: "2026-09-24T08:00:00Z")! // LA Sep 24 01:00, Tokyo Sep 24 17:00
        let meeting = [TodayMeetingFact(date: instant, durationSeconds: 600)]

        let inLA = build(meetings: meeting, now: viewedAt, calendar: la)
        assertEqual(inLA.meetings.figures.first?.value, "0", "in LA it was yesterday's meeting")
        assertEqual(inLA.meetings.streak.currentDays, 1, "yesterday still holds the streak")

        let inTokyo = build(meetings: meeting, now: viewedAt, calendar: tokyo)
        assertEqual(inTokyo.meetings.figures.first?.value, "1", "in Tokyo it was today's meeting")
    }

    runSuite("StatsHeatmap - 53 weeks ending this week, rows follow the first weekday") {
        let heatmap = build(dictation: [dictation(sep(24), words: 5)]).dictation.heatmap
        assertEqual(heatmap.columns.count, 53, "53 week columns")
        assertTrue(heatmap.columns.allSatisfy { $0.count == 7 }, "seven days per column")
        let first = heatmap.cell(column: 0, row: 0)
        assertEqual(first?.day, dayKey(at(2025, 9, 21)), "starts the Sunday 52 weeks before this week's")
        assertEqual(heatmap.cell(column: 52, row: 4)?.isToday, true, "today is Thursday in the last column")
        assertEqual(heatmap.cell(column: 52, row: 4)?.level, 4, "the only active day is the busiest")
        assertNil(heatmap.cell(column: 52, row: 5), "tomorrow isn't drawn")
        assertEqual(heatmap.columns.flatMap { $0 }.compactMap { $0 }.count, 52 * 7 + 5, "every day up to today")
        assertEqual(heatmap.weekdayLabels, ["", "Mon", "", "Wed", "", "Fri", ""], "every other row is labeled")
        assertTrue(heatmap.monthLabels.allSatisfy { $0.column <= StatsHeatmap.weekCount - 3 }, "no label hangs off the right edge")
        assertTrue(heatmap.monthLabels.contains { $0.title == "Oct" }, "months are labeled")
        let gaps = zip(heatmap.monthLabels, heatmap.monthLabels.dropFirst()).map { $1.column - $0.column }
        assertTrue(gaps.allSatisfy { $0 >= 3 }, "labels never crowd each other")

        var mondayFirst = la
        mondayFirst.firstWeekday = 2
        let monday = build(dictation: [dictation(sep(24), words: 5)], calendar: mondayFirst).dictation.heatmap
        assertEqual(mondayFirst.component(.weekday, from: monday.cell(column: 0, row: 0)!.day), 2, "Monday-first calendars start rows on Monday")
        assertEqual(monday.cell(column: 52, row: 3)?.isToday, true, "Thursday is row 3 when weeks start Monday")
    }

    runSuite("StatsBuilder.levels - quartiles, with the busiest day always darkest") {
        let level = StatsBuilder.levels(for: [0, 10, 20, 30, 40, 100])
        assertEqual([0, 10, 20, 30, 40, 50, 100].map(level), [0, 1, 1, 2, 3, 4, 4], "quartile cut points 20 / 30 / 40")
        assertEqual(StatsBuilder.levels(for: [5])(5), 4, "a single active day is darkest")
        assertEqual(StatsBuilder.levels(for: [0, 0])(0), 0, "nothing active, nothing shaded")

        let noLength = build(meetings: [TodayMeetingFact(date: sep(24), durationSeconds: nil)]).meetings.heatmap
        assertEqual(noLength.cell(column: 52, row: 4)?.level, 4, "a meeting with no saved length still shades its day")
    }

    runSuite("StatsTimeSaved - 40 wpm typing versus 150 wpm speaking") {
        assertEqual(StatsTimeSaved.minutesSaved(words: 600), 11, "600 words: 15 min typing, 4 min speaking")
        assertEqual(StatsTimeSaved.minutesSaved(words: -5), 0, "negative clamps")
        assertEqual(StatsTimeSaved.copy(minutes: 0.4), "under a minute", "tiny")
        assertEqual(StatsTimeSaved.copy(minutes: 1), "1 minute", "singular")
        assertEqual(StatsTimeSaved.copy(minutes: 72), "1h 12m", "under ten hours")
        assertEqual(StatsTimeSaved.copy(minutes: 9_420), "157 hours", "long totals in whole hours")
    }

    runSuite("StatsBuilder - personal records with dates") {
        let overview = build(
            meetings: [
                TodayMeetingFact(date: at(2025, 11, 3, 9), durationSeconds: 60),
                TodayMeetingFact(date: at(2025, 11, 3, 11), durationSeconds: 60),
                TodayMeetingFact(date: at(2025, 11, 3, 14), durationSeconds: 60),
                TodayMeetingFact(date: sep(10), durationSeconds: 7_200),
            ],
            dictation: [
                dictation(at(2026, 8, 3), words: 300),
                dictation(at(2026, 8, 4), words: 300),
                dictation(sep(1), words: 500),
                dictation(sep(2), words: 500),
            ]
        )
        assertEqual(
            overview.dictation.records,
            [
                StatsRecord(title: "Most words in a day", value: "500 words", detail: "Sep 2"),
                StatsRecord(title: "Longest streak", value: "2 days", detail: "Sep 2"),
                // Digit grouping follows the test machine's locale.
                StatsRecord(title: "Best week", value: TodayCopy.words(1_000), detail: "Aug 30"),
                StatsRecord(title: "Best month", value: TodayCopy.words(1_000), detail: "Sep"),
            ],
            "ties go to the most recent day; weeks start Sunday"
        )
        assertEqual(
            overview.meetings.records,
            [
                StatsRecord(title: "Longest meeting", value: "2h", detail: "Sep 10"),
                StatsRecord(title: "Most in a day", value: "3 meetings", detail: "Nov 2025"),
                StatsRecord(title: "Busiest week", value: "2h", detail: "Sep 6"),
            ],
            "older records show month and year; a one-day streak isn't a record"
        )
    }

    runSuite("StatsCopy - heatmap tooltips") {
        let words = StatsHeatmapCell(day: dayKey(sep(14)), value: 412, count: 3, level: 2, isToday: false)
        assertEqual(StatsCopy.tooltip(words, stream: .dictation, locale: locale, calendar: la), "Mon, Sep 14 \u{00B7} 412 words", "dictation day")
        let quiet = StatsHeatmapCell(day: dayKey(sep(15)), value: 0, count: 0, level: 0, isToday: false)
        assertEqual(StatsCopy.tooltip(quiet, stream: .dictation, locale: locale, calendar: la), "Tue, Sep 15 \u{00B7} No dictation", "empty dictation day")
        assertEqual(StatsCopy.tooltip(quiet, stream: .meetings, locale: locale, calendar: la), "Tue, Sep 15 \u{00B7} No meetings", "empty meeting day")
        let calls = StatsHeatmapCell(day: dayKey(sep(15)), value: 3_900, count: 2, level: 3, isToday: false)
        assertEqual(
            StatsCopy.tooltip(calls, stream: .meetings, locale: locale, calendar: la),
            "Tue, Sep 15 \u{00B7} 2 meetings \u{00B7} 1h 5m",
            "meeting day"
        )
        assertEqual(StatsCopy.activeDays(1), "1 active day", "singular")
    }
}
