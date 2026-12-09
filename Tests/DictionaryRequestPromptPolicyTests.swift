import Foundation

func testDictionaryRequestPromptPolicy() {
    func request(_ rules: [(String, String)]) -> CustomDictionaryRequest {
        CustomDictionaryRequest(
            version: CustomDictionaryRequest.currentVersion,
            id: UUID().uuidString,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            rules: rules.map { CustomDictionaryRequest.Rule(heard: $0.0, term: $0.1) }
        )
    }

    runSuite("DictionaryRequestPrompt asks once, lists the exact rules, and says only Add saves") {
        let content = DictionaryRequestPromptContent(request: request([("post hog", "PostHog"), ("Kubernetes", "Kubernetes")]))
        assertEqual(content.title, "Add 2 words from your AI assistant?")
        assertEqual(content.lines, ["post hog → PostHog", "Kubernetes"], "a bare term shows once; a fix shows heard → term")
        assertTrue(content.subtitle.contains("Only Add saves them"), "the user knows Ignore changes nothing")
        assertEqual(content.addTitle, "Add")
        assertEqual(content.ignoreTitle, "Ignore")
        assertEqual(DictionaryRequestPromptContent(request: request([("Acme", "Acme")])).title, "Add 1 word from your AI assistant?")
    }

    runSuite("DictionaryRequestPrompt lists every rule Add would save, in full") {
        let long = String(repeating: "y", count: 60)
        let many = request((1...20).map { ("Heard\($0)", "Term\($0)\(long)") })
        let content = DictionaryRequestPromptContent(request: many)
        assertEqual(content.lines.count, 20, "no rule hides behind a count")
        assertTrue(content.lines.allSatisfy { $0.hasSuffix(long) }, "no line is cut short")
        assertTrue(DictionaryRequestPromptView.listHeight(for: content.lines) <= DictionaryRequestPromptView.maxListHeight, "a long list scrolls")
    }

    runSuite("DictionaryRequestPrompt says what Add left out, and keeps a request it couldn't add") {
        assertEqual(DictionaryRequestPromptPolicy.afterAdd(.saved(added: 2, conflicts: 0)), .done)
        assertEqual(DictionaryRequestPromptPolicy.afterAdd(.saved(added: 0, conflicts: 0)), .done)
        assertEqual(DictionaryRequestPromptPolicy.afterAdd(.gone), .done)
        if case .doneWithResult(let title, let detail) = DictionaryRequestPromptPolicy.afterAdd(.saved(added: 2, conflicts: 1)) {
            assertEqual(title, "Added 2 words")
            assertTrue(detail.contains("1 word wasn't added"), detail)
        } else {
            assertTrue(false, "a partial add says so")
        }
        assertEqual(
            DictionaryRequestPromptPolicy.afterAdd(.saved(added: 0, conflicts: 3)),
            .doneWithResult(
                title: "No words added",
                detail: "3 words weren't added: your dictionary already has a different fix for them. Change them in Settings › General if you want."
            ),
            "an add where every word conflicted doesn't read as success"
        )
        assertEqual(DictionaryRequestPromptPolicy.afterAdd(.full("full")), .keep(problem: "full"))
        assertEqual(DictionaryRequestPromptPolicy.afterAdd(.failed("lock")), .keep(problem: "lock"))
    }
}
