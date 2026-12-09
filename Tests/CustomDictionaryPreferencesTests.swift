import Foundation

func testCustomDictionaryPreferences() {
    runSuite("CustomDictionaryPreferences cached parsing follows raw values across suites and external edits") {
        let (first, firstName) = makeCustomDictionaryDefaults()
        let (second, secondName) = makeCustomDictionaryDefaults()
        defer {
            first.removePersistentDomain(forName: firstName)
            second.removePersistentDomain(forName: secondName)
        }
        CustomDictionaryPreferences.setRawText("aye -> A", userDefaults: first)
        CustomDictionaryPreferences.setRawText("bee -> B", userDefaults: second)
        for _ in 0..<3 {
            assertEqual(CustomDictionaryPreferences.entries(userDefaults: first), [CustomDictionaryEntry(spoken: "aye", replacement: "A")], "cache must follow the requested suite")
            assertEqual(CustomDictionaryPreferences.entries(userDefaults: second), [CustomDictionaryEntry(spoken: "bee", replacement: "B")], "cache must not leak another suite")
        }
        first.set("see -> C", forKey: "customDictionaryRawText")
        assertEqual(CustomDictionaryPreferences.entries(userDefaults: first), [CustomDictionaryEntry(spoken: "see", replacement: "C")], "direct preference edits must invalidate by value")
        first.removeObject(forKey: "customDictionaryRawText")
        assertEqual(CustomDictionaryPreferences.entries(userDefaults: first), [], "clearing preferences must clear cached content")
    }

    runSuite("CustomDictionaryPreferences applies words another process appends") {
        // The CLI (and the approval prompt) append "heard -> Term" lines to
        // this preference; the CLI from its own process (a second UserDefaults instance
        // stands in for it). The app must use them on the next transcript and
        // tell an open Settings editor through the KVO property.
        let (app, suiteName) = makeCustomDictionaryDefaults()
        defer { app.removePersistentDomain(forName: suiteName) }
        CustomDictionaryPreferences.setRawText("- PostHog", userDefaults: app)
        assertEqual(CustomDictionaryTextProcessor.apply(to: "ask tilled line", entries: CustomDictionaryPreferences.entries(userDefaults: app)), "ask tilled line", "not a rule yet")

        final class Observer: NSObject {
            var changes = 0
            override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
                changes += 1
            }
        }
        let observer = Observer()
        app.addObserver(observer, forKeyPath: "customDictionaryRawText", options: [.new], context: nil)
        defer { app.removeObserver(observer, forKeyPath: "customDictionaryRawText") }

        let tool = UserDefaults(suiteName: suiteName)!
        tool.set("- PostHog\nKubernetes\ntilled line -> Tilde Line", forKey: CustomDictionaryFormat.preferenceKey)

        assertEqual(app.customDictionaryRawText, "- PostHog\nKubernetes\ntilled line -> Tilde Line", "the KVO property reads the preference")
        assertEqual(
            CustomDictionaryTextProcessor.apply(to: "ask tilled line about kubernetes", entries: CustomDictionaryPreferences.entries(userDefaults: app)),
            "ask Tilde Line about Kubernetes",
            "appended rules apply on the next call"
        )
        assertTrue(observer.changes > 0, "an open Settings editor hears the change")
    }

    runSuite("CustomDictionaryOutsideChange finds what another process added, removed or changed") {
        let change = CustomDictionaryOutsideChange(
            lastSaved: "PostHog\nokay ours -> OKRs\ngraph ana -> Graphana",
            stored: "PostHog\ngraph ana -> Grafana\nKubernetes"
        )
        assertEqual(change.added, [
            CustomDictionaryEntry(spoken: "graph ana", replacement: "Grafana"),
            CustomDictionaryEntry(spoken: "Kubernetes", replacement: "Kubernetes"),
        ], "a new phrase and a changed fix are additions")
        assertEqual(change.removedKeys, ["okay ours", "graph ana"], "a gone rule and the old fix are removals")
        assertTrue(CustomDictionaryOutsideChange(lastSaved: "- PostHog", stored: "PostHog").isEmpty, "the same rules written differently are no change")
    }

    runSuite("CustomDictionaryCapacity never drops a saved rule to fit") {
        let saved = (1...199).map { "Saved\($0)" }.joined(separator: "\n")
        let fits = CustomDictionaryCapacity.fit(desired: saved + "\nLocal1", committed: saved)
        assertFalse(fits.droppedLocal, "200 rules fit")
        let committed = saved + "\nAgentWord"
        // The editor's rows: the agent's word merged in, plus a new local row.
        let over = CustomDictionaryCapacity.fit(desired: saved + "\nAgentWord\nLocal1", committed: committed)
        assertTrue(over.droppedLocal, "the 201st rule is the editor's own new row")
        let kept = Set(CustomDictionaryFormat.entries(from: over.raw).map(\.replacement))
        assertTrue(kept.contains("AgentWord"), "the saved word survives")
        assertFalse(kept.contains("Local1"))
        assertEqual(kept.count, 200)
    }

    runSuite("CustomDictionaryCapacity keeps a saved rule whose edit doesn't fit") {
        // Fill the text limit, then lengthen one saved rule's fix.
        var lines = (1...140).map { "Word\($0) -> " + String(repeating: "x", count: 70) }
        let saved = lines.joined(separator: "\n")
        assertTrue(saved.count <= CustomDictionaryFormat.maxRawTextLength)
        let room = CustomDictionaryFormat.maxRawTextLength - saved.count
        lines[0] = "Word1 -> " + String(repeating: "x", count: 70 + room + 5)
        let fitted = CustomDictionaryCapacity.fit(desired: lines.joined(separator: "\n"), committed: saved)
        assertTrue(fitted.droppedLocal, "the edit doesn't fit")
        let word1 = CustomDictionaryFormat.entries(from: fitted.raw).first { $0.spoken == "Word1" }
        assertEqual(word1?.replacement, String(repeating: "x", count: 70), "the saved version stays instead of the rule disappearing")
        assertEqual(CustomDictionaryFormat.entries(from: fitted.raw).count, 140)
    }

    runSuite("CustomDictionaryOutsideChange folds rules saved elsewhere into typed text, saved rule first") {
        let change = CustomDictionaryOutsideChange(lastSaved: "Acme", stored: "Acme\nacmee -> Acme\nKubernetes")
        let typed = "Acme\nacmee -> Acme Labs\nGrafana"
        let merged = change.applied(toText: typed)
        assertTrue(merged.conflicted, "the user is told their unsaved line gave way")
        assertEqual(
            Set(CustomDictionaryFormat.entries(from: merged.text)),
            [
                CustomDictionaryEntry(spoken: "Acme", replacement: "Acme"),
                CustomDictionaryEntry(spoken: "Grafana", replacement: "Grafana"),
                CustomDictionaryEntry(spoken: "acmee", replacement: "Acme"),
                CustomDictionaryEntry(spoken: "Kubernetes", replacement: "Kubernetes"),
            ],
            "the saved rule wins and nothing saved elsewhere is lost"
        )
    }

    runSuite("CustomDictionaryApproval adds a request's new rules in one transaction") {
        let (defaults, suiteName) = makeCustomDictionaryDefaults()
        let lockFolder = FileManager.default.temporaryDirectory.appendingPathComponent("dictionary-lock-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: lockFolder)
        }
        let commit: ((String) throws -> String?) throws -> String = { change in
            try CustomDictionaryPreferences.commit(
                userDefaults: defaults,
                domain: suiteName,
                lockURL: lockFolder.appendingPathComponent(CustomDictionaryLockFile.name),
                change
            )
        }
        CustomDictionaryPreferences.setRawText("post hog -> PostHog", userDefaults: defaults)
        let request = CustomDictionaryRequest(
            version: CustomDictionaryRequest.currentVersion,
            id: UUID().uuidString,
            createdAt: Date(),
            rules: [.init(heard: "Post Hog", term: "PostHog"), .init(heard: "Kubernetes", term: "Kubernetes")]
        )
        assertEqual(CustomDictionaryApproval.add(request, commit: commit), .saved(added: 1, conflicts: 0), "only the new rule is added")
        assertEqual(CustomDictionaryPreferences.rawText(userDefaults: defaults), "post hog -> PostHog\nKubernetes")
        assertEqual(CustomDictionaryApproval.add(request, commit: commit), .saved(added: 0, conflicts: 0), "pressing Add twice changes nothing")
        let other = CustomDictionaryRequest(version: 1, id: UUID().uuidString, createdAt: Date(), rules: [.init(heard: "post hog", term: "Posthog"), .init(heard: "Grafana", term: "Grafana")])
        assertEqual(CustomDictionaryApproval.add(other, commit: commit), .saved(added: 1, conflicts: 1), "a word with a different saved fix is counted, not added")
        assertEqual(CustomDictionaryPreferences.rawText(userDefaults: defaults), "post hog -> PostHog\nKubernetes\nGrafana")

        CustomDictionaryPreferences.setRawText((1...200).map { "Word\($0)" }.joined(separator: "\n"), userDefaults: defaults)
        let extra = CustomDictionaryRequest(version: 1, id: UUID().uuidString, createdAt: Date(), rules: [.init(heard: "Extra", term: "Extra")])
        if case .full = CustomDictionaryApproval.add(extra, commit: commit) {} else { assertTrue(false, "a full dictionary is reported, not cut") }
        assertEqual(CustomDictionaryPreferences.entries(from: CustomDictionaryPreferences.rawText(userDefaults: defaults)).count, 200)
    }

    runSuite("CustomDictionaryPreferences.commit refuses to write without the lock") {
        let (defaults, suiteName) = makeCustomDictionaryDefaults()
        let lockFolder = FileManager.default.temporaryDirectory.appendingPathComponent("dictionary-lock-\(UUID().uuidString)")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: lockFolder)
        }
        let lockURL = lockFolder.appendingPathComponent(CustomDictionaryLockFile.name)
        try? FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: true)
        var threw = false
        do {
            try CustomDictionaryPreferences.commit(userDefaults: defaults, domain: suiteName, lockURL: lockURL) { _ in "Acme" }
        } catch {
            threw = true
        }
        assertTrue(threw, "a lock that can't be taken fails the write")
        assertEqual(CustomDictionaryPreferences.rawText(userDefaults: defaults), "", "and nothing is saved")
    }

    runSuite("CustomDictionaryPreferences defaults to an empty dictionary") {
        let (defaults, suiteName) = makeCustomDictionaryDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        assertEqual(CustomDictionaryPreferences.rawText(userDefaults: defaults), "", "raw text should default empty")
        assertEqual(CustomDictionaryPreferences.entries(userDefaults: defaults), [], "entries should default empty")
    }

    runSuite("CustomDictionaryPreferences parses terms and corrections") {
        let rawText = """

        PostHog
        r three d bars -> r3dbars
        - parakeet tdt v3 => Parakeet TDT V3
        * jay son = JSON
        PostHog

        """

        let entries = CustomDictionaryPreferences.entries(from: rawText)

        assertEqual(
            entries,
            [
                CustomDictionaryEntry(spoken: "PostHog", replacement: "PostHog"),
                CustomDictionaryEntry(spoken: "r three d bars", replacement: "r3dbars"),
                CustomDictionaryEntry(spoken: "parakeet tdt v3", replacement: "Parakeet TDT V3"),
                CustomDictionaryEntry(spoken: "jay son", replacement: "JSON"),
            ],
            "parser should trim blank lines, bullets, corrections, and duplicate sources"
        )
    }

    runSuite("CustomDictionary editor refuses only rows that would read back as a different rule") {
        for word in ["E=mc2", "a->b", "x => y"] {
            assertTrue(CustomDictionaryFormat.containsRuleDelimiter(word), "\(word) holds a delimiter")
            assertTrue(
                CustomDictionaryFormat.editorRowSplitsAtDelimiter(spoken: word, replacement: ""),
                "bare \(word) would save as a different rule"
            )
            assertEqual(CustomDictionaryFormat.editorLine(spoken: word, replacement: ""), nil, "bare \(word) isn't saved")
            assertEqual(CustomDictionaryFormat.editorLine(spoken: word, replacement: word), nil, "\(word) fixed to itself isn't saved")
        }
        assertEqual(
            CustomDictionaryFormat.editorLine(spoken: "a->b", replacement: "ab"),
            nil,
            "a Mistake holding '->' would split there, so it isn't saved"
        )
        for word in ["PostHog", "e-mail", "C++", "a > b"] {
            assertFalse(CustomDictionaryFormat.containsRuleDelimiter(word), "\(word) saves as written")
            assertEqual(CustomDictionaryFormat.editorLine(spoken: word, replacement: ""), word, "\(word) saves as written")
        }

        // Rules whose Fix (or a Mistake with a Fix) holds "=" or "=>" read back
        // as the same rule, so editing anything else in Settings keeps them.
        let saved = """
        equals -> =
        arrow -> ->
        fat arrow -> =>
        E=mc2 -> E=mc²
        a => b -> a⇒b
        """
        let reparsed = CustomDictionaryPreferences.entries(from: saved)
        assertEqual(reparsed.count, 5, "every saved rule parses")
        let lines = reparsed.compactMap { CustomDictionaryFormat.editorLine(spoken: $0.spoken, replacement: $0.replacement) }
        assertEqual(lines.joined(separator: "\n"), saved, "each rule saves back as the same line")
        assertEqual(CustomDictionaryPreferences.entries(from: lines.joined(separator: "\n")), reparsed, "and reads back as the same rule")
        assertEqual(
            CustomDictionarySaveNote.text(saveFailed: false, droppedLocal: false, delimiterRow: true),
            "A word can't contain \"->\", \"=>\" or \"=\", so that row isn't saved.",
            "the editor says why the row isn't saved"
        )
        assertEqual(CustomDictionarySaveNote.text(saveFailed: false, droppedLocal: false), nil, "no note without a problem")
    }

    runSuite("CustomDictionaryPreferences persists raw text") {
        let (defaults, suiteName) = makeCustomDictionaryDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        CustomDictionaryPreferences.setRawText("post hog -> PostHog", userDefaults: defaults)

        assertEqual(
            CustomDictionaryPreferences.rawText(userDefaults: defaults),
            "post hog -> PostHog",
            "raw dictionary text should persist"
        )
        assertEqual(
            CustomDictionaryPreferences.entries(userDefaults: defaults),
            [CustomDictionaryEntry(spoken: "post hog", replacement: "PostHog")],
            "persisted raw text should parse into entries"
        )
    }

    runSuite("CustomDictionaryTextProcessor applies preferred casing and spoken corrections") {
        let entries = CustomDictionaryPreferences.entries(from: """
        PostHog
        r three d bars -> r3dbars
        g rpc -> gRPC
        c plus plus -> C++
        """)

        let corrected = CustomDictionaryTextProcessor.apply(
            to: "we use posthog, r three d bars, g rpc, and c plus plus.",
            entries: entries
        )

        assertEqual(
            corrected,
            "we use PostHog, r3dbars, gRPC, and C++.",
            "processor should apply dictionary replacements case-insensitively"
        )
    }

    runSuite("CustomDictionaryTextProcessor respects word boundaries") {
        let entries = [CustomDictionaryEntry(spoken: "cat", replacement: "CAT")]

        let corrected = CustomDictionaryTextProcessor.apply(
            to: "the cat should not alter concatenate or bobcat",
            entries: entries
        )

        assertEqual(
            corrected,
            "the CAT should not alter concatenate or bobcat",
            "processor should not replace inside larger words"
        )
    }

    runSuite("CustomDictionaryTextProcessor applies corrections inside Chinese and Japanese text") {
        let entries = CustomDictionaryPreferences.entries(from: """
        とうきょう -> 東京
        post hog -> PostHog
        """)

        assertEqual(
            CustomDictionaryTextProcessor.apply(to: "私はとうきょうに行きます", entries: entries),
            "私は東京に行きます",
            "a correction between kana with no spaces still applies"
        )
        assertEqual(
            CustomDictionaryTextProcessor.apply(to: "我们用post hog看数据", entries: entries),
            "我们用PostHog看数据",
            "a Latin term next to Han characters still applies"
        )
        assertEqual(
            CustomDictionaryTextProcessor.apply(to: "the post hogs stay", entries: entries),
            "the post hogs stay",
            "Latin word boundaries still hold"
        )
    }

    runSuite("CustomDictionaryTextProcessor prefers longer terms and flexible spacing") {
        let entries = CustomDictionaryPreferences.entries(from: """
        llama -> Llama
        llama stack -> Llama Stack
        """)

        let corrected = CustomDictionaryTextProcessor.apply(
            to: "llama   stack uses llama",
            entries: entries
        )

        assertEqual(
            corrected,
            "Llama Stack uses Llama",
            "processor should match longer phrases before shorter terms and tolerate extra spaces"
        )
    }

    runSuite("CustomDictionaryTextProcessor picks up dictionary changes between calls") {
        let original = [CustomDictionaryEntry(spoken: "post hog", replacement: "PostHog")]

        assertEqual(
            CustomDictionaryTextProcessor.apply(to: "post hog events", entries: original),
            "PostHog events",
            "first call should apply the original replacement"
        )
        assertEqual(
            CustomDictionaryTextProcessor.apply(to: "post hog events", entries: original),
            "PostHog events",
            "repeated calls with unchanged entries should keep applying the same replacement"
        )

        let updated = [CustomDictionaryEntry(spoken: "post hog", replacement: "Post Hog Inc")]

        assertEqual(
            CustomDictionaryTextProcessor.apply(to: "post hog events", entries: updated),
            "Post Hog Inc events",
            "changed entries must take effect immediately, not serve a stale replacement"
        )
        assertEqual(
            CustomDictionaryTextProcessor.apply(to: "post hog events", entries: []),
            "post hog events",
            "clearing the dictionary must stop replacements immediately"
        )
    }

    runSuite("CustomDictionaryTextProcessor escapes replacement templates") {
        let entries = [
            CustomDictionaryEntry(spoken: "home bin", replacement: "$HOME\\bin")
        ]

        let corrected = CustomDictionaryTextProcessor.apply(
            to: "open home bin",
            entries: entries
        )

        assertEqual(
            corrected,
            "open $HOME\\bin",
            "processor should preserve dollar signs and backslashes in replacements"
        )
    }
}

private func makeCustomDictionaryDefaults() -> (UserDefaults, String) {
    let suiteName = "CustomDictionaryPreferencesTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    return (defaults, suiteName)
}
