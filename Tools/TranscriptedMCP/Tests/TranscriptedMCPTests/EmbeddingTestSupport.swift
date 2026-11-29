import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import transcripted_mcp

/// A scratch support root for one test: a fake model with its own pin, a
/// compiled stand-in server installed as `mcp/llama-server`, and a cleanup
/// that stops every process the test started and deletes only this folder.
final class EmbeddingTestRoot {
    let url: URL
    let layout: EmbeddingLayout
    let modelBytes: Data

    init(modelSize: Int = 4_096) throws {
        let base = try XCTUnwrap(EmbeddingProcesses.realPath(FileManager.default.temporaryDirectory.path))
        let folder = URL(fileURLWithPath: base, isDirectory: true)
            .appendingPathComponent("embedding-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder
        var bytes = Data("GGUF".utf8)
        var generator = SystemRandomNumberGenerator()
        bytes.append(contentsOf: (0..<(modelSize - 4)).map { _ in UInt8.random(in: 0...255, using: &generator) })
        modelBytes = bytes
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        layout = EmbeddingLayout(
            supportRoot: folder,
            pin: EmbeddingModelPin(fileName: EmbeddingModelPin.embeddingGemma2.fileName, bytes: Int64(modelSize), sha256: digest)
        )
    }

    // MARK: - Files

    func installModel(corrupted: Bool = false) throws {
        try FileManager.default.createDirectory(at: layout.modelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var bytes = modelBytes
        if corrupted { bytes[bytes.count - 1] ^= 0xFF }
        try bytes.write(to: layout.modelURL)
    }

    /// Copies the stand-in server in as the program, with a behaviour mode.
    func installProgram(mode: String = "ok", unsigned: Bool = false) throws {
        try FileManager.default.createDirectory(at: layout.mcpDirectory, withIntermediateDirectories: true)
        let program = layout.programURL
        if FileManager.default.fileExists(atPath: program.path) { try FileManager.default.removeItem(at: program) }
        try FileManager.default.copyItem(at: try EmbeddingStandInServer.compiled(), to: program)
        try setMode(mode)
        if unsigned {
            try EmbeddingTestProcess.run("/usr/bin/codesign", ["--remove-signature", program.path])
        }
    }

    func setMode(_ mode: String) throws {
        try Data(mode.utf8).write(to: URL(fileURLWithPath: layout.programURL.path + ".mode"))
    }

    /// How many times the stand-in server has been started.
    var serverStarts: Int {
        guard let text = try? String(contentsOfFile: layout.programURL.path + ".starts", encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").count
    }

    var store: EmbeddingStateStore { EmbeddingStateStore(layout: layout) }

    func embedder(idle: TimeInterval = EmbeddingTimings.defaultIdle,
                  launcher: (any EmbeddingSupervisorLaunching)? = nil,
                  identity: EmbeddingIdentity = SharedServerEmbedder.productionIdentity,
                  adjust: (inout EmbeddingTimings) -> Void = { _ in }) throws -> SharedServerEmbedder {
        var timings = EmbeddingTimings()
        timings.idle = idle
        timings.clientWait = 30
        adjust(&timings)
        let launch = try launcher ?? EmbeddingSelfLauncher(executable: EmbeddingTestHelper.executable())
        return SharedServerEmbedder(layout: layout, timings: timings, launcher: launch, identity: identity)
    }

    /// The recorded supervisor and server, once a server is ready.
    var readyState: EmbeddingServerState? {
        guard let state = store.readState().state, state.phase == .ready, state.server != nil else { return nil }
        return state
    }

    // MARK: - Processes

    /// The stand-in servers running this root's program file.
    var runningServers: [Int32] {
        guard let program = EmbeddingProcesses.realPath(layout.programURL.path) else { return [] }
        return EmbeddingProcesses.allPIDs().filter { EmbeddingProcesses.executablePath(of: $0) == program }
    }

    /// Supervisors started for this root, and guards watching its servers.
    var runningHelpers: [Int32] {
        guard let helper = try? EmbeddingTestHelper.executable() else { return [] }
        let root = layout.supportRoot.path
        let servers = runningServers
        return EmbeddingProcesses.allPIDs().filter { pid in
            guard pid != getpid(), EmbeddingProcesses.executablePath(of: pid) == helper else { return false }
            let arguments = EmbeddingTestProcess.arguments(of: pid)
            if arguments.contains(root) { return true }
            guard arguments.count == 4, arguments[1] == EmbeddingSupervisorArguments.guardian,
                  let server = EmbeddingProcessStamp(token: arguments[3]) else { return false }
            return servers.contains(server.pid)
        }
    }

    func cleanUp() {
        for pid in runningHelpers { kill(pid, SIGKILL) }
        for pid in runningServers { kill(pid, SIGKILL) }
        for pid in runningHelpers + runningServers { EmbeddingProcesses.reapIfChild(pid) }
        let base = EmbeddingProcesses.realPath(FileManager.default.temporaryDirectory.path) ?? "/nonexistent"
        if url.path.hasPrefix(base + "/embedding-tests-") {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Polls until `condition` holds or a generous limit passes. Tests assert
/// the outcome, never how long it took.
func embeddingWaitUntil(_ limit: TimeInterval = 20, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(limit)
    while Date() < deadline {
        if condition() { return true }
        usleep(20_000)
    }
    return condition()
}

enum EmbeddingTestHelper {
    /// The helper binary built beside the test bundle (`transcripted-mcp`),
    /// which runs the supervisor when asked. Override with
    /// TRANSCRIPTED_EMBEDDING_TEST_HELPER.
    static func executable() throws -> String {
        if let override = ProcessInfo.processInfo.environment["TRANSCRIPTED_EMBEDDING_TEST_HELPER"] {
            return try XCTUnwrap(EmbeddingProcesses.realPath(override))
        }
        let bundle = Bundle(for: EmbeddingTestRoot.self).bundleURL
        let candidate = bundle.deletingLastPathComponent().appendingPathComponent("transcripted-mcp").path
        return try XCTUnwrap(EmbeddingProcesses.realPath(candidate), "build the transcripted-mcp product first")
    }
}

enum EmbeddingTestProcess {
    @discardableResult
    static func run(_ executable: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// argv of one of this user's processes (KERN_PROCARGS2), without the
    /// environment that follows it.
    static func arguments(of pid: Int32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = 4
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        while arguments.count < argc, index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return arguments
    }

    /// A long-lived unrelated process, for "not ours, leave it alone".
    static func sleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        return process
    }
}

/// Counts launches while doing the real one.
final class EmbeddingCountingLauncher: EmbeddingSupervisorLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var launched = 0
    let real: EmbeddingSelfLauncher

    init() throws { real = EmbeddingSelfLauncher(executable: try EmbeddingTestHelper.executable()) }

    var count: Int { lock.withLock { launched } }

    func launch(layout: EmbeddingLayout, timings: EmbeddingTimings) throws -> EmbeddingProcessStamp {
        lock.withLock { launched += 1 }
        return try real.launch(layout: layout, timings: timings)
    }
}

/// A virtual clock for decisions that read the time.
final class EmbeddingTestClock: EmbeddingClock, @unchecked Sendable {
    private let lock = NSLock()
    private var wall: Date
    private var monotonic: TimeInterval = 1_000

    init(_ start: Date) { wall = start }

    func now() -> Date { lock.withLock { wall } }
    func uptime() -> TimeInterval { lock.withLock { monotonic } }

    func advance(_ seconds: TimeInterval) {
        lock.withLock {
            wall = wall.addingTimeInterval(seconds)
            monotonic += seconds
        }
    }

    func setWall(_ date: Date) { lock.withLock { wall = date } }
}

/// The stand-in server's source, compiled with clang into one temp folder
/// per source version (reused across runs instead of piling up).
enum EmbeddingStandInServer {
    private static let lock = NSLock()
    private static var built: URL?

    static func compiled() throws -> URL {
        try lock.withLock {
            if let built, FileManager.default.fileExists(atPath: built.path) { return built }
            let version = SHA256.hash(data: Data(sourceText.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("embedding-standin-\(version)", isDirectory: true)
            let binary = folder.appendingPathComponent("standin")
            if FileManager.default.isExecutableFile(atPath: binary.path) {
                built = binary
                return binary
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let source = folder.appendingPathComponent("standin-\(getpid()).c")
            let staging = folder.appendingPathComponent("standin-\(getpid())")
            defer { try? FileManager.default.removeItem(at: source) }
            try Data(sourceText.utf8).write(to: source)
            let status = try EmbeddingTestProcess.run("/usr/bin/xcrun", ["clang", "-O1", "-o", staging.path, source.path])
            guard status == 0 else { throw XCTSkip("clang is not available to build the stand-in server") }
            guard rename(staging.path, binary.path) == 0 else { throw XCTSkip("could not place the stand-in server") }
            built = binary
            return binary
        }
    }

    static let sourceText = #"""
// Stand-in embedding server for tests. Speaks just enough HTTP:
// GET /health, POST /v1/embeddings, POST /tokenize. Behaviour comes from a
// sidecar file "<own path>.mode":
//   ok            serve
//   exit[:N]      exit with code N (default 1) before listening, saying nothing
//   tooold        print the loader's unknown-architecture line on stderr, exit 1
//   crash         SIGKILL itself (like memory pressure)
//   slow:N        wait N seconds, then serve
//   holdport-once the first start leaves a child holding its port for a few
//                 seconds and exits 1 (the port was taken); later starts serve
// Each start is appended to "<own path>.starts".
#include <arpa/inet.h>
#include <libproc.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>

#define DIMS 768
#define TOKEN_LIMIT 512
#define MAX_INPUTS 64

static char self_path[PROC_PIDPATHINFO_MAXSIZE];
static const char *api_key;

static void sidecar(const char *suffix, char *out, size_t size) { snprintf(out, size, "%s.%s", self_path, suffix); }

static void read_mode(char *mode, size_t size) {
    char path[PROC_PIDPATHINFO_MAXSIZE + 16];
    sidecar("mode", path, sizeof path);
    snprintf(mode, size, "ok");
    FILE *file = fopen(path, "r");
    if (!file) return;
    if (fscanf(file, "%31s", mode) != 1) snprintf(mode, size, "ok");
    fclose(file);
}

static void note_start(void) {
    char path[PROC_PIDPATHINFO_MAXSIZE + 16];
    sidecar("starts", path, sizeof path);
    FILE *file = fopen(path, "a");
    if (!file) return;
    fprintf(file, "%d\n", getpid());
    fclose(file);
}

static void respond(int client, int status, const char *body) {
    const char *reason = status == 200 ? "OK" : status == 401 ? "Unauthorized" : status == 404 ? "Not Found" : "Error";
    char header[256];
    int length = snprintf(header, sizeof header,
                          "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n",
                          status, reason, strlen(body));
    write(client, header, length);
    size_t sent = 0, total = strlen(body);
    while (sent < total) {
        ssize_t count = write(client, body + sent, total - sent);
        if (count <= 0) break;
        sent += count;
    }
}

// Finds the JSON string (or array of strings) after "field". Records the
// raw (still escaped) start and length of each string.
static int parse_strings(const char *body, const char *field, const char **starts, int *lengths, int max) {
    char needle[64];
    snprintf(needle, sizeof needle, "\"%s\"", field);
    const char *cursor = strstr(body, needle);
    if (!cursor) return -1;
    cursor += strlen(needle);
    while (*cursor == ' ' || *cursor == ':') cursor++;
    int array = *cursor == '[';
    if (array) cursor++;
    int count = 0;
    while (*cursor) {
        while (*cursor == ' ' || *cursor == ',' || *cursor == '\n') cursor++;
        if (*cursor == ']') break;
        if (*cursor != '"') return -1;
        cursor++;
        const char *start = cursor;
        while (*cursor && *cursor != '"') cursor += (*cursor == '\\' && cursor[1]) ? 2 : 1;
        if (*cursor != '"' || count >= max) return -1;
        starts[count] = start;
        lengths[count] = (int)(cursor - start);
        count++;
        cursor++;
        if (!array) break;
    }
    return count;
}

static unsigned long long fnv(const char *text, int length) {
    unsigned long long hash = 1469598103934665603ULL;
    for (int i = 0; i < length; i++) hash = (hash ^ (unsigned char)text[i]) * 1099511628211ULL;
    return hash;
}

static int authorized(const char *request) {
    char expected[160];
    snprintf(expected, sizeof expected, "Authorization: Bearer %s\r\n", api_key ? api_key : "");
    return api_key && *api_key && strcasestr(request, expected) != NULL;
}

static void embeddings(int client, const char *body) {
    const char *starts[MAX_INPUTS];
    int lengths[MAX_INPUTS];
    int count = parse_strings(body, "input", starts, lengths, MAX_INPUTS);
    if (count <= 0) { respond(client, 400, "{\"error\":\"no input\"}"); return; }
    for (int i = 0; i < count; i++) {
        if (lengths[i] + 2 > TOKEN_LIMIT) { respond(client, 500, "{\"error\":\"input is too large\"}"); return; }
    }
    size_t capacity = (size_t)count * DIMS * 16 + 256;
    char *out = malloc(capacity);
    size_t used = (size_t)snprintf(out, capacity, "{\"object\":\"list\",\"data\":[");
    // Reverse order on purpose: clients must follow "index", not position.
    for (int n = count - 1; n >= 0; n--) {
        unsigned long long seed = fnv(starts[n], lengths[n]);
        used += snprintf(out + used, capacity - used, "{\"object\":\"embedding\",\"index\":%d,\"embedding\":[", n);
        for (int d = 0; d < DIMS; d++) {
            seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
            double value = ((double)((seed >> 33) % 2001) - 1000.0) / 250.0;
            used += snprintf(out + used, capacity - used, d ? ",%.4f" : "%.4f", value);
        }
        used += snprintf(out + used, capacity - used, n ? "]}," : "]}");
    }
    snprintf(out + used, capacity - used, "]}");
    respond(client, 200, out);
    free(out);
}

static void tokenize(int client, const char *body) {
    const char *starts[1];
    int lengths[1];
    if (parse_strings(body, "content", starts, lengths, 1) != 1) { respond(client, 400, "{}"); return; }
    int tokens = lengths[0] + 2;
    char *out = malloc((size_t)tokens * 2 + 32);
    size_t used = (size_t)sprintf(out, "{\"tokens\":[");
    for (int i = 0; i < tokens; i++) used += sprintf(out + used, i ? ",1" : "1");
    sprintf(out + used, "]}");
    respond(client, 200, out);
    free(out);
}

static void serve(int client) {
    size_t capacity = 1 << 20, used = 0;
    char *request = malloc(capacity + 1);
    char *body = NULL;
    long content_length = 0;
    while (used < capacity) {
        ssize_t count = read(client, request + used, capacity - used);
        if (count <= 0) break;
        used += count;
        request[used] = 0;
        if (!body) {
            char *end = strstr(request, "\r\n\r\n");
            if (!end) continue;
            body = end + 4;
            char *length = strcasestr(request, "Content-Length:");
            if (length && length < body) content_length = strtol(length + 15, NULL, 10);
        }
        if (body && (long)(request + used - body) >= content_length) break;
    }
    if (!body) { free(request); return; }
    if (strncmp(request, "GET /health ", 12) == 0) {
        respond(client, 200, "{\"status\":\"ok\"}");
    } else if (!authorized(request)) {
        respond(client, 401, "{\"error\":\"unauthorized\"}");
    } else if (strncmp(request, "POST /v1/embeddings ", 20) == 0) {
        embeddings(client, body);
    } else if (strncmp(request, "POST /tokenize ", 15) == 0) {
        tokenize(client, body);
    } else {
        respond(client, 404, "{}");
    }
    free(request);
}

static int listen_on(int port) {
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    int on = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    struct sockaddr_in address = {0};
    address.sin_len = sizeof address;
    address.sin_family = AF_INET;
    address.sin_port = htons((unsigned short)port);
    address.sin_addr.s_addr = inet_addr("127.0.0.1");
    if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0) return -1;
    if (listen(listener, 16) != 0) return -1;
    return listener;
}

// First start only: a child takes the port and keeps it a few seconds.
static int hold_port_once(int port) {
    char path[PROC_PIDPATHINFO_MAXSIZE + 16];
    sidecar("held", path, sizeof path);
    int marker = open(path, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (marker < 0) return 0;
    close(marker);
    int ready[2];
    if (pipe(ready) != 0) return 0;
    pid_t child = fork();
    if (child == 0) {
        close(ready[0]);
        int held = listen_on(port);
        char byte = held >= 0 ? '1' : '0';
        write(ready[1], &byte, 1);
        close(ready[1]);
        sleep(4);
        _exit(0);
    }
    close(ready[1]);
    char byte = 0;
    read(ready[0], &byte, 1);
    return 1;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    if (proc_pidpath(getpid(), self_path, sizeof self_path) <= 0) return 3;
    note_start();
    char mode[32];
    read_mode(mode, sizeof mode);
    if (strcmp(mode, "exit") == 0) return 1;
    if (strncmp(mode, "exit:", 5) == 0) return atoi(mode + 5);
    if (strcmp(mode, "tooold") == 0) {
        fprintf(stderr, "E llama_model_load: error loading model: unknown model architecture: 'gemma-embedding2'\n");
        fprintf(stderr, "E srv  llama_server: exiting due to model loading error\n");
        return 1;
    }
    if (strcmp(mode, "crash") == 0) kill(getpid(), SIGKILL);
    if (strncmp(mode, "slow:", 5) == 0) sleep((unsigned)atoi(mode + 5));
    api_key = getenv("LLAMA_API_KEY");
    int port = 0, loopback = 0, model_on_stdin = 0;
    for (int i = 1; i + 1 < argc; i++) {
        if (strcmp(argv[i], "--port") == 0) port = atoi(argv[i + 1]);
        if (strcmp(argv[i], "--host") == 0 && strcmp(argv[i + 1], "127.0.0.1") == 0) loopback = 1;
        if (strcmp(argv[i], "-m") == 0 && strcmp(argv[i + 1], "/dev/fd/0") == 0) model_on_stdin = 1;
    }
    unsigned char magic[4] = {0};
    if (!port || !loopback || !model_on_stdin || pread(0, magic, 4, 0) != 4 || memcmp(magic, "GGUF", 4) != 0) return 2;
    if (strcmp(mode, "holdport-once") == 0 && hold_port_once(port)) return 1;
    int listener = listen_on(port);
    if (listener < 0) return 4;
    for (;;) {
        int client = accept(listener, NULL, NULL);
        if (client < 0) continue;
        serve(client);
        close(client);
    }
}
"""#
}
