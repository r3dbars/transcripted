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
/// It verifies the program and the model, launches the server suspended,
/// checks the code the kernel loaded, starts a guard, lets the server run,
/// waits for health, publishes `state.json`, then sleeps in kqueue until one
/// of: idle for `timings.idle`, the server exits, the guard exits, the model
/// file changes or goes away, or SIGTERM / SIGINT / SIGHUP. On any of them it
/// withdraws `state.json` and stops the server.
final class EmbeddingSupervisor {
    enum StartFailure: Error, Equatable {
        case programUnusable
        case remembered
        case signatureRejected
        case model(EmbeddingModelCheckFailure)
        case noPortOrKey
        case launchFailed
        case cannotLoadModel
        case healthTimedOut
        case signalled
        case superseded
        case guardFailed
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
    private var seenLastUsed: Date?
    private var seenLastUsedAtUptime: TimeInterval = 0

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
        } catch {
            return finish(code: 1)
        }
        guard let server, let guardian, let model else { return finish(code: 1) }
        guard events.watchExit(server.pid), events.watchExit(guardian.pid) else { return finish(code: 0) }
        events.watchFile(model.descriptor)
        guard modelPathStillNamesVerifiedFile() else { return finish(code: 0) }
        events.setTimer(seconds: timings.idle)
        while true {
            for event in events.wait(timeout: nil) {
                switch event {
                case .signal, .processExit, .modelChanged:
                    return finish(code: 0)
                case .timer:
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

    // MARK: - Start

    private func start(events: EmbeddingEventQueue) throws {
        let program = layout.programURL
        guard let programStamp = EmbeddingFileStamp.of(program),
              EmbeddingCodeSignature.programFileIsPrivate(program),
              let programPath = EmbeddingProcesses.realPath(program.path) else {
            throw StartFailure.programUnusable
        }
        if let failure = store.readFailure(), failure.program == programStamp { throw StartFailure.remembered }
        let rule = EmbeddingCodeSignature.ruleForThisHelper()
        guard EmbeddingCodeSignature.fileSatisfies(program, rule: rule) else {
            store.rememberFailure(.init(program: programStamp, reason: .signatureRejected))
            throw StartFailure.signatureRejected
        }
        do {
            model = try EmbeddingModelCheck.openVerified(layout: layout)
        } catch let failure as EmbeddingModelCheckFailure {
            store.touchWanted()
            throw StartFailure.model(failure)
        }
        guard let model else { throw StartFailure.launchFailed }

        let deadline = clock.uptime() + timings.serverStart
        for attempt in 0..<3 {
            guard let port = EmbeddingProcesses.freeLoopbackPort(),
                  let key = EmbeddingProcesses.generateKey() else { throw StartFailure.noPortOrKey }
            guard lseek(model.descriptor, 0, SEEK_SET) == 0 else { throw StartFailure.launchFailed }
            var environment: [String: String] = [EmbeddingEnvironment.apiKey: key]
            for name in ["HOME", "TMPDIR"] {
                if let value = ProcessInfo.processInfo.environment[name] { environment[name] = value }
            }
            let pid: Int32
            do {
                pid = try EmbeddingProcesses.spawn(EmbeddingSpawnRequest(
                    executable: programPath,
                    arguments: EmbeddingServerFlags.arguments(port: port),
                    environment: environment,
                    standardInput: model.descriptor,
                    standardOutput: nil,
                    startSuspended: true
                ))
            } catch {
                throw StartFailure.launchFailed
            }
            guard let stamp = EmbeddingProcesses.stamp(of: pid) else {
                kill(pid, SIGKILL)
                EmbeddingProcesses.reapIfChild(pid)
                throw StartFailure.launchFailed
            }
            server = stamp
            // Checked while suspended: nothing in it has run yet.
            guard EmbeddingProcesses.executablePath(of: pid) == programPath,
                  EmbeddingCodeSignature.runningProcessSatisfies(pid: pid, rule: rule) else {
                EmbeddingProcesses.stop(stamp, grace: 0)
                server = nil
                store.rememberFailure(.init(program: programStamp, reason: .signatureRejected))
                throw StartFailure.signatureRejected
            }
            try record(phase: .starting, server: stamp, port: nil, key: nil, program: programStamp)
            guardian = try spawnGuard(server: stamp)
            kill(pid, SIGCONT)

            switch waitUntilHealthy(stamp, port: port, key: key, deadline: deadline, events: events) {
            case .healthy:
                try record(phase: .ready, server: stamp, port: port, key: key, program: programStamp)
                store.touchLastUsed()
                seenLastUsed = store.lastUsed()
                seenLastUsedAtUptime = clock.uptime()
                return
            case .exited(let status):
                stopGuard()
                server = nil
                let exitedNormally = status & 0x7f == 0
                if attempt < 2, EmbeddingProcesses.portIsHeldByAnyone(port) { continue }
                if exitedNormally {
                    // It ran, then quit before ever answering: the usual way an
                    // older build says it cannot load this model. A crash or a
                    // kill (memory pressure) is not remembered.
                    store.rememberFailure(.init(program: programStamp, reason: .cannotLoadModel))
                    throw StartFailure.cannotLoadModel
                }
                throw StartFailure.launchFailed
            case .timedOut:
                throw StartFailure.healthTimedOut
            case .signalled:
                throw StartFailure.signalled
            }
        }
        throw StartFailure.launchFailed
    }

    private enum HealthWait {
        case healthy
        case exited(status: Int32)
        case timedOut
        case signalled
    }

    private func waitUntilHealthy(_ stamp: EmbeddingProcessStamp, port: Int, key: String, deadline: TimeInterval,
                                  events: EmbeddingEventQueue) -> HealthWait {
        var delay = 0.02
        while true {
            var status: Int32 = 0
            if waitpid(stamp.pid, &status, WNOHANG) == stamp.pid { return .exited(status: status) }
            // The key goes only to a listener this exact server holds.
            if EmbeddingProcesses.holdsListeningSocket(pid: stamp.pid, port: port),
               EmbeddingHealthProbe.isHealthy(port: port, key: key, timeout: 2) {
                return .healthy
            }
            if clock.uptime() >= deadline { return .timedOut }
            if events.wait(timeout: delay).contains(where: { if case .signal = $0 { return true } else { return false } }) {
                return .signalled
            }
            delay = min(delay * 1.5, 0.25)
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
                identity: SharedServerEmbedder.productionIdentity.key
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

    /// Reads `last-used` under the lock. When the server is idle, withdraws
    /// `state.json` in that same critical section, so a client that touched
    /// `last-used` and read the record a moment earlier is not cut off:
    /// either its touch is seen here, or it finds no record and starts anew.
    func idleCheck() -> EmbeddingIdleDecision {
        let result = try? store.withLock(timeout: timings.lockWait) { () -> EmbeddingIdleDecision in
            let lastUsed = store.lastUsed()
            let uptime = clock.uptime()
            if lastUsed != seenLastUsed {
                seenLastUsed = lastUsed
                seenLastUsedAtUptime = uptime
            }
            let decision = EmbeddingIdlePolicy.decide(
                now: clock.now(),
                lastUsed: lastUsed,
                unchangedFor: uptime - seenLastUsedAtUptime,
                idle: timings.idle
            )
            if decision == .stop, store.readState().state?.supervisor == me {
                store.removeState()
            }
            return decision
        }
        return result ?? .checkAgain(after: 5)
    }

    /// The path must still be the inode that was hashed (it could have been
    /// replaced between the check and the vnode watch starting).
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
        if let model { close(model.descriptor) }
        model = nil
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
