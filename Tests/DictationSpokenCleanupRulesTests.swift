import Foundation

func testDictationSpokenCleanupRules() {
    func clean(_ text: String) -> String { DictationFillerCleanupPolicy.clean(text).text }

    runSuite("Spoken cleanup removes filler 'like' but keeps it where it means something") {
        assertEqual(clean("It's like the best option we have."), "It's the best option we have.", "filler like goes")
        assertEqual(clean("Like, can you send the draft to Maya?"), "Can you send the draft to Maya?", "leading filler like goes and the next word is capitalized")
        let kept: [String] = [
            "I like the new layout a lot.",
            "It looks like the build passed.",
            "Make it feel like a real notebook.",
            "Something like that would work.",
            "I would like to try the blue one.",
            "We kind of like the second version.",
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
            "I was, like, no way that happened to us."
        ]
        for text in kept {
            assertEqual(clean(text), text, "meaningful like stays: \(text)")
        }
    }

    runSuite("Spoken cleanup removes filler 'you know' but keeps the question and the verb") {
        assertEqual(clean("The import is, you know, a little slow today."), "The import is a little slow today.", "comma-wrapped you know goes with both commas")
        assertEqual(clean("It needs a better name, you know."), "It needs a better name.", "trailing you know goes and the period stays")
        let kept = [
            "Do you know where the export went?",
            "Let me know if you know the answer.",
            "You know what, ship it today.",
            "You know how the old menu worked.",
            "Since you know the codebase, can you review it?",
            "I think you know the answer here.",
            "You know Sarah, right?"
        ]
        for text in kept {
            assertEqual(clean(text), text, "verb you know stays: \(text)")
        }
    }

    runSuite("Spoken cleanup removes repeated phrases and cut-off word starts") {
        assertEqual(clean("Can you can you open the settings page?"), "Can you open the settings page?", "repeated phrase collapses")
        assertEqual(clean("Put the the card on top."), "Put the card on top.", "repeated word collapses")
        assertEqual(clean("Please re rebuild the preview."), "Please rebuild the preview.", "cut-off start goes")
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
            "Plan B is ready.",
            "My ex explained it and Al also agreed.",
            "Duran Duran is the band I like.",
            "Thank you thank you so much.",
            "Can you can you can you open the settings page?",
            "I think I think I think we should ship it.",
            "No no no no, not that one."
        ]
        for text in kept {
            assertEqual(clean(text), text, "intentional repeat stays: \(text)")
        }
    }

    runSuite("Spoken cleanup drops hedge words only before an action") {
        assertEqual(clean("I want you to essentially rebuild the sidebar."), "I want you to rebuild the sidebar.", "hedge before a verb goes")
        assertEqual(clean("Basically, the sync runs twice when you open the app."), "The sync runs twice when you open the app.", "sentence-start hedge goes")
        assertEqual(clean("The two plans are essentially the same."), "The two plans are essentially the same.", "meaningful hedge after 'are' stays")
        assertEqual(clean("It literally crashed on launch."), "It literally crashed on launch.", "literally is never touched")
    }

    runSuite("Spoken cleanup adds question marks only to short sentences that open like a question") {
        assertEqual(clean("Can you check the release notes."), "Can you check the release notes?", "can-you request becomes a question")
        assertEqual(clean("Thanks. Is this the right folder."), "Thanks. Is this the right folder?", "inverted question after an opener")
        assertEqual(clean("What I want is a shorter intro."), "What I want is a shorter intro.", "embedded what-clause stays a statement")
        assertEqual(clean("Why don't you merge it after lunch."), "Why don't you merge it after lunch.", "why-don't suggestion stays a statement")
        assertEqual(clean("Can you ship 5.5 today."), "Can you ship 5.5 today?", "a decimal point isn't a sentence end")
    }

    runSuite("Spoken cleanup fixes spoken versions, compound words and product casing") {
        assertEqual(clean("Can you update to version five dot five tonight."), "Can you update to version 5.5 tonight?", "spoken version becomes digits")
        assertEqual(clean("Let's ship one dot one dot seven zero to the beta first."), "Let's ship 1.1.70 to the beta first.", "multi-part version keeps every part")
        assertEqual(clean("At one point two people asked about it."), "At one point two people asked about it.", "'point' in prose is never a decimal")
        assertEqual(clean("Search the code base on github for the api."), "Search the codebase on GitHub for the API.", "compounds join and products are cased")
        assertEqual(clean("i think i'm ready."), "I think I'm ready.", "lowercase pronoun I is capitalized")
        assertEqual(clean("Open https://example.com/github/api now"), "Open https://example.com/github/api now", "URL segments keep their case")
        assertEqual(clean("Open api.example.com and github.com/acme today."), "Open api.example.com and github.com/acme today.", "host names keep their case")
        assertEqual(clean("Then edit ui.swift and config config.json."), "Then edit ui.swift and config config.json.", "a word before its own file name stays")
        assertEqual(clean("The Data Base company makes it."), "The Data Base company makes it.", "casing the speaker chose stays")
        assertEqual(clean("I phone my mom every day."), "I phone my mom every day.", "'I phone' is not iPhone")
        assertEqual(clean("I think we should upgrade to five dot one one tonight."), "I think we should upgrade to 5.11 tonight.", "a doubled digit inside a version stays")
    }

    runSuite("Spoken cleanup adds commas after openers and before a closing please") {
        assertEqual(clean("Yeah I think the second one is better."), "Yeah, I think the second one is better.", "comma after a sentence-start yeah")
        assertEqual(clean("Can you merge it please."), "Can you merge it, please?", "comma before a closing please")
        assertEqual(clean("Okay good"), "Okay good", "two-word notes are left alone")
        assertEqual(clean("Well water should be tested today"), "Well water should be tested today.", "'well' as a noun gets no comma")
    }

    runSuite("Spoken cleanup capitalizes sentence starts but not code or on-purpose casing") {
        assertEqual(clean("great. in addition, can you add a footer to the page."), "Great. In addition, can you add a footer to the page.", "each sentence start is capitalized")
        assertEqual(clean("iPhone builds are slow today."), "iPhone builds are slow today.", "on-purpose lowercase-first names stay")
        assertEqual(clean("npm/install is the script name."), "npm/install is the script name.", "path-like first token stays")
    }

    runSuite("Spoken cleanup leaves other languages alone") {
        let texts = [
            "Pon la lavadora en enero, el elefante lo logró.",
            "Nous nous sommes vus le lendemain.",
            "Das Buch, das das Kind liest.",
            "Wij openen de deur morgen vroeg.",
            "I bambini mangiano le api e vanno ai giardini.",
            "Pon la lavadora y me voy.",
            "Eu preciso do relatório de desempenho hoje.",
            "We weten niet of we het kunnen doen, maar we zien dat dat waar is."
        ]
        for text in texts {
            assertEqual(clean(text), text, "non-English dictation passes through: \(text)")
        }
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

    runSuite("Spoken cleanup counts removed words and reports changes") {
        let result = DictationFillerCleanupPolicy.clean("It's like, you know, the the plan.")
        assertEqual(result.text, "It's the plan.", "all three cleanups apply")
        assertEqual(result.removedCount, 4, "like, you know (two words) and one repeated the")
        assertTrue(result.changed, "a cleaned take reports a change")
        let untouched = DictationFillerCleanupPolicy.clean("Send the invoice to Priya tomorrow.")
        assertFalse(untouched.changed, "clean text reports no change")
    }
}
