func testDictationMessageActionFollowUp() {
    runSuite("A message action that starts work keeps the island up") {
        assertFalse(
            DictationMessageActionFollowUp.closesIsland(actionShowsNothingNext: false, stillOnClearedMessage: true),
            "an action that returns before its async work shows anything (Transcribe captured audio, Retry saving) keeps the island"
        )
        assertFalse(
            DictationMessageActionFollowUp.closesIsland(actionShowsNothingNext: false, stillOnClearedMessage: false),
            "a retry that already moved on is left alone"
        )
    }

    runSuite("A message action that shows nothing next closes the island") {
        assertTrue(
            DictationMessageActionFollowUp.closesIsland(actionShowsNothingNext: true, stillOnClearedMessage: true),
            "Open microphone settings doesn't leave the island on Writing"
        )
        assertFalse(
            DictationMessageActionFollowUp.closesIsland(actionShowsNothingNext: true, stillOnClearedMessage: false),
            "unless the handler put another message or state up first"
        )
    }
}
