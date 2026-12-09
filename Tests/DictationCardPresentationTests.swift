// DictationCardPresentationTests.swift
// The Dictations card's metadata line and the Transcribe again rules.

import Foundation

func testDictationCardPresentation() {
    runSuite("Card length reads as plain words: seconds, minutes and seconds, then whole minutes") {
        assertEqual(DictationCardFormatting.lengthText(seconds: 16), "16 sec", "short takes are seconds")
        assertEqual(DictationCardFormatting.lengthText(seconds: 0.3), "1 sec", "a blip still reads as a length")
        assertEqual(DictationCardFormatting.lengthText(seconds: 59.4), "59 sec", "rounds to the nearest second")
        assertEqual(DictationCardFormatting.lengthText(seconds: 60), "1 min", "an even minute drops the seconds")
        assertEqual(DictationCardFormatting.lengthText(seconds: 84), "1 min 24 sec", "under five minutes shows both")
        assertEqual(DictationCardFormatting.lengthText(seconds: 1_930), "32 min", "long takes are whole minutes")
        assertEqual(DictationCardFormatting.lengthText(seconds: 3_900), "1 hr 5 min", "an hour and more shows hours")
        assertEqual(DictationCardFormatting.lengthText(seconds: 7_200), "2 hr", "even hours drop the minutes")
    }

    runSuite("Player clock is m:ss, with hours only when needed") {
        assertEqual(DictationCardFormatting.clockText(seconds: 7.9), "0:07", "the clock counts whole seconds played")
        assertEqual(DictationCardFormatting.clockText(seconds: 84), "1:24", "minutes and padded seconds")
        assertEqual(DictationCardFormatting.clockText(seconds: 3_723), "1:02:03", "hours when the take is that long")
        assertEqual(DictationCardFormatting.clockText(seconds: -3), "0:00", "never negative")
        assertEqual(DictationCardFormatting.clockText(seconds: .nan), "0:00", "a bad duration reads as zero")
    }

    runSuite("Card metadata reads length, time, words, app, then any delivery problem") {
        let items = DictationCardFormatting.metadata(
            time: "5:30 AM", length: 16, wordCount: 46, appName: "Claude", delivery: .pasted
        )
        assertEqual(items.map(\.text), ["16 sec", "5:30 AM", "46 words", "Claude"], "a pasted take has no problem note")
        assertEqual(items.map(\.kind), [.length, .time, .words, .app], "kinds follow the same order")
        assertEqual(
            DictationCardFormatting.accessibilitySummary(items),
            "16 sec, 5:30 AM, 46 words, Claude",
            "VoiceOver reads the whole bar"
        )
        assertEqual(
            items.filter(\.collapsesWhilePlaying).map(\.kind),
            [.length, .app],
            "length and app step aside while the player is open"
        )
    }

    runSuite("Card metadata leaves out what it doesn't know") {
        let items = DictationCardFormatting.metadata(
            time: "9:41 PM", length: nil, wordCount: 1, appName: "Unknown", delivery: .pasted
        )
        assertEqual(items.map(\.text), ["9:41 PM", "1 word"], "no length until it's read, no made-up app")
        let blankApp = DictationCardFormatting.metadata(
            time: "9:41 PM", length: 0, wordCount: 2, appName: "  ", delivery: .pasted
        )
        assertEqual(blankApp.map(\.text), ["9:41 PM", "2 words"], "a zero length and a blank app are left out")
    }

    runSuite("Delivery problems show in the bar without claiming a destination") {
        assertNil(DictationCardFormatting.deliveryProblem(.pasted), "pasted takes have no problem")
        assertEqual(DictationCardFormatting.deliveryProblem(.copied), "copied, not pasted", "copied takes say so")
        assertEqual(DictationCardFormatting.deliveryProblem(.failed), "saved only", "failed paste-back still says the Markdown was saved")
        assertEqual(DictationCardFormatting.deliveryProblem(.savedWithoutPaste), "saved only", "capped takes were only saved")
        let items = DictationCardFormatting.metadata(
            time: "4:41 AM", length: 41, wordCount: 94, appName: "Mail", delivery: .copied
        )
        assertEqual(items.last, DictationCardFormatting.MetadataItem(kind: .problem, text: "copied, not pasted"),
                    "the problem note comes last")
        assertFalse(items.last?.collapsesWhilePlaying ?? true, "the problem note stays visible while playing")
    }

    runSuite("Transcribe again shows only with kept audio and follows the saved-audio busy rules") {
        typealias Policy = DictationTranscribeAgainPolicy
        let hidden = Policy.availability(entryID: "a", hasAudio: false, runningEntryID: nil, globalUnavailableReason: nil)
        assertEqual(hidden, .hidden, "no kept audio hides the item")
        assertNil(Policy.menuTitle(for: hidden), "a hidden item has no title")

        let ready = Policy.availability(entryID: "a", hasAudio: true, runningEntryID: nil, globalUnavailableReason: nil)
        assertEqual(ready, .available, "kept audio and nothing busy means available")
        assertEqual(Policy.menuTitle(for: ready), "Transcribe again", "plain title when it can run")
        assertTrue(Policy.isEnabled(ready), "available is enabled")

        let dictating = Policy.availability(
            entryID: "a", hasAudio: true, runningEntryID: nil,
            globalUnavailableReason: SavedMeetingRetranscriptionAvailabilityPolicy.dictationActiveReason
        )
        assertFalse(Policy.isEnabled(dictating), "a live dictation blocks it")
        assertEqual(Policy.menuTitle(for: dictating), "Transcribe again (after this dictation)", "the title says when it'll work")

        let loading = Policy.availability(
            entryID: "a", hasAudio: true, runningEntryID: nil,
            globalUnavailableReason: SavedMeetingRetranscriptionAvailabilityPolicy.preparingModelsReason
        )
        assertEqual(Policy.menuTitle(for: loading), "Transcribe again (once models load)", "loading models blocks it")

        let recording = Policy.availability(
            entryID: "a", hasAudio: true, runningEntryID: nil,
            globalUnavailableReason: SavedMeetingRetranscriptionAvailabilityPolicy.meetingRecordingReason
        )
        assertEqual(Policy.menuTitle(for: recording), "Transcribe again (after this recording)", "a recording meeting blocks it")
    }

    runSuite("A Transcribe again failure offers Try again only when another run could work") {
        typealias Policy = DictationTranscribeAgainPolicy
        assertFalse(Policy.missingAudio.canRetry, "audio that aged out won't come back")
        assertFalse(Policy.failure(for: DictationRetranscription.Failure.unreadableAudio).canRetry, "unreadable audio stays unreadable")
        assertFalse(Policy.failure(for: DictationRetranscription.Failure.missingEntryID).canRetry, "an old entry never gets an ID")
        assertFalse(
            Policy.failure(for: DictationEntryTextRewrite.RewriteError.entryNotFound).canRetry,
            "a deleted entry can't be rewritten"
        )
        assertEqual(
            Policy.failure(for: DictationEntryTextRewrite.RewriteError.entryNotFound).message,
            "This dictation changed or was deleted while it was being transcribed again, so nothing was saved."
        )
        assertTrue(Policy.failure(for: DictationRetranscription.Failure.noWords).canRetry, "the model may hear words next time")
        let other = Policy.failure(for: CocoaError(.fileReadUnknown))
        assertTrue(other.canRetry, "an unexpected failure may pass")
        assertEqual(other.message, "Transcripted couldn't transcribe this dictation again. The original text was kept.")
    }

    runSuite("Transcribe again runs one dictation at a time") {
        typealias Policy = DictationTranscribeAgainPolicy
        let this = Policy.availability(entryID: "a", hasAudio: true, runningEntryID: "a", globalUnavailableReason: nil)
        assertEqual(this, .running, "the running entry says it's running")
        assertFalse(Policy.isEnabled(this), "it can't be started twice")
        assertEqual(Policy.menuTitle(for: this), "Transcribing again\u{2026}", "running title")

        let other = Policy.availability(entryID: "b", hasAudio: true, runningEntryID: "a", globalUnavailableReason: nil)
        assertFalse(Policy.isEnabled(other), "another entry waits")
        assertEqual(Policy.menuTitle(for: other), "Transcribe again (after the current one)", "and says why")
    }

    runSuite("Find dictations matches every word against the text, app, and date") {
        func entry(_ text: String, app: String, daysAgo: Int = 0) -> SavedDictationEntry {
            SavedDictationEntry(
                url: URL(fileURLWithPath: "/nonexistent/Dictations_fixture.md"),
                entryID: text,
                title: "Dictation",
                text: text,
                createdAt: Date(timeIntervalSince1970: 1_800_000_000 - Double(daysAgo) * 86_400),
                delivery: .pasted,
                sourceAppName: app,
                sourceAppBundleID: nil
            )
        }
        let entries = [
            entry("Ship the onboarding fix first", app: "Slack"),
            entry("Thanks, I'll review it tomorrow", app: "Mail", daysAgo: 1),
            entry("Notes for the design review", app: "Unknown", daysAgo: 2),
        ]
        assertEqual(DictationSearch.matches(entries, query: "review").map(\.text),
                    ["Thanks, I'll review it tomorrow", "Notes for the design review"], "text matches, order kept")
        assertEqual(DictationSearch.matches(entries, query: "slack ONBOARDING").map(\.text),
                    ["Ship the onboarding fix first"], "every word must match, across text and app, any case")
        assertEqual(DictationSearch.matches(entries, query: "unknown").count, 0, "a missing app name isn't searchable")
        assertEqual(DictationSearch.matches(entries, query: "  ").count, 3, "a blank query matches everything")
        assertFalse(DictationSearch.isActive(query: " \n"), "whitespace isn't a search")
        assertTrue(DictationSearch.isActive(query: "mail"), "a word is")
        assertEqual(DictationSearch.emptyMessage(isSearchPassRunning: true), "Searching all dictations\u{2026}",
                    "doesn't claim none while looking")
        assertEqual(DictationSearch.emptyMessage(isSearchPassRunning: false), "No dictations match your search.",
                    "says none once it has looked")
    }

    runSuite("Dictations day headers show the year for older days and move on at midnight") {
        let pacific = TimeZone(identifier: "America/Los_Angeles")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = pacific
        func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
        }
        func entry(_ text: String, _ date: Date) -> SavedDictationEntry {
            SavedDictationEntry(
                url: URL(fileURLWithPath: "/nonexistent/Dictations_fixture.md"),
                entryID: text,
                title: "Dictation",
                text: text,
                createdAt: date,
                delivery: .pasted,
                sourceAppName: "Notes",
                sourceAppBundleID: nil
            )
        }
        func clock(_ now: Date) -> MeetingsPageClock {
            MeetingsPageClock(now: now, locale: Locale(identifier: "en_US"), timeZone: pacific)
        }
        let entries = [
            entry("Book the venue", at(2026, 12, 9, 9)),
            entry("Reply to the landlord", at(2026, 12, 8, 17)),
            entry("Draft the agenda", at(2026, 11, 16, 10)),
            entry("Send the invoice", at(2024, 12, 9, 11)),
            entry("Order the cake", at(2019, 12, 9, 15)),
        ]

        let evening = DictationsPageSections.sections(entries, clock: clock(at(2026, 12, 9, 22)))
        assertEqual(
            evening.map(\.label),
            ["Today", "Yesterday", "Monday, Nov 16", "Monday, Dec 9, 2024", "Monday, Dec 9, 2019"],
            "two Dec 9s from different years never read the same"
        )
        assertEqual(evening.map { $0.items.map(\.text) }.flatMap { $0 }, entries.map(\.text), "order kept")

        let pastMidnight = DictationsPageSections.sections(entries, clock: clock(at(2026, 12, 10, 0, 5)))
        assertEqual(Array(pastMidnight.map(\.label).prefix(2)), ["Yesterday", "Tuesday, Dec 8"],
                    "a clock refreshed after midnight moves Today on")
    }
}
