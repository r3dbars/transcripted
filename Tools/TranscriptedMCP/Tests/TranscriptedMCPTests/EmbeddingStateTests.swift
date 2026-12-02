import Darwin
import Foundation
import XCTest
@testable import transcripted_mcp

private struct FakeProbe: EmbeddingProcessProbing {
    var alive: Set<Int32> = []
    var listening: Set<Int32> = []
    func isAlive(_ stamp: EmbeddingProcessStamp) -> Bool { alive.contains(stamp.pid) }
    func isListening(pid: Int32, port: Int) -> Bool { listening.contains(pid) }
}

private final class RefusingLauncher: EmbeddingSupervisorLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }
    func launch(layout: EmbeddingLayout, timings: EmbeddingTimings) throws -> EmbeddingProcessStamp {
        lock.withLock { calls += 1 }
        throw EmbeddingClientError.launchFailed
    }
}

final class EmbeddingStateTests: XCTestCase {
    private var root: EmbeddingTestRoot!

    override func setUpWithError() throws {
        root = try EmbeddingTestRoot()
    }

    override func tearDown() {
        root?.cleanUp()
        root = nil
    }

    private func mode(of url: URL) -> mode_t {
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        return info.st_mode & 0o777
    }

    // MARK: - Availability

    func testNoModelFileMeansModelMissing() throws {
        try root.installProgram()
        XCTAssertEqual(try root.embedder().availability(), .modelMissing)
    }

    func testAModelOfTheWrongSizeMeansModelMissing() throws {
        try root.installProgram()
        try FileManager.default.createDirectory(at: root.layout.modelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("GGUF partial".utf8).write(to: root.layout.modelURL)
        XCTAssertEqual(try root.embedder().availability(), .modelMissing)
    }

    func testAModelWithNoProgramMeansProgramMissing() throws {
        try root.installModel()
        XCTAssertEqual(try root.embedder().availability(), .programMissing)
        try FileManager.default.createDirectory(at: root.layout.mcpDirectory, withIntermediateDirectories: true)
        try Data("not a program".utf8).write(to: root.layout.programURL)
        XCTAssertEqual(try root.embedder().availability(), .programMissing, "a file that cannot be executed is not the program")
    }

    func testModelAndProgramInPlaceMeanReady() throws {
        try root.installModel()
        try root.installProgram()
        XCTAssertEqual(try root.embedder().availability(), .ready)
    }

    func testARememberedFailureHoldsOnlyForThatExactProgramFile() throws {
        try root.installModel()
        try root.installProgram()
        let program = try XCTUnwrap(EmbeddingFileStamp.of(root.layout.programURL))
        try root.store.prepareDirectory()
        root.store.rememberFailure(EmbeddingRememberedFailure(program: program, reason: .cannotLoadModel))
        guard case .unusable(let reason) = try root.embedder().availability() else {
            return XCTFail("expected unusable")
        }
        XCTAssertFalse(reason.contains("/"), "the reason has no paths")

        // An updated program (new modification time) gets a fresh try.
        let later = Date().addingTimeInterval(5)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: root.layout.programURL.path)
        XCTAssertEqual(try root.embedder().availability(), .ready)
    }

    func testAskingAvailabilityNeverStartsAnything() throws {
        try root.installModel()
        try root.installProgram()
        let launcher = RefusingLauncher()
        let embedder = try root.embedder(launcher: launcher)
        for _ in 0..<3 { XCTAssertEqual(embedder.availability(), .ready) }
        XCTAssertEqual(launcher.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.layout.stateURL.path))
        XCTAssertTrue(root.runningServers.isEmpty)
    }

    func testAMissingModelStopsACallBeforeAnyLaunch() async throws {
        try root.installProgram()
        let launcher = RefusingLauncher()
        let embedder = try root.embedder(launcher: launcher)
        do {
            _ = try await embedder.embedQuery("anything")
            XCTFail("expected a throw")
        } catch let error as EmbeddingClientError {
            XCTAssertEqual(error, .unavailable(.modelMissing))
        }
        XCTAssertEqual(launcher.count, 0)
    }

    func testNotingTheModelWantedTouchesTheMarker() throws {
        let embedder = try root.embedder()
        embedder.noteModelWanted()
        let marker = root.layout.wantedURL
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        let past = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: marker.path)
        embedder.noteModelWanted()
        let touched = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: marker.path)[.modificationDate] as? Date)
        XCTAssertGreaterThan(touched, past)
        XCTAssertEqual(mode(of: root.layout.serverDirectory), 0o700)
    }

    // MARK: - State file

    private func sampleState(supervisor: Int32 = 4242) -> EmbeddingServerState {
        EmbeddingServerState(
            phase: .ready,
            supervisor: EmbeddingProcessStamp(pid: supervisor, startSeconds: 100, startMicroseconds: 5),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            server: EmbeddingProcessStamp(pid: 4343, startSeconds: 101, startMicroseconds: 6),
            port: 51_000,
            key: String(repeating: "ab", count: 32),
            program: EmbeddingFileStamp(size: 10, modifiedNanoseconds: 20),
            modelSHA256: modelSHA256
        )
    }

    func testTheStateFileIsOwnerOnlyInAnOwnerOnlyFolder() throws {
        let store = root.store
        try store.prepareDirectory()
        try store.writeState(sampleState())
        XCTAssertEqual(mode(of: root.layout.stateURL), 0o600)
        XCTAssertEqual(mode(of: root.layout.serverDirectory), 0o700)
        XCTAssertEqual(store.readState(), .valid(sampleState()))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.layout.serverDirectory.path)
            .filter { $0.hasPrefix(".") }
        XCTAssertEqual(leftovers, [], "no temp files are left behind")
    }

    func testALooseFolderIsTightenedToOwnerOnly() throws {
        try FileManager.default.createDirectory(at: root.layout.serverDirectory, withIntermediateDirectories: true)
        chmod(root.layout.serverDirectory.path, 0o755)
        try root.store.prepareDirectory()
        XCTAssertEqual(mode(of: root.layout.serverDirectory), 0o700)
    }

    func testAStateFileOthersCouldReadIsNotTrusted() throws {
        let store = root.store
        try store.prepareDirectory()
        try store.writeState(sampleState())
        chmod(root.layout.stateURL.path, 0o644)
        XCTAssertEqual(store.readState(), .invalid)
    }

    func testAStateFileThatIsASymlinkIsNotFollowed() throws {
        let store = root.store
        try store.prepareDirectory()
        let elsewhere = root.url.appendingPathComponent("elsewhere.json")
        try EmbeddingStateStore.writeOwnerOnly(Data("{}".utf8), to: elsewhere)
        try FileManager.default.createSymbolicLink(at: root.layout.stateURL, withDestinationURL: elsewhere)
        XCTAssertEqual(store.readState(), .invalid)
        // Writing replaces the link itself; the place it pointed to is untouched.
        try store.writeState(sampleState())
        XCTAssertEqual(try Data(contentsOf: elsewhere), Data("{}".utf8))
        XCTAssertEqual(store.readState(), .valid(sampleState()))
    }

    func testAServerFolderThatIsASymlinkIsRefused() throws {
        try FileManager.default.createDirectory(at: root.layout.mcpDirectory, withIntermediateDirectories: true)
        let elsewhere = root.url.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.layout.serverDirectory, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try root.store.prepareDirectory())
    }

    // MARK: - Starting versus dead

    private let timings = EmbeddingTimings()
    private let modelSHA256 = String(repeating: "c4", count: 32)

    private func verdict(_ state: EmbeddingServerState?, probe: FakeProbe, now: Date? = nil) -> EmbeddingStateVerdict {
        EmbeddingStateVerdict.classify(
            state, now: now ?? state?.startedAt ?? Date(), timings: timings, modelSHA256: modelSHA256,
            program: EmbeddingFileStamp(size: 10, modifiedNanoseconds: 20), probe: probe
        )
    }

    func testNoRecordMeansNobodyIsRunning() {
        XCTAssertEqual(verdict(nil, probe: FakeProbe()), .none)
    }

    func testAStartingRecordWithALiveSupervisorMeansWait() {
        var state = sampleState()
        state.phase = .starting
        state.server = nil
        XCTAssertEqual(verdict(state, probe: FakeProbe(alive: [4242])), .wait)
    }

    func testARecordWhoseSupervisorIsGoneIsStale() {
        var starting = sampleState()
        starting.phase = .starting
        XCTAssertEqual(verdict(starting, probe: FakeProbe(alive: [4343], listening: [4343])), .stale)
        XCTAssertEqual(verdict(sampleState(), probe: FakeProbe(alive: [4343], listening: [4343])), .stale)
    }

    func testAStartingRecordPastTheStartLimitIsStaleEvenWithALiveSupervisor() {
        var state = sampleState()
        state.phase = .starting
        let late = state.startedAt.addingTimeInterval(timings.serverStart + timings.stuckGrace + 1)
        XCTAssertEqual(verdict(state, probe: FakeProbe(alive: [4242]), now: late), .stale)
        let onTime = state.startedAt.addingTimeInterval(timings.serverStart)
        XCTAssertEqual(verdict(state, probe: FakeProbe(alive: [4242]), now: onTime), .wait)
    }

    func testAReadyRecordWithALiveListeningServerConnects() {
        let state = sampleState()
        XCTAssertEqual(
            verdict(state, probe: FakeProbe(alive: [4242, 4343], listening: [4343])),
            .ready(EmbeddingConnection(port: 51_000, key: state.key!, server: state.server!, supervisor: state.supervisor))
        )
    }

    func testAReadyRecordWhoseServerIsGoneWaitsForItsSupervisorToWindDown() {
        XCTAssertEqual(verdict(sampleState(), probe: FakeProbe(alive: [4242])), .wait)
        XCTAssertEqual(verdict(sampleState(), probe: FakeProbe(alive: [4242, 4343])), .wait, "alive but not listening")
    }

    func testAServerForAnotherModelOrProgramIsNeitherUsedNorStopped() {
        let live = FakeProbe(alive: [4242, 4343], listening: [4343])
        var other = sampleState()
        other.modelSHA256 = String(repeating: "0e", count: 32)
        XCTAssertEqual(verdict(other, probe: live), .incompatible)
        var unnamed = sampleState()
        unnamed.modelSHA256 = nil
        XCTAssertEqual(verdict(unnamed, probe: live), .incompatible)
        var replaced = sampleState()
        replaced.program = EmbeddingFileStamp(size: 10, modifiedNanoseconds: 99)
        XCTAssertEqual(verdict(replaced, probe: live), .incompatible)
    }

    // MARK: - Signatures

    func testAnAdHocHelperAcceptsAnyValidSignatureInEveryBuild() {
        XCTAssertEqual(EmbeddingSignatureRule.forHelper(.adHoc, isDebugBuild: true), .anyValidSignature)
        XCTAssertEqual(EmbeddingSignatureRule.forHelper(.adHoc, isDebugBuild: false), .anyValidSignature)
        XCTAssertNil(EmbeddingSignatureRule.anyValidSignature.requirementText)
    }

    func testAReleaseHelperThatCannotReadItsOwnSignatureRunsNothing() {
        XCTAssertEqual(EmbeddingSignatureRule.forHelper(.unreadable, isDebugBuild: false), .rejectAll)
        XCTAssertEqual(EmbeddingSignatureRule.forHelper(.unreadable, isDebugBuild: true), .anyValidSignature,
                       "debug builds keep the permissive rule")
    }

    func testWithATeamTheProgramMustBeTheServerSignedByThatTeamFromApple() {
        let rule = EmbeddingSignatureRule.forHelper(.team("AB12CD34EF"), isDebugBuild: false)
        XCTAssertEqual(rule, .team("AB12CD34EF"))
        XCTAssertEqual(
            rule.requirementText,
            "anchor apple generic and identifier \"llama-server\" and certificate leaf[subject.OU] = \"AB12CD34EF\""
        )
    }

    func testAMalformedTeamRunsNothing() {
        XCTAssertEqual(EmbeddingSignatureRule.forHelper(.team("AB\" or true"), isDebugBuild: true), .rejectAll)
        XCTAssertFalse(EmbeddingCodeSignature.fileSatisfies(URL(fileURLWithPath: "/bin/ls"), rule: .rejectAll))
    }

    func testAnUnsignedProgramFailsTheFileCheck() throws {
        try root.installProgram(unsigned: true)
        XCTAssertFalse(EmbeddingCodeSignature.fileSatisfies(root.layout.programURL, rule: .anyValidSignature))
        try root.installProgram()
        XCTAssertTrue(EmbeddingCodeSignature.fileSatisfies(root.layout.programURL, rule: .anyValidSignature))
    }

    // MARK: - Idle

    private func supervisor(clock: EmbeddingTestClock, idle: TimeInterval = 600) throws -> EmbeddingSupervisor {
        var timings = EmbeddingTimings()
        timings.idle = idle
        return EmbeddingSupervisor(
            layout: root.layout, timings: timings, clock: clock, selfExecutable: "/nonexistent",
            me: EmbeddingProcessStamp(pid: 4242, startSeconds: 100, startMicroseconds: 5)
        )
    }

    func testTheServerStopsOnlyAfterTheIdleTimeWithNoUse() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = EmbeddingTestClock(start)
        let store = root.store
        try store.prepareDirectory()
        try store.writeState(sampleState(supervisor: 4242))
        store.touchLastUsed(at: start)
        store.touchLastQueryUsed(at: start)
        let supervisor = try supervisor(clock: clock)

        guard case .checkAgain(let first) = supervisor.idleCheck() else { return XCTFail("stopped at once") }
        XCTAssertEqual(first, 600, accuracy: 0.01)
        clock.advance(599)
        guard case .checkAgain = supervisor.idleCheck() else { return XCTFail("stopped early") }

        // A query call just before the deadline pushes it out again.
        store.touchLastUsed(at: clock.now())
        store.touchLastQueryUsed(at: clock.now())
        clock.advance(2)
        guard case .checkAgain(let later) = supervisor.idleCheck() else { return XCTFail("ignored the new use") }
        XCTAssertEqual(later, 598, accuracy: 0.01)
        XCTAssertNotNil(store.readState().state)

        clock.advance(598)
        XCTAssertEqual(supervisor.idleCheck(), .stop)
        XCTAssertEqual(store.readState(), .missing, "the record is withdrawn in the same locked step")
    }

    func testBackgroundIndexingLingersBrieflyWithoutExtendingQueryWindow() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = EmbeddingTestClock(start)
        let store = root.store
        try store.prepareDirectory()
        try store.writeState(sampleState(supervisor: 4242))
        // Background document pass only touches last-used, never last-query-used.
        store.touchLastUsed(at: start)
        let supervisor = try supervisor(clock: clock, idle: 600)

        guard case .checkAgain(let first) = supervisor.idleCheck() else { return XCTFail("stopped at once") }
        XCTAssertEqual(first, EmbeddingTimings.defaultBackgroundIdle, accuracy: 0.01)
        clock.advance(EmbeddingTimings.defaultBackgroundIdle)
        XCTAssertEqual(supervisor.idleCheck(), .stop, "background-only work exits after 60 s, not 600 s")
    }

    func testDefaultIdleIsTieredByMacMemoryAndOverridable() {
        let sixteenGB: UInt64 = 16 * 1_073_741_824
        let thirtyTwoGB: UInt64 = 32 * 1_073_741_824
        XCTAssertEqual(EmbeddingTimings.defaultIdle(physicalMemoryBytes: sixteenGB), 180)
        XCTAssertEqual(EmbeddingTimings.defaultIdle(physicalMemoryBytes: thirtyTwoGB), 600)
        XCTAssertEqual(EmbeddingEnvironment.idle(from: [:], physicalMemoryBytes: sixteenGB), 180)
        XCTAssertEqual(EmbeddingEnvironment.idle(from: [EmbeddingEnvironment.idleSeconds: "90"], physicalMemoryBytes: sixteenGB), 90)
        XCTAssertEqual(EmbeddingEnvironment.idle(from: [EmbeddingEnvironment.idleSeconds: "9999"], physicalMemoryBytes: sixteenGB), 600)
    }

    func testAppLLMAdvisoryLockSignalsActiveAndClearsOnClose() throws {
        let store = root.store
        try store.prepareDirectory()
        XCTAssertFalse(store.isAppLLMActive())
        let fd = open(root.layout.appLLMLockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertTrue(store.isAppLLMActive(), "an exclusive flock held by the app signals MCP to yield")
        _ = flock(fd, LOCK_UN)
        close(fd)
        XCTAssertFalse(store.isAppLLMActive(), "releasing the lock lets MCP resume")
    }

    func testAWallClockSetBackDoesNotKeepAnUnusedServerAlive() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = EmbeddingTestClock(start)
        let store = root.store
        try store.prepareDirectory()
        try store.writeState(sampleState(supervisor: 4242))
        store.touchLastUsed(at: start.addingTimeInterval(86_400))
        let supervisor = try supervisor(clock: clock, idle: 600)
        guard case .checkAgain = supervisor.idleCheck() else { return XCTFail("stopped at once") }
        clock.advance(600)
        clock.setWall(start)
        XCTAssertEqual(supervisor.idleCheck(), .stop)
    }

    func testAnIdleStopNeverWithdrawsAnotherSupervisorsRecord() throws {
        let clock = EmbeddingTestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = root.store
        try store.prepareDirectory()
        try store.writeState(sampleState(supervisor: 9999))
        store.touchLastUsed(at: clock.now().addingTimeInterval(-700))
        XCTAssertEqual(try supervisor(clock: clock).idleCheck(), .stop)
        XCTAssertEqual(store.readState().state?.supervisor.pid, 9999)
    }

    func testASupervisorWhoseRecordWasReplacedStopsAndLeavesTheNewRecord() throws {
        let clock = EmbeddingTestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = root.store
        try store.prepareDirectory()
        try store.writeState(sampleState(supervisor: 9999))
        store.touchLastUsed(at: clock.now())
        XCTAssertEqual(try supervisor(clock: clock).idleCheck(), .stop, "in use, but no longer the recorded supervisor")
        XCTAssertEqual(store.readState().state?.supervisor.pid, 9999)

        store.removeState()
        XCTAssertEqual(try supervisor(clock: clock).idleCheck(), .stop, "the record was withdrawn")
    }

    func testAnIdleSupervisorStopsEvenWhenTheLockCannotBeOpened() throws {
        let clock = EmbeddingTestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = root.store
        try store.prepareDirectory()
        try store.writeState(sampleState(supervisor: 4242))
        store.touchLastUsed(at: clock.now().addingTimeInterval(-700))
        try FileManager.default.createDirectory(at: root.layout.lockURL, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.withLock(timeout: 0.1) {}, "the lock really cannot be opened")
        XCTAssertEqual(try supervisor(clock: clock).idleCheck(), .stop)
    }

    // MARK: - Remembered failures

    func testAFailedStartIsRetriedAndOnlyARunOfThemPausesStarts() throws {
        try root.installModel()
        try root.installProgram()
        let program = try XCTUnwrap(EmbeddingFileStamp.of(root.layout.programURL))
        try root.store.prepareDirectory()
        let now = Date()
        var failure: EmbeddingRememberedFailure?
        for _ in 1..<EmbeddingFailurePolicy.attempts {
            failure = .startFailed(after: failure, program: program, now: now)
            root.store.rememberFailure(try XCTUnwrap(failure))
            XCTAssertEqual(try root.embedder().availability(), .ready, "a single failure is tried again")
        }
        failure = .startFailed(after: failure, program: program, now: now)
        root.store.rememberFailure(try XCTUnwrap(failure))
        guard case .unusable(let reason) = try root.embedder().availability() else { return XCTFail("expected a pause") }
        XCTAssertFalse(reason.contains("too old"), "a failed start is not called too old")
        XCTAssertFalse(reason.contains("/"))
    }

    func testAPauseAfterFailedStartsEnds() throws {
        try root.installModel()
        try root.installProgram()
        let program = try XCTUnwrap(EmbeddingFileStamp.of(root.layout.programURL))
        try root.store.prepareDirectory()
        let old = Date().addingTimeInterval(-EmbeddingFailurePolicy.retryAfter - 60)
        root.store.rememberFailure(.init(program: program, reason: .startFailed, count: 10, at: old))
        XCTAssertEqual(try root.embedder().availability(), .ready)
        let later = Date().addingTimeInterval(3_600)
        root.store.rememberFailure(.init(program: program, reason: .startFailed, count: 10, at: later))
        XCTAssertEqual(try root.embedder().availability(), .ready, "a time from a clock set back does not pause")
    }

    func testAnOldRunOfFailuresStartsCountingAgain() throws {
        let program = EmbeddingFileStamp(size: 10, modifiedNanoseconds: 20)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = EmbeddingRememberedFailure(program: program, reason: .startFailed, count: 7,
                                             at: now.addingTimeInterval(-EmbeddingFailurePolicy.retryAfter - 1))
        XCTAssertEqual(EmbeddingRememberedFailure.startFailed(after: old, program: program, now: now).count, 1)
        let recent = EmbeddingRememberedFailure(program: program, reason: .startFailed, count: 1, at: now)
        XCTAssertEqual(EmbeddingRememberedFailure.startFailed(after: recent, program: program, now: now).count, 2)
        let otherProgram = EmbeddingFileStamp(size: 11, modifiedNanoseconds: 20)
        XCTAssertEqual(EmbeddingRememberedFailure.startFailed(after: recent, program: otherProgram, now: now).count, 1)
    }

    func testAModelThatFailedItsCheckIsReportedUntilTheFileChanges() throws {
        try root.installModel()
        try root.installProgram()
        try root.store.prepareDirectory()
        let model = try XCTUnwrap(EmbeddingFileStamp.of(root.layout.modelURL))
        root.store.rememberModelFailure(EmbeddingModelFailure(model: model))
        guard case .unusable(let reason) = try root.embedder().availability() else { return XCTFail("expected unusable") }
        XCTAssertTrue(reason.contains("downloads it again"), "it says the app fetches the model again by itself")
        XCTAssertFalse(reason.contains("/"))

        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(30)],
                                              ofItemAtPath: root.layout.modelURL.path)
        XCTAssertEqual(try root.embedder().availability(), .ready, "a new download is a new file")
    }

    // MARK: - Launching

    func testARecordThatCannotBeWrittenStopsTheCallBeforeAnyLaunch() async throws {
        try root.installModel()
        try root.installProgram()
        try root.store.prepareDirectory()
        // A folder where state.json goes: every write of the record fails,
        // the way a full disk makes it fail.
        try FileManager.default.createDirectory(at: root.layout.stateURL, withIntermediateDirectories: false)
        let launcher = RefusingLauncher()
        let embedder = try root.embedder(launcher: launcher)
        do {
            _ = try await embedder.embedQuery("disk full")
            XCTFail("expected a throw")
        } catch {}
        XCTAssertEqual(launcher.count, 0)
    }
}
