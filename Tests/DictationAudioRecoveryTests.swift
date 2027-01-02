import Foundation

// A take that decodes to nothing over speech-like sound gets exactly one more
// try, on audio the model hasn't already seen, whichever engine is in use.

@MainActor
func testDictationAudioRecovery() async {
    let rate = Int(TranscriptedConstants.parakeetSampleRate)
    func tone(seconds: Double, amplitude: Float = 0.6) -> [Float] {
        (0..<Int(seconds * Double(rate))).map { amplitude * sin(Float($0) * 0.2) }
    }
    func quiet(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * Double(rate)))
    }
    func retry(_ samples: [Float]) -> [Float]? {
        DictationAudioRecovery.retrySamples(from: samples, sampleRate: Double(rate))
    }

    runSuite("A loud take with sound from end to end gets a second try with silence around it") {
        let take = tone(seconds: 5)
        guard let samples = retry(take) else {
            assertTrue(false, "nothing to trim or boost must not mean no second try")
            return
        }
        assertEqual(samples.count, take.count + rate, "half a second of silence on each side")
        assertEqual(Array(samples[(rate / 2)..<(rate / 2 + take.count)]), take, "the take itself is unchanged")
        assertTrue(samples.prefix(rate / 2).allSatisfy { $0 == 0 })
        assertTrue(samples.suffix(rate / 2).allSatisfy { $0 == 0 })
    }

    runSuite("Trimming a sliver of quiet doesn't count as different audio") {
        let take = quiet(seconds: 0.3) + tone(seconds: 3)
        guard let samples = retry(take) else {
            assertTrue(false, "expected a second try")
            return
        }
        assertTrue(samples.count > take.count, "a 50 ms trim alone would repeat the same decode")
    }

    runSuite("One short word gets a second try long enough for the model") {
        for take in [quiet(seconds: 1) + tone(seconds: 0.3) + quiet(seconds: 1), tone(seconds: 0.4)] {
            guard let samples = retry(take) else {
                assertTrue(false, "a short active part must not mean no second try")
                continue
            }
            assertTrue(TranscriptedConstants.hasMinimumParakeetAudioSamples(samples.count))
        }
    }

    runSuite("A quiet take with long pauses is still trimmed and boosted, with no silence added") {
        let take = quiet(seconds: 2) + tone(seconds: 2, amplitude: 0.05) + quiet(seconds: 2)
        guard let samples = retry(take) else {
            assertTrue(false, "expected a second try")
            return
        }
        assertTrue(samples.count < take.count - 2 * rate, "the pauses are trimmed")
        assertTrue((samples.map { abs($0) }.max() ?? 0) > 0.4, "the speech is boosted")
    }

    runSuite("Silence gets no second try") {
        assertNil(retry(quiet(seconds: 3)))
        assertNil(retry([]))
    }

    await runSuite("Words on the first try mean one decode") {
        var calls = 0
        let attempt = try? await DictationEmptyRetry.run(samples: tone(seconds: 3)) { _ in
            calls += 1
            return "hello"
        }
        assertEqual(attempt, DictationEmptyRetry.Attempt(text: "hello", outcome: nil))
        assertEqual(calls, 1)
    }

    await runSuite("An empty first try is decoded once more on different audio and its words are used") {
        let take = tone(seconds: 3)
        var heard: [[Float]] = []
        let attempt = try? await DictationEmptyRetry.run(samples: take) { samples in
            heard.append(samples)
            return heard.count == 1 ? "  " : "hello"
        }
        assertEqual(attempt, DictationEmptyRetry.Attempt(text: "hello", outcome: .recovered))
        assertEqual(heard.count, 2)
        assertEqual(heard.first, take, "the first try is the take as recorded")
        assertFalse(heard.last == take, "the second must not repeat it")
    }

    await runSuite("A second empty answer stops there") {
        var calls = 0
        let attempt = try? await DictationEmptyRetry.run(samples: tone(seconds: 3)) { _ in
            calls += 1
            return ""
        }
        assertEqual(attempt?.outcome, .empty)
        assertEqual(calls, 2)
    }

    await runSuite("Silence is decoded once, so a second try can't invent words for it") {
        var calls = 0
        let attempt = try? await DictationEmptyRetry.run(samples: quiet(seconds: 3)) { _ in
            calls += 1
            return ""
        }
        assertEqual(attempt?.outcome, .notAttempted)
        assertEqual(calls, 1)
    }

    await runSuite("A second try that fails keeps the take empty; a cancelled one stops the take") {
        struct Failed: Error {}
        func run(secondThrows error: any Error) async throws -> DictationEmptyRetry.Attempt {
            var calls = 0
            return try await DictationEmptyRetry.run(samples: tone(seconds: 3)) { _ in
                calls += 1
                if calls == 2 { throw error }
                return ""
            }
        }
        let failed = try? await run(secondThrows: Failed())
        assertEqual(failed, DictationEmptyRetry.Attempt(text: "", outcome: .failed))
        do {
            _ = try await run(secondThrows: CancellationError())
            assertTrue(false, "cancellation must get through")
        } catch {
            assertTrue(error is CancellationError)
        }
    }

    runSuite("The second try's result reaches analytics on both outcomes") {
        for (event, outcome) in [("dictation_audio_needs_recovery", DictationEmptyInferencePolicy.RetryOutcome.empty),
                                 ("dictation_audio_needs_recovery", .notAttempted),
                                 ("dictation_completed", .recovered)] {
            let sent = AnalyticsPayloadSanitizer.sanitizeProperties(
                ["retry_outcome_kind": outcome.rawValue],
                allowedKeys: AnalyticsEventPolicy.policy(forEvent: event)?.allowedProperties ?? []
            )
            assertEqual(sent["retry_outcome_kind"], outcome.rawValue, event)
        }
    }
}
