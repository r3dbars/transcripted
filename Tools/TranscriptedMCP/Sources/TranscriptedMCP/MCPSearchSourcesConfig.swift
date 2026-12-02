import Darwin
import Foundation

/// Which capture kinds MCP exposes and indexes, shared with the Transcripted app
/// via `<supportRoot>/mcp-search-config.json`.
///
/// Missing file or missing keys default to `true` so existing installs and tests
/// keep seeing everything until the user turns a source off in Transcripted › Search.
struct MCPSearchSourcesConfig: Codable, Equatable, Sendable {
    static let fileName = "mcp-search-config.json"

    var meetings: Bool
    var dictations: Bool
    var writing: Bool

    static let allEnabled = MCPSearchSourcesConfig(meetings: true, dictations: true, writing: true)

    init(meetings: Bool = true, dictations: Bool = true, writing: Bool = true) {
        self.meetings = meetings
        self.dictations = dictations
        self.writing = writing
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.meetings = try container.decodeIfPresent(Bool.self, forKey: .meetings) ?? true
        self.dictations = try container.decodeIfPresent(Bool.self, forKey: .dictations) ?? true
        self.writing = try container.decodeIfPresent(Bool.self, forKey: .writing) ?? true
    }

    var enabledKinds: Set<ContextKind> {
        var kinds: Set<ContextKind> = []
        if meetings { kinds.insert(.meeting) }
        if dictations { kinds.insert(.dictation) }
        if writing { kinds.insert(.writing) }
        return kinds
    }

    func includes(_ kind: ContextKind) -> Bool {
        switch kind {
        case .meeting: return meetings
        case .dictation: return dictations
        case .writing: return writing
        case .all: return meetings || dictations || writing
        }
    }

    static func configURL(supportRoot: URL) -> URL {
        supportRoot.appendingPathComponent(fileName, isDirectory: false)
    }

    static func load(supportRoot: URL) -> MCPSearchSourcesConfig {
        let url = configURL(supportRoot: supportRoot)
        guard let data = try? Data(contentsOf: url),
              data.count <= 65_536,
              let decoded = try? JSONDecoder().decode(MCPSearchSourcesConfig.self, from: data) else {
            return .allEnabled
        }
        return decoded
    }
}

/// Stat-cached reader for `mcp-search-config.json` so already-running MCP
/// servers pick up source toggles from the app immediately without polling or
/// re-parsing JSON on every tool call.
final class MCPSearchSourcesLoader: @unchecked Sendable {
    private struct Stamp: Equatable {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private let url: URL
    private let lock = NSLock()
    private var cachedStamp: Stamp?
    private var cachedConfig: MCPSearchSourcesConfig = .allEnabled

    init(supportRoot: URL) {
        self.url = MCPSearchSourcesConfig.configURL(supportRoot: supportRoot)
    }

    func current() -> MCPSearchSourcesConfig {
        var info = stat()
        let exists = lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
        let stamp = exists
            ? Stamp(
                inode: UInt64(info.st_ino),
                size: Int64(info.st_size),
                mtimeSec: Int(info.st_mtimespec.tv_sec),
                mtimeNsec: Int(info.st_mtimespec.tv_nsec)
            )
            : nil

        return lock.withLock {
            if stamp == cachedStamp {
                return cachedConfig
            }
            cachedStamp = stamp
            guard exists,
                  info.st_size <= 65_536,
                  let data = try? Data(contentsOf: url),
                  let decoded = try? JSONDecoder().decode(MCPSearchSourcesConfig.self, from: data) else {
                cachedConfig = .allEnabled
                return cachedConfig
            }
            cachedConfig = decoded
            return decoded
        }
    }
}
