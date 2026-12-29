import Foundation

@MainActor
func testLiveMeetingTranscriptJobs() async {
    let first = UUID(), second = UUID()
    let jobA = UUID(), jobB = UUID()

    await runSuite("Live transcript follows only its own pipeline save") {
        var jobs = LiveMeetingTranscriptJobs()
        jobs.enqueue(jobID: jobA, sessionID: first)
        jobs.start(jobID: jobA)
        jobs.enqueue(jobID: jobB, sessionID: second)
        assertNil(jobs.takeSaved(origin: .speakerReview, savedTaskID: jobA))
        assertNil(jobs.takeSaved(origin: .pipeline, savedTaskID: nil))
        assertNil(jobs.takeSaved(origin: .pipeline, savedTaskID: jobB))
        assertEqual(jobs.takeSaved(origin: .pipeline, savedTaskID: jobA), first)
        assertNil(jobs.runningJobID, "completion cannot discard the saved session")
        jobs.start(jobID: jobB)
        assertNil(jobs.takeSaved(origin: .pipeline, savedTaskID: jobA))
        assertEqual(jobs.takeSaved(origin: .pipeline, savedTaskID: jobB), second)
        assertTrue(jobs.cancelAll().isEmpty)
    }

    await runSuite("Live transcript failure, skipped audio and cancel retire their sessions once") {
        var jobs = LiveMeetingTranscriptJobs()
        jobs.enqueue(jobID: jobA, sessionID: first)
        jobs.enqueue(jobID: jobB, sessionID: second)
        assertEqual(jobs.remove(jobID: jobA), first, "model preparation failed")
        jobs.start(jobID: jobB)
        assertEqual(jobs.runningJobID, jobB)
        assertEqual(jobs.remove(jobID: jobB), second, "finished without a save")
        assertNil(jobs.remove(jobID: jobB))
        assertNil(jobs.runningJobID)

        jobs.enqueue(jobID: jobA, sessionID: first)
        jobs.start(jobID: jobA)
        jobs.enqueue(jobID: jobB, sessionID: second)
        assertEqual(Set(jobs.cancelAll()), Set([first, second]), "running and queued recordings")
        assertNil(jobs.takeSaved(origin: .pipeline, savedTaskID: jobA), "late callback after cancellation")
        assertTrue(jobs.cancelAll().isEmpty)
    }
}
