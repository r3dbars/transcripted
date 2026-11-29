import Foundation

func testAgentSearchProgramSync() {
    runSuite("The embedding program is copied next to the helper, bytes unchanged, and only replaced when it differs") {
        let layout = ProgramLayout()
        defer { layout.cleanUp() }
        layout.writeBundledProgram("program v1")

        assertEqual(layout.sync(), .installed)
        assertEqual(layout.installedProgramText, "program v1")
        assertTrue(FileManager.default.contentsEqual(atPath: layout.bundledProgram.path, andPath: layout.installedProgram.path),
                   "the same bytes, so the signature stays intact")
        assertTrue(FileManager.default.isExecutableFile(atPath: layout.installedProgram.path))

        assertEqual(layout.sync(), .unchanged, "a current copy is left alone")

        layout.writeBundledProgram("program v2")
        assertEqual(layout.sync(), .installed, "an app update replaces it")
        assertEqual(layout.installedProgramText, "program v2")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: layout.mcp.path)) ?? []
        assertFalse(leftovers.contains { $0.hasPrefix(".llama-server.install-") }, "no staged copies left behind")
    }

    runSuite("A copy with the right bytes that others can write to is replaced with one the helper will run") {
        let layout = ProgramLayout()
        defer { layout.cleanUp() }
        layout.writeBundledProgram("program v1")
        assertEqual(layout.sync(), .installed)
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o775)], ofItemAtPath: layout.installedProgram.path)
        assertFalse(AgentSearchProgramSync.helperCanRun(layout.installedProgram), "group-writable: the helper refuses it")

        assertEqual(layout.sync(), .installed)
        assertTrue(AgentSearchProgramSync.helperCanRun(layout.installedProgram))
        assertEqual(layout.installedMode, 0o755)
        assertEqual(layout.installedProgramText, "program v1")
        assertEqual(layout.sync(), .unchanged, "and then it's left alone")
    }

    runSuite("A link to a file with the right bytes is replaced with a real copy, and the link's target is left alone") {
        let layout = ProgramLayout()
        defer { layout.cleanUp() }
        layout.writeBundledProgram("program v1")
        let elsewhere = layout.root.appendingPathComponent("elsewhere/llama-server")
        try? FileManager.default.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.copyItem(at: layout.bundledProgram, to: elsewhere)
        try? FileManager.default.createDirectory(at: layout.mcp, withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(at: layout.installedProgram, withDestinationURL: elsewhere)
        assertFalse(AgentSearchProgramSync.helperCanRun(layout.installedProgram), "a link: the helper refuses it")

        assertEqual(layout.sync(), .installed)
        assertTrue(AgentSearchProgramSync.helperCanRun(layout.installedProgram), "now a regular file")
        assertEqual(layout.installedProgramText, "program v1")
        assertEqual(try? String(contentsOf: elsewhere, encoding: .utf8), "program v1", "the link's target is untouched")
    }

    runSuite("With the feature switched off, the program is never copied") {
        let layout = ProgramLayout()
        defer { layout.cleanUp() }
        layout.writeBundledProgram("program v1")
        assertEqual(layout.sync(featureAvailable: false), .featureOff)
        assertFalse(FileManager.default.fileExists(atPath: layout.installedProgram.path))
    }

    runSuite("A build without the program leaves an installed copy alone") {
        let layout = ProgramLayout()
        defer { layout.cleanUp() }
        layout.writeInstalledProgram("older program")
        assertEqual(layout.sync(), .bundledProgramMissing)
        assertEqual(layout.installedProgramText, "older program")
    }

    runSuite("Connecting any agent installs the program with the helper, even when the helper was already current") {
        let layout = ProgramLayout()
        defer { layout.cleanUp() }
        layout.writeBundledHelper(selfTestOK: true)
        layout.writeBundledProgram("program v1")

        let first = try? AgentMCPConnector.ensureHelperInstalled(
            bundledBinaryURL: layout.bundledHelper,
            installedBinaryURL: layout.installedHelper,
            observabilityConfigURL: layout.observabilityConfig,
            infoDictionary: [:],
            agentSearchProgramEnabled: true
        )
        assertEqual(first?.action, .freshInstall)
        assertEqual(layout.installedProgramText, "program v1")

        try? FileManager.default.removeItem(at: layout.installedProgram)
        let second = try? AgentMCPConnector.ensureHelperInstalled(
            bundledBinaryURL: layout.bundledHelper,
            installedBinaryURL: layout.installedHelper,
            observabilityConfigURL: layout.observabilityConfig,
            infoDictionary: [:],
            agentSearchProgramEnabled: true
        )
        assertEqual(second?.action, .unchanged)
        assertEqual(layout.installedProgramText, "program v1", "a missing program comes back")
    }

    runSuite("The launch refresh keeps the program current for anyone who already uses an agent") {
        let layout = ProgramLayout()
        defer { layout.cleanUp() }
        layout.writeBundledHelper(selfTestOK: true)
        layout.writeBundledProgram("program v2")
        // Helper already current, program stale.
        try? FileManager.default.createDirectory(at: layout.mcp, withIntermediateDirectories: true)
        try? FileManager.default.copyItem(at: layout.bundledHelper, to: layout.installedHelper)
        layout.writeInstalledProgram("program v1")

        let refreshed = try? ClaudeDesktopIntegrationInstaller.refreshInstalledHelperIfNeeded(
            bundledBinaryURL: layout.bundledHelper,
            installedBinaryURL: layout.installedHelper,
            configURL: layout.claudeConfig,
            observabilityConfigURL: layout.observabilityConfig,
            infoDictionary: [:],
            agentSearchProgramEnabled: true
        )
        assertEqual(refreshed, false, "the helper itself was current")
        assertEqual(layout.installedProgramText, "program v2")

        // Helper stale too: both are replaced.
        try? "#!/bin/sh\nexit 0\n".write(to: layout.installedHelper, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: layout.installedHelper.path)
        layout.writeBundledProgram("program v3")
        let refreshedAgain = try? ClaudeDesktopIntegrationInstaller.refreshInstalledHelperIfNeeded(
            bundledBinaryURL: layout.bundledHelper,
            installedBinaryURL: layout.installedHelper,
            configURL: layout.claudeConfig,
            observabilityConfigURL: layout.observabilityConfig,
            infoDictionary: [:],
            agentSearchProgramEnabled: true
        )
        assertEqual(refreshedAgain, true)
        assertEqual(layout.installedProgramText, "program v3")
    }

    runSuite("The launch refresh never copies the program for someone who never connected an agent") {
        let layout = ProgramLayout()
        defer { layout.cleanUp() }
        layout.writeBundledHelper(selfTestOK: true)
        layout.writeBundledProgram("program v1")
        let refreshed = try? ClaudeDesktopIntegrationInstaller.refreshInstalledHelperIfNeeded(
            bundledBinaryURL: layout.bundledHelper,
            installedBinaryURL: layout.installedHelper,
            configURL: layout.claudeConfig,
            observabilityConfigURL: layout.observabilityConfig,
            infoDictionary: [:],
            agentSearchProgramEnabled: true
        )
        assertEqual(refreshed, false)
        assertFalse(FileManager.default.fileExists(atPath: layout.installedProgram.path))
    }

    runSuite("A helper whose new version fails its check keeps the old program too") {
        let layout = ProgramLayout()
        defer { layout.cleanUp() }
        layout.writeBundledHelper(selfTestOK: false)
        layout.writeBundledProgram("program v2")
        try? FileManager.default.createDirectory(at: layout.mcp, withIntermediateDirectories: true)
        try? "#!/bin/sh\nexit 0\n".write(to: layout.installedHelper, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: layout.installedHelper.path)
        layout.writeInstalledProgram("program v1")
        _ = try? ClaudeDesktopIntegrationInstaller.refreshInstalledHelperIfNeeded(
            bundledBinaryURL: layout.bundledHelper,
            installedBinaryURL: layout.installedHelper,
            configURL: layout.claudeConfig,
            observabilityConfigURL: layout.observabilityConfig,
            infoDictionary: [:],
            agentSearchProgramEnabled: true
        )
        assertEqual(layout.installedProgramText, "program v1")
    }

    runSuite("Setting up Claude Desktop installs the program with the helper") {
        let layout = ProgramLayout()
        defer { layout.cleanUp() }
        layout.writeBundledHelper(selfTestOK: true)
        layout.writeBundledProgram("program v1")
        do {
            _ = try ClaudeDesktopIntegrationInstaller.installForClaudeDesktop(
                bundledBinaryURL: layout.bundledHelper,
                installedBinaryURL: layout.installedHelper,
                configURL: layout.claudeConfig,
                agentSearchProgramEnabled: true
            )
        } catch {
            assertTrue(false, "install failed: \(error)")
        }
        assertEqual(layout.installedProgramText, "program v1")
    }
}

/// A fake app bundle's Helpers folder and a fake support root's `mcp/`.
private struct ProgramLayout {
    let root: URL
    var helpers: URL { root.appendingPathComponent("Bundle/Contents/Helpers", isDirectory: true) }
    var mcp: URL { root.appendingPathComponent("support/mcp", isDirectory: true) }
    var bundledHelper: URL { helpers.appendingPathComponent("transcripted-mcp") }
    var bundledProgram: URL { helpers.appendingPathComponent("llama-server") }
    var installedHelper: URL { mcp.appendingPathComponent("transcripted-mcp") }
    var installedProgram: URL { mcp.appendingPathComponent("llama-server") }
    var claudeConfig: URL { root.appendingPathComponent("Claude/claude_desktop_config.json") }
    var observabilityConfig: URL { root.appendingPathComponent("support/mcp-observability.plist") }

    init() {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-search-program-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
    }

    var installedProgramText: String? { try? String(contentsOf: installedProgram, encoding: .utf8) }

    var installedMode: Int? {
        (try? FileManager.default.attributesOfItem(atPath: installedProgram.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    @discardableResult
    func sync(featureAvailable: Bool = true) -> AgentSearchProgramSync.Outcome {
        AgentSearchProgramSync.sync(
            bundledHelperURL: bundledHelper,
            installedHelperURL: installedHelper,
            featureAvailable: featureAvailable
        )
    }

    func writeBundledProgram(_ text: String) { writeExecutable(text, to: bundledProgram) }
    func writeInstalledProgram(_ text: String) { writeExecutable(text, to: installedProgram) }

    /// A stand-in helper that answers `--self-test`.
    func writeBundledHelper(selfTestOK: Bool) {
        let json = #"{"ok":\#(selfTestOK),"meetings_directory":"m","dictations_directory":"d","index_directory":"i","meeting_file_count":0,"dictation_file_count":0}"#
        writeExecutable("#!/bin/sh\necho '\(json)'\n", to: bundledHelper)
    }

    private func writeExecutable(_ text: String, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: url.path)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}
