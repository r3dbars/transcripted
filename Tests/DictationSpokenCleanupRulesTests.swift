import Foundation

func testDictationSpokenCleanupRules() {
    var allInputs: [String] = []
    func clean(_ text: String) -> String {
        allInputs.append(text)
        return DictationFillerCleanupPolicy.clean(text).text
    }

    runSuite("Spoken cleanup removes filler 'like' but keeps it where it means something") {
        assertEqual(clean("It's like the best option we have."), "It's the best option we have.", "filler like goes")
        assertEqual(clean("It's like the best one."), "It's the best one.", "filler like after it's before the goes")
        assertEqual(clean("I want to like rebuild it."), "I want to rebuild it.", "filler like between to and bare verb goes")
        assertEqual(clean("It is, like, way too slow."), "It is way too slow.", "comma-wrapped filler like goes")
        assertEqual(clean("Like, can you send the draft to Maya?"), "Can you send the draft to Maya?", "leading filler like goes and the next word is capitalized")
        assertEqual(clean("Like, I think we should ship it."), "I think we should ship it.", "sentence-initial like with comma goes")
        let kept: [String] = [
            "I like the new layout a lot.",
            "It looks like the build passed.",
            "Make it feel like a real notebook.",
            "Something like that would work.",
            "I would like to try the blue one.",
            "We kind of like the second version.",
            "It is kind of like a notebook.",
            "It is sort of like a wiki.",
            "I do like the dark theme.",
            "It took like ten minutes to load.",
            "Make it look like this.",
            "Languages like Python and companies like Google.",
            "This app is like Notion but faster.",
            "I was like, no way.",
            "Customers like the new layout.",
            "Users won't like the change.",
            "You might like the new layout.",
            "Do it like Bob did.",
            "Add a like button.",
            "I don\u{2019}t like the new layout.",
            "It costs like $5 to run.",
            "I was, like, no way that happened to us.",
            "What will it be like tomorrow?",
            "What's it like working on the team?",
            "I want to like the new design.",
            "I always like the morning standup.",
            "I still like the old shortcut.",
            "I don't even like the dark theme.",
            "It's kinda like a search engine.",
            "It's like a search engine.",
            "The new cache worked like a charm.",
            "Like I care about that.",
            "Like I said, fix the tests.",
            "Like most people, I prefer dark mode.",
            "She's like my mentor on this team.",
            "That's like saying we should skip tests.",
            "We can't like every single post.",
            "They all like the new sidebar.",
            "It behaves like a real terminal.",
            "They treated it like a draft."
        ]
        for text in kept {
            assertEqual(clean(text), text, "meaningful like stays: \(text)")
        }
    }

    runSuite("Spoken cleanup removes filler 'you know' but keeps the question and the verb") {
        assertEqual(clean("The import is, you know, a little slow today."), "The import is a little slow today.", "comma-wrapped you know goes with both commas")
        assertEqual(clean("It needs a better name, you know."), "It needs a better name.", "trailing you know goes and the period stays")
        assertEqual(clean("You know, the import is slow today."), "The import is slow today.", "sentence-initial you know with comma goes")
        let kept = [
            "Do you know where the export went?",
            "Let me know if you know the answer.",
            "You know what, ship it today.",
            "You know how the old menu worked.",
            "Since you know the codebase, can you review it?",
            "I think you know the answer here.",
            "You know Sarah, right?",
            "Once you know the pattern, it is easy.",
            "When you know the answer, tell me.",
            "Before you know it, the build finishes.",
            "Someone you know recommended this app.",
            "You know the guy who built it.",
            "You know a lot about this codebase."
        ]
        for text in kept {
            assertEqual(clean(text), text, "verb you know stays: \(text)")
        }
    }

    runSuite("Spoken cleanup removes repeated phrases and cut-off word starts") {
        assertEqual(clean("Can you can you open the settings page?"), "Can you open the settings page?", "repeated phrase collapses")
        assertEqual(clean("Put the the card on top."), "Put the card on top.", "repeated word collapses")
        assertEqual(clean("We fixed the bug and and shipped it."), "We fixed the bug and shipped it.", "repeated 'and' collapses")
        assertEqual(clean("I think the like the plan is solid."), "I think the plan is solid.", "repeat exposed after filler removal collapses in one pass")
        assertEqual(clean("I want to re like rebuild the sidebar."), "I want to rebuild the sidebar.", "fragment exposed after filler removal collapses in one pass")
        assertEqual(clean("I want to, like, essentially rebuild the sidebar."), "I want to rebuild the sidebar.", "hedge after comma-wrapped like collapses in one pass")
        assertEqual(clean("We should. We should we should ship it."), "We should. We should ship it.", "triple-repeat guard stops at sentence boundary")
        assertEqual(clean("I think we should we should. We should ship it."), "I think we should. We should ship it.", "triple-repeat guard does not cross trailing period")
        assertEqual(clean("Please re rebuild the preview."), "Please rebuild the preview.", "cut-off start goes")
        assertEqual(clean("I want to t take a look at it."), "I want to take a look at it.", "single-letter stutter goes")
        let kept = [
            "We went through it frame by frame today.",
            "This is way, way better than before.",
            "The issue is that that policy still applies.",
            "No no no, the other file.",
            "Go to the go menu.",
            "It is way way way better.",
            "The code is seven seven three nine and the line is 555 555 1234.",
            "Sign in in the top corner.",
            "We flew to Bora Bora and Walla Walla.",
            "What I do do is test it.",
            "Take vitamin D daily and get a type C cable.",
            "Get a type c cable for the desk.",
            "Taking vitamin c can help in winter.",
            "Let's write a c compiler this weekend.",
            "You can press q quickly to exit.",
            "The graph has n nodes in total.",
            "Compare tearing vs vsync on this screen.",
            "Please run sh shell scripts carefully.",
            "Plan B is ready.",
            "My ex explained it and Al also agreed.",
            "Duran Duran is the band I like.",
            "Thank you thank you so much.",
            "Can you can you can you open the settings page?",
            "I think I think I think we should ship it.",
            "No no no no, not that one."
        ]
        for text in kept {
            assertEqual(clean(text), text, "intentional repeat or abbreviation stays: \(text)")
        }
    }

    runSuite("Spoken cleanup drops hedge words only before an action") {
        assertEqual(clean("I want you to essentially rebuild the sidebar."), "I want you to rebuild the sidebar.", "hedge before a verb goes")
        assertEqual(clean("Basically, the sync runs twice when you open the app."), "The sync runs twice when you open the app.", "sentence-start hedge goes")
        assertEqual(clean("The two plans are essentially the same."), "The two plans are essentially the same.", "meaningful hedge after 'are' stays")
        assertEqual(clean("It literally crashed on launch."), "It literally crashed on launch.", "literally is never touched")
    }

    runSuite("Spoken cleanup adds question marks safely and handles abbreviations, URLs, and clefts") {
        assertEqual(clean("Can you check the release notes."), "Can you check the release notes?", "can-you request becomes a question")
        assertEqual(clean("Thanks. Is this the right folder."), "Thanks. Is this the right folder?", "inverted question after an opener")
        assertEqual(clean("What I want is a shorter intro."), "What I want is a shorter intro.", "embedded what-clause stays a statement")
        assertEqual(clean("Why don't you merge it after lunch."), "Why don't you merge it after lunch.", "why-don't suggestion stays a statement")
        assertEqual(clean("Can you ship 5.5 today."), "Can you ship 5.5 today?", "a decimal point isn't a sentence end")
        assertEqual(clean("Can you check e.g. the release notes."), "Can you check e.g. the release notes?", "e.g. does not split a question")
        assertEqual(clean("Can you meet at 5 p.m. today."), "Can you meet at 5 p.m. today?", "p.m. does not split a question")
        assertEqual(clean("Did you call Dr. Smith about the results."), "Did you call Dr. Smith about the results?", "Dr. does not split a question")
        assertEqual(clean("Can you check https://example.com"), "Can you check https://example.com", "trailing URL does not get a question mark")
        assertEqual(clean("Can you open /tmp/foo"), "Can you open /tmp/foo", "trailing file path does not get a question mark")
        assertEqual(clean("Can you ping @alice"), "Can you ping @alice", "trailing handle does not get a question mark")
        assertEqual(clean("Can you inspect foo_bar"), "Can you inspect foo_bar", "trailing code identifier does not get a question mark")
        assertEqual(clean("Can you check example.com"), "Can you check example.com", "trailing host name does not get a question mark")
        assertEqual(clean("What happened is we forgot the migration."), "What happened is we forgot the migration.", "what-happened cleft stays a statement")
        assertEqual(clean("What happens is the cache resets every night."), "What happens is the cache resets every night.", "what-happens cleft stays a statement")
        assertEqual(clean("What's important is that we ship cleanly."), "What's important is that we ship cleanly.", "what's-important cleft stays a statement")
        assertEqual(clean("How long it takes depends on the cache."), "How long it takes depends on the cache.", "how-long cleft stays a statement")
        assertEqual(clean("Should you need help, let me know."), "Should you need help, let me know.", "inverted conditional stays a statement")
        assertEqual(clean("Should you have any questions, reach out."), "Should you have any questions, reach out.", "inverted conditional with have stays a statement")
        assertEqual(clean("May you have a wonderful trip."), "May you have a wonderful trip.", "optative stays a statement")
        assertEqual(clean("May I ask you about that."), "May I ask you about that?", "may-I permission request becomes a question")
        assertEqual(
            clean("Can you review the release notes and check whether the migration script handles the old folder layout before we ship tonight."),
            "Can you review the release notes and check whether the migration script handles the old folder layout before we ship tonight?",
            "21-word question within the 25-word cap gets a question mark"
        )
        let longRunOn = "Can you review the release notes and check whether the migration script handles the old folder layout and also double check the archive naming before we ship the beta build tonight."
        assertEqual(clean(longRunOn), longRunOn, "questions over 25 words stay untouched")
    }

    runSuite("Spoken cleanup fixes spoken versions, compound words and product casing") {
        assertEqual(clean("Can you update to version five dot five tonight."), "Can you update to version 5.5 tonight?", "spoken version becomes digits")
        assertEqual(clean("Let's ship one dot one dot seven zero to the beta first."), "Let's ship 1.1.70 to the beta first.", "multi-part version keeps every part")
        assertEqual(clean("Can you repeat version one dot zero one more time?"), "Can you repeat version 1.0 one more time?", "count word after version is not swallowed")
        assertEqual(clean("We tested version four dot two five times and it worked."), "We tested version 4.2 five times and it worked.", "five times after version is not swallowed")
        assertEqual(clean("We should upgrade to 2 dot 10 one week from now."), "We should upgrade to 2.10 one week from now.", "multi-digit patch does not absorb following count word")
        assertEqual(clean("We started with zero dot one and it worked."), "We started with 0.1 and it worked.", "zero dot one becomes 0.1")
        assertEqual(clean("It is one dot two inches wide today."), "It is one dot two inches wide today.", "measurement noun after dot stays prose")
        assertEqual(clean("We should ship five point five right now."), "We should ship 5.5 right now.", "spoken point decimal becomes digits")
        assertEqual(clean("The constant is about three point one four."), "The constant is about 3.14.", "three point one four becomes 3.14")
        assertEqual(clean("We ran it one point two times today."), "We ran it one point two times today.", "point before count noun stays prose")
        assertEqual(clean("At one point two people asked about it."), "At one point two people asked about it.", "'point' in prose is never a decimal")
        assertEqual(clean("Search the code base on github for the api."), "Search the codebase on GitHub for the API.", "compounds join and products are cased")
        assertEqual(clean("My i phone and i pad sync over i cloud with web gpu and swift ui."), "My iPhone and iPad sync over iCloud with WebGPU and SwiftUI.", "unambiguous product compounds join and case")
        assertEqual(clean("Update the front end and back end drop down auto complete for mcp."), "Update the frontend and backend dropdown autocomplete for MCP.", "split tech compounds and MCP acronym normalize cleanly")
        assertEqual(clean("We should drop down to the cheaper plan next month."), "We should drop down to the cheaper plan next month.", "the verb 'drop down' stays two words")
        assertEqual(clean("Prices will drop down after the launch week."), "Prices will drop down after the launch week.", "'drop down' after a modal is the verb")
        assertEqual(clean("Click the drop down to the left of the search box."), "Click the dropdown to the left of the search box.", "'the drop down' names the control")
        assertEqual(clean("Then use drop down to pick the region for the account."), "Then use dropdown to pick the region for the account.", "'drop down' with no subject or modal before it joins")
        assertEqual(clean("Pick it from drop down on the right."), "Pick it from dropdown on the right.", "a preposition after 'drop down' alone doesn't make it the verb")
        assertEqual(clean("You can switch to drop down menu mode."), "You can switch to dropdown menu mode.", "'drop down menu' names the control even after 'to'")
        assertEqual(clean("We have discord in the team."), "We have discord in the team.", "ordinary word discord stays lowercase")
        assertEqual(clean("Run it on device today."), "Run it on device today.", "on device stays two words")
        assertEqual(clean("That is a dead line right now."), "That is a dead line right now.", "dead line stays two words")
        assertEqual(clean("i think i'm ready."), "I think I'm ready.", "lowercase pronoun I is capitalized")
        assertEqual(clean("Open https://example.com/github/api now"), "Open https://example.com/github/api now", "URL segments keep their case")
        assertEqual(clean("Open api.example.com and github.com/acme today."), "Open api.example.com and github.com/acme today.", "host names keep their case")
        assertEqual(clean("Then edit ui.swift and config config.json."), "Then edit ui.swift and config config.json.", "a word before its own file name stays")
        assertEqual(clean("The Data Base company makes it."), "The Data Base company makes it.", "casing the speaker chose stays")
        assertEqual(clean("I phone my mom every day."), "I phone my mom every day.", "'I phone' is not iPhone")
        assertEqual(clean("I think we should upgrade to five dot one one tonight."), "I think we should upgrade to 5.11 tonight.", "a doubled digit inside a version stays")
    }

    runSuite("Spoken cleanup adds commas safely after openers, before closing please, and before but") {
        assertEqual(clean("Yeah I think the second one is better."), "Yeah, I think the second one is better.", "comma after a sentence-start yeah")
        assertEqual(clean("No I think we should ship it."), "No, I think we should ship it.", "comma after sentence-start no before subject")
        assertEqual(clean("Sure. Well I think we should ship it."), "Sure. Well, I think we should ship it.", "comma after mid-text well before subject")
        assertEqual(clean("Well you can go."), "Well, you can go.", "comma after short well opener")
        assertEqual(clean("No can do today."), "No can do today.", "'no can do' idiom stays untouched")
        assertEqual(clean("Can you merge it please."), "Can you merge it, please?", "comma before a closing please")
        assertEqual(clean("I will send it to you though."), "I will send it to you, though.", "comma before closing though after you")
        assertEqual(clean("He is hard to please."), "He is hard to please.", "'hard to please' gets no comma")
        assertEqual(clean("You can do what you please."), "You can do what you please.", "'what you please' gets no comma")
        assertEqual(clean("You can do as you please."), "You can do as you please.", "'as you please' gets no comma")
        assertEqual(clean("Hey there, can you check this?"), "Hey there, can you check this?", "'Hey there' gets no comma after Hey")
        assertEqual(clean("Hey guys, let's ship it."), "Hey guys, let's ship it.", "'Hey guys' gets no comma after Hey")
        assertEqual(clean("Hey everyone, quick update for you."), "Hey everyone, quick update for you.", "'Hey everyone' gets no comma after Hey")
        assertEqual(clean("Hey Sarah, can you review this?"), "Hey Sarah, can you review this?", "'Hey Sarah' gets no comma after Hey")
        assertEqual(clean("Hey can you check this?"), "Hey, can you check this?", "bare 'Hey can you' still gets a comma")
        assertEqual(clean("Oh my god, that worked."), "Oh my god, that worked.", "'Oh my god' gets no comma after Oh")
        assertEqual(clean("I tried to fix the build yesterday but it failed again."), "I tried to fix the build yesterday, but it failed again.", "mid-sentence comma before but")
        assertEqual(clean("We tried nothing but the default config here."), "We tried nothing but the default config here.", "'nothing but' gets no comma")
        assertEqual(clean("It is fast but not ready yet."), "It is fast but not ready yet.", "short clause before but gets no comma")
        assertEqual(clean("Okay good"), "Okay good", "two-word notes are left alone")
        assertEqual(clean("Well water should be tested today"), "Well water should be tested today.", "'well' as a noun gets no comma")
    }

    runSuite("Spoken cleanup capitalizes sentence starts, including after opener stripping") {
        assertEqual(clean("great. in addition, can you add a footer to the page."), "Great. In addition, can you add a footer to the page.", "each sentence start is capitalized")
        assertEqual(clean("Okay, fix the bug now."), "Fix the bug now.", "leading opener strip capitalizes the new start even on short takes")
        assertEqual(clean("Basically, okay, we should ship this today."), "We should ship this today.", "exposed leading opener after hedge removal strips cleanly in one pass")
        assertEqual(clean("Okay we should ship this today."), "Okay we should ship this today.", "leading okay without comma stays idempotent with pass 1")
        assertEqual(clean("Alright we should ship this today."), "Alright we should ship this today.", "leading alright without comma stays idempotent with pass 1")
        assertEqual(clean("Well we should ship this today."), "Well we should ship this today.", "leading well without comma stays idempotent with pass 1")
        assertEqual(clean("iPhone builds are slow today."), "iPhone builds are slow today.", "on-purpose lowercase-first names stay")
        assertEqual(clean("npm/install is the script name."), "npm/install is the script name.", "path-like first token stays")
    }

    runSuite("Spoken cleanup leaves other languages and Spanglish alone") {
        let texts = [
            "Pon la lavadora en enero, el elefante lo logró.",
            "Has visto si has terminado la tarea hoy?",
            "Nous nous sommes vus le lendemain.",
            "Le but de ce projet est un bon but pour nous.",
            "Das Buch, das das Kind liest.",
            "Der See liegt hier, komm her zum See.",
            "Wij openen de deur morgen vroeg.",
            "Ik wil dat doen, want het is goed, want we moeten gaan.",
            "My mamy nowy but i my idziemy do domu.",
            "I bambini mangiano le api e vanno ai giardini.",
            "Pon la lavadora y me voy.",
            "Eu preciso do relatório de desempenho hoje.",
            "We weten niet of we het kunnen doen, maar we zien dat dat waar is.",
            "Hey, necesito revisar esto por favor, okay?",
            "Necesito like revisar like el código hoy."
        ]
        for text in texts {
            assertFalse(DictationSpokenCleanupRules.looksEnglish(text), "non-English fails language gate: \(text)")
            assertEqual(clean(text), text, "non-English dictation passes through: \(text)")
        }
        let longNounHeavyEnglish = "Architecture inventory covers storage paths, cache buckets, telemetry pipelines, audio buffers, transcription adapters, speaker diarization, hotkey bindings, clipboard restoration, window geometry, menu layouts, launch agents, updater manifests, release archives, crash reports, settings screens, microphone selectors, overlay timers, export formatters, import queues, markdown parsers, index builders, query planners, model loaders, tokenizers, and also we should check that this works with your team."
        assertTrue(DictationSpokenCleanupRules.looksEnglish(longNounHeavyEnglish), "long noun-heavy English take with 6+ distinct markers passes language gate")
    }

    runSuite("Pass 1 filler removal preserves sentence boundaries, newlines, and avoids orphaned commas") {
        assertEqual(clean("I want to, um, rebuild the sidebar today."), "I want to rebuild the sidebar today.", "comma-wrapped um collapses to one space without orphaned comma")
        assertEqual(clean("I think so, um. Next sentence here."), "I think so. Next sentence here.", "terminal period after filler is preserved")
        assertEqual(clean("Wait, uh? Really?"), "Wait? Really?", "terminal question mark after filler is preserved")
        assertEqual(clean("First line um\nsecond line here"), "First line\nsecond line here", "newline after filler is preserved without trailing space")
        assertEqual(clean("First line, um,\nsecond line here"), "First line\nsecond line here", "comma-wrapped filler before newline keeps newline")
        assertEqual(clean("Um. Next sentence here."), "Next sentence here.", "standalone sentence-start filler drops stray period")
    }

    runSuite("Spoken cleanup leaves code-like text and abbreviations alone") {
        assertEqual(clean("Now that the build passed we can ship."), "Now that the build passed we can ship.", "no comma in 'now that'")
        assertEqual(clean("Cool it down before we ship."), "Cool it down before we ship.", "no comma in 'cool it down'")
        assertEqual(clean("So set i to zero and then loop until i equals ten."), "So set i to zero and then loop until i equals ten.", "a bare i stays lowercase")
        assertEqual(clean("Pick one, i.e. the second one is better."), "Pick one, i.e. the second one is better.", "no capital after i.e.")
        assertEqual(clean("Meet at 5 p.m. tomorrow with the team."), "Meet at 5 p.m. tomorrow with the team.", "no capital after p.m.")
        assertEqual(clean("I sent it to the team,\nlike, the whole thing works now."), "I sent it to the team,\nthe whole thing works now.", "a line break survives a removed filler")
        assertEqual(clean("can you check this\n\nthanks for the help"), "Can you check this\n\nthanks for the help", "a question mark never jumps paragraphs")
        assertEqual(clean("the line ends with like\nnext line here"), "The line ends with\nnext line here", "no trailing space before a line break")
    }

    runSuite("Spoken cleanup respects Custom Dictionary protected terms") {
        let protected: Set<String> = ["github", "code base", "mytool", "foo foo"]
        assertEqual(
            DictationFillerCleanupPolicy.clean("Search the code base on github for the api.", protectedTerms: protected).text,
            "Search the code base on github for the API.",
            "protected compound and brand keep custom dictionary spelling while other rules still run"
        )
        assertEqual(
            DictationFillerCleanupPolicy.clean("mytool runs fast today.", protectedTerms: protected).text,
            "mytool runs fast today.",
            "protected lowercase sentence-start term is not capitalized"
        )
        assertEqual(
            DictationFillerCleanupPolicy.clean("We opened foo foo today.", protectedTerms: protected).text,
            "We opened foo foo today.",
            "protected repeated term is not collapsed"
        )
        assertEqual(
            DictationRetranscription.cleanedText("Search github today.", cleanupEnabled: true, protectedTerms: ["github"]),
            "Search github today.",
            "retranscription cleanup passes protected terms through"
        )
    }

    runSuite("Spoken cleanup counts removed words and reports changes") {
        let result = DictationFillerCleanupPolicy.clean("It's like, you know, the the plan.")
        assertEqual(result.text, "It's the plan.", "all three cleanups apply")
        assertEqual(result.removedCount, 4, "like, you know (two words) and one repeated the")
        assertTrue(result.changed, "a cleaned take reports a change")
        let untouched = DictationFillerCleanupPolicy.clean("Send the invoice to Priya tomorrow.")
        assertFalse(untouched.changed, "clean text reports no change")
    }

    runSuite("Spoken cleanup is idempotent across every test case") {
        for input in allInputs {
            let once = DictationFillerCleanupPolicy.clean(input).text
            let twice = DictationFillerCleanupPolicy.clean(once).text
            assertEqual(twice, once, "clean must be idempotent for: \(input)")
        }
    }
}
