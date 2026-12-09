import Foundation

func testSearchTabContract() async {
    runSuite("MCPSearchSourcesConfig defaults to all enabled and round-trips with owner-only permissions") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-search-sources-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        assertEqual(MCPSearchSourcesConfig.load(supportRoot: root), .allEnabled, "missing file defaults to all enabled")

        let custom = MCPSearchSourcesConfig(meetings: true, dictations: false, writing: false)
        do {
            try MCPSearchSourcesConfig.save(custom, supportRoot: root)
        } catch {
            assertTrue(false, "save failed: \(error)")
        }

        assertEqual(MCPSearchSourcesConfig.load(supportRoot: root), custom, "saved config round-trips")

        let configPath = MCPSearchSourcesConfig.configURL(supportRoot: root).path
        let attrs = try? FileManager.default.attributesOfItem(atPath: configPath)
        let perms = (attrs?[.posixPermissions] as? NSNumber)?.intValue
        assertEqual(perms, 0o600, "config file is owner-only")
    }

    runSuite("SearchSettingsCopy keeps surface copy plain-English and accurate across source states") {
        assertFalse(
            SearchSettingsCopy.smartSearchTitle.localizedCaseInsensitiveContains("gemma"),
            "headline stays plain-English, not a model name"
        )
        assertTrue(
            SearchSettingsCopy.smartSearchInfoDetails.contains("EmbeddingGemma 2"),
            "model provenance stays available inside info"
        )
        assertEqual(
            SearchSettingsCopy.sourcesSummary(
                for: MCPSearchSourcesConfig(meetings: true, dictations: true, writing: false),
                writingAvailable: false
            ),
            "Meetings & Dictations"
        )
        assertEqual(
            SearchSettingsCopy.sourcesSummary(
                for: MCPSearchSourcesConfig(meetings: false, dictations: false, writing: false),
                writingAvailable: true
            ),
            "Nothing shared"
        )
        assertEqual(
            SearchSettingsCopy.sourcesSummary(
                for: MCPSearchSourcesConfig(meetings: true, dictations: true, writing: true),
                writingAvailable: true
            ),
            "All 3 sources"
        )
        assertEqual(
            SearchSettingsCopy.meetingsSubtitle(enabled: true, fileCount: 107),
            "107"
        )
        assertEqual(
            SearchSettingsCopy.meetingsSubtitle(enabled: false, fileCount: 107),
            "Off"
        )
        assertEqual(
            SearchSettingsCopy.dictationsSubtitle(enabled: true, dayCount: 69),
            "69 days"
        )
        assertEqual(
            SearchSettingsCopy.writingSubtitle(searchEnabled: true, captureEnabled: false, dayCount: 0, hasLoadedSnapshot: false),
            "",
            "writing subtitle stays blank while loading instead of flashing On next to an OFF switch"
        )
        assertEqual(
            SearchSettingsCopy.writingSubtitle(searchEnabled: true, captureEnabled: false, dayCount: 0),
            "Off"
        )
        assertEqual(
            SearchSettingsCopy.writingSubtitle(searchEnabled: false, captureEnabled: true, dayCount: 2),
            "Hidden · capturing"
        )
        assertEqual(
            SearchSettingsCopy.writingSubtitle(searchEnabled: false, captureEnabled: true, isPaused: true, dayCount: 2),
            "Hidden · paused",
            "paused capture with Writing hidden from search doesn't claim to be capturing"
        )
        assertEqual(
            SearchSettingsCopy.writingHelp(
                searchEnabled: false, captureEnabled: true, isPaused: true, pauseResumeTime: "3:00 PM", dayCount: 2
            ),
            "Hidden from your AI · paused until 3:00 PM"
        )
        assertEqual(
            SearchSettingsCopy.writingHelp(searchEnabled: false, captureEnabled: true, dayCount: 2),
            "Hidden from your AI · still saving what you type"
        )
        assertEqual(
            SearchSettingsCopy.writingSubtitle(searchEnabled: true, captureEnabled: true, dayCount: 2),
            "2 days"
        )
        assertEqual(
            SearchSettingsCopy.writingSubtitle(searchEnabled: true, captureEnabled: true, dayCount: 2, pickedAppCount: 3),
            "2 days · 3 apps"
        )
        assertEqual(
            SearchSettingsCopy.readySummary(searchableCount: 10, embeddedFiles: 4, isIndexing: false, indexDone: nil, indexTotal: nil),
            "On · 4/10",
            "ready summary reports actual embedded count rather than inflating to total searchable count"
        )
        assertEqual(
            SearchSettingsCopy.readySummary(searchableCount: 10, embeddedFiles: 10, isIndexing: false, indexDone: nil, indexTotal: nil),
            "On · 10 files"
        )
        let sampleFile = SearchIndexFile(
            id: "/tmp/a.md", filename: "a", title: "A", kind: "meeting",
            date: "2026-11-30", detail: "Nov 30", path: "/tmp/a.md",
            folderPath: "/tmp", sizeBytes: 100, enabled: true, indexState: "words"
        )
        assertNil(
            SearchSettingsCopy.fileStatusLabel(for: sampleFile, smarterSearchOn: false),
            "file status stays hidden when Smart search is off"
        )
        assertEqual(
            SearchSettingsCopy.fileStatusLabel(for: sampleFile, smarterSearchOn: true),
            "Not yet"
        )
    }

    runSuite("TranscriptedSettingsPage keeps Agents as the home for AI search without adding a sixth tab") {
        assertEqual(TranscriptedSettingsPage.connectAgent.title, "Agents")
        assertEqual(TranscriptedSettingsPage.connectAgent.rawValue, "connectAgent", "raw value stays for deep links")
        assertEqual(TranscriptedSettingsPage.connectAgent.analyticsValue, "connect_agent", "analytics id stays")
        assertEqual(
            TranscriptedSettingsPage.connectAgent.automationIdentifier,
            "transcripted.settings.sidebar.connect-agent",
            "sidebar automation id stays"
        )
        assertEqual(TranscriptedSettingsPage.connectAgent.navigationShortcutKey, "4")
        assertEqual(TranscriptedSettingsPage.today.navigationShortcutKey, "5")
    }

    await runSuite("SearchIndexBridge isolates non-default supportRoot and passes compare query over stdin without argv") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("search-bridge-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let scriptURL = root.appendingPathComponent("fake-mcp.sh")
        let script = """
        #!/bin/sh
        if [ "$1" = "--compare-search" ]; then
          if [ "$#" -ne 1 ]; then
            echo "unexpected argv query" >&2
            exit 9
          fi
          q=$(cat)
          printf '{"query":"%s","smarterSearchAvailable":true,"meaningState":"ready","wordsOnly":[],"withSmarterSearch":[{"kind":"meeting","title":"Pricing Sync","filename":"2026-11-30_Pricing","entryId":"e1","date":"2026-11-30","quote":"Cost objection"}]}\n' "$q"
          exit 0
        fi
        if [ "$1" = "--inspect-index" ]; then
          printf 'not-json'
          exit 0
        fi
        exit 2
        """
        try? script.write(to: scriptURL, atomically: true, encoding: .utf8)
        _ = chmod(scriptURL.path, 0o755)

        let bridge = SearchIndexBridge.forSupportRoot(root, helperExecutableURL: { scriptURL })
        assertEqual(bridge.environmentOverrides["TRANSCRIPTED_SUPPORT_ROOT"], root.path)
        assertNotNil(bridge.environmentOverrides["TRANSCRIPTED_DATA_DIR"], "isolated supportRoot sets TRANSCRIPTED_DATA_DIR")
        assertNotNil(bridge.environmentOverrides["TRANSCRIPTED_INDEX_DIR"], "isolated supportRoot sets TRANSCRIPTED_INDEX_DIR")
        assertEqual(bridge.environmentOverrides["TRANSCRIPTED_MCP_DISABLE_ANALYTICS"], "1")
        assertEqual(bridge.environmentOverrides["TRANSCRIPTED_MCP_INTERNAL_CALLER"], "1", "the app's own helper runs are not agent activity")

        do {
            let result = try await bridge.compareSearch(query: "pricing pushback")
            assertEqual(result.query, "pricing pushback")
            assertTrue(result.smarterSearchAvailable)
            assertEqual(result.withSmarterSearch?.first?.entryId, "e1")
        } catch {
            assertTrue(false, "compareSearch via stdin failed: \(error)")
        }

        do {
            _ = try await bridge.inspectIndex()
            assertTrue(false, "invalid JSON should throw invalidOutput")
        } catch let error as SearchIndexBridgeError {
            assertEqual(error, .invalidOutput)
        } catch {
            assertTrue(false, "unexpected error: \(error)")
        }

        let missingBridge = SearchIndexBridge(helperExecutableURL: { nil }, environmentOverrides: [:])
        do {
            _ = try await missingBridge.inspectIndex()
            assertTrue(false, "missing helper should throw helperUnavailable")
        } catch let error as SearchIndexBridgeError {
            assertEqual(error, .helperUnavailable)
        } catch {
            assertTrue(false, "unexpected error: \(error)")
        }
    }

    await runSuite("SearchIndexBridge cancels and times out cleanly") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("search-bridge-cancel-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let slowScriptURL = root.appendingPathComponent("slow-mcp.sh")
        let slowScript = """
        #!/bin/sh
        trap 'exit 143' TERM
        if [ "$1" = "--index-now" ]; then
          printf '{"event":"reconciled"}\n'
        fi
        sleep 30
        """
        try? slowScript.write(to: slowScriptURL, atomically: true, encoding: .utf8)
        _ = chmod(slowScriptURL.path, 0o755)

        let bridge = SearchIndexBridge.forSupportRoot(root, helperExecutableURL: { slowScriptURL })

        do {
            _ = try await bridge.inspectIndex(timeout: .milliseconds(120))
            assertTrue(false, "slow helper should time out")
        } catch let error as SearchIndexBridgeError {
            assertEqual(error, .timedOut)
        } catch {
            assertTrue(false, "unexpected timeout error: \(error)")
        }

        let startedGate = AsyncStream<Void>.makeStream()
        let task = Task {
            try await bridge.runIndexing(timeout: .seconds(10)) { _ in
                startedGate.continuation.yield(())
                startedGate.continuation.finish()
            }
        }
        for await _ in startedGate.stream { break }
        task.cancel()
        do {
            _ = try await task.value
            assertTrue(false, "cancelled bridge call should throw")
        } catch is CancellationError {
            assertTrue(true)
        } catch {
            assertTrue(true)
        }
    }
}
