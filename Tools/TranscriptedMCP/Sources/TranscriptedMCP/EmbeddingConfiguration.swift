import Foundation

/// The search model the helper accepts. Same values as the app's download
/// pin; the supervisor checks size and SHA-256 itself before every start.
struct EmbeddingModelPin: Sendable, Equatable {
    var fileName: String
    var bytes: Int64
    var sha256: String

    static let embeddingGemma2 = EmbeddingModelPin(
        fileName: "embeddinggemma-2-Q8_0.gguf",
        bytes: 309_855_456,
        sha256: "2188ac1deca4b77dffefd603c2776a9d76d9d74ec01841392982ebb840b09135"
    )
}

/// Every file the shared embedding process uses. All of them sit under one
/// support root (the app's Application Support folder in real use).
struct EmbeddingLayout: Sendable, Equatable {
    let supportRoot: URL
    let pin: EmbeddingModelPin

    init(supportRoot: URL, pin: EmbeddingModelPin = .embeddingGemma2) {
        self.supportRoot = supportRoot.standardizedFileURL
        self.pin = pin
    }

    var modelURL: URL {
        supportRoot
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("agent-search", isDirectory: true)
            .appendingPathComponent(pin.fileName, isDirectory: false)
    }

    var mcpDirectory: URL { supportRoot.appendingPathComponent("mcp", isDirectory: true) }
    var programURL: URL { mcpDirectory.appendingPathComponent("llama-server", isDirectory: false) }
    var serverDirectory: URL { mcpDirectory.appendingPathComponent("embedding-server", isDirectory: true) }
    var lockURL: URL { serverDirectory.appendingPathComponent("lock", isDirectory: false) }
    var stateURL: URL { serverDirectory.appendingPathComponent("state.json", isDirectory: false) }
    var lastUsedURL: URL { serverDirectory.appendingPathComponent("last-used", isDirectory: false) }
    var lastQueryUsedURL: URL { serverDirectory.appendingPathComponent("last-query-used", isDirectory: false) }
    /// Advisory flock held by the app while its 3.5 GB Meeting Titles helper is
    /// running so background embedding batches defer instead of overlapping.
    var appLLMLockURL: URL { serverDirectory.appendingPathComponent("app-llm.lock", isDirectory: false) }
    var wantedURL: URL { serverDirectory.appendingPathComponent("wanted", isDirectory: false) }
    var failureURL: URL { serverDirectory.appendingPathComponent("failure.json", isDirectory: false) }
    /// "The model file with this size and modification time failed its hash."
    var modelFailureURL: URL { serverDirectory.appendingPathComponent("model-failure.json", isDirectory: false) }
}

/// How long each step may take. Production uses the defaults; tests and the
/// live check shorten `idle` through `EmbeddingEnvironment.idleSeconds`.
struct EmbeddingTimings: Sendable, Equatable {
    static let maxIdle: TimeInterval = 600
    static let lowMemoryIdle: TimeInterval = 180
    static let highMemoryThresholdBytes: UInt64 = 32 * 1_073_741_824
    static let defaultBackgroundIdle: TimeInterval = 60

    /// RAM-tiered idle stop after a search query: 3 minutes on <32 GB Macs,
    /// 10 minutes on 32 GB+ Macs.
    static func defaultIdle(physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory) -> TimeInterval {
        physicalMemoryBytes < highMemoryThresholdBytes ? lowMemoryIdle : maxIdle
    }

    static var defaultIdle: TimeInterval { defaultIdle() }

    /// The supervisor stops the server when no search query used it for this
    /// long.
    var idle: TimeInterval = EmbeddingTimings.defaultIdle()
    /// Shorter linger after background document indexing when no search query
    /// arrived recently, so background re-embeds never pin 677 MB in RAM.
    var backgroundIdle: TimeInterval = EmbeddingTimings.defaultBackgroundIdle
    /// Supervisor: everything from its own start (signature check, model
    /// hash, server load) to a healthy server must finish within this.
    var serverStart: TimeInterval = 60
    /// Client, document batches: how long one call waits for a ready server
    /// (its own launch or another helper's) before it throws `stillStarting`.
    var clientWait: TimeInterval = 30
    /// Client, queries: the same wait, short so a search falls back to word
    /// matching now while the launch carries on in the background. Kept
    /// under the search's own 5 s wait for a query vector, so the search sees
    /// `stillStarting` rather than its own timeout.
    var queryStartWait: TimeInterval = 4
    /// A "starting" record older than `serverStart` plus this is treated as
    /// stuck even when its supervisor is still alive.
    var stuckGrace: TimeInterval = 30
    /// One query (or tokenize) request to a server that is already up.
    var queryRequest: TimeInterval = 3
    var documentsRequest: TimeInterval = 120
    /// After a request timed out: how long `/health` gets before the server
    /// counts as hung.
    var healthProbe: TimeInterval = 1
    var lockWait: TimeInterval = 10
    /// SIGTERM, then SIGKILL after this.
    var stopGrace: TimeInterval = 1
    var poll: TimeInterval = 0.05

    static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> EmbeddingTimings {
        var timings = EmbeddingTimings()
        timings.idle = EmbeddingEnvironment.idle(from: environment)
        return timings
    }
}

/// The server's command line. Loopback only, the model on stdin (an
/// already verified descriptor), no web UI, no slot listing (it can echo
/// prompt text), and errors-only logging (`-lv 1`; the info log can hold
/// prompt text). Its stderr goes to a pipe the supervisor drains and throws
/// away; the only thing ever taken from it is whether
/// `unknownArchitectureMarker` appeared before the server answered.
enum EmbeddingServerFlags {
    /// What llama.cpp's loader prints when the build predates the model's
    /// architecture ("error loading model: unknown model architecture:
    /// 'gemma-embedding2'" from the older bundled build). The one positive
    /// sign that the program is too old for the model.
    static let unknownArchitectureMarker = "unknown model architecture"

    /// Four slots of 512 tokens. Short passages from one request are packed
    /// into one batch, which made 32 short passages about 3x faster than one
    /// slot at the same peak memory (about 0.65 GB) on an M5 Max.
    static let slots = 4
    static let contextTokens = 2_048
    /// The model's attention is not causal, so one input must fit in one
    /// physical batch (and in one slot). 512 keeps the warm server near
    /// 0.65 GB; 2048 let one long input take it to 2 GB.
    static let batchTokens = 512
    /// Longest input in tokens (the prompt's special tokens included) the
    /// client sends; longer ones are shortened first.
    static let inputTokenBudget = batchTokens - 12

    static func arguments(port: Int) -> [String] {
        [
            "-m", "/dev/fd/0",
            "--embedding",
            "--host", "127.0.0.1",
            "--port", String(port),
            "-c", String(contextTokens),
            "-b", String(batchTokens),
            "-ub", String(batchTokens),
            "-np", String(slots),
            "-ngl", "99",
            "--no-webui",
            "--no-slots",
            "--cache-ram", "0",
            "--poll", "0",
            "-lv", "1",
        ]
    }
}

/// Environment names the embedding code reads or sets.
enum EmbeddingEnvironment {
    /// Read by llama-server for `--api-key`. Set only in the server's own
    /// environment, never in anyone's arguments.
    static let apiKey = "LLAMA_API_KEY"
    /// Shortens the Metal residency heartbeat window so an idle server parks
    /// its ~142 wakeups/s thread in ~20 s instead of ~250 s.
    static let metalResidencyKeepAlive = "GGML_METAL_RESIDENCY_KEEP_ALIVE_S"
    static let metalResidencyKeepAliveSeconds = "15"
    /// Overrides the idle stop (1...600 s). Supported for power users, tests,
    /// and live checks.
    static let idleSeconds = "TRANSCRIPTED_EMBEDDING_IDLE_SECONDS"
    /// Debug builds only: a stand-in model pin as "bytes:sha256".
    static let testModelPin = "TRANSCRIPTED_EMBEDDING_TEST_MODEL_PIN"

    /// Passed through from a helper to the supervisor it starts.
    static let passThrough = ["HOME", "TMPDIR", "TRANSCRIPTED_DISABLE_FILE_LOGGER"]

    static func idle(
        from environment: [String: String],
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> TimeInterval {
        guard let raw = environment[idleSeconds], let seconds = TimeInterval(raw), seconds.isFinite else {
            return EmbeddingTimings.defaultIdle(physicalMemoryBytes: physicalMemoryBytes)
        }
        return min(max(seconds, 1), EmbeddingTimings.maxIdle)
    }

    /// The model pin a supervisor should check. Release builds always use
    /// the production pin; debug builds accept a stand-in for tests.
    static func modelPin(from environment: [String: String]) -> EmbeddingModelPin {
        #if DEBUG
        if let raw = environment[testModelPin] {
            let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2, let bytes = Int64(parts[0]), bytes > 0,
               parts[1].count == 64, parts[1].allSatisfy(\.isHexDigit) {
                return EmbeddingModelPin(fileName: EmbeddingModelPin.embeddingGemma2.fileName, bytes: bytes, sha256: parts[1].lowercased())
            }
        }
        #endif
        return .embeddingGemma2
    }

    static func encodedTestPin(_ pin: EmbeddingModelPin) -> String? {
        #if DEBUG
        guard pin != .embeddingGemma2 else { return nil }
        return "\(pin.bytes):\(pin.sha256)"
        #else
        return nil
        #endif
    }
}

/// What the client and the supervisor read the time from. Tests inject one.
protocol EmbeddingClock: Sendable {
    /// Wall clock, comparable with file times other processes wrote.
    func now() -> Date
    /// Monotonic seconds, for this process's own intervals.
    func uptime() -> TimeInterval
}

struct EmbeddingSystemClock: EmbeddingClock {
    func now() -> Date { Date() }
    func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
}
