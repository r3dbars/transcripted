import Foundation

/// Promise: a user-set titles endpoint can only be on this Mac, so transcript
/// text is never sent off device.
@MainActor
func testMeetingTitlesLocalEndpoint() async {
    runSuite("Addresses off this Mac are rejected") {
        let rejected = [
            "http://192.168.1.20:11434/v1",
            "http://10.0.0.5:1234",
            "https://api.example.com/v1",
            "http://localhost.example.com:11434/v1",
            "http://127.0.0.2:11434/v1",
            "http://0.0.0.0:11434/v1",
            "http://[fe80::1]:8080/v1",
        ]
        for address in rejected {
            assertEqual(
                MeetingTitlesLocalEndpoint.validate(urlString: address, model: "llama3"),
                .failure(.notLoopback),
                address
            )
        }
        assertEqual(
            MeetingTitlesLocalEndpoint.validate(urlString: "http://user:secret@127.0.0.1:11434/v1", model: "llama3"),
            .failure(.credentialsInURL)
        )
        assertEqual(MeetingTitlesLocalEndpoint.validate(urlString: "ftp://127.0.0.1/v1", model: "llama3"), .failure(.unsupportedScheme))
        assertEqual(MeetingTitlesLocalEndpoint.validate(urlString: "  ", model: "llama3"), .failure(.empty))
        assertEqual(MeetingTitlesLocalEndpoint.validate(urlString: "http://127.0.0.1:11434/v1", model: " "), .failure(.missingModel))
        assertTrue(MeetingTitlesLocalEndpoint.ValidationError.notLoopback.message.contains("127.0.0.1"))
    }

    runSuite("Loopback addresses are accepted and point at chat completions") {
        func url(_ address: String) -> String? {
            try? MeetingTitlesLocalEndpoint.validate(urlString: address, model: "m").get().chatCompletionsURL.absoluteString
        }
        assertEqual(url("http://127.0.0.1:11434/v1"), "http://127.0.0.1:11434/v1/chat/completions")
        assertEqual(url("http://127.0.0.1:1234"), "http://127.0.0.1:1234/v1/chat/completions")
        assertEqual(url("http://[::1]:8080/v1/chat/completions"), "http://[::1]:8080/v1/chat/completions")
        // localhost is pinned to 127.0.0.1, so a hosts-file entry can't move it.
        assertEqual(url("http://LocalHost:11434/v1/"), "http://127.0.0.1:11434/v1/chat/completions")
    }

    runSuite("Only a valid applied pair changes the endpoint used by a meeting") {
        typealias Preferences = MeetingTitlesLocalEndpointPreferences
        let suite = "MeetingTitlesLocalEndpointTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("http://127.0.0.1:1234", forKey: Preferences.urlKey)
        defaults.set("old", forKey: Preferences.modelKey)
        assertTrue(Preferences.current(userDefaults: defaults) == nil)
        defaults.set(true, forKey: Preferences.enabledKey)
        let original = Preferences.current(userDefaults: defaults)
        assertEqual(original?.model, "old")
        var draft = Preferences.saved(userDefaults: defaults)
        draft.urlString = "http://localhost:4321"
        assertEqual(Preferences.current(userDefaults: defaults), original)
        draft.model = "new"
        assertEqual(Preferences.current(userDefaults: defaults), original)
        assertTrue(draft.apply(userDefaults: defaults))
        let applied = Preferences.current(userDefaults: defaults)
        assertEqual(applied?.chatCompletionsURL.port, 4321)
        assertEqual(applied?.model, "new")
        draft.urlString = "https://example.com"
        assertFalse(draft.apply(userDefaults: defaults))
        assertEqual(Preferences.current(userDefaults: defaults), applied)
        defaults.set(false, forKey: Preferences.enabledKey)
        assertTrue(Preferences.current(userDefaults: defaults) == nil)
    }

    await runSuite("A failed endpoint must obtain the dictation helper handoff before a bundled start") {
        let suite = "MeetingTitlesLocalEndpointTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let store = PinnedModelStore(asset: .meetingTitles, rootDirectory: root, modelDirectory: root, modelFileName: "absent.gguf")
        // A deliberately missing executable lets us observe admission without
        // opening any model, launching a helper or making a network request.
        let server = MeetingTitlesLlamaServer(
            configuration: .init(helperURL: root.appendingPathComponent("absent")),
            openModel: { throw MeetingTitlesEngineError.launchFailed }
        )
        let host = MeetingTitlesEndpointRoutingHost(
            bundled: server,
            endpoint: { try? MeetingTitlesLocalEndpoint.validate(urlString: "http://localhost:1234", model: "m").get() },
            makeClient: { _ in FailingTitlesEndpoint() }
        )
        let controller = MeetingTitlesController(store: store, host: host, defaults: defaults, meetingsDirectory: { nil })
        var handoffs = 0
        controller.beforeServerStart = {
            handoffs += 1
            return false
        }
        do {
            let engine = try await host.start()
            assertEqual(handoffs, 0, "a custom endpoint alone needs no handoff")
            _ = try await engine.chat(body: Data())
            assertTrue(false, "fallback should defer")
        } catch {
            assertEqual(error as? MeetingTitlesEngineError, .deferred)
        }
        assertEqual(handoffs, 1)
        controller.beforeServerStart = {
            handoffs += 1
            return true
        }
        do {
            let engine = try await host.start()
            _ = try await engine.chat(body: Data())
            assertTrue(false, "the fixture has no executable")
        } catch {
            assertEqual(error as? MeetingTitlesEngineError, .helperMissing)
        }
        assertEqual(handoffs, 2)
        withExtendedLifetime(controller) {}
    }
}

private final class FailingTitlesEndpoint: MeetingTitlesEngine {
    func countTokens(_ text: String) async throws -> Int { 1 }
    func chat(body: Data) async throws -> String { throw MeetingTitlesEngineError.requestFailed }
}
