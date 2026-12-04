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

    runSuite("DictionaryRequestPrompt shows a few rules and counts the rest") {
        let many = request((1...11).map { ("Term\($0)", "Term\($0)") })
        let content = DictionaryRequestPromptContent(request: many)
        assertEqual(content.lines.count, DictionaryRequestPromptContent.maxShownLines)
        assertEqual(content.moreLine, "+3 more")
    }

    runSuite("DictionaryRequestPrompt keeps a request it couldn't add and says why") {
        assertEqual(DictionaryRequestPromptPolicy.afterAdd(.added(2)), .done)
        assertEqual(DictionaryRequestPromptPolicy.afterAdd(.nothingNew), .done)
        assertEqual(DictionaryRequestPromptPolicy.afterAdd(.full("full")), .keep(problem: "full"))
        assertEqual(DictionaryRequestPromptPolicy.afterAdd(.failed("lock")), .keep(problem: "lock"))
    }
}
