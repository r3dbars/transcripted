import Foundation

func testCohereUseEpochs() {
    runSuite("A Cohere removal decided before the variant was picked again keeps its files") {
        let epochs = CohereUseEpochs()
        let decided = epochs.epoch(of: .transcribe2B)
        assertTrue(epochs.isUnchanged(.transcribe2B, since: decided), "nothing happened since: the removal may go ahead")

        // The removal waits behind Nano's work on the engine; meanwhile the
        // person picks the 2B again (or a job claims it).
        epochs.noteUse(of: .transcribe2B)
        assertFalse(epochs.isUnchanged(.transcribe2B, since: decided),
                    "picking it again stops the queued removal")
    }

    runSuite("Using one Cohere variant never blocks removing the other") {
        let epochs = CohereUseEpochs()
        let decided = epochs.epoch(of: .transcribe2B)
        epochs.noteUse(of: .nano)
        epochs.noteUse(of: .nano)
        assertTrue(epochs.isUnchanged(.transcribe2B, since: decided))
    }
}
