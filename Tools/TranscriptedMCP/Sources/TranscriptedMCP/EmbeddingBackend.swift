import Darwin
import Foundation

/// Where the helper gets its embedder, and the hidden modes that run the
/// shared embedding process.
///
/// The model lives in ONE `llama-server --embedding` process shared by every
/// helper. Whoever needs it first starts a supervisor (this binary re-run
/// with `--embedding-supervisor`); the supervisor owns the server, publishes
/// its port and key in an owner-only `state.json`, and stops it after
/// `EmbeddingTimings.defaultIdle` of no use. See `EmbeddingSupervisor`.
enum EmbeddingBackend {
    /// `supportRoot` is the app's Application Support folder (the one that
    /// holds `models/` and `mcp/`). One embedder per root per process.
    static func shared(supportRoot: URL) -> any PassageEmbedding {
        let layout = EmbeddingLayout(supportRoot: supportRoot)
        return cache.embedder(for: layout) {
            SharedServerEmbedder(
                layout: layout,
                timings: .fromEnvironment(),
                launcher: EmbeddingProcesses.currentExecutablePath().map { EmbeddingSelfLauncher(executable: $0) }
            )
        }
    }

    /// Call first thing in `main`. When the process was started as the
    /// supervisor or its guard, runs that and exits; otherwise returns at
    /// once. Only an exact flag in the first argument position counts.
    static func runSupervisorIfRequested(arguments: [String]) {
        guard arguments.count >= 2 else { return }
        switch arguments[1] {
        case EmbeddingSupervisorArguments.supervisor:
            exit(EmbeddingSupervisor.main(arguments: arguments))
        case EmbeddingSupervisorArguments.guardian:
            exit(EmbeddingGuard.main(arguments: arguments))
        default:
            return
        }
    }

    private static let cache = EmbedderCache()

    private final class EmbedderCache: @unchecked Sendable {
        private let lock = NSLock()
        private var embedders: [String: any PassageEmbedding] = [:]

        func embedder(for layout: EmbeddingLayout, make: () -> any PassageEmbedding) -> any PassageEmbedding {
            lock.withLock {
                if let existing = embedders[layout.supportRoot.path] { return existing }
                let made = make()
                embedders[layout.supportRoot.path] = made
                return made
            }
        }
    }
}
