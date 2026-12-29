import Foundation
import Synchronization

@MainActor
func testRuntimeDiagnostics() {
    runSuite("Dictation progresses during a blocked marker save and shutdown writes last") {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let saving = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let events = Mutex<[String]>([])
        let diagnostics = RuntimeDiagnostics(markerURL: url, environment: [:]) { marker, _ in
            if marker.lastEvent == "dictation_start_requested" {
                saving.signal()
                // Escape a synchronous regression without hanging the test runner.
                _ = resume.wait(timeout: .now() + 5)
            }
            events.withLock { $0.append(marker.lastEvent) }
        }
        diagnostics.start()
        diagnostics.recordSession(kind: "dictation", stage: "start_requested")
        assertEqual(saving.wait(timeout: .now() + 5), .success, "stage save should start")
        diagnostics.recordSession(kind: "dictation", stage: "recording")
        assertEqual(diagnostics.currentAnalyticsContext()["session_stage"], "recording", "live stage advances")
        diagnostics.clearSession(kind: "dictation", outcome: "completed")
        assertEqual(events.withLock { $0 }, ["app_launched"], "session changes return before the save finishes")
        resume.signal()
        diagnostics.markCleanShutdown()
        assertEqual(events.withLock { $0 }, [
            "app_launched", "dictation_start_requested", "dictation_completed", "clean_shutdown",
        ], "only the newest pending stage should land before shutdown returns")
    }
}
