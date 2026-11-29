import Foundation

/// The fast-test runner must keep a synchronous @MainActor entry on the main
/// actor. Off it, a main-actor Task the code under test schedules (a detector's
/// `requestEvaluation()`, say) can run on the main thread in the middle of the
/// test body and change the state the test is about to check.
@MainActor
func testFastTestRunnerIsolation() {
    runSuite("A synchronous @MainActor fast-test entry runs on the main thread") {
        assertTrue(Thread.isMainThread, "a @MainActor entry must not be moved to a pool thread")
    }
}
