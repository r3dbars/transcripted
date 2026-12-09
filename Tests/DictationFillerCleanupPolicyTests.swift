import Foundation

func testDictationFillerCleanupPolicy() {
    runSuite("DictationFillerCleanupPolicy collapses whole runs with case and boundaries preserved") {
        let cases: [(String, String, Int)] = [
            ("i I i I", "i", 3),
            ("I\tI  i feel ready", "I feel ready", 2),
            ("I I, I I", "I, I", 2),
            ("I I\nI I", "I \nI", 2),
            ("I I_item I I9 I Î", "I I_item I I9 I Î.", 0),
            ("👋 I I café", "👋 I café", 1)
        ]
        for (input, output, count) in cases {
            let result = DictationFillerCleanupPolicy.clean(input)
            assertEqual(result.text, output, "duplicate runs must preserve text boundaries")
            assertEqual(result.removedCount, count, "count every removed word")
        }
        let longRun = DictationFillerCleanupPolicy.clean(Array(repeating: "I", count: 2_000).joined(separator: " "))
        assertEqual(longRun.text, "I", "long run must collapse completely")
        assertEqual(longRun.removedCount, 1_999, "long run removal count must remain exact")
    }

    runSuite("DictationFillerCleanupPolicy removes clear spoken fillers") {
        let cleaned = DictationFillerCleanupPolicy.clean("Um, okay, I I think we should ship this uh today")

        assertEqual(
            cleaned.text,
            "I think we should ship this today.",
            "cleanup should remove fillers, trim a leading opener, collapse duplicates, and add final punctuation"
        )
        assertTrue(cleaned.changed, "cleanup should report that it changed the text")
        assertEqual(cleaned.removedCount, 4, "cleanup should count removed fillers/openers/duplicates")
    }

    runSuite("DictationFillerCleanupPolicy preserves already clean text") {
        let cleaned = DictationFillerCleanupPolicy.clean("I think we should ship this today.")

        assertEqual(cleaned.text, "I think we should ship this today.", "clean text should pass through")
        assertFalse(cleaned.changed, "unchanged text should not report cleanup")
        assertEqual(cleaned.removedCount, 0, "unchanged text should not report removed items")
    }

    runSuite("DictationFillerCleanupPolicy keeps short opener-only notes") {
        let cleaned = DictationFillerCleanupPolicy.clean("Okay good")

        assertEqual(cleaned.text, "Okay good", "short notes should not lose meaningful openers")
        assertFalse(cleaned.changed, "short opener-only notes should not report cleanup")
    }

    runSuite("DictationFillerCleanupPolicy avoids URLs and code-ish punctuation") {
        let cleaned = DictationFillerCleanupPolicy.clean("open https://transcripted.app/download um now")

        assertEqual(
            cleaned.text,
            "Open https://transcripted.app/download now",
            "cleanup may remove clear filler and capitalize sentence starts without adding sentence punctuation to URLs"
        )
    }

    runSuite("DictationFillerCleanupPolicy preserves filler-looking URL and path segments") {
        let url = DictationFillerCleanupPolicy.clean("open https://example.com/er now")
        let filePath = DictationFillerCleanupPolicy.clean("save this under /tmp/um-notes today")

        assertEqual(url.text, "Open https://example.com/er now", "URL path segment should not be removed")
        assertEqual(filePath.text, "Save this under /tmp/um-notes today", "file path segment should not be removed")
    }

    runSuite("DictationFillerCleanupPolicy keeps meaningful leading words") {
        let soFar = DictationFillerCleanupPolicy.clean("So far we have shipped two builds")
        let wellWater = DictationFillerCleanupPolicy.clean("Well water should be tested today")

        assertEqual(soFar.text, "So far we have shipped two builds.", "leading 'so' should survive without opener punctuation")
        assertEqual(wellWater.text, "Well water should be tested today.", "leading 'well' should survive without opener punctuation")
    }

    runSuite("DictationFillerCleanupPolicy keeps acronyms and valid repeated words") {
        let acronym = DictationFillerCleanupPolicy.clean("send this to ER before noon")
        let repeatedThat = DictationFillerCleanupPolicy.clean("the issue is that that policy still applies")
        let repeatedHad = DictationFillerCleanupPolicy.clean("we had had enough context")

        assertEqual(acronym.text, "Send this to ER before noon.", "uppercase acronym should not be treated as filler")
        assertEqual(repeatedThat.text, "The issue is that that policy still applies.", "valid repeated 'that' should survive")
        assertEqual(repeatedHad.text, "We had had enough context", "valid repeated 'had' should survive")
    }

    runSuite("DictationFillerCleanupPolicy does not collapse emphasized punctuation") {
        let cleaned = DictationFillerCleanupPolicy.clean("This is very, very important.")

        assertEqual(cleaned.text, "This is very, very important.", "comma-separated emphasis should survive")
        assertFalse(cleaned.changed, "emphasis should not count as cleanup")
    }

    runSuite("DictationFillerCleanupPolicy keeps 'um' and 'er' where they are real words") {
        let cases: [(String, String)] = [
            ("Er kommt morgen um drei Uhr zum Treffen.", "German 'er' (he) and 'um' (at) stay"),
            ("Ik heb er vandaag geen zin in.", "Dutch 'er' (there) stays"),
            ("Vou comprar um carro novo amanhã de manhã.", "Portuguese 'um' (a) stays"),
            ("Hun er hjemme nu og venter på os.", "Danish 'er' (is) stays"),
        ]
        for (input, message) in cases {
            assertEqual(DictationFillerCleanupPolicy.clean(input).text, input, message)
        }
        assertEqual(
            DictationFillerCleanupPolicy.clean("Er kommt uh morgen um drei Uhr zum Treffen.").text,
            "Er kommt morgen um drei Uhr zum Treffen.",
            "'uh' is a filler in any language"
        )
        assertEqual(
            DictationFillerCleanupPolicy.clean("er, can you send me the deck?").text,
            "Can you send me the deck?",
            "English 'er' still goes"
        )
    }

    runSuite("DictationFillerCleanupPolicy keeps paired answers whole") {
        assertEqual(DictationFillerCleanupPolicy.clean("Uh-huh, sounds good").text, "Uh-huh, sounds good", "uh-huh is a yes")
        assertEqual(DictationFillerCleanupPolicy.clean("uh-oh the build broke").text, "Uh-oh the build broke", "uh-oh stays")
        assertEqual(DictationFillerCleanupPolicy.clean("uh huh that works").text, "Uh huh that works", "spaced uh huh stays")
        assertEqual(DictationFillerCleanupPolicy.clean("Uh oh, the build broke").text, "Uh oh, the build broke", "spaced uh oh stays")
        assertEqual(DictationFillerCleanupPolicy.clean("mm hmm, ship it").text, "Mm hmm, ship it", "mm hmm stays")
    }

    runSuite("DictationFillerCleanupPolicy leaves no orphan punctuation") {
        for take in ["Uh.", "Hmm?", "um.", "Uh!"] {
            let cleaned = DictationFillerCleanupPolicy.clean(take)
            assertEqual(cleaned.text, "", "\(take) is no speech, not a lone mark")
            assertTrue(cleaned.removedCount > 0, "\(take) counts its filler")
        }
        assertEqual(
            DictationFillerCleanupPolicy.clean("I think we should ship this today. Um.").text,
            "I think we should ship this today.",
            "a trailing filler sentence takes its period with it"
        )
        assertEqual(
            DictationFillerCleanupPolicy.clean("Is the build ready? Uh? Let me check the logs.").text,
            "Is the build ready? Let me check the logs.",
            "a filler sentence mid-take takes its mark with it"
        )
        assertEqual(DictationFillerCleanupPolicy.clean("...").text, "...", "text without fillers is left alone")
    }

    runSuite("DictationFillerCleanupPolicy can reduce filler-only dictation to empty") {
        let cleaned = DictationFillerCleanupPolicy.clean("um uh ah")

        assertEqual(cleaned.text, "", "filler-only dictation should become empty so existing no-speech handling can run")
        assertEqual(cleaned.removedCount, 3, "all clear fillers should be counted")
    }
}
