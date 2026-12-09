import Foundation

/// Promises for the person's summary choices: the instruction and the
/// Short/Detailed length reach the on-device request, the defaults change
/// nothing, and a Detailed summary is kept longer and marked in the file.
func testMeetingTitlesSummaryOptions() async {
    func requestParts(_ options: MeetingTitlesSummaryOptions) -> (system: String, maxTokens: Int?) {
        let bytes = MeetingTitlesPrompt.chatRequestBody(transcript: "You: hello", options: options)
        let body = (try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]) ?? [:]
        let messages = body["messages"] as? [[String: String]]
        return (messages?.first?["content"] ?? "", body["max_tokens"] as? Int)
    }

    runSuite("No instruction and Short send the tested request, byte for byte") {
        assertEqual(
            MeetingTitlesPrompt.chatRequestBody(transcript: "You: hello", options: .standard),
            MeetingTitlesPrompt.chatRequestBody(transcript: "You: hello")
        )
        assertEqual(MeetingTitlesPrompt.system(for: .standard), MeetingTitlesPrompt.system)
        let blank = MeetingTitlesSummaryOptions(length: .short, instruction: "  \n\t ")
        assertTrue(blank.isStandard, "an instruction of only spaces counts as none")
        assertEqual(MeetingTitlesPrompt.system(for: blank), MeetingTitlesPrompt.system)
    }

    runSuite("A custom instruction is sent to the model after the standard rules") {
        let instruction = "Say what the meeting was about, not what it concluded."
        let parts = requestParts(MeetingTitlesSummaryOptions(length: .short, instruction: instruction))
        assertTrue(parts.system.hasPrefix(MeetingTitlesPrompt.system), "the standard rules stay, in front")
        assertTrue(parts.system.hasSuffix(instruction), "the instruction is the last thing the model reads")
        assertEqual(parts.maxTokens, 400, "Short keeps the short reply budget")
    }

    runSuite("An instruction is one clean line, capped in length") {
        let options = MeetingTitlesSummaryOptions(length: .short, instruction: "Topics first.\n\nNo\u{0007} outcomes.\u{2028}Thanks")
        assertEqual(options.instruction, "Topics first. No outcomes. Thanks")
        let long = MeetingTitlesSummaryOptions(length: .short, instruction: String(repeating: "word ", count: 200))
        assertTrue(long.instruction.count <= MeetingTitlesSummaryOptions.maxInstructionCharacters)
        assertTrue(!long.instruction.hasSuffix(" "))
    }

    runSuite("Detailed asks for a longer summary with more room to answer") {
        let short = requestParts(.standard)
        let detailed = requestParts(MeetingTitlesSummaryOptions(length: .detailed, instruction: ""))
        assertTrue(short.system.contains("summary: 2 or 3 short sentences"))
        assertTrue(!detailed.system.contains("summary: 2 or 3 short sentences"), "Detailed replaces the short rule")
        assertTrue(detailed.system.contains("summary: one paragraph of 5 to 8"))
        assertTrue((detailed.maxTokens ?? 0) > (short.maxTokens ?? 0), "Detailed gets a bigger reply budget")
        assertTrue(
            (detailed.maxTokens ?? 0) + MeetingTitlesFit.promptTokenBudget <= 40_960,
            "the prompt budget plus the reply still fit the helper's context"
        )
    }

    runSuite("Short keeps three summary sentences; Detailed keeps up to eight") {
        let reply = "One. Two. Three. Four. Five. Six. Seven. Eight. Nine. Ten."
        assertEqual(MeetingTitlesGuards.summary(reply, length: .short), "One. Two. Three.")
        assertEqual(
            MeetingTitlesGuards.summary(reply, length: .detailed),
            "One. Two. Three. Four. Five. Six. Seven. Eight."
        )
        assertEqual(
            MeetingTitlesGuards.summary("One. You will do two. Three.", length: .detailed),
            "One. Three.",
            "Detailed still drops tasks handed to the recorder"
        )
    }

    await runSuite("The labeler sends the chosen options and guards the reply at that length") {
        let sentences = (1...8).map { "Point \($0) came up." }.joined(separator: " ")
        let engine = FakeTitlesEngine(
            reply: #"{"title": "Vendor contract renewal", "line": "The renewal goes ahead.", "summary": "\#(sentences)"}"#
        )
        let turns = MeetingTitlesLabeler.labelableTurns(fromMeetingMarkdown: MeetingTitlesFixtures.meetingMarkdown()) ?? []
        let options = MeetingTitlesSummaryOptions(length: .detailed, instruction: "Name the topics.")
        let outcome = try? await MeetingTitlesLabeler.label(turns, engine: engine, options: options)
        guard case .labeled(let label, _)? = outcome else {
            assertTrue(false, "expected a label")
            return
        }
        assertEqual(label.summary, sentences, "all eight sentences are kept for Detailed")
        let sent = engine.chatBodies.last.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let system = (sent?["messages"] as? [[String: String]])?.first?["content"] ?? ""
        assertEqual(system, MeetingTitlesPrompt.system(for: options))
    }

    runSuite("Options read from preferences, with unknown or missing values falling back to the defaults") {
        let suite = "MeetingTitlesSummaryOptionsTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assertTrue(false, "test defaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        assertEqual(MeetingTitlesSummaryOptions.load(from: defaults), .standard)
        defaults.set("detailed", forKey: MeetingTitlesSummaryOptions.lengthKey)
        defaults.set("Topics, not outcomes.", forKey: MeetingTitlesSummaryOptions.instructionKey)
        assertEqual(
            MeetingTitlesSummaryOptions.load(from: defaults),
            MeetingTitlesSummaryOptions(length: .detailed, instruction: "Topics, not outcomes.")
        )
        defaults.set("enormous", forKey: MeetingTitlesSummaryOptions.lengthKey)
        assertEqual(MeetingTitlesSummaryOptions.load(from: defaults).length, .short)
    }

    runSuite("A Detailed summary is marked in the frontmatter and mirrored in full under ## Summary; Short adds no key") {
        let detailedSummary = "Two bids were compared. The current vendor was cheaper. Support times came up. The renewal goes ahead."
        let label = MeetingTitlesLabel(title: nil, line: "The renewal goes ahead.", summary: detailedSummary)
        let raw = MeetingTitlesFixtures.meetingMarkdown()
        let detailed = MeetingTitlesFrontmatterWriter.markdown(
            byApplying: label, replaceableTitle: nil, speakers: "s1", summaryLength: .detailed, to: raw
        ) ?? ""
        let values = TranscriptFrontmatter.values(in: detailed) ?? [:]
        assertEqual(values["ai_summary_length"], "detailed")
        assertEqual(values["ai_summary"], detailedSummary)
        assertEqual(MeetingTitlesBody.summary(in: TranscriptFrontmatter.body(in: detailed) ?? ""), detailedSummary)

        let short = MeetingTitlesFrontmatterWriter.markdown(
            byApplying: label, replaceableTitle: nil, speakers: "s1", to: raw
        ) ?? ""
        assertNil((TranscriptFrontmatter.values(in: short) ?? [:])["ai_summary_length"])

        // A later Short relabel drops the old Detailed marker.
        let relabeled = MeetingTitlesFrontmatterWriter.markdown(
            byApplying: label, replaceableTitle: nil, speakers: "s2", to: detailed
        ) ?? ""
        assertNil((TranscriptFrontmatter.values(in: relabeled) ?? [:])["ai_summary_length"])
    }

    runSuite("The model that wrote a summary is read back and named for the card") {
        let fields = MeetingTitlesFields(frontmatterValues: [
            "ai_summary": "Two bids were compared.",
            "ai_summary_model": "gemma-4-e2b-it-q4km",
        ])
        assertEqual(fields.model, "gemma-4-e2b-it-q4km")
        assertEqual(fields.modelCredit, "Summary by Gemma 4 E2B")
        let other = MeetingTitlesFields(frontmatterValues: ["ai_summary": "x", "ai_summary_model": "my-local-model"])
        assertEqual(other.modelCredit, "Summary by my-local-model", "an unknown model shows its saved id")
        let noSummary = MeetingTitlesFields(frontmatterValues: [
            "ai_summary_status": "too_short",
            "ai_summary_model": "gemma-4-e2b-it-q4km",
        ])
        assertNil(noSummary.modelCredit, "no credit line without a line or summary")
    }
}
