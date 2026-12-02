import Darwin
import Foundation

/// Hidden command-line modes of the helper binary.
enum EmbeddingSupervisorArguments {
    /// `transcripted-mcp --embedding-supervisor <support root>`
    static let supervisor = "--embedding-supervisor"
    /// `transcripted-mcp --embedding-guard <supervisor stamp> <server stamp>`
    static let guardian = "--embedding-guard"
}

/// The one process that owns the shared `llama-server`. A helper starts it
/// detached (its own session, stdio on /dev/null) when no live server is
/// recorded; it outlives that helper and serves every helper.
///
/// It verifies the program and the model (watching both files from before
/// the hash), launches the server suspended, checks the code the kernel
/// loaded, starts a guard, lets the server run, waits for health, publishes
/// `state.json`, then sleeps in kqueue until one of: idle for
/// `timings.idle`, the server exits, the guard exits, the model or program
/// file changes or goes away, the record no longer names this supervisor,
/// or SIGTERM / SIGINT / SIGHUP. On any of them it withdraws `state.json`
/// (if still its own) and stops the server.
final class EmbeddingSupervisor {
    enum StartFailure: Error, Equatable {
        case programUnusable
        case remembered
        case signatureRejected
        /// This helper could not read its own signature (release build), or
        /// its Team ID looked malformed.
        case helperSignatureUnreadable
        case model(EmbeddingModelCheckFailure)
        case noPortOrKey
        case launchFailed
        /// Positive: the server said it does not know the model's architecture.
        case cannotLoadModel
        /// It exited before answering, with no sign it was too old.
        case serverExited
        case healthTimedOut
        case signalled
        /// The model or program file changed while starting.
        case inputsChanged
        case superseded
        case guardFailed

        /// Failures that may clear by themselves: remembered with a count
        /// and a time limit (`EmbeddingRememberedFailure.startFailed`).
        var isTransient: Bool {
            switch self {
            case .helperSignatureUnreadable, .noPortOrKey, .launchFailed, .serverExited, .healthTimedOut, .guardFailed:
                return true
            default:
                return false
            }
        }
    }

    let layout: EmbeddingLayout
    let store: EmbeddingStateStore
    let timings: EmbeddingTimings
    let clock: any EmbeddingClock
    let selfExecutable: String
    let me: EmbeddingProcessStamp

    private var server: EmbeddingProcessStamp?
    private var guardian: EmbeddingProcessStamp?
    private var model: EmbeddingVerifiedModel?
    private var programStamp: EmbeddingFileStamp?
    private var programWatch: Int32 = -1
    private var recordsWatch: Int32 = -1
    /// Read end of the server's stderr. Drained and discarded; before
    /// health the bytes only go through `scanner`.
    private var serverOutput: Int32 = -1
    private var scanningOutput = false
    private var scanner = EmbeddingOutputScanner(marker: EmbeddingServerFlags.unknownArchitectureMarker)
    private var seenLastUsed: Date?
    private var seenLastQueryUsed: Date?
    private var seenLastUsedAtUptime: TimeInterval = 0
    private var pressurePipeRead: Int32 = -1
    private var pressurePipeWrite: Int32 = -1
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    init(layout: EmbeddingLayout, timings: EmbeddingTimings, clock: any EmbeddingClock,
         selfExecutable: String, me: EmbeddingProcessStamp) {
        self.layout = layout
        self.store = EmbeddingStateStore(layout: layout)
        self.timings = timings
        self.clock = clock
        self.selfExecutable = selfExecutable
        self.me = me
    }

    /// Entry point for `--embedding-supervisor <support root>`. Returns the
    /// process exit code.
    static func main(arguments: [String]) -> Int32 {
        guard arguments.count == 3, arguments[2].hasPrefix("/") else { return 64 }
        umask(0o077)
        _ = chdir("/")
        signal(SIGPIPE, SIG_IGN)
        let environment = ProcessInfo.processInfo.environment
        let layout = EmbeddingLayout(
            supportRoot: URL(fileURLWithPath: arguments[2], isDirectory: true),
            pin: EmbeddingEnvironment.modelPin(from: environment)
        )
        guard let executable = EmbeddingProcesses.currentExecutablePath(),
              let me = EmbeddingProcesses.stamp(of: getpid()) else { return 70 }
        let supervisor = EmbeddingSupervisor(
            layout: layout,
            timings: .fromEnvironment(environment),
            clock: EmbeddingSystemClock(),
            selfExecutable: executable,
            me: me
        )
        return supervisor.run()
    }

    func run() -> Int32 {
        guard let events = EmbeddingEventQueue() else { return finish(code: 71) }
        for signalNumber in [SIGTERM, SIGINT, SIGHUP] { events.watchSignal(signalNumber) }
        do {
            try start(events: events)
        } catch let failure as StartFailure {
            if failure.isTransient, let programStamp { rememberStartFailure(program: programStamp) }
            return finish(code: 1)
        } catch {
            return finish(code: 1)
        }
        guard let server, let guardian, model != nil else { return finish(code: 1) }
        guard events.watchExit(server.pid), events.watchExit(guardian.pid) else { return finish(code: 0) }
        guard watchRecords(events), modelPathStillNamesVerifiedFile() else { return finish(code: 0) }
        if serverOutput >= 0 { events.watchReadable(serverOutput) }
        installMemoryPressureWatch(events)
        reapOrphans()
        events.setTimer(seconds: min(timings.backgroundIdle, timings.idle))
        while true {
            for event in events.wait(timeout: nil) {
                switch event {
                case .signal, .processExit, .changed(.model), .changed(.program):
                    return finish(code: 0)
                case .changed(.records):
                    if !recordStillNamesMe() { return finish(code: 0) }
                case .readable(let fd):
                    if fd == pressurePipeRead {
                        if handleMemoryPressurePipe() { return finish(code: 0) }
                    } else {
                        drainServerOutput()
                    }
                case .timer:
                    reapOrphans()
                    switch idleCheck() {
                    case .stop:
                        return finish(code: 0)
                    case .checkAgain(let seconds):
                        events.setTimer(seconds: seconds)
                    }
                }
            }
        }
    }

    private func installMemoryPressureWatch(_ events: EmbeddingEventQueue) {
        var pipeEnds: [Int32] = [-1, -1]
        guard pipe(&pipeEnds) == 0 else { return }
        for end in pipeEnds {
            _ = fcntl(end, F_SETFD, FD_CLOEXEC)
            _ = fcntl(end, F_SETFL, O_NONBLOCK)
        }
        guard events.watchReadable(pipeEnds[0]) else {
            close(pipeEnds[0])
            close(pipeEnds[1])
            return
        }
        pressurePipeRead = pipeEnds[0]
        pressurePipeWrite = pipeEnds[1]
        let writeFD = pipeEnds[1]
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak source] in
            guard let source else { return }
            var byte: UInt8 = source.data.contains(.critical) ? 2 : 1
            _ = write(writeFD, &byte, 1)
        }
        source.setCancelHandler {
            close(writeFD)
        }
        source.resume()
        memoryPressureSource = source
    }

    /// Drains pressure signals from the self-pipe. `.critical` (2) always
    /// stops the server immediately; `.warning` (1) stops unless an active
    /// search query ran within the last 30 seconds (prevents reload thrashing
    /// on 16 GB Macs during an active search).
    private func handleMemoryPressurePipe() -> Bool {
        guard pressurePipeRead >= 0 else { return false }
        var highest: UInt8 = 0
        var buffer = [UInt8](repeating: 0, count: 64)
        while true {
            let count = read(pressurePipeRead, &buffer, buffer.count)
            if count > 0 {
                for index in 0..<count { highest = max(highest, buffer[index]) }
                continue
            }
            if count < 0, errno == EINTR { continue }
            break
        }
        if highest >= 2 { return true }
        guard highest == 1 else { return false }
        if let lastQuery = store.lastQueryUsed(), clock.now().timeIntervalSince(lastQuery) < 30 {
            return false
        }
        return true
    }

    // MARK: - Start

    private func start(events: EmbeddingEventQueue) throws {
        // `serverStart` covers everything from here: signature, hash, load.
        let deadline = clock.uptime() + timings.serverStart
        let program = layout.programURL
        guard let stamp = EmbeddingFileStamp.of(program),
              EmbeddingCodeSignature.programFileIsPrivate(program),
              let programPath = EmbeddingProcesses.realPath(program.path) else {
            throw StartFailure.programUnusable
        }
        programStamp = stamp
        if let failure = store.readFailure(), failure.blocks(program: stamp, now: clock.now()) {
            throw StartFailure.remembered
        }
        try watchProgram(events, expected: stamp)
        let rule = EmbeddingCodeSignature.ruleForThisHelper()
        guard rule != .rejectAll else { throw StartFailure.helperSignatureUnreadable }
        guard EmbeddingCodeSignature.fileSatisfies(program, rule: rule) else {
            store.rememberFailure(.init(program: stamp, reason: .signatureRejected))
            throw StartFailure.signatureRejected
        }
        let model = try openAndVerifyModel(events: events)
        self.model = model

        for attempt in 0..<3 {
            guard let port = EmbeddingProcesses.freeLoopbackPort(),
                  let key = EmbeddingProcesses.generateKey() else { throw StartFailure.noPortOrKey }
            guard lseek(model.descriptor, 0, SEEK_SET) == 0 else { throw StartFailure.launchFailed }
            let pid = try spawnServer(programPath: programPath, port: port, key: key, model: model)
            guard let serverStamp = EmbeddingProcesses.stamp(of: pid) else {
                kill(pid, SIGKILL)
                EmbeddingProcesses.reapIfChild(pid)
                throw StartFailure.launchFailed
            }
            server = serverStamp
            // Checked while suspended: nothing in it has run yet.
            guard EmbeddingProcesses.executablePath(of: pid) == programPath,
                  EmbeddingCodeSignature.runningProcessSatisfies(pid: pid, rule: rule) else {
                EmbeddingProcesses.stop(serverStamp, grace: 0)
                server = nil
                store.rememberFailure(.init(program: stamp, reason: .signatureRejected))
                throw StartFailure.signatureRejected
            }
            try record(phase: .starting, server: serverStamp, port: nil, key: nil, program: stamp)
            guardian = try spawnGuard(server: serverStamp)
            kill(pid, SIGCONT)

            switch waitUntilHealthy(serverStamp, port: port, key: key, deadline: deadline, events: events) {
            case .healthy:
                scanningOutput = false
                try record(phase: .ready, server: serverStamp, port: port, key: key, program: stamp)
                store.clearFailure()
                store.touchLastUsed()
                seenLastUsed = store.lastUsed()
                seenLastQueryUsed = store.lastQueryUsed()
                seenLastUsedAtUptime = clock.uptime()
                return
            case .exited:
                stopGuard()
                server = nil
                drainServerOutput()
                closeServerOutput()
                if scanner.found {
                    store.rememberFailure(.init(program: stamp, reason: .cannotLoadModel))
                    throw StartFailure.cannotLoadModel
                }
                // Another process took the port between the pick and the bind.
                if attempt < 2, EmbeddingProcesses.portIsHeldByAnyone(port) { continue }
                throw StartFailure.serverExited
            case .timedOut:
                throw StartFailure.healthTimedOut
            case .signalled:
                throw StartFailure.signalled
            case .inputsChanged:
                throw StartFailure.inputsChanged
            }
        }
        throw StartFailure.serverExited
    }

    /// Opens the model, starts watching it, then hashes it, so a change made
    /// while hashing ends the start. A file that fails the hash is
    /// remembered by size and mtime and left where it is.
    private func openAndVerifyModel(events: EmbeddingEventQueue) throws -> EmbeddingVerifiedModel {
        let opened: EmbeddingOpenedModel
        do {
            opened = try EmbeddingModelCheck.open(layout: layout)
        } catch let failure as EmbeddingModelCheckFailure {
            store.touchWanted()
            throw StartFailure.model(failure)
        }
        if let known = store.readModelFailure(), known.model == opened.stamp {
            close(opened.descriptor)
            throw StartFailure.model(.checksumMismatch(opened.stamp))
        }
        guard events.watchFile(opened.descriptor, as: .model) else {
            close(opened.descriptor)
            throw StartFailure.launchFailed
        }
        let verified: EmbeddingVerifiedModel
        do {
            verified = try EmbeddingModelCheck.verify(opened, layout: layout)
        } catch let failure as EmbeddingModelCheckFailure {
            if case .checksumMismatch(let bad) = failure { store.rememberModelFailure(.init(model: bad)) }
            throw StartFailure.model(failure)
        }
        model = verified
        if FileManager.default.fileExists(atPath: layout.modelFailureURL.path) { store.clearModelFailure() }
        guard modelPathStillNamesVerifiedFile() else { throw StartFailure.inputsChanged }
        return verified
    }

    private func watchProgram(_ events: EmbeddingEventQueue, expected: EmbeddingFileStamp) throws {
        let descriptor = open(layout.programURL.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw StartFailure.programUnusable }
        programWatch = descriptor
        var info = stat()
        guard events.watchFile(descriptor, as: .program), fstat(descriptor, &info) == 0,
              EmbeddingFileStamp(info) == expected else { throw StartFailure.inputsChanged }
    }

    /// Spawns the server suspended, its stderr on a fresh non-blocking pipe.
    private func spawnServer(programPath: String, port: Int, key: String, model: EmbeddingVerifiedModel) throws -> Int32 {
        closeServerOutput()
        var pipeEnds: [Int32] = [-1, -1]
        guard pipe(&pipeEnds) == 0 else { throw StartFailure.launchFailed }
        for end in pipeEnds { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(pipeEnds[0], F_SETFL, O_NONBLOCK)
        var environment: [String: String] = [
            EmbeddingEnvironment.apiKey: key,
            EmbeddingEnvironment.metalResidencyKeepAlive: EmbeddingEnvironment.metalResidencyKeepAliveSeconds,
        ]
        for name in ["HOME", "TMPDIR"] {
            if let value = ProcessInfo.processInfo.environment[name] { environment[name] = value }
        }
        defer { close(pipeEnds[1]) }
        do {
            let pid = try EmbeddingProcesses.spawn(EmbeddingSpawnRequest(
                executable: programPath,
                arguments: EmbeddingServerFlags.arguments(port: port),
                environment: environment,
                standardInput: model.descriptor,
                standardOutput: nil,
                standardError: pipeEnds[1],
                startSuspended: true
            ))
            serverOutput = pipeEnds[0]
            scanner = EmbeddingOutputScanner(marker: EmbeddingServerFlags.unknownArchitectureMarker)
            scanningOutput = true
            return pid
        } catch {
            close(pipeEnds[0])
            throw StartFailure.launchFailed
        }
    }

    private enum HealthWait {
        case healthy
        case exited
        case timedOut
        case signalled
        case inputsChanged
    }

    private func waitUntilHealthy(_ stamp: EmbeddingProcessStamp, port: Int, key: String, deadline: TimeInterval,
                                  events: EmbeddingEventQueue) -> HealthWait {
        var delay = 0.02
        while true {
            drainServerOutput()
            var status: Int32 = 0
            if waitpid(stamp.pid, &status, WNOHANG) == stamp.pid { return .exited }
            // The key goes only to a listener this exact server holds.
            if EmbeddingProcesses.holdsListeningSocket(pid: stamp.pid, port: port),
               EmbeddingHealthProbe.isHealthy(port: port, key: key, timeout: 2) {
                return .healthy
            }
            if clock.uptime() >= deadline { return .timedOut }
            for event in events.wait(timeout: delay) {
                switch event {
                case .signal: return .signalled
                case .changed(.model), .changed(.program): return .inputsChanged
                default: continue
                }
            }
            delay = min(delay * 1.5, 0.25)
        }
    }

    /// Reads what the server wrote to stderr without blocking. Before health
    /// it only feeds the scanner; afterwards it is thrown away. Closes the
    /// pipe at end of file.
    private func drainServerOutput() {
        guard serverOutput >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = read(serverOutput, &buffer, buffer.count)
            if count > 0 {
                if scanningOutput { scanner.feed(buffer[0..<count]) }
                continue
            }
            if count < 0, errno == EINTR { continue }
            if count == 0 { closeServerOutput() }
            return
        }
    }

    private func closeServerOutput() {
        if serverOutput >= 0 { close(serverOutput) }
        serverOutput = -1
    }

    /// Counts a transient start failure under the lock (so two supervisors
    /// cannot lose an increment).
    private func rememberStartFailure(program: EmbeddingFileStamp) {
        _ = try? store.withLock(timeout: 2) {
            store.rememberFailure(.startFailed(after: store.readFailure(), program: program, now: clock.now()))
        }
    }

    /// Writes this supervisor's record under the lock. The record must
    /// still name this supervisor: a client that judged it stuck may have
    /// withdrawn it, and then this supervisor must step aside.
    private func record(phase: EmbeddingServerState.Phase, server: EmbeddingProcessStamp, port: Int?, key: String?,
                        program: EmbeddingFileStamp) throws {
        try store.withLock(timeout: timings.lockWait) {
            guard let current = store.readState().state, current.supervisor == me else {
                throw StartFailure.superseded
            }
            try store.writeState(EmbeddingServerState(
                phase: phase,
                supervisor: me,
                startedAt: current.startedAt,
                server: server,
                port: port,
                key: key,
                program: program,
                modelSHA256: layout.pin.sha256
            ))
        }
    }

    /// Re-runs this binary as `--embedding-guard`, a second watcher that
    /// stops the server if this supervisor dies (SIGKILL included, which no
    /// cleanup code here can catch). It reports in through a pipe once it is
    /// watching both processes; only then is the server let run.
    private func spawnGuard(server: EmbeddingProcessStamp) throws -> EmbeddingProcessStamp {
        var pipeEnds: [Int32] = [-1, -1]
        guard pipe(&pipeEnds) == 0 else { throw StartFailure.guardFailed }
        _ = fcntl(pipeEnds[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(pipeEnds[1], F_SETFD, FD_CLOEXEC)
        defer { close(pipeEnds[0]) }
        let pid: Int32
        do {
            pid = try EmbeddingProcesses.spawn(EmbeddingSpawnRequest(
                executable: selfExecutable,
                arguments: [EmbeddingSupervisorArguments.guardian, me.token, server.token],
                environment: [:],
                standardInput: nil,
                standardOutput: pipeEnds[1]
            ))
        } catch {
            close(pipeEnds[1])
            throw StartFailure.guardFailed
        }
        close(pipeEnds[1])
        var ready = pollfd(fd: pipeEnds[0], events: Int16(POLLIN), revents: 0)
        var byte: UInt8 = 0
        guard poll(&ready, 1, 10_000) == 1, read(pipeEnds[0], &byte, 1) == 1, byte == UInt8(ascii: "1"),
              let stamp = EmbeddingProcesses.stamp(of: pid) else {
            kill(pid, SIGKILL)
            EmbeddingProcesses.reapIfChild(pid)
            throw StartFailure.guardFailed
        }
        return stamp
    }

    private func stopGuard() {
        guard let guardian else { return }
        if !EmbeddingProcesses.waitForExit(pid: guardian.pid, timeout: timings.stopGrace) {
            EmbeddingProcesses.stop(guardian, grace: timings.stopGrace)
        }
        EmbeddingProcesses.reapIfChild(guardian.pid)
        self.guardian = nil
    }

    // MARK: - Running

    /// Watches the `embedding-server` folder, so a record that is withdrawn
    /// or replaced (by a client that found it unreadable, stuck or hung)
    /// wakes this supervisor to step aside at once.
    private func watchRecords(_ events: EmbeddingEventQueue) -> Bool {
        let descriptor = open(layout.serverDirectory.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        recordsWatch = descriptor
        return events.watchFile(descriptor, as: .records) && recordStillNamesMe()
    }

    /// False only when the record was read and does not name this
    /// supervisor (missing, unreadable, or another's). When the lock cannot
    /// be had it answers true and leaves the decision to the idle check.
    private func recordStillNamesMe() -> Bool {
        guard let read = try? store.withLock(timeout: 2, { store.readState() }) else { return true }
        return read.state?.supervisor == me
    }

    /// Servers of this program whose supervisor and guard both died. They
    /// serve nobody; this supervisor's own server is its child, never one.
    private func reapOrphans() {
        for orphan in EmbeddingProcesses.orphanedServers(programPath: layout.programURL.path) where orphan != server {
            EmbeddingProcesses.stop(orphan, grace: timings.stopGrace)
        }
    }

    /// Reads `last-used` under the lock. When the server is idle, withdraws
    /// `state.json` in that same critical section. A record that no longer
    /// names this supervisor means it was replaced: stop, and leave that
    /// record alone. When the lock cannot be had at all, the same decision
    /// is made without it (a client that cannot take the lock cannot use
    /// the server either), so an idle supervisor always exits.
    func idleCheck() -> EmbeddingIdleDecision {
        if let decision = try? store.withLock(timeout: timings.lockWait, { decideIdle() }) { return decision }
        return decideIdle()
    }

    private func decideIdle() -> EmbeddingIdleDecision {
        guard store.readState().state?.supervisor == me else { return .stop }
        let lastUsed = store.lastUsed()
        let lastQueryUsed = store.lastQueryUsed()
        let uptime = clock.uptime()
        if lastUsed != seenLastUsed || lastQueryUsed != seenLastQueryUsed {
            seenLastUsed = lastUsed
            seenLastQueryUsed = lastQueryUsed
            seenLastUsedAtUptime = uptime
        }
        let decision = EmbeddingIdlePolicy.decide(
            now: clock.now(),
            lastUsed: lastUsed,
            lastQueryUsed: lastQueryUsed,
            unchangedFor: uptime - seenLastUsedAtUptime,
            idle: timings.idle,
            backgroundIdle: timings.backgroundIdle
        )
        if decision == .stop { store.removeState() }
        return decision
    }

    /// The path must still be the inode that was hashed (it could have been
    /// replaced between the open and the vnode watch starting).
    private func modelPathStillNamesVerifiedFile() -> Bool {
        guard let model else { return false }
        var info = stat()
        return lstat(layout.modelURL.path, &info) == 0
            && Int64(info.st_dev) == model.device
            && UInt64(info.st_ino) == model.inode
    }

    /// Withdraws the record (if it is still ours), stops the server and the
    /// guard, and returns `code`.
    private func finish(code: Int32) -> Int32 {
        _ = try? store.withLock(timeout: 2) {
            if store.readState().state?.supervisor == me { store.removeState() }
        }
        if let server { EmbeddingProcesses.stop(server, grace: timings.stopGrace) }
        server = nil
        stopGuard()
        closeServerOutput()
        if let model { close(model.descriptor) }
        model = nil
        if let source = memoryPressureSource {
            source.cancel()
            memoryPressureSource = nil
            // `pressurePipeWrite` is closed by `source.setCancelHandler` so no
            // concurrent event handler can ever write to a closed descriptor.
            pressurePipeWrite = -1
        }
        for descriptor in [programWatch, recordsWatch, pressurePipeRead, pressurePipeWrite] where descriptor >= 0 {
            close(descriptor)
        }
        programWatch = -1
        recordsWatch = -1
        pressurePipeRead = -1
        pressurePipeWrite = -1
        return code
    }
}

/// `--embedding-guard <supervisor> <server>`: waits in kqueue for either
/// process to exit. If the supervisor goes first, it stops the server.
enum EmbeddingGuard {
    static func main(arguments: [String]) -> Int32 {
        guard arguments.count == 4,
              let supervisor = EmbeddingProcessStamp(token: arguments[2]),
              let server = EmbeddingProcessStamp(token: arguments[3]) else { return 64 }
        signal(SIGPIPE, SIG_IGN)
        _ = chdir("/")
        guard let events = EmbeddingEventQueue() else { return 71 }
        let watchingServer = events.watchExit(server.pid)
        let watchingSupervisor = events.watchExit(supervisor.pid)
        guard watchingServer, EmbeddingProcesses.isAlive(server) else { return 0 }
        guard watchingSupervisor, EmbeddingProcesses.isAlive(supervisor) else {
            EmbeddingProcesses.stop(server, grace: 1)
            return 0
        }
        var ready = UInt8(ascii: "1")
        _ = write(1, &ready, 1)
        let null = open("/dev/null", O_WRONLY)
        if null >= 0 {
            dup2(null, 1)
            close(null)
        }
        while true {
            for event in events.wait(timeout: nil) {
                guard case .processExit(let pid) = event else { continue }
                if pid == supervisor.pid {
                    EmbeddingProcesses.stop(server, grace: 1)
                    return 0
                }
                if pid == server.pid { return 0 }
            }
        }
    }
}
