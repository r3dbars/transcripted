func testDictationEscapeCancelPolicy() {
    runSuite("DictationEscapeCancelPolicy cancels at once before much audio exists") {
        assertEqual(
            DictationEscapeCancelPolicy.decision(capturedSeconds: nil, secondsSinceFirstPress: nil),
            .cancel,
            "Esc before the mic starts recording should cancel straight away"
        )
        assertEqual(
            DictationEscapeCancelPolicy.decision(capturedSeconds: 4.9, secondsSinceFirstPress: nil),
            .cancel,
            "a short take has little to lose, so one Esc cancels"
        )
    }

    runSuite("DictationEscapeCancelPolicy asks before discarding a long take") {
        assertEqual(
            DictationEscapeCancelPolicy.decision(capturedSeconds: 240, secondsSinceFirstPress: nil),
            .askToConfirm,
            "a stray Esc must not silently throw away a long hands-free dictation"
        )
        assertEqual(
            DictationEscapeCancelPolicy.decision(capturedSeconds: 240, secondsSinceFirstPress: 1.2),
            .cancel,
            "a second Esc inside the window confirms the discard"
        )
        assertEqual(
            DictationEscapeCancelPolicy.decision(capturedSeconds: 240, secondsSinceFirstPress: 3.5),
            .askToConfirm,
            "an Esc long after the first one asks again instead of discarding"
        )
        assertEqual(
            DictationEscapeCancelPolicy.decision(capturedSeconds: 240, secondsSinceFirstPress: -1),
            .askToConfirm,
            "a clock that went backwards never counts as a confirm"
        )
        assertEqual(
            DictationEscapeCancelPolicy.confirmNotice,
            "Press Esc again to discard",
            "the confirm prompt says what the second press does"
        )
    }

    runSuite("DictationEscapeCancelPolicy keeps a take whose paste already went out") {
        assertEqual(
            DictationEscapeCancelPolicy.sessionAction(isDictating: true, pasteSentForThisTake: true),
            .keepTake,
            "Esc pressed to close an autocomplete after the words were pasted must not drop the take from Dictations"
        )
        assertEqual(
            DictationEscapeCancelPolicy.sessionAction(isDictating: true, pasteSentForThisTake: false),
            .cancel,
            "before the paste goes out, Esc still cancels the take"
        )
        assertEqual(
            DictationEscapeCancelPolicy.sessionAction(isDictating: false, pasteSentForThisTake: false),
            .dismissMessage,
            "with no take running, Esc only closes the message"
        )
    }
}
