import Foundation

/// MCP-capable agents Transcripted can connect by pointing the agent's own
/// config at the installed `transcripted-mcp` helper. Claude Desktop keeps its
/// richer install/self-test flow in `ClaudeDesktopIntegrationInstaller`; this
/// seam gives every other agent the same one-click connect.
enum AgentMCPAgent: String, CaseIterable, Identifiable {
    case claudeDesktop = "claude_desktop"
    case claudeCode = "claude_code"
    case codex
    case cursor

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeDesktop: return "Claude Desktop"
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .cursor: return "Cursor"
        }
    }

    var detail: String {
        switch self {
        case .claudeDesktop: return "Desktop app"
        case .claudeCode: return "Terminal"
        case .codex: return "App and terminal"
        case .cursor: return "Editor"
        }
    }
}

struct AgentMCPConnectorPaths {
    let homeDirectory: URL
    let applicationDirectories: [URL]
    let systemBinaryDirectories: [URL]
    let searchEnvironmentPATH: Bool
    let loginShellPATHLookup: (() -> [URL])?
    let appSupportRoot: URL

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        applicationDirectories: [URL]? = nil,
        systemBinaryDirectories: [URL] = [
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
        ],
        searchEnvironmentPATH: Bool? = nil,
        loginShellPATHLookup: (() -> [URL])? = nil,
        appSupportRoot: URL? = nil
    ) {
        self.homeDirectory = homeDirectory.standardizedFileURL
        self.applicationDirectories = applicationDirectories ?? [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            homeDirectory.appendingPathComponent("Applications", isDirectory: true),
        ]
        self.systemBinaryDirectories = systemBinaryDirectories
        self.searchEnvironmentPATH = searchEnvironmentPATH ?? !systemBinaryDirectories.isEmpty
        self.loginShellPATHLookup = loginShellPATHLookup
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        if let appSupportRoot {
            self.appSupportRoot = appSupportRoot.standardizedFileURL
        } else if self.homeDirectory == defaultHome {
            self.appSupportRoot = FileManager.default.transcriptedAppSupportRootURL.standardizedFileURL
        } else {
            self.appSupportRoot = self.homeDirectory
                .appendingPathComponent("Library/Application Support/Transcripted", isDirectory: true)
                .standardizedFileURL
        }
    }

    var claudeCodeUserConfigURL: URL {
        homeDirectory.appendingPathComponent(".claude.json", isDirectory: false)
    }

    var claudeCodeFallbackBackupURL: URL {
        appSupportRoot
            .appendingPathComponent("backups", isDirectory: true)
            .appendingPathComponent("claude.json.backup", isDirectory: false)
    }

    var claudeCodeStateDirectory: URL {
        homeDirectory.appendingPathComponent(".claude", isDirectory: true)
    }

    var claudeCodeBinaryCandidates: [URL] {
        [
            homeDirectory.appendingPathComponent(".claude/local/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".claude/bin/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".local/bin/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".local/node/bin/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".volta/bin/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".bun/bin/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".npm-global/bin/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".pnpm-global/bin/claude", isDirectory: false),
            homeDirectory.appendingPathComponent("Library/pnpm/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".local/share/pnpm/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".fnm/aliases/default/bin/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".mise/shims/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".local/share/mise/shims/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".asdf/shims/claude", isDirectory: false),
            homeDirectory.appendingPathComponent(".nodenv/shims/claude", isDirectory: false),
            homeDirectory.appendingPathComponent("n/bin/claude", isDirectory: false),
        ] + systemBinaryDirectories.map { $0.appendingPathComponent("claude", isDirectory: false) }
    }

    var codexConfigURL: URL {
        homeDirectory.appendingPathComponent(".codex/config.toml", isDirectory: false)
    }

    var codexStateDirectory: URL {
        homeDirectory.appendingPathComponent(".codex", isDirectory: true)
    }

    var codexBinaryCandidates: [URL] {
        [
            homeDirectory.appendingPathComponent(".local/bin/codex", isDirectory: false),
        ] + systemBinaryDirectories.map { $0.appendingPathComponent("codex", isDirectory: false) }
    }

    var cursorConfigURL: URL {
        homeDirectory.appendingPathComponent(".cursor/mcp.json", isDirectory: false)
    }

    var cursorStateDirectory: URL {
        homeDirectory.appendingPathComponent(".cursor", isDirectory: true)
    }

    func applicationExists(named name: String, fileManager: FileManager) -> Bool {
        applicationDirectories.contains { directory in
            fileManager.fileExists(atPath: directory.appendingPathComponent(name, isDirectory: true).path)
        }
    }
}

enum AgentMCPConnectorError: LocalizedError, Equatable {
    case agentCLINotFound(AgentMCPAgent)
    case agentCLIFailed(AgentMCPAgent, status: Int32, output: String)
    case agentCLITimedOut(AgentMCPAgent)
    case codexConfigUsesInlineServers
    case codexConfigDefinesServerInUnsupportedForm
    case codexConfigUnreadable

    var errorDescription: String? {
        switch self {
        case .agentCLINotFound(let agent):
            return "\(agent.displayName) was not found on this Mac."
        case .agentCLIFailed(let agent, _, let output):
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? "\(agent.displayName) could not register Transcripted."
                : trimmed
        case .agentCLITimedOut(let agent):
            return "\(agent.displayName) did not respond. Try again, or register Transcripted from the \(agent.displayName) side."
        case .codexConfigUsesInlineServers:
            return "Your Codex config defines mcp_servers inline. Add Transcripted there manually, or convert it to [mcp_servers.transcripted] table form."
        case .codexConfigDefinesServerInUnsupportedForm:
            return "Your Codex config already defines mcp_servers.transcripted in a form Transcripted can't safely edit. Remove or update that entry in ~/.codex/config.toml, then connect again."
        case .codexConfigUnreadable:
            return "Your Codex config at ~/.codex/config.toml couldn't be read as UTF-8 text, so Transcripted left it unchanged. Fix or remove that file, then connect again."
        }
    }
}

/// Outcome of a connect. Most connects edit the agent's config in place, but
/// when an existing config file is unreadable it is backed up and replaced —
/// callers must surface that, because the rewritten file no longer carries
/// the user's other MCP servers.
struct AgentMCPConnectResult: Equatable {
    let replacedConfigBackupURL: URL?
}

struct AgentMCPHelperInstallResult: Equatable {
    enum Action: String, Equatable {
        case unchanged
        case freshInstall = "fresh_install"
        case repair
    }

    let helperURL: URL
    let action: Action

    var path: String {
        helperURL.path
    }
}

enum AgentMCPConnector {
    static let serverName = ClaudeDesktopIntegrationInstaller.serverName

    // MARK: - Detection

    static func isDetected(
        _ agent: AgentMCPAgent,
        paths: AgentMCPConnectorPaths = AgentMCPConnectorPaths(),
        fileManager: FileManager = .default
    ) -> Bool {
        switch agent {
        case .claudeDesktop:
            return paths.applicationExists(named: "Claude.app", fileManager: fileManager)
        case .claudeCode:
            return claudeCodeBinary(paths: paths, fileManager: fileManager) != nil
                || fileManager.fileExists(atPath: paths.claudeCodeStateDirectory.path)
                || fileManager.fileExists(atPath: paths.claudeCodeUserConfigURL.path)
        case .codex:
            return paths.applicationExists(named: "Codex.app", fileManager: fileManager)
                || fileManager.fileExists(atPath: paths.codexStateDirectory.path)
                || paths.codexBinaryCandidates.contains { fileManager.isExecutableFile(atPath: $0.path) }
        case .cursor:
            return paths.applicationExists(named: "Cursor.app", fileManager: fileManager)
                || fileManager.fileExists(atPath: paths.cursorStateDirectory.path)
        }
    }

    // MARK: - Connection state

    static func isConnected(
        _ agent: AgentMCPAgent,
        helperCommandPath: String = ClaudeDesktopIntegrationInstaller.installedMCPBinaryURL.path,
        paths: AgentMCPConnectorPaths = AgentMCPConnectorPaths(),
        fileManager: FileManager = .default
    ) -> Bool {
        configuredCommandPath(for: agent, paths: paths, fileManager: fileManager) == helperCommandPath
    }

    static func configuredCommandPath(
        for agent: AgentMCPAgent,
        paths: AgentMCPConnectorPaths = AgentMCPConnectorPaths(),
        fileManager: FileManager = .default
    ) -> String? {
        switch agent {
        case .claudeDesktop:
            return ClaudeDesktopIntegrationInstaller.currentStatus(fileManager: fileManager).isInstalled
                ? ClaudeDesktopIntegrationInstaller.installedMCPBinaryURL.path
                : nil
        case .claudeCode:
            return configuredCommandPath(inJSONConfigAt: paths.claudeCodeUserConfigURL, fileManager: fileManager)
        case .codex:
            guard let text = try? String(contentsOf: paths.codexConfigURL, encoding: .utf8) else {
                return nil
            }
            return codexConfiguredCommandPath(inConfigText: text)
        case .cursor:
            return configuredCommandPath(inJSONConfigAt: paths.cursorConfigURL, fileManager: fileManager)
        }
    }

    // MARK: - Connect

    /// Copies the bundled helper into place when it is missing or stale, so a
    /// Connect click is the single consent point for every agent.
    @discardableResult
    static func ensureHelperInstalled(
        bundledBinaryURL: URL? = ClaudeDesktopIntegrationInstaller.bundledMCPBinaryURL(),
        installedBinaryURL: URL = ClaudeDesktopIntegrationInstaller.installedMCPBinaryURL,
        observabilityConfigURL: URL = ClaudeDesktopIntegrationInstaller.mcpObservabilityConfigURL,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        agentSearchProgramEnabled: Bool = AgentSearchFeature.bundledServerCanLoadSearchModel,
        fileManager: FileManager = .default
    ) throws -> AgentMCPHelperInstallResult {
        guard let bundledBinaryURL,
              fileManager.isExecutableFile(atPath: bundledBinaryURL.path) else {
            throw ClaudeDesktopIntegrationError.bundledBinaryMissing(bundledBinaryURL)
        }

        let installedExists = fileManager.fileExists(atPath: installedBinaryURL.path)
        let installedIsCurrent = installedExists
            && fileManager.contentsEqual(atPath: installedBinaryURL.path, andPath: bundledBinaryURL.path)
        let action: AgentMCPHelperInstallResult.Action
        if !installedIsCurrent {
            try ClaudeDesktopIntegrationInstaller.installBundledBinary(
                from: bundledBinaryURL,
                to: installedBinaryURL,
                fileManager: fileManager
            )
            action = installedExists ? .repair : .freshInstall
        } else {
            action = .unchanged
        }
        try ClaudeDesktopIntegrationInstaller.writeMCPObservabilityConfigIfAvailable(
            configURL: observabilityConfigURL,
            infoDictionary: infoDictionary,
            fileManager: fileManager
        )
        AgentSearchProgramSync.sync(
            bundledHelperURL: bundledBinaryURL,
            installedHelperURL: installedBinaryURL,
            featureAvailable: agentSearchProgramEnabled,
            fileManager: fileManager
        )
        return AgentMCPHelperInstallResult(helperURL: installedBinaryURL, action: action)
    }

    /// Points the agent's config at the installed helper. Claude Desktop runs
    /// its own full install + self-test flow; for every other agent the
    /// helper must already be installed (callers run `ensureHelperInstalled`
    /// first).
    @discardableResult
    static func connect(
        _ agent: AgentMCPAgent,
        helperCommandPath: String = ClaudeDesktopIntegrationInstaller.installedMCPBinaryURL.path,
        paths: AgentMCPConnectorPaths = AgentMCPConnectorPaths(),
        fileManager: FileManager = .default,
        cliTimeout: TimeInterval = defaultCLITimeout
    ) throws -> AgentMCPConnectResult {
        switch agent {
        case .claudeDesktop:
            // Claude Desktop keeps its dedicated install + self-test flow.
            let result = try ClaudeDesktopIntegrationInstaller.installForClaudeDesktop(fileManager: fileManager)
            return AgentMCPConnectResult(replacedConfigBackupURL: result.backupURL)
        case .claudeCode:
            try connectClaudeCode(
                helperCommandPath: helperCommandPath,
                paths: paths,
                fileManager: fileManager,
                cliTimeout: cliTimeout
            )
            return AgentMCPConnectResult(replacedConfigBackupURL: nil)
        case .codex:
            try connectCodex(helperCommandPath: helperCommandPath, paths: paths, fileManager: fileManager)
            // The Codex path takes routine safety backups but never replaces
            // an unreadable config (it throws instead), so there is no
            // replacement to surface.
            return AgentMCPConnectResult(replacedConfigBackupURL: nil)
        case .cursor:
            let backupURL = try ClaudeDesktopIntegrationInstaller.writeMCPServersConfig(
                commandPath: helperCommandPath,
                configURL: paths.cursorConfigURL,
                fileManager: fileManager
            )
            return AgentMCPConnectResult(replacedConfigBackupURL: backupURL)
        }
    }

    /// Notice for the agent row after a connect had to replace an unreadable
    /// config. The backup must be named in UI — without it the rewrite
    /// silently drops every other MCP server the user had configured.
    static func replacedConfigNotice(for agent: AgentMCPAgent, backupURL: URL) -> String {
        "Your previous \(agent.displayName) config wasn't readable, so it was backed up as \(backupURL.lastPathComponent) next to the config file and replaced. Re-add any other tools you'd added there from that backup."
    }

    // MARK: - Codex

    private static func connectCodex(
        helperCommandPath: String,
        paths: AgentMCPConnectorPaths,
        fileManager: FileManager
    ) throws {
        // Write through a dotfiles symlink instead of replacing it with a plain file.
        let configURL = paths.codexConfigURL.resolvingSymlinksInPath()
        try fileManager.createDirectory(
            at: configURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // A missing config starts empty. One that exists but can't be read as
        // UTF-8 text must never be treated as empty: rewriting it would drop
        // every other server the user configured.
        let existing: String
        if fileManager.fileExists(atPath: configURL.path) {
            guard let text = try? String(contentsOf: configURL, encoding: .utf8) else {
                throw AgentMCPConnectorError.codexConfigUnreadable
            }
            existing = text
        } else {
            existing = ""
        }
        let updated = try codexConfigText(updating: existing, commandPath: helperCommandPath)
        guard updated != existing else {
            fileManager.restrictFileToOwnerOnly(at: configURL)
            return
        }

        // The text-level TOML edit is conservative, but the file belongs to
        // Codex — keep a copy of what was there before the first byte changes.
        _ = try ClaudeDesktopIntegrationInstaller.backupConfig(at: configURL, fileManager: fileManager)
        try updated.write(to: configURL, atomically: true, encoding: .utf8)
        fileManager.restrictFileToOwnerOnly(at: configURL)
    }

    static let codexServerTableHeader = "[mcp_servers.transcripted]"

    /// Conservative text-level TOML edit: replaces the `command` entry inside
    /// the `[mcp_servers.transcripted]` table, or appends the table when it is
    /// missing. Everything else in the user's config is preserved byte for
    /// byte. Throws instead of appending when any TOML spelling of the server
    /// table already exists or when `mcp_servers` is defined without table
    /// headers — appending a table header after either would corrupt the file
    /// with a duplicate-table error.
    static func codexConfigText(updating existing: String, commandPath: String) throws -> String {
        let commandLine = "command = \(tomlBasicString(commandPath))"
        var lines = existing.components(separatedBy: "\n")

        if let headerIndex = lines.firstIndex(where: { trimmedTOMLLine($0) == codexServerTableHeader }) {
            var tableEnd = lines.count
            for index in (headerIndex + 1)..<lines.count
            where trimmedTOMLLine(lines[index]).hasPrefix("[") {
                tableEnd = index
                break
            }

            if let commandIndex = ((headerIndex + 1)..<tableEnd).first(where: { index in
                lineDefinesTOMLCommandKey(trimmedTOMLLine(lines[index]))
            }) {
                lines[commandIndex] = commandLine
            } else {
                lines.insert(commandLine, at: headerIndex + 1)
            }

            return lines.joined(separator: "\n")
        }

        try ensureCodexConfigSafeToAppendServerTable(lines: lines)

        var text = existing
        if !text.isEmpty, !text.hasSuffix("\n") {
            text += "\n"
        }
        if !text.isEmpty {
            text += "\n"
        }
        text += "\(codexServerTableHeader)\n\(commandLine)\n"
        return text
    }

    /// The append path is only safe when no TOML spelling of the Transcripted
    /// server table exists anywhere in the config. TOML accepts spellings this
    /// text-level editor does not rewrite — `[ mcp_servers.transcripted ]`,
    /// `[mcp_servers."transcripted"] # comment`, dotted assignments like
    /// `mcp_servers.transcripted.command = "…"` — and appending a second
    /// definition would make Codex reject the whole file, disabling every MCP
    /// server in it. Throw a manual-edit error instead.
    private static func ensureCodexConfigSafeToAppendServerTable(lines: [String]) throws {
        var currentSection: [String] = []

        for rawLine in lines {
            let line = trimmedTOMLLine(rawLine)

            if line.hasPrefix("[") {
                // An unparseable header line leaves the config invalid TOML on
                // its own; appending cannot make it less valid.
                guard let header = tomlTableHeader(line) else { continue }
                currentSection = header.keyPath
                if header.keyPath.starts(with: codexServerTableKeyPath) {
                    throw AgentMCPConnectorError.codexConfigDefinesServerInUnsupportedForm
                }
                continue
            }

            guard let keyPath = tomlAssignmentKeyPath(line) else { continue }
            if (currentSection + keyPath).starts(with: codexServerTableKeyPath) {
                throw AgentMCPConnectorError.codexConfigDefinesServerInUnsupportedForm
            }
            // Root-level `mcp_servers = …` or `mcp_servers.other = …` defines
            // the server map without table headers; appending a table header
            // after either is corruption-prone, so route to manual edit.
            if currentSection.isEmpty, keyPath.first == "mcp_servers" {
                throw AgentMCPConnectorError.codexConfigUsesInlineServers
            }
        }
    }

    static func codexConfiguredCommandPath(inConfigText text: String) -> String? {
        var inServerTable = false

        for rawLine in text.components(separatedBy: "\n") {
            let line = trimmedTOMLLine(rawLine)

            if line.hasPrefix("[") {
                // Recognize every legal spelling of the table header (inner
                // whitespace, quoted key, trailing comment) so an existing
                // hand-written entry reads as connected instead of luring a
                // Connect click into the duplicate-table guard.
                if let header = tomlTableHeader(line) {
                    inServerTable = !header.isArrayOfTables && header.keyPath == codexServerTableKeyPath
                } else {
                    inServerTable = false
                }
                continue
            }

            guard inServerTable, lineDefinesTOMLCommandKey(line) else { continue }
            guard let equalsIndex = line.firstIndex(of: "=") else { continue }
            let value = String(line[line.index(after: equalsIndex)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return tomlBasicStringValue(value)
        }

        return nil
    }

    /// Trims horizontal whitespace plus the stray `\r` left behind when a
    /// CRLF config is split on `\n`.
    private static func trimmedTOMLLine(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True only for the bare `command` key — not `command_timeout` or any
    /// other key that merely starts with "command".
    private static func lineDefinesTOMLCommandKey(_ trimmedLine: String) -> Bool {
        guard trimmedLine.hasPrefix("command") else { return false }
        let remainder = trimmedLine.dropFirst("command".count)
            .trimmingCharacters(in: .whitespaces)
        return remainder.hasPrefix("=")
    }

    private static var codexServerTableKeyPath: [String] {
        ["mcp_servers", serverName]
    }

    /// Normalized dotted-key path of a `[table]` or `[[array-of-tables]]`
    /// header line, plus whether the header used array-of-tables form.
    private static func tomlTableHeader(_ trimmedLine: String) -> (keyPath: [String], isArrayOfTables: Bool)? {
        guard trimmedLine.hasPrefix("[") else { return nil }
        var inner = trimmedLine.dropFirst()
        var isArrayOfTables = false
        if inner.hasPrefix("[") {
            isArrayOfTables = true
            inner = inner.dropFirst()
        }

        let characters = Array(inner)
        var keyText = ""
        var quote: Character?
        var index = 0
        var closeIndex: Int?
        while index < characters.count {
            let character = characters[index]
            if let activeQuote = quote {
                if activeQuote == "\"", character == "\\" {
                    guard index + 1 < characters.count else { return nil }
                    keyText.append(character)
                    keyText.append(characters[index + 1])
                    index += 2
                    continue
                }
                if character == activeQuote {
                    quote = nil
                }
                keyText.append(character)
            } else if character == "\"" || character == "'" {
                quote = character
                keyText.append(character)
            } else if character == "]" {
                closeIndex = index
                break
            } else {
                keyText.append(character)
            }
            index += 1
        }

        guard var afterClose = closeIndex.map({ $0 + 1 }) else { return nil }
        if isArrayOfTables {
            guard afterClose < characters.count, characters[afterClose] == "]" else { return nil }
            afterClose += 1
        }
        let remainder = String(characters[afterClose...]).trimmingCharacters(in: .whitespaces)
        guard remainder.isEmpty || remainder.hasPrefix("#") else { return nil }

        guard let keyPath = tomlDottedKeyParts(keyText) else { return nil }
        return (keyPath: keyPath, isArrayOfTables: isArrayOfTables)
    }

    /// Normalized dotted-key path on the left-hand side of a TOML assignment
    /// line, or nil when the line carries no top-level `=`.
    private static func tomlAssignmentKeyPath(_ trimmedLine: String) -> [String]? {
        guard !trimmedLine.isEmpty,
              !trimmedLine.hasPrefix("#"),
              !trimmedLine.hasPrefix("[") else {
            return nil
        }

        let characters = Array(trimmedLine)
        var quote: Character?
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if let activeQuote = quote {
                if activeQuote == "\"", character == "\\" {
                    index += 2
                    continue
                }
                if character == activeQuote {
                    quote = nil
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "=" {
                return tomlDottedKeyParts(String(characters[..<index]))
            }
            index += 1
        }
        return nil
    }

    /// Splits a TOML dotted key (`mcp_servers . "transcripted" . command`)
    /// into normalized parts. Returns nil for anything that is not a
    /// well-formed dotted key, so unparseable lines never match.
    private static func tomlDottedKeyParts(_ text: String) -> [String]? {
        let characters = Array(text)
        var parts: [String] = []
        var index = 0

        func skipWhitespace() {
            while index < characters.count, characters[index] == " " || characters[index] == "\t" {
                index += 1
            }
        }

        while true {
            skipWhitespace()
            guard index < characters.count else { return nil }

            var part = ""
            let leading = characters[index]
            if leading == "\"" || leading == "'" {
                let quote = leading
                index += 1
                var closed = false
                while index < characters.count {
                    let character = characters[index]
                    if quote == "\"", character == "\\" {
                        guard index + 1 < characters.count else { return nil }
                        switch characters[index + 1] {
                        case "\\": part.append("\\")
                        case "\"": part.append("\"")
                        case "n": part.append("\n")
                        case "r": part.append("\r")
                        case "t": part.append("\t")
                        default: return nil
                        }
                        index += 2
                        continue
                    }
                    if character == quote {
                        closed = true
                        index += 1
                        break
                    }
                    part.append(character)
                    index += 1
                }
                guard closed else { return nil }
            } else {
                while index < characters.count, isTOMLBareKeyCharacter(characters[index]) {
                    part.append(characters[index])
                    index += 1
                }
                guard !part.isEmpty else { return nil }
            }

            parts.append(part)
            skipWhitespace()
            guard index < characters.count else { return parts }
            guard characters[index] == "." else { return nil }
            index += 1
        }
    }

    private static func isTOMLBareKeyCharacter(_ character: Character) -> Bool {
        (character.isASCII && (character.isLetter || character.isNumber))
            || character == "_"
            || character == "-"
    }

    static func tomlBasicString(_ value: String) -> String {
        var escaped = ""
        for character in value.unicodeScalars {
            switch character {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            default: escaped.unicodeScalars.append(character)
            }
        }
        return "\"\(escaped)\""
    }

    static func tomlBasicStringValue(_ quoted: String) -> String? {
        guard quoted.count >= 2, quoted.hasPrefix("\""), quoted.hasSuffix("\"") else {
            return nil
        }

        var value = ""
        var pendingEscape = false
        for character in quoted.dropFirst().dropLast() {
            if pendingEscape {
                switch character {
                case "\\": value.append("\\")
                case "\"": value.append("\"")
                case "n": value.append("\n")
                case "r": value.append("\r")
                case "t": value.append("\t")
                default: return nil
                }
                pendingEscape = false
            } else if character == "\\" {
                pendingEscape = true
            } else {
                value.append(character)
            }
        }

        return pendingEscape ? nil : value
    }

    // MARK: - Shared

    static func configuredCommandPath(
        inJSONConfigAt configURL: URL,
        fileManager: FileManager
    ) -> String? {
        guard fileManager.fileExists(atPath: configURL.path),
              let data = try? Data(contentsOf: configURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any],
              let transcripted = servers[serverName] as? [String: Any] else {
            return nil
        }

        return transcripted["command"] as? String
    }

    static let defaultCLITimeout: TimeInterval = 30

    static func runCLI(
        _ executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        currentDirectoryURL: URL? = nil,
        agent: AgentMCPAgent = .claudeCode,
        timeout: TimeInterval = defaultCLITimeout
    ) throws -> (status: Int32, output: String) {
        let result: BoundedProcessRunner.Output
        do {
            result = try BoundedProcessRunner.run(
                executable: executable,
                arguments: arguments,
                environment: environment,
                currentDirectoryURL: currentDirectoryURL,
                timeout: timeout
            )
        } catch is BoundedProcessRunner.RunError {
            throw AgentMCPConnectorError.agentCLITimedOut(agent)
        }

        return (result.status, String(decoding: result.stdoutData + result.stderrData, as: UTF8.self))
    }
}
