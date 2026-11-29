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
    /// A live, listening server for this identity and program.
    case ready(EmbeddingConnection)
    /// The record names dead or wrong processes and must be cleaned up.
    case stale

    /// "Starting" versus "dead": a starting record is trusted only while its
    /// supervisor is the same live process (pid and kernel start time) and
    /// the launch is not older than the start limit plus a grace period.
    static func classify(_ state: EmbeddingServerState?, now: Date, timings: EmbeddingTimings,
                         identity: String, program: EmbeddingFileStamp?,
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
            // A server from another helper version, or from a program file
            // that has since been replaced, is retired and started fresh.
            guard state.identity == identity, state.program == program else { return .stale }
            guard probe.isAlive(server), probe.isListening(pid: server.pid, port: port) else { return .wait }
            return .ready(EmbeddingConnection(port: port, key: key, server: server, supervisor: state.supervisor))
        }
    }
}

enum EmbeddingClientError: Error, Equatable {
    case unavailable(EmbeddingAvailability)
    /// The server did not become ready in time; another call will retry.
    case startTimedOut
    /// The supervisor gave up without a reason worth remembering.
    case launchFailed
    case requestFailed(status: Int)
    case noHelperExecutable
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
    let identity: String

    init(layout: EmbeddingLayout, timings: EmbeddingTimings, launcher: (any EmbeddingSupervisorLaunching)?,
         identity: String = SharedServerEmbedder.productionIdentity.key,
         clock: any EmbeddingClock = EmbeddingSystemClock(),
         probe: any EmbeddingProcessProbing = EmbeddingSystemProbe()) {
        self.layout = layout
        self.store = EmbeddingStateStore(layout: layout)
        self.timings = timings
        self.clock = clock
        self.probe = probe
        self.launcher = launcher
        self.identity = identity
    }

    private enum Step {
        case connected(EmbeddingConnection)
        case wait
        case gaveUp
    }

    /// A live connection, touching `last-used` under the lock so the
    /// supervisor's idle check cannot stop the server between this return
    /// and the request.
    func connection() async throws -> EmbeddingConnection {
        let deadline = clock.uptime() + timings.clientWait
        var launched = false
        var delay = timings.poll
        while true {
            let step: Step = try await store.withLock(timeout: timings.lockWait) {
                let read = store.readState()
                if read == .invalid { store.removeState() }
                let verdict = EmbeddingStateVerdict.classify(
                    read.state, now: clock.now(), timings: timings, identity: identity,
                    program: EmbeddingFileStamp.of(layout.programURL), probe: probe
                )
                switch verdict {
                case .ready(let connection):
                    store.touchLastUsed()
                    return .connected(connection)
                case .wait:
                    return .wait
                case .stale:
                    if let state = read.state { cleanUpStale(state) }
                    store.removeState()
                    fallthrough
                case .none:
                    if launched { return .gaveUp }
                    guard let launcher else { throw EmbeddingClientError.noHelperExecutable }
                    reapOrphanedServers()
                    let supervisor = try launcher.launch(layout: layout, timings: timings)
                    try store.writeState(EmbeddingServerState(
                        phase: .starting, supervisor: supervisor, startedAt: clock.now()
                    ))
                    store.touchLastUsed()
                    launched = true
                    return .wait
                }
            }
            switch step {
            case .connected(let connection):
                return connection
            case .gaveUp:
                if let failure = store.readFailure(), failure.program == EmbeddingFileStamp.of(layout.programURL) {
                    throw EmbeddingClientError.unavailable(.unusable(reason: failure.sentence))
                }
                throw EmbeddingClientError.launchFailed
            case .wait:
                guard clock.uptime() < deadline else { throw EmbeddingClientError.startTimedOut }
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                delay = min(delay * 1.5, 0.25)
            }
        }
    }

    /// Called under the lock for a record that names dead or wrong
    /// processes. A supervisor still alive (stuck starting, or from another
    /// identity) is asked to stop; it takes its server with it. A recorded
    /// server whose supervisor is gone is stopped when it is still that same
    /// process, runs this program file, and launchd has adopted it.
    private func cleanUpStale(_ state: EmbeddingServerState) {
        if probe.isAlive(state.supervisor) {
            kill(state.supervisor.pid, SIGTERM)
        }
        if let server = state.server, EmbeddingProcesses.isAlive(server),
           EmbeddingProcesses.parentPID(of: server.pid) == 1,
           EmbeddingProcesses.executablePath(of: server.pid) == EmbeddingProcesses.realPath(layout.programURL.path) {
            EmbeddingProcesses.stop(server, grace: timings.stopGrace)
        }
    }

    /// Before a launch: any server running this program file that launchd
    /// adopted lost its supervisor and guard both, and nobody will ever
    /// stop it. With no live record it serves nobody.
    private func reapOrphanedServers() {
        for orphan in EmbeddingProcesses.orphanedServers(programPath: layout.programURL.path) {
            EmbeddingProcesses.stop(orphan, grace: timings.stopGrace)
        }
    }
}
