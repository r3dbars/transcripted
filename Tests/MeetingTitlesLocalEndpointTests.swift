import Darwin
import Foundation

/// Promise: titles and summaries may use the person's own OpenAI-compatible
/// server, but only one on this Mac, and any failure falls back to the
/// bundled model.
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

    runSuite("The saved endpoint is used only when switched on and valid") {
        let suite = "meeting-titles-local-endpoint-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return assertTrue(false, "suite") }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("http://127.0.0.1:11434/v1", forKey: MeetingTitlesLocalEndpointPreferences.urlKey)
        defaults.set("llama3", forKey: MeetingTitlesLocalEndpointPreferences.modelKey)
        assertNil(MeetingTitlesLocalEndpointPreferences.current(userDefaults: defaults), "off by default")
        defaults.set(true, forKey: MeetingTitlesLocalEndpointPreferences.enabledKey)
        assertEqual(MeetingTitlesLocalEndpointPreferences.current(userDefaults: defaults)?.model, "llama3")
        defaults.set("http://192.168.1.20:11434/v1", forKey: MeetingTitlesLocalEndpointPreferences.urlKey)
        assertNil(MeetingTitlesLocalEndpointPreferences.current(userDefaults: defaults), "non-loopback never used")
    }

    runSuite("The request names the server's model and keeps the tested request") {
        let endpoint = try? MeetingTitlesLocalEndpoint.validate(urlString: "http://127.0.0.1:11434/v1", model: "qwen3:8b").get()
        let body = MeetingTitlesPrompt.chatRequestBody(transcript: "You: hello")
        let sent = endpoint.map { $0.requestBody(from: body) } ?? Data()
        let object = (try? JSONSerialization.jsonObject(with: sent)) as? [String: Any]
        assertEqual(object?["model"] as? String, "qwen3:8b")
        assertEqual((object?["messages"] as? [[String: Any]])?.count, 2)
    }

    let turns = MeetingTitlesLabeler.labelableTurns(fromMeetingMarkdown: MeetingTitlesFixtures.meetingMarkdown()) ?? []
    let endpoint = try! MeetingTitlesLocalEndpoint.validate(urlString: "http://127.0.0.1:9/v1", model: "m").get()

    await runSuite("With no endpoint set, the bundled model runs as before") {
        let bundled = FakeTitlesHost()
        let host = MeetingTitlesEndpointRoutingHost(bundled: bundled, endpoint: { nil })
        let outcome = try? await MeetingTitlesLabeler.label(turns, engine: host.start())
        assertEqual(bundled.startCount, 1)
        assertTrue(outcome.map { if case .labeled = $0 { true } else { false } } ?? false)
    }

    await runSuite("A working local endpoint labels without starting the bundled model") {
        let local = FakeTitlesEngine()
        let bundled = FakeTitlesHost()
        let host = MeetingTitlesEndpointRoutingHost(bundled: bundled, endpoint: { endpoint }, makeClient: { _ in local })
        let outcome = try? await MeetingTitlesLabeler.label(turns, engine: host.start())
        assertEqual(bundled.startCount, 0)
        assertEqual(local.chatBodies.count, 1)
        assertTrue(outcome.map { if case .labeled = $0 { true } else { false } } ?? false)
    }

    await runSuite("A failing local endpoint falls back to the bundled model") {
        let local = FakeTitlesEngine()
        local.failChat = true
        let bundled = FakeTitlesHost()
        let host = MeetingTitlesEndpointRoutingHost(bundled: bundled, endpoint: { endpoint }, makeClient: { _ in local })
        let outcome = try? await MeetingTitlesLabeler.label(turns, engine: host.start())
        assertEqual(bundled.startCount, 1)
        assertEqual(bundled.engine.chatBodies.count, 1)
        assertEqual(outcome, .labeled(
            MeetingTitlesGuards.label(fromModelReply: FakeTitlesEngine.goodReply)!, droppedTurns: 0
        ))
    }

    await runSuite("An unusable reply from the local endpoint falls back to the bundled model") {
        let local = FakeTitlesEngine(reply: "Sure! Here is a title for you.")
        let bundled = FakeTitlesHost()
        let host = MeetingTitlesEndpointRoutingHost(bundled: bundled, endpoint: { endpoint }, makeClient: { _ in local })
        let outcome = try? await MeetingTitlesLabeler.label(turns, engine: host.start())
        assertEqual(bundled.startCount, 1)
        assertTrue(outcome.map { if case .labeled = $0 { true } else { false } } ?? false)
    }

    await runSuite("A local server that never answers times out and falls back") {
        // A listening socket that accepts but never replies.
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic -> Bool in
                bind(listener, generic, length) == 0 && listen(listener, 4) == 0
                    && getsockname(listener, generic, &length) == 0
            }
        }
        guard bound else { return assertTrue(false, "listener") }
        let port = Int(UInt16(bigEndian: address.sin_port))
        let silent = try! MeetingTitlesLocalEndpoint.validate(urlString: "http://127.0.0.1:\(port)/v1", model: "m").get()
        let bundled = FakeTitlesHost()
        let host = MeetingTitlesEndpointRoutingHost(
            bundled: bundled,
            endpoint: { silent },
            makeClient: { MeetingTitlesLocalEndpointClient(endpoint: $0, requestTimeout: 0.5) }
        )
        let outcome = try? await MeetingTitlesLabeler.label(turns, engine: host.start())
        assertEqual(bundled.startCount, 1)
        assertTrue(outcome.map { if case .labeled = $0 { true } else { false } } ?? false)
    }

    await runSuite("A refused connection to the local endpoint falls back") {
        let bundled = FakeTitlesHost()
        // Port 9 (discard) has no listener on a normal Mac; the request fails.
        let host = MeetingTitlesEndpointRoutingHost(
            bundled: bundled,
            endpoint: { endpoint },
            makeClient: { MeetingTitlesLocalEndpointClient(endpoint: $0, requestTimeout: 5) }
        )
        let outcome = try? await MeetingTitlesLabeler.label(turns, engine: host.start())
        assertEqual(bundled.startCount, 1)
        assertTrue(outcome.map { if case .labeled = $0 { true } else { false } } ?? false)
    }
}
