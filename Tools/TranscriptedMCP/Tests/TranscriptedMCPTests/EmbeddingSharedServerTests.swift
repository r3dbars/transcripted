import Darwin
import Foundation
import XCTest
@testable import transcripted_mcp

/// Real processes: the helper binary re-run as the supervisor, and a
/// compiled stand-in for `llama-server`. Nothing here reads the time to
/// judge a result; waits only bound how long a test may hang.
final class EmbeddingSharedServerTests: XCTestCase {
    private var root: EmbeddingTestRoot!

    override func setUpWithError() throws {
        root = try EmbeddingTestRoot()
        try root.installModel()
        try root.installProgram()
    }

    override func tearDown() {
        root?.cleanUp()
        root = nil
    }

    private var readyState: EmbeddingServerState? {
        guard let state = root.store.readState().state, state.phase == .ready else { return nil }
        return state
    }

    private func length(_ vector: [Float]) -> Float { vector.reduce(0) { $0 + $1 * $1 }.squareRoot() }

    // MARK: - Sharing

    func testTheFirstCallStartsOneServerAndLaterCallsReuseIt() async throws {
        let embedder = try root.embedder()
        let first = try await embedder.embedQuery("when is the bake sale")
        let again = try await embedder.embedQuery("when is the bake sale")
        let other = try await embedder.embedQuery("who fixed the brakes")
        XCTAssertEqual(first.count, 768)
        XCTAssertEqual(length(first), 1, accuracy: 1e-4)
        XCTAssertEqual(first, again)
        XCTAssertNotEqual(first, other)
        XCTAssertEqual(root.serverStarts, 1)
        let state = try XCTUnwrap(readyState)
        XCTAssertTrue(EmbeddingProcesses.isAlive(try XCTUnwrap(state.server)))
    }

    func testDocumentsComeBackOnePerInputInOrder() async throws {
        let embedder = try root.embedder()
        let documents = (0..<40).map { EmbeddingDocument(title: $0 % 2 == 0 ? "Call \($0)" : nil, text: "Passage \($0)") }
        let vectors = try await embedder.embedDocuments(documents)
        XCTAssertEqual(vectors.count, 40)
        let single = try await embedder.embedDocuments([documents[37]])
        XCTAssertEqual(vectors[37], single[0])
        XCTAssertTrue(vectors.allSatisfy { abs(length($0) - 1) < 1e-4 })
    }

    func testTwoHelpersRacingToStartShareOneServer() async throws {
        let launcher = try EmbeddingCountingLauncher()
        let first = try root.embedder(launcher: launcher)
        let second = try root.embedder(launcher: launcher)
        async let a = first.embedQuery("first helper")
        async let b = second.embedQuery("second helper")
        let (vectorA, vectorB) = try await (a, b)
        XCTAssertEqual(vectorA.count, 768)
        XCTAssertEqual(vectorB.count, 768)
        XCTAssertEqual(launcher.count, 1)
        XCTAssertEqual(root.serverStarts, 1)
        XCTAssertEqual(root.runningServers.count, 1)
    }

    func testALongDocumentIsFittedToTheContextInsteadOfFailingTheBatch() async throws {
        let embedder = try root.embedder()
        let documents = [
            EmbeddingDocument(text: "short one"),
            EmbeddingDocument(text: String(repeating: "abcd ", count: 800)),
        ]
        let vectors = try await embedder.embedDocuments(documents)
        XCTAssertEqual(vectors.count, 2)
    }

    func testTheKeyNeverAppearsInAnyProcessArguments() async throws {
        let embedder = try root.embedder()
        _ = try await embedder.embedQuery("anything")
        let state = try XCTUnwrap(readyState)
        let key = try XCTUnwrap(state.key)
        let pids = [state.supervisor.pid, try XCTUnwrap(state.server).pid] + root.runningHelpers
        for pid in Set(pids) {
            let arguments = EmbeddingTestProcess.arguments(of: pid)
            XCTAssertFalse(arguments.isEmpty)
            XCTAssertFalse(arguments.joined(separator: " ").contains(key))
        }
        var info = stat()
        XCTAssertEqual(lstat(root.layout.stateURL.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o077, 0)
    }

    func testTheSupervisorRunsInItsOwnSessionAwayFromTheHelper() async throws {
        let embedder = try root.embedder()
        _ = try await embedder.embedQuery("anything")
        let supervisor = try XCTUnwrap(readyState).supervisor.pid
        XCTAssertEqual(getsid(supervisor), supervisor, "a new session, so the client's group signals miss it")
        XCTAssertNotEqual(getpgid(supervisor), getpgrp())
    }

    // MARK: - Stale records

    func testARecordLeftByADeadSupervisorIsReplaced() async throws {
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        let store = root.store
        try store.prepareDirectory()
        try store.writeState(EmbeddingServerState(
            phase: .ready,
            supervisor: EmbeddingProcessStamp(pid: gone.processIdentifier, startSeconds: 1, startMicroseconds: 1),
            startedAt: Date(),
            server: EmbeddingProcessStamp(pid: gone.processIdentifier, startSeconds: 1, startMicroseconds: 1),
            port: 9, key: "stale", program: EmbeddingFileStamp.of(root.layout.programURL),
            identity: SharedServerEmbedder.productionIdentity.key
        ))
        let vector = try await root.embedder().embedQuery("after a crash")
        XCTAssertEqual(vector.count, 768)
        let state = try XCTUnwrap(readyState)
        XCTAssertNotEqual(state.supervisor.pid, gone.processIdentifier)
        XCTAssertNotEqual(state.key, "stale")
    }

    func testALivePidWithAnotherStartTimeIsNeitherTrustedNorKilled() async throws {
        let bystander = try EmbeddingTestProcess.sleeper()
        defer { bystander.terminate(); bystander.waitUntilExit() }
        let real = try XCTUnwrap(EmbeddingProcesses.stamp(of: bystander.processIdentifier))
        let store = root.store
        try store.prepareDirectory()
        try store.writeState(EmbeddingServerState(
            phase: .starting,
            supervisor: EmbeddingProcessStamp(pid: real.pid, startSeconds: real.startSeconds - 100, startMicroseconds: 0),
            startedAt: Date(),
            server: EmbeddingProcessStamp(pid: real.pid, startSeconds: real.startSeconds - 100, startMicroseconds: 0)
        ))
        let vector = try await root.embedder().embedQuery("pid reuse")
        XCTAssertEqual(vector.count, 768)
        XCTAssertTrue(bystander.isRunning, "a process that only shares the pid is left alone")
        XCTAssertNotEqual(try XCTUnwrap(readyState).supervisor.pid, real.pid)
    }

    // MARK: - Lifetime

    func testTheServerStopsAfterTheIdleTimeAndTheNextCallStartsItAgain() async throws {
        let embedder = try root.embedder(idle: 1)
        _ = try await embedder.embedQuery("before idle")
        let first = try XCTUnwrap(readyState)
        XCTAssertTrue(embeddingWaitUntil { self.root.store.readState() == .missing })
        XCTAssertTrue(embeddingWaitUntil { !EmbeddingProcesses.isAlive(first.supervisor) && self.root.runningServers.isEmpty })
        _ = try await embedder.embedQuery("after idle")
        XCTAssertEqual(root.serverStarts, 2)
    }

    func testKillingTheSupervisorTakesTheServerWithIt() async throws {
        _ = try await root.embedder().embedQuery("then the supervisor dies")
        let state = try XCTUnwrap(readyState)
        let server = try XCTUnwrap(state.server)
        kill(state.supervisor.pid, SIGKILL)
        XCTAssertTrue(embeddingWaitUntil { !EmbeddingProcesses.isAlive(server) }, "the guard stops an orphaned server")
        XCTAssertTrue(embeddingWaitUntil { self.root.runningHelpers.isEmpty })

        // The record it left is stale; the next call starts a fresh one.
        let vector = try await root.embedder().embedQuery("next call")
        XCTAssertEqual(vector.count, 768)
        XCTAssertNotEqual(try XCTUnwrap(readyState).supervisor, state.supervisor)
    }

    func testKillingTheServerEndsItsSupervisorAndTheNextCallStartsAgain() async throws {
        let embedder = try root.embedder()
        _ = try await embedder.embedQuery("then the server dies")
        let state = try XCTUnwrap(readyState)
        kill(try XCTUnwrap(state.server).pid, SIGKILL)
        XCTAssertTrue(embeddingWaitUntil { !EmbeddingProcesses.isAlive(state.supervisor) })
        XCTAssertEqual(root.store.readState(), .missing)
        let vector = try await embedder.embedQuery("next call")
        XCTAssertEqual(vector.count, 768)
        XCTAssertEqual(root.serverStarts, 2)
    }

    func testKillingTheGuardStopsTheServerRatherThanLeaveItUnwatched() async throws {
        _ = try await root.embedder().embedQuery("then the guard dies")
        let state = try XCTUnwrap(readyState)
        let guardian = try XCTUnwrap(root.runningHelpers.first { $0 != state.supervisor.pid })
        kill(guardian, SIGKILL)
        XCTAssertTrue(embeddingWaitUntil { !EmbeddingProcesses.isAlive(try! XCTUnwrap(state.server)) })
        XCTAssertTrue(embeddingWaitUntil { !EmbeddingProcesses.isAlive(state.supervisor) })
    }

    func testRemovingTheModelStopsTheServer() async throws {
        let embedder = try root.embedder()
        _ = try await embedder.embedQuery("then the model is removed")
        let state = try XCTUnwrap(readyState)
        try FileManager.default.removeItem(at: root.layout.modelURL)
        XCTAssertTrue(embeddingWaitUntil { !EmbeddingProcesses.isAlive(try! XCTUnwrap(state.server)) })
        XCTAssertTrue(embeddingWaitUntil { !EmbeddingProcesses.isAlive(state.supervisor) })
        XCTAssertEqual(embedder.availability(), .modelMissing)
    }

    func testReplacingTheModelFileStopsTheServerSoTheNewFileIsChecked() async throws {
        _ = try await root.embedder().embedQuery("then the model is replaced")
        let state = try XCTUnwrap(readyState)
        let replacement = root.url.appendingPathComponent("replacement.gguf")
        try root.modelBytes.write(to: replacement)
        XCTAssertEqual(rename(replacement.path, root.layout.modelURL.path), 0)
        XCTAssertTrue(embeddingWaitUntil { !EmbeddingProcesses.isAlive(state.supervisor) })
    }

    // MARK: - Refusals

    func testAModelThatFailsItsHashIsNeverRunAndIsRemoved() async throws {
        try root.installModel(corrupted: true)
        let embedder = try root.embedder()
        do {
            _ = try await embedder.embedQuery("bad model")
            XCTFail("expected a throw")
        } catch {}
        XCTAssertEqual(root.serverStarts, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.layout.modelURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.layout.wantedURL.path), "the app is asked to fetch it again")
        XCTAssertEqual(embedder.availability(), .modelMissing)
    }

    func testAnUnsignedProgramIsNeverRunAndThatIsRemembered() async throws {
        try root.installProgram(unsigned: true)
        let launcher = try EmbeddingCountingLauncher()
        let embedder = try root.embedder(launcher: launcher)
        do {
            _ = try await embedder.embedQuery("unsigned")
            XCTFail("expected a throw")
        } catch {}
        XCTAssertEqual(root.serverStarts, 0)
        guard case .unusable = embedder.availability() else { return XCTFail("expected unusable") }
        do {
            _ = try await embedder.embedQuery("again")
            XCTFail("expected a throw")
        } catch {}
        XCTAssertEqual(launcher.count, 1, "no second launch for the same program file")
    }

    func testAProgramThatCannotLoadTheModelIsRememberedUntilTheProgramChanges() async throws {
        try root.setMode("exit")
        let launcher = try EmbeddingCountingLauncher()
        let embedder = try root.embedder(launcher: launcher)
        do {
            _ = try await embedder.embedQuery("too old")
            XCTFail("expected a throw")
        } catch let error as EmbeddingClientError {
            guard case .unavailable(.unusable) = error else { return XCTFail("unexpected \(error)") }
        }
        XCTAssertEqual(root.serverStarts, 1)
        guard case .unusable(let reason) = embedder.availability() else { return XCTFail("expected unusable") }
        XCTAssertTrue(reason.contains("too old"))
        do {
            _ = try await embedder.embedQuery("still too old")
            XCTFail("expected a throw")
        } catch {}
        XCTAssertEqual(launcher.count, 1, "nobody retries the same program file")

        // A new program file (an app update: a new build, so a new
        // modification time) gets tried again.
        try root.installProgram(mode: "ok")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: root.layout.programURL.path)
        XCTAssertEqual(embedder.availability(), .ready)
        let vector = try await embedder.embedQuery("updated")
        XCTAssertEqual(vector.count, 768)
    }

    func testAServerCrashBeforeHealthIsNotRememberedAsTooOld() async throws {
        try root.setMode("crash")
        let embedder = try root.embedder()
        do {
            _ = try await embedder.embedQuery("crash")
            XCTFail("expected a throw")
        } catch {}
        XCTAssertEqual(embedder.availability(), .ready, "a crash may be memory pressure; the next call tries again")
    }

    func testOrphanedServersOfThisProgramAreStoppedBeforeALaunch() async throws {
        // A server whose supervisor and guard both died: started here and
        // disowned by exiting its parent, so launchd adopts it.
        let port = try XCTUnwrap(EmbeddingProcesses.freeLoopbackPort())
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "LLAMA_API_KEY=x \"$0\" -m /dev/fd/0 --host 127.0.0.1 --port \"$2\" < \"$1\" > /dev/null 2>&1 &",
                           root.layout.programURL.path, root.layout.modelURL.path, String(port)]
        try shell.run()
        shell.waitUntilExit()
        XCTAssertTrue(embeddingWaitUntil { self.root.runningServers.contains { EmbeddingProcesses.parentPID(of: $0) == 1 } })
        let orphan = try XCTUnwrap(root.runningServers.first)

        _ = try await root.embedder().embedQuery("after the orphan")
        XCTAssertTrue(embeddingWaitUntil { EmbeddingProcesses.stamp(of: orphan) == nil })
        XCTAssertEqual(root.runningServers.count, 1)
    }
}
