import Foundation

/// Shared source-visibility preferences for MCP search and indexing, written by
/// the app to `<supportRoot>/mcp-search-config.json` and read live by
/// `transcripted-mcp` (`MCPSearchSourcesConfig`).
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

    static func configURL(supportRoot: URL = FileManager.default.transcriptedAppSupportRootURL) -> URL {
        supportRoot.appendingPathComponent(fileName, isDirectory: false)
    }

    static func load(supportRoot: URL = FileManager.default.transcriptedAppSupportRootURL) -> MCPSearchSourcesConfig {
        let url = configURL(supportRoot: supportRoot)
        guard let data = try? Data(contentsOf: url),
              data.count <= 65_536,
              let decoded = try? JSONDecoder().decode(MCPSearchSourcesConfig.self, from: data) else {
            return .allEnabled
        }
        return decoded
    }

    static func save(
        _ config: MCPSearchSourcesConfig,
        supportRoot: URL = FileManager.default.transcriptedAppSupportRootURL,
        fileManager: FileManager = .default
    ) throws {
        try fileManager.createDirectory(at: supportRoot, withIntermediateDirectories: true)
        let url = configURL(supportRoot: supportRoot)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config) + Data("\n".utf8)
        try data.write(to: url, options: [.atomic])
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
