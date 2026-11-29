import Darwin
import Foundation

/// Where a client sends its requests: a live, healthy shared server.
struct EmbeddingConnection: Equatable, Sendable {
    var port: Int
    var key: String
    var server: EmbeddingProcessStamp
    var supervisor: EmbeddingProcessStamp
}

/// What a client makes of the current `state.json`.
enum EmbeddingStateVerdict: Equatable {
    /// No record: nobody is running or starting a server.
    case none
    /// Another launch is under way, or a live supervisor is winding down.
    case wait
    /// A live, listening server for this model and program file.
    case ready(EmbeddingConnection)
    /// A live supervisor whose server runs another model or another program
    /// file (another helper version, or a program update it has not noticed
    /// yet). Not this client's to use, and never this client's to stop.
    case incompatible
    /// The record names dead or stuck processes and must be cleaned up.
    case stale

    /// "Starting" versus "dead": a starting record is trusted only while its
    /// supervisor is the same live process (pid and kernel start time) and
    /// the launch is not older than the start limit plus a grace period.
    /// A ready server is reused by model and program file only; the prompt
    /// version is the client's own business.
    static func classify(_ state: EmbeddingServerState?, now: Date, timings: EmbeddingTimings,
                         modelSHA256: String, program: EmbeddingFileStamp?,
                         probe: any EmbeddingProcessProbing) -> EmbeddingStateVerdict {
        guard let state else { return .none }
        guard probe.isAlive(state.supervisor) else { return .stale }
        switch state.phase {
        case .starting:
            let age = now.timeIntervalSince(state.startedAt)
            return age > timings.serverStart + timings.stuckGrace ? .stale : .wait
        case .ready:
            guard let server = state.server, let port = state.port, let key = state.key, !key.isEmpty else {
                return .stale
            }
            guard state.modelSHA256 == modelSHA256, let program, state.program == program else { return .incompatible }
            guard probe.isAlive(server), probe.isListening(pid: server.pid, port: port) else { return .wait }
            return .ready(EmbeddingConnection(port: port, key: key, server: server, supervisor: state.supervisor))
        }
    }
}

enum EmbeddingClientError: Error, Equatable {
    case unavailable(EmbeddingAvailability)
    /// The server is still starting (this call's launch or another
    /// helper's). The launch carries on; a later call finds it warm.
    case stillStarting
    /// The supervisor gave up without a reason worth remembering.
    case launchFailed
    case requestFailed(status: Int)
    /// A request got no answer in time. When `/health` did not answer
    /// either, the server was retired and the next call starts a fresh one.
    case requestTimedOut
    /// The recorded server runs another model or program file; it is left
    /// alone (`EmbeddingStateVerdict.incompatible`).
    case serverInUse
    case noHelperExecutable
}

extension EmbeddingClientError: EmbeddingStartupSignaling {
    var isStillStarting: Bool { self == .stillStarting }
}

/// Starts a supervisor. Tests wrap it to count launches.
protocol EmbeddingSupervisorLaunching: Sendable {
    func launch(layout: EmbeddingLayout, timings: EmbeddingTimings) throws -> EmbeddingProcessStamp
}

/// Re-runs a helper binary as `--embedding-supervisor <support root>`, in
/// a new session (so the agent client's process-group signals and the
/// helper's exit do not reach it), with stdio on /dev/null (so it never
/// holds the MCP pipes open) and only a short list of environment names.
struct EmbeddingSelfLauncher: EmbeddingSupervisorLaunching {
    /// Absolute path of the helper binary. Production passes the kernel's
    /// path of the running helper (`EmbeddingProcesses.currentExecutablePath`).
    var executable: String

    func launch(layout: EmbeddingLayout, timings: EmbeddingTimings) throws -> EmbeddingProcessStamp {
        var environment: [String: String] = [:]
        let inherited = ProcessInfo.processInfo.environment
        for name in EmbeddingEnvironment.passThrough {
            if let value = inherited[name] { environment[name] = value }
        }
        if timings.idle != EmbeddingTimings.defaultIdle {
            environment[EmbeddingEnvironment.idleSeconds] = String(timings.idle)
        }
        if let pin = EmbeddingEnvironment.encodedTestPin(layout.pin) {
            environment[EmbeddingEnvironment.testModelPin] = pin
        }
        let pid = try EmbeddingProcesses.spawn(EmbeddingSpawnRequest(
            executable: executable,
            arguments: [EmbeddingSupervisorArguments.supervisor, layout.supportRoot.path],
            environment: environment,
            standardInput: nil,
            standardOutput: nil,
            newSession: true
        ))
        EmbeddingProcesses.reapWhenExited(pid)
        guard let stamp = EmbeddingProcesses.stamp(of: pid) else { throw EmbeddingClientError.launchFailed }
        return stamp
    }
}

/// Finds the shared server for a client, starting it when nobody has.
/// Every look at `state.json` happens under the `flock`, so exactly one
/// client launches a supervisor; the others see its "starting" record and
/// wait for it, polling without the lock.
final class EmbeddingConnector: @unchecked Sendable {
    let layout: EmbeddingLayout
    let store: EmbeddingStateStore
    let timings: EmbeddingTimings
    let clock: any EmbeddingClock
    let probe: any EmbeddingProcessProbing
    let launcher: (any EmbeddingSupervisorLaunching)?

    init(layout: EmbeddingLayout, timings: EmbeddingTimings, launcher: (any EmbeddingSupervisorLaunching)?,
         clock: any EmbeddingClock = EmbeddingSystemClock(),
         probe: any EmbeddingProcessProbing = EmbeddingSystemProbe()) {
        self.layout = layout
        self.store = EmbeddingStateStore(layout: layout)
        self.timings = timings
        self.clock = clock
        self.probe = probe
        self.launcher = launcher
    }

    private enum Step {
        case connected(EmbeddingConnection)
        case wait
        case incompatible
        case gaveUp
    }

    /// A live connection, or `stillStarting` once `deadline` (on
    /// `clock.uptime()`) passes while a server is starting. Nothing here
    /// touches `last-used`: only a call that got its vectors does, so a
    /// server that only ever fails idles out.
    func connection(until deadline: TimeInterval) async throws -> EmbeddingConnection {
        var launched = false
        var delay = timings.poll
        while true {
            let lockWait = min(timings.lockWait, max(0.05, deadline - clock.uptime()))
            let step: Step = try await store.withLock(timeout: lockWait) {
                let read = store.readState()
                // Its supervisor (unnamed here) sees the folder change and
                // steps aside once a new record does not name it.
                if read == .invalid { store.removeState() }
                let verdict = EmbeddingStateVerdict.classify(
                    read.state, now: clock.now(), timings: timings, modelSHA256: layout.pin.sha256,
                    program: EmbeddingFileStamp.of(layout.programURL), probe: probe
                )
                switch verdict {
                case .ready(let connection):
                    return .connected(connection)
                case .wait:
                    return .wait
                case .incompatible:
                    return .incompatible
                case .stale:
                    if let state = read.state { cleanUpStale(state) }
                    store.removeState()
                    fallthrough
                case .none:
                    reapOrphanedServers()
                    if launched { return .gaveUp }
                    try launch()
                    launched = true
                    return .wait
                }
            }
            switch step {
            case .connected(let connection):
                return connection
            case .incompatible:
                throw EmbeddingClientError.serverInUse
            case .gaveUp:
                let availability = EmbeddingAvailabilityCheck.evaluate(layout: layout, store: store, now: clock.now())
                if availability != .ready { throw EmbeddingClientError.unavailable(availability) }
                throw EmbeddingClientError.launchFailed
            case .wait:
                guard clock.uptime() < deadline else { throw EmbeddingClientError.stillStarting }
                let pause = min(delay, max(0.01, deadline - clock.uptime()))
                try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
                delay = min(delay * 1.5, 0.25)
            }
        }
    }

    /// Under the lock. The record is written once before the launch, so a
    /// full disk or an unwritable folder fails here instead of after a
    /// supervisor has hashed the model. That first record names this client
    /// (only lock holders read it); the second names the supervisor.
    private func launch() throws {
        guard let launcher else { throw EmbeddingClientError.noHelperExecutable }
        guard let me = EmbeddingProcesses.stamp(of: getpid()) else { throw EmbeddingClientError.launchFailed }
        try store.writeState(EmbeddingServerState(phase: .starting, supervisor: me, startedAt: clock.now()))
        let supervisor: EmbeddingProcessStamp
        do {
            supervisor = try launcher.launch(layout: layout, timings: timings)
        } catch {
            store.removeState()
            throw error
        }
        do {
            try store.writeState(EmbeddingServerState(phase: .starting, supervisor: supervisor, startedAt: clock.now()))
        } catch {
            // It finds no record naming it and steps aside.
            kill(supervisor.pid, SIGTERM)
            store.removeState()
            throw error
        }
    }

    /// After a request to `connection` timed out. Under the lock: when the
    /// record still names that server and its `/health` does not answer
    /// either, the server is hung, so the record is withdrawn and its
    /// supervisor and server are told to stop (without waiting); the next
    /// call starts a fresh one. A busy server still answers `/health` and is
    /// left alone. Returns true when it retired the server.
    @discardableResult
    func retireIfUnresponsive(_ connection: EmbeddingConnection) async -> Bool {
        let retired = try? await store.withLock(timeout: min(timings.lockWait, 2)) { () -> Bool in
            guard let state = store.readState().state, state.phase == .ready,
                  state.server == connection.server, state.supervisor == connection.supervisor else { return false }
            // The key goes only to a listener this exact server holds.
            if EmbeddingProcesses.holdsListeningSocket(pid: connection.server.pid, port: connection.port),
               EmbeddingHealthProbe.isHealthy(port: connection.port, key: connection.key, timeout: timings.healthProbe) {
                return false
            }
            store.removeState()
            if probe.isAlive(connection.supervisor) {
                kill(connection.supervisor.pid, SIGTERM)
                kill(connection.supervisor.pid, SIGCONT)
            }
            if isOurServer(connection.server) {
                kill(connection.server.pid, SIGTERM)
                kill(connection.server.pid, SIGCONT)
            }
            return true
        }
        return retired ?? false
    }

    /// Called under the lock for a record that names dead or stuck
    /// processes. A supervisor still alive (stuck starting, or a malformed
    /// record) is asked to stop; it takes its server with it. A recorded
    /// server whose supervisor is gone is stopped when it is still that same
    /// process, runs this program file, and launchd has adopted it.
    private func cleanUpStale(_ state: EmbeddingServerState) {
        if probe.isAlive(state.supervisor) {
            kill(state.supervisor.pid, SIGTERM)
        }
        if let server = state.server, EmbeddingProcesses.parentPID(of: server.pid) == 1, isOurServer(server) {
            EmbeddingProcesses.stop(server, grace: timings.stopGrace)
        }
    }

    private func isOurServer(_ server: EmbeddingProcessStamp) -> Bool {
        EmbeddingProcesses.isAlive(server)
            && EmbeddingProcesses.executablePath(of: server.pid) == EmbeddingProcesses.realPath(layout.programURL.path)
    }

    /// On the stale and none paths: any server running this program file
    /// that launchd adopted lost its supervisor and guard both, and nobody
    /// will ever stop it. With no live record it serves nobody.
    private func reapOrphanedServers() {
        for orphan in EmbeddingProcesses.orphanedServers(programPath: layout.programURL.path) {
            EmbeddingProcesses.stop(orphan, grace: timings.stopGrace)
        }
    }
}
