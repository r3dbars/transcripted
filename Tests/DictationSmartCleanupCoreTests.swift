import Foundation

func testDictationSmartCleanupCore() {
    runSuite("Smart cleanup router follows Policy P5 thresholds and signals") {
        let nonEnglish = DictationSmartCleanupRouter.decide(
            for: "Bonjour tout le monde comment allez vous aujourd'hui dans le bureau"
        )
        assertFalse(nonEnglish.shouldUseAI, "non-English dictation stays off AI")
        assertEqual(nonEnglish.reason, .nonEnglish, "non-English reason")

        let emptyDecision = DictationSmartCleanupRouter.decide(for: "   ")
        assertFalse(emptyDecision.shouldUseAI, "empty dictation stays off AI")
        assertEqual(emptyDecision.reason, .nonEnglish, "empty dictation fails English gate")
        assertEqual(emptyDecision.wordCount, 0, "empty word count is zero")
        assertEqual(emptyDecision.maxUnpunctuatedRun, 0, "empty run is zero")

        let shortTake = DictationSmartCleanupRouter.decide(for: "Can you check the build logs now?")
        assertFalse(shortTake.shouldUseAI, "under-8-word English take stays off AI")
        assertEqual(shortTake.reason, .tooShort, "7-word take gets tooShort")
        assertEqual(shortTake.wordCount, 7, "contraction/punctuation word count")

        let cleanShort = DictationSmartCleanupRouter.decide(
            for: "We should update the release checklist today. The smoke suite passed on every lane."
        )
        assertFalse(cleanShort.shouldUseAI, "clean punctuated short take skips AI")
        assertEqual(cleanShort.reason, .cleanShortTake, "clean short take reason")
        assertEqual(cleanShort.wordCount, 14, "exact word count")
        assertEqual(cleanShort.maxUnpunctuatedRun, 7, "period resets unpunctuated run")

        let seventeenUnpunctuated = DictationSmartCleanupRouter.decide(
            for: "we can check the staging build logs first and then run the full smoke test right now"
        )
        assertFalse(seventeenUnpunctuated.shouldUseAI, "17-word unpunctuated run stays below 18 threshold")
        assertEqual(seventeenUnpunctuated.reason, .cleanShortTake, "17-word run is cleanShortTake")
        assertEqual(seventeenUnpunctuated.maxUnpunctuatedRun, 17, "run count is 17")

        let eighteenUnpunctuated = DictationSmartCleanupRouter.decide(
            for: "we can check the staging build logs first and then run the full smoke test suite right now"
        )
        assertTrue(eighteenUnpunctuated.shouldUseAI, "18-word unpunctuated run routes to AI")
        assertEqual(eighteenUnpunctuated.reason, .unpunctuatedRun, "18-word run gets unpunctuatedRun")
        assertEqual(eighteenUnpunctuated.maxUnpunctuatedRun, 18, "run count is 18")

        let dashAndNewlineBreaks = DictationSmartCleanupRouter.decide(
            for: "we checked the logs first — then updated the worker;\nfinally we verified the status report today"
        )
        assertFalse(dashAndNewlineBreaks.shouldUseAI, "em-dash, semicolon, and newline break long runs")
        assertEqual(dashAndNewlineBreaks.reason, .cleanShortTake, "punctuated breaks stay cleanShortTake")
        assertTrue(dashAndNewlineBreaks.maxUnpunctuatedRun < 18, "breaks keep max run short")

        let adjacentRepeat = DictationSmartCleanupRouter.decide(
            for: "we should we should check the build logs before shipping."
        )
        assertTrue(adjacentRepeat.shouldUseAI, "adjacent non-glue bigram restart routes to AI")
        assertEqual(adjacentRepeat.reason, .nearRepeat, "offset-2 repeat gets nearRepeat")

        let windowEdgeRepeat = DictationSmartCleanupRouter.decide(
            for: "we should update the staging cluster before we should ship the patch."
        )
        assertTrue(windowEdgeRepeat.shouldUseAI, "offset-7 non-glue bigram repeat routes to AI")
        assertEqual(windowEdgeRepeat.reason, .nearRepeat, "offset-7 repeat gets nearRepeat")

        let outsideWindowRepeat = DictationSmartCleanupRouter.decide(
            for: "we should update the staging cluster right away, because we should verify everything."
        )
        assertFalse(outsideWindowRepeat.shouldUseAI, "offset-8 repeat is outside 2..7 window")
        assertEqual(outsideWindowRepeat.reason, .cleanShortTake, "far repeat stays cleanShortTake")

        let glueOnlyRepeat = DictationSmartCleanupRouter.decide(
            for: "put the file in the folder, then drop the report in the archive."
        )
        assertFalse(glueOnlyRepeat.shouldUseAI, "glue-only bigram 'in the' does not trigger nearRepeat")
        assertEqual(glueOnlyRepeat.reason, .cleanShortTake, "glue-only repeat stays cleanShortTake")

        let longTake = DictationSmartCleanupRouter.decide(
            for: "First, check the build logs. Second, verify the migration script. Third, confirm the staging queue is empty. Fourth, review the changelog entries. Fifth, run the smoke checks. Sixth, tag the candidate commit. Seventh, post the summary note for the team."
        )
        assertTrue(longTake.shouldUseAI, "40+ word take routes to AI even when punctuated")
        assertEqual(longTake.reason, .longTake, "40+ word take gets longTake")
        assertTrue(longTake.wordCount >= 40, "long take has at least 40 words")

        let urlAndDecimal = DictationSmartCleanupRouter.decide(
            for: "Can you open https://github.com/org/repo/pull/1234/files and check 3.14?"
        )
        assertEqual(urlAndDecimal.wordCount, 7, "URL and decimal each count as 1 whitespace-separated word")
        assertEqual(urlAndDecimal.maxUnpunctuatedRun, 7, "URL slashes and decimal point do not split run count")
        assertFalse(urlAndDecimal.shouldUseAI, "7-word take with URL and decimal stays tooShort")
        assertEqual(urlAndDecimal.reason, .tooShort, "7-word URL/decimal take gets tooShort")

        let urlWithTrailingPeriod = DictationSmartCleanupRouter.decide(
            for: "Inspect https://github.com/org/repo/pull/1234/files. Then verify src/app.swift and 3.14 today."
        )
        assertEqual(urlWithTrailingPeriod.wordCount, 8, "path, URL, and decimal each count as 1 word")
        assertEqual(urlWithTrailingPeriod.maxUnpunctuatedRun, 6, "trailing period on URL still resets unpunctuated run")
    }

    runSuite("Smart cleanup prompt builds deterministic cache-friendly payloads and strips wrappers") {
        let basePrompt = DictationSmartCleanupPrompt.systemPrompt()
        assertTrue(basePrompt.contains("Reply with the fixed text only."), "plain text instruction present")
        assertFalse(basePrompt.contains("JSON"), "prompt never asks for JSON output")

        let orderedA = DictationSmartCleanupPrompt.systemPrompt(
            customDictionaryTerms: ["  GraphQL  ", "PostgreSQL", "GraphQL", "", "  \n ", "FastAPI"]
        )
        let orderedB = DictationSmartCleanupPrompt.systemPrompt(
            customDictionaryTerms: ["FastAPI", "GraphQL", "PostgreSQL"]
        )
        assertEqual(orderedA, orderedB, "dictionary terms are normalized, deduped, and deterministically sorted")
        assertTrue(
            orderedA.contains("Keep these exact spellings and capitalization when they appear or are clearly intended: FastAPI, GraphQL, PostgreSQL."),
            "dictionary guidance line appended cleanly"
        )

        let fiftyTerms = (1...50).map { String(format: "Term%02d", $0) }
        let cappedPrompt = DictationSmartCleanupPrompt.systemPrompt(customDictionaryTerms: fiftyTerms)
        assertTrue(cappedPrompt.contains("Term40"), "40th sorted term included")
        assertFalse(cappedPrompt.contains("Term41"), "terms beyond 40 cap are excluded")

        do {
            let bodyData = try DictationSmartCleanupPrompt.completionRequestBody(
                for: "can you check the logs",
                wordCount: 50,
                customDictionaryTerms: ["GraphQL"]
            )
            let prewarmData = try DictationSmartCleanupPrompt.prewarmRequestBody(
                customDictionaryTerms: ["GraphQL"]
            )
            let bodyObj = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            let prewarmObj = try JSONSerialization.jsonObject(with: prewarmData) as? [String: Any]
            assertNotNil(bodyObj, "completion payload is a JSON object")
            assertNotNil(prewarmObj, "prewarm payload is a JSON object")

            assertEqual(bodyObj?["temperature"] as? Double, 0, "temperature is 0")
            assertEqual(bodyObj?["top_p"] as? Double, 1, "top_p is 1")
            assertEqual(bodyObj?["max_tokens"] as? Int, 122, "max_tokens matches 50*1.8+32")
            assertEqual(bodyObj?["cache_prompt"] as? Bool, true, "cache_prompt is true")
            assertEqual(bodyObj?["stream"] as? Bool, false, "stream is false")
            assertNil(bodyObj?["response_format"], "no JSON schema response_format")

            let shortBodyData = try DictationSmartCleanupPrompt.completionRequestBody(for: "hi", wordCount: 2)
            let shortBodyObj = try JSONSerialization.jsonObject(with: shortBodyData) as? [String: Any]
            assertEqual(shortBodyObj?["max_tokens"] as? Int, 64, "max_tokens floors at 64")

            assertEqual(prewarmObj?["max_tokens"] as? Int, 1, "prewarm max_tokens is 1")
            assertEqual(prewarmObj?["temperature"] as? Double, 0, "prewarm temperature is 0")
            assertEqual(prewarmObj?["cache_prompt"] as? Bool, true, "prewarm enables cache_prompt")
            assertEqual(prewarmObj?["stream"] as? Bool, false, "prewarm disables streaming")

            let bodyMessages = bodyObj?["messages"] as? [[String: String]] ?? []
            let prewarmMessages = prewarmObj?["messages"] as? [[String: String]] ?? []
            assertEqual(bodyMessages.count, prewarmMessages.count, "completion and prewarm share turn count")
            assertTrue(bodyMessages.count >= 4, "includes system, few-shots, and user turn")
            assertEqual(
                Array(bodyMessages.dropLast()),
                Array(prewarmMessages.dropLast()),
                "completion and prewarm share byte-identical KV prefix messages"
            )
            assertEqual(
                bodyMessages.last?["content"],
                "<dictation>\ncan you check the logs\n</dictation>",
                "user dictation is wrapped in <dictation> tags"
            )
            assertEqual(
                prewarmMessages.last?["content"],
                "<dictation>\nokay\n</dictation>",
                "prewarm uses tiny wrapped dummy turn"
            )
        } catch {
            recordFailure("  FAIL unexpected error encoding prompt payload: \(error)")
        }

        assertEqual(
            DictationSmartCleanupPrompt.extractCleanedText(from: "  <dictation>\nHello world.\n</dictation>  "),
            "Hello world.",
            "strips wrapping <dictation> tags"
        )
        assertEqual(
            DictationSmartCleanupPrompt.extractCleanedText(from: "```text\n<dictation>\nShip it today.\n</dictation>\n```"),
            "Ship it today.",
            "strips wrapping markdown fences and tags"
        )
        assertEqual(
            DictationSmartCleanupPrompt.extractCleanedText(from: "Run `swift test` before merging."),
            "Run `swift test` before merging.",
            "preserves inline backticks"
        )
    }

    runSuite("Smart cleanup merge guard allows safe edits and blocks hallucinations or dropped clauses") {
        let cleanPunct = DictationSmartCleanupMergeGuard.apply(
            input: "so the import works now which is great the next thing is the export it is still slow",
            candidate: "So the import works now, which is great.\n\nThe next thing is the export. It is still slow."
        )
        assertTrue(cleanPunct.usedAIOutput, "clean punctuation and paragraph split accepted")
        assertNil(cleanPunct.fallbackReason, "no fallback on clean edit")
        assertFalse(cleanPunct.stats.intervened, "no intervention needed")
        assertEqual(
            cleanPunct.text,
            "So the import works now, which is great.\n\nThe next thing is the export. It is still slow.",
            "paragraph break and punctuation preserved"
        )

        let emptyCand = DictationSmartCleanupMergeGuard.apply(
            input: "Please check the logs.",
            candidate: "   <dictation></dictation>   "
        )
        assertFalse(emptyCand.usedAIOutput, "empty candidate falls back")
        assertEqual(emptyCand.fallbackReason, .emptyOutput, "emptyOutput reason")
        assertEqual(emptyCand.text, "Please check the logs.", "input restored verbatim")

        for refusal in [
            "I cannot complete that request right now.",
            "I can't help with that dictation.",
            "I'm sorry, I cannot process this.",
            "As an AI language model, here is a summary.",
            "Here is the cleaned dictation: Please check the logs.",
            "Here's the fixed text: Please check the logs.",
            "Sure, here is your cleaned text.",
            "Certainly, please check the logs.",
        ] {
            let result = DictationSmartCleanupMergeGuard.apply(
                input: "please check the logs and rerun the smoke suite today",
                candidate: refusal
            )
            assertFalse(result.usedAIOutput, "refusal/chatter falls back: \(refusal)")
            assertEqual(result.fallbackReason, .refusalOrChatter, "refusalOrChatter reason")
        }

        let genuineSorry = DictationSmartCleanupMergeGuard.apply(
            input: "i'm sorry we missed the build window yesterday afternoon",
            candidate: "I'm sorry we missed the build window yesterday afternoon."
        )
        assertTrue(genuineSorry.usedAIOutput, "input starting with 'I'm sorry' is not treated as refusal")
        assertEqual(genuineSorry.text, "I'm sorry we missed the build window yesterday afternoon.", "genuine apology kept")

        let overDeletedShort = DictationSmartCleanupMergeGuard.apply(
            input: "one two three four five six seven eight nine ten",
            candidate: "One two three four five six."
        )
        assertFalse(overDeletedShort.usedAIOutput, "dropping below 70% falls back")
        assertEqual(overDeletedShort.fallbackReason, .excessiveDeletion, "excessiveDeletion for <=60 words")

        let longWords = (1...70).map { "word\($0)" }
        let overDeletedLong = DictationSmartCleanupMergeGuard.apply(
            input: longWords.joined(separator: " "),
            candidate: longWords.prefix(50).joined(separator: " ")
        )
        assertFalse(overDeletedLong.usedAIOutput, "dropping below 75% on >60 words falls back")
        assertEqual(overDeletedLong.fallbackReason, .excessiveDeletion, "excessiveDeletion for >60 words")

        let overExpanded = DictationSmartCleanupMergeGuard.apply(
            input: "check the build logs right now please",
            candidate: "Please check the build logs right now and also remember to inspect every single staging worker before deployment."
        )
        assertFalse(overExpanded.usedAIOutput, "large expansion falls back")
        assertEqual(overExpanded.fallbackReason, .excessiveExpansion, "excessiveExpansion reason")

        let hugeInput = Array(repeating: "alpha", count: 1201).joined(separator: " ")
        let tooLarge = DictationSmartCleanupMergeGuard.apply(input: hugeInput, candidate: hugeInput)
        assertFalse(tooLarge.usedAIOutput, ">1200 word input skips alignment")
        assertEqual(tooLarge.fallbackReason, .inputTooLargeForAlignment, "inputTooLargeForAlignment reason")

        let insertion = DictationSmartCleanupMergeGuard.apply(
            input: "we should check the staging logs and rerun the build today",
            candidate: "We should carefully check the staging logs and rerun the build today."
        )
        assertTrue(insertion.usedAIOutput, "insertion repaired in place")
        assertTrue(insertion.stats.intervened, "merge guard intervened on insertion")
        assertEqual(insertion.stats.blockedInsertions, 1, "one insertion blocked")
        assertEqual(insertion.text, "We should check the staging logs and rerun the build today.", "inserted word dropped")

        let shortDelete = DictationSmartCleanupMergeGuard.apply(
            input: "can you um essentially like check the staging logs and rerun the build today",
            candidate: "Can you check the staging logs and rerun the build today?"
        )
        assertTrue(shortDelete.usedAIOutput, "short filler deletion allowed")
        assertFalse(shortDelete.stats.intervened, "3-word filler deletion needs no intervention")
        assertEqual(shortDelete.stats.allowedDeletions, 1, "allowed deletion counted")
        assertEqual(shortDelete.text, "Can you check the staging logs and rerun the build today?", "fillers dropped cleanly")

        let droppedNot = DictationSmartCleanupMergeGuard.apply(
            input: "we should not ship this build until the release notes are done",
            candidate: "We should ship this build until the release notes are done."
        )
        assertEqual(droppedNot.stats.blockedDeletions, 1, "a dropped 'not' is a meaning change, not a filler")
        assertEqual(droppedNot.text, "We should not ship this build until the release notes are done.", "'not' restored")

        for (input, candidate) in [
            ("i did not mean to delete the staging branch", "I did mean to delete the staging branch."),
            ("we should not actually ship this build", "We should actually ship this build."),
            ("i can not wait to ship the build", "I can wait to ship the build."),
        ] {
            let flipped = DictationSmartCleanupMergeGuard.apply(input: input, candidate: candidate)
            assertEqual(flipped.stats.blockedDeletions, 1, "a lone 'not' before a cue word is kept: \(input)")
            assertTrue(flipped.text.lowercased().contains(" not "), "'not' restored: \(input)")
        }

        let droppedLoneNo = DictationSmartCleanupMergeGuard.apply(
            input: "there is no reason to rerun the staging build tonight",
            candidate: "There is reason to rerun the staging build tonight."
        )
        assertEqual(droppedLoneNo.text, "There is no reason to rerun the staging build tonight.", "a lone 'no' is kept")

        let droppedNumbers = DictationSmartCleanupMergeGuard.apply(
            input: "we need 12 more seats and two extra monitors for the new office",
            candidate: "We need more seats and extra monitors for the new office."
        )
        assertEqual(droppedNumbers.stats.blockedDeletions, 2, "digits and number words are kept")
        assertEqual(droppedNumbers.text, "We need 12 more seats and two extra monitors for the new office.", "numbers restored")

        let correctedNumber = DictationSmartCleanupMergeGuard.apply(
            input: "book the room for three no four people on friday afternoon",
            candidate: "Book the room for four people on Friday afternoon."
        )
        assertFalse(correctedNumber.stats.intervened, "a self-corrected number may still be dropped")
        assertEqual(correctedNumber.text, "Book the room for four people on Friday afternoon.", "only the corrected number stays")

        let repeatedNot = DictationSmartCleanupMergeGuard.apply(
            input: "we should not we should not ship this build before the release review",
            candidate: "We should not ship this build before the release review."
        )
        assertFalse(repeatedNot.stats.intervened, "a restart that says 'not' again may drop the first copy")

        let cueDelete = DictationSmartCleanupMergeGuard.apply(
            input: "we should deploy the blue banner on tuesday morning actually we should deploy the gray banner on wednesday morning instead of friday",
            candidate: "We should deploy actually we should deploy the gray banner on Wednesday morning instead of Friday."
        )
        assertTrue(cueDelete.usedAIOutput, "self-correction cue deletion allowed")
        assertFalse(cueDelete.stats.intervened, "6-word deletion before 'actually' allowed")
        assertEqual(cueDelete.stats.allowedDeletions, 1, "cue-guided deletion counted")

        let restartDelete = DictationSmartCleanupMergeGuard.apply(
            input: "please update the staging cache worker please update the staging cache worker and verify the export pipeline right away",
            candidate: "Please update the staging cache worker and verify the export pipeline right away."
        )
        assertTrue(restartDelete.usedAIOutput, "true restart deletion allowed")
        assertFalse(restartDelete.stats.intervened, "6-word restart with >=50% content overlap allowed")
        assertEqual(restartDelete.stats.allowedDeletions, 1, "restart deletion counted")

        let revisedRestartDelete = DictationSmartCleanupMergeGuard.apply(
            input: "please update the blue staging cache please update the green staging cache and verify the export pipeline right away",
            candidate: "Please update the green staging cache and verify the export pipeline right away."
        )
        assertTrue(revisedRestartDelete.usedAIOutput, "revised restart deletion allowed")
        assertFalse(revisedRestartDelete.stats.intervened, "revised 6-word restart keeps final version")
        assertEqual(
            revisedRestartDelete.text,
            "Please update the green staging cache and verify the export pipeline right away.",
            "abandoned earlier clause dropped cleanly"
        )

        let blockedDelete = DictationSmartCleanupMergeGuard.apply(
            input: "we should verify the checksum after launch and send a short release summary note to the whole team on friday afternoon please",
            candidate: "We should and send a short release summary note to the whole team on Friday afternoon, please."
        )
        assertTrue(blockedDelete.usedAIOutput, "blocked deletion restores dropped words")
        assertTrue(blockedDelete.stats.intervened, "5-word unguided deletion blocked")
        assertEqual(blockedDelete.stats.blockedDeletions, 1, "blocked deletion counted")
        assertTrue(blockedDelete.text.contains("verify the checksum after launch"), "dropped clause restored")

        let allowedReplace = DictationSmartCleanupMergeGuard.apply(
            input: "i cant find the code base and auto complete helper for post gres right now",
            candidate: "I can't find the codebase and autocomplete helper for PostgreSQL right now.",
            customDictionaryTerms: ["PostgreSQL"]
        )
        assertTrue(allowedReplace.usedAIOutput, "compounds, contractions, and dictionary terms allowed")
        assertFalse(allowedReplace.stats.intervened, "no intervention on allowed replacements")
        assertEqual(allowedReplace.stats.allowedReplacements, 4, "contraction + 2 compounds + dictionary term")
        assertEqual(
            allowedReplace.text,
            "I can't find the codebase and autocomplete helper for PostgreSQL right now.",
            "allowed replacements preserved"
        )

        let blockedReplace = DictationSmartCleanupMergeGuard.apply(
            input: "we should inspect the fast cache before shipping the release",
            candidate: "We should inspect the swift store before shipping the launch."
        )
        assertTrue(blockedReplace.usedAIOutput, "blocked replacements keep original words")
        assertTrue(blockedReplace.stats.intervened, "synonym replacements blocked")
        assertEqual(blockedReplace.stats.blockedReplacements, 2, "two synonym spans blocked")
        assertEqual(
            blockedReplace.text,
            "We should inspect the fast cache before shipping the release.",
            "original words restored and safe trailing period preserved"
        )

        // Technical tokens: decimals, paths, emails, snake_case cannot have separators stripped
        let techTokens = DictationSmartCleanupMergeGuard.apply(
            input: "please check 3.14 in src/app.swift and email user@domain.com about foo_bar right now",
            candidate: "Please check 314 in src app swift and email user domain com about foo bar right now."
        )
        assertTrue(techTokens.usedAIOutput, "technical token corruption repaired in place")
        assertEqual(techTokens.stats.blockedReplacements, 4, "all four technical tokens protected")
        assertEqual(
            techTokens.text,
            "Please check 3.14 in src/app.swift and email user@domain.com about foo_bar right now.",
            "decimals, paths, emails, and snake_case restored verbatim"
        )

        // Dotfile protection in tidyPatterns and token core
        let dotfiles = DictationSmartCleanupMergeGuard.apply(
            input: "check .env and edit .gitignore before pushing the release branch today",
            candidate: "Check .env and edit .gitignore before pushing the release branch today."
        )
        assertTrue(dotfiles.usedAIOutput, "dotfile dictation accepted cleanly")
        assertFalse(dotfiles.stats.intervened, "dotfile dictation needs no intervention")
        assertEqual(
            dotfiles.text,
            "Check .env and edit .gitignore before pushing the release branch today.",
            "space before .env and .gitignore is preserved"
        )

        // Symbol-bearing custom dictionary terms (C++ / C#) and possessives
        let dictSymbols = DictationSmartCleanupMergeGuard.apply(
            input: "we use c plus plus and c sharp with post gres's query planner every day",
            candidate: "We use C++ and C# with PostgreSQL's query planner every day.",
            customDictionaryTerms: ["C++", "C#", "PostgreSQL"]
        )
        assertTrue(dictSymbols.usedAIOutput, "symbol-bearing dictionary terms and possessives accepted")
        assertFalse(dictSymbols.stats.intervened, "no intervention for C++, C#, or PostgreSQL's")
        assertEqual(
            dictSymbols.text,
            "We use C++ and C# with PostgreSQL's query planner every day.",
            "C++, C#, and PostgreSQL's preserved cleanly"
        )

        let cppProtected = DictationSmartCleanupMergeGuard.apply(
            input: "our core parser is written in C++ and compiles fast on macOS",
            candidate: "Our core parser is written in C and compiles fast on macOS."
        )
        assertTrue(cppProtected.stats.intervened, "stripping ++ from C++ is blocked")
        assertEqual(
            cppProtected.text,
            "Our core parser is written in C++ and compiles fast on macOS.",
            "C++ is not silently degraded to C"
        )

        // Standalone symbols/operators (+, =, ->, &, $, emoji)
        let swappedOperator = DictationSmartCleanupMergeGuard.apply(
            input: "we compute a + b and check x = 5 before mapping input -> output today",
            candidate: "We compute a = b and check x 5 before mapping input -> output 🚀 today."
        )
        assertTrue(swappedOperator.usedAIOutput, "operator edits repaired in place")
        assertTrue(swappedOperator.stats.blockedReplacements >= 1, "+ -> = swap blocked")
        assertTrue(swappedOperator.stats.blockedDeletions >= 1, "deleting = blocked")
        assertTrue(swappedOperator.stats.blockedInsertions >= 1, "inserting hallucinated emoji blocked")
        assertEqual(
            swappedOperator.text,
            "We compute a + b and check x = 5 before mapping input -> output today.",
            "standalone operators preserved and hallucinated symbol dropped"
        )

        // Self-correction cue deleted at tail of 5-8 word abandoned clause
        let cueDeleted = DictationSmartCleanupMergeGuard.apply(
            input: "deploy the blue banner tuesday no actually we should ship the gray banner on wednesday afternoon after the staging smoke suite finishes cleanly today",
            candidate: "We should ship the gray banner on Wednesday afternoon after the staging smoke suite finishes cleanly today."
        )
        assertTrue(cueDeleted.usedAIOutput, "cue-deleted self-correction accepted")
        assertFalse(cueDeleted.stats.intervened, "7-word deletion ending in 'no actually' allowed")
        assertEqual(cueDeleted.stats.allowedDeletions, 1, "tail-cue deletion counted")
        assertEqual(
            cueDeleted.text,
            "We should ship the gray banner on Wednesday afternoon after the staging smoke suite finishes cleanly today.",
            "abandoned clause + 'no actually' removed cleanly"
        )

        let scratchThatDeleted = DictationSmartCleanupMergeGuard.apply(
            input: "send the draft invoice to finance scratch that please hold the full invoice until monday morning when the accounting team opens the new ledger for next quarter",
            candidate: "Please hold the full invoice until Monday morning when the accounting team opens the new ledger for next quarter."
        )
        assertTrue(scratchThatDeleted.usedAIOutput, "'scratch that' tail cue accepted")
        assertFalse(scratchThatDeleted.stats.intervened, "8-word deletion ending in 'scratch that' allowed")
        assertEqual(
            scratchThatDeleted.text,
            "Please hold the full invoice until Monday morning when the accounting team opens the new ledger for next quarter.",
            "abandoned clause + 'scratch that' removed cleanly"
        )
    }

    runSuite("Smart cleanup admission enforces memory, thermal, warm-server, and budget gates") {
        let gib: UInt64 = 1024 * 1024 * 1024
        assertEqual(DictationSmartCleanupAdmission.minimumMemoryBytes, 16 * gib, "minimum RAM is 16 GiB")
        assertEqual(DictationSmartCleanupAdmission.prewarmDelaySeconds, 4.5, "prewarm delay is 4.5s")

        assertEqual(DictationSmartCleanupAdmission.idleTTLSeconds(physicalMemoryBytes: 16 * gib), 300, "<32 GiB TTL is 300s")
        assertEqual(DictationSmartCleanupAdmission.idleTTLSeconds(physicalMemoryBytes: 24 * gib), 300, "24 GiB TTL is 300s")
        assertEqual(DictationSmartCleanupAdmission.idleTTLSeconds(physicalMemoryBytes: 32 * gib), 900, ">=32 GiB TTL is 900s")

        assertEqual(DictationSmartCleanupAdmission.cacheRAMMiB(physicalMemoryBytes: 16 * gib), 512, "<32 GiB cache is 512 MiB")
        assertEqual(DictationSmartCleanupAdmission.cacheRAMMiB(physicalMemoryBytes: 32 * gib), 2048, ">=32 GiB cache is 2048 MiB")

        assertEqual(DictationSmartCleanupAdmission.latencyBudgetMs(tokensPerSecond: 55.0), 1800, "sub-90 tok/s budget is 1800ms")
        assertEqual(DictationSmartCleanupAdmission.latencyBudgetMs(tokensPerSecond: 89.9), 1800, "89.9 tok/s budget is 1800ms")
        assertEqual(DictationSmartCleanupAdmission.latencyBudgetMs(tokensPerSecond: 90.0), 1500, "90+ tok/s budget is 1500ms")

        let coldReady = DictationSmartCleanupAdmission.EnvironmentSnapshot(
            cleanupEnabled: true,
            modelInstalled: true,
            physicalMemoryBytes: 32 * gib,
            thermalState: .fair,
            isLowPowerModeEnabled: false,
            isServerWarm: false
        )
        assertNil(DictationSmartCleanupAdmission.canPrewarm(snapshot: coldReady), "cold server can prewarm")

        let coldDecision = DictationSmartCleanupAdmission.evaluate(
            wordCount: 30,
            snapshot: coldReady,
            estimator: DictationSmartCleanupTimingEstimator()
        )
        assertFalse(coldDecision.admitted, "cold server never runs on key-up")
        assertEqual(coldDecision.skipReason, .serverNotWarm, "cold server returns serverNotWarm")

        let disabledSnap = DictationSmartCleanupAdmission.EnvironmentSnapshot(
            cleanupEnabled: false, modelInstalled: true, physicalMemoryBytes: 32 * gib,
            thermalState: .nominal, isLowPowerModeEnabled: false, isServerWarm: true
        )
        assertEqual(DictationSmartCleanupAdmission.canPrewarm(snapshot: disabledSnap), .cleanupDisabled, "disabled check")

        let lowRamSnap = DictationSmartCleanupAdmission.EnvironmentSnapshot(
            cleanupEnabled: true, modelInstalled: true, physicalMemoryBytes: 8 * gib,
            thermalState: .nominal, isLowPowerModeEnabled: false, isServerWarm: true
        )
        assertEqual(DictationSmartCleanupAdmission.canPrewarm(snapshot: lowRamSnap), .insufficientMemory, "8 GiB rejected")

        let missingModelSnap = DictationSmartCleanupAdmission.EnvironmentSnapshot(
            cleanupEnabled: true, modelInstalled: false, physicalMemoryBytes: 32 * gib,
            thermalState: .nominal, isLowPowerModeEnabled: false, isServerWarm: true
        )
        assertEqual(DictationSmartCleanupAdmission.canPrewarm(snapshot: missingModelSnap), .modelNotInstalled, "missing model rejected")

        let hotSnap = DictationSmartCleanupAdmission.EnvironmentSnapshot(
            cleanupEnabled: true, modelInstalled: true, physicalMemoryBytes: 32 * gib,
            thermalState: .serious, isLowPowerModeEnabled: false, isServerWarm: true
        )
        assertEqual(DictationSmartCleanupAdmission.canPrewarm(snapshot: hotSnap), .thermalThrottled, "serious thermal rejected")

        let criticalSnap = DictationSmartCleanupAdmission.EnvironmentSnapshot(
            cleanupEnabled: true, modelInstalled: true, physicalMemoryBytes: 32 * gib,
            thermalState: .critical, isLowPowerModeEnabled: false, isServerWarm: true
        )
        assertEqual(DictationSmartCleanupAdmission.canPrewarm(snapshot: criticalSnap), .thermalThrottled, "critical thermal rejected")

        let lowPowerSnap = DictationSmartCleanupAdmission.EnvironmentSnapshot(
            cleanupEnabled: true, modelInstalled: true, physicalMemoryBytes: 32 * gib,
            thermalState: .nominal, isLowPowerModeEnabled: true, isServerWarm: true
        )
        assertEqual(DictationSmartCleanupAdmission.canPrewarm(snapshot: lowPowerSnap), .lowPowerMode, "low power mode rejected")

        let warmReady = DictationSmartCleanupAdmission.EnvironmentSnapshot(
            cleanupEnabled: true, modelInstalled: true, physicalMemoryBytes: 32 * gib,
            thermalState: .nominal, isLowPowerModeEnabled: false, isServerWarm: true
        )
        let fastEstimator = DictationSmartCleanupTimingEstimator(tokensPerSecond: 100.0, prefillMs: 100.0, sampleCount: 3)
        let admitted = DictationSmartCleanupAdmission.evaluate(
            wordCount: 50,
            snapshot: warmReady,
            estimator: fastEstimator
        )
        assertTrue(admitted.admitted, "warm fast machine admits 50-word take")
        assertNil(admitted.skipReason, "no skip reason when admitted")
        assertEqual(admitted.budgetMs, 1500, "fast machine budget is 1500ms")
        assertEqual(admitted.hardTimeoutSeconds, 1.8, "hard timeout is 1.2x budget")

        let overBudget = DictationSmartCleanupAdmission.evaluate(
            wordCount: 250,
            snapshot: warmReady,
            estimator: fastEstimator
        )
        assertFalse(overBudget.admitted, "250-word take exceeds budget")
        assertEqual(overBudget.skipReason, .predictedLatencyExceeded, "predictedLatencyExceeded reason")
        assertTrue(overBudget.estimatedMs > overBudget.budgetMs, "estimated ms exceeds budget ms")
    }

    runSuite("Smart cleanup timing estimator filters invalid samples and applies EMA") {
        var estimator = DictationSmartCleanupTimingEstimator()
        assertEqual(estimator.tokensPerSecond, 55.0, "default tok/s seed")
        assertEqual(estimator.prefillMs, 120.0, "default prefill seed")
        assertEqual(estimator.sampleCount, 0, "initial sample count is zero")

        estimator.record(predictedTokensPerSecond: .nan, promptMs: .infinity)
        estimator.record(predictedTokensPerSecond: 5.0, promptMs: -1.0)
        estimator.record(predictedTokensPerSecond: 1001.0, promptMs: 10_001.0)
        assertEqual(estimator.sampleCount, 0, "invalid samples are ignored")
        assertEqual(estimator.tokensPerSecond, 55.0, "seed tok/s unchanged after invalid samples")
        assertEqual(estimator.prefillMs, 120.0, "seed prefill unchanged after invalid samples")

        estimator.record(predictedTokensPerSecond: 100.0, promptMs: 200.0)
        assertEqual(estimator.sampleCount, 1, "first valid sample increments count to 1")
        assertEqual(estimator.tokensPerSecond, 100.0, "first sample replaces tok/s seed directly")
        assertEqual(estimator.prefillMs, 200.0, "first sample replaces prefill seed directly")

        estimator.record(predictedTokensPerSecond: 60.0, promptMs: 100.0)
        assertEqual(estimator.sampleCount, 2, "second sample increments count to 2")
        assertTrue(abs(estimator.tokensPerSecond - 86.0) < 0.0001, "EMA tok/s = 0.35*60 + 0.65*100 = 86")
        assertTrue(abs(estimator.prefillMs - 165.0) < 0.0001, "EMA prefill = 0.35*100 + 0.65*200 = 165")

        let shortEstimate = estimator.estimatedMilliseconds(wordCount: 20)
        let longEstimate = estimator.estimatedMilliseconds(wordCount: 60)
        assertTrue(longEstimate > shortEstimate, "estimated ms increases with word count")
        assertEqual(estimator.estimatedMilliseconds(wordCount: 0), 165, "zero words returns prefill ms")

        // Non-finite init values fall back to safe defaults
        let nonFiniteInit = DictationSmartCleanupTimingEstimator(
            tokensPerSecond: .nan,
            prefillMs: .infinity,
            sampleCount: -3
        )
        assertEqual(nonFiniteInit.tokensPerSecond, 55.0, "NaN tok/s falls back to 55.0")
        assertEqual(nonFiniteInit.prefillMs, 120.0, "Infinity prefill falls back to 120.0")
        assertEqual(nonFiniteInit.sampleCount, 0, "negative sample count clamps to 0")
        assertTrue(nonFiniteInit.estimatedMilliseconds(wordCount: 20) > 0, "non-finite init still estimates safely")

        // Partial sample (promptMs only) does not block first real tok/s sample from replacing seed
        var partial = DictationSmartCleanupTimingEstimator()
        partial.record(predictedTokensPerSecond: nil, promptMs: 250.0)
        assertEqual(partial.prefillMs, 250.0, "first prompt sample replaces prefill seed directly")
        assertEqual(partial.tokensPerSecond, 55.0, "tok/s seed unchanged by prompt-only sample")
        assertEqual(partial.prefillSampleCount, 1, "prefill sample count is 1")
        assertEqual(partial.tpsSampleCount, 0, "tps sample count remains 0")

        partial.record(predictedTokensPerSecond: 110.0, promptMs: nil)
        assertEqual(partial.tokensPerSecond, 110.0, "first real tok/s sample replaces seed directly instead of EMA")
        assertEqual(partial.prefillMs, 250.0, "prefill unchanged by tok/s-only sample")
        assertEqual(partial.tpsSampleCount, 1, "tps sample count is 1")
        assertEqual(partial.prefillSampleCount, 1, "prefill sample count stays 1")
    }
}
