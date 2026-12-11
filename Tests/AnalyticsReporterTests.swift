import Foundation

func testAnalyticsReporter() {
    runSuite("AnalyticsReporter persists only sanitized allowlisted retry records") {
        let fixture = makeAnalyticsReporterFixture(responses: [.networkFailure])
        defer { fixture.cleanup() }

        fixture.reporter.trackEvent(
            "dictation_completed",
            properties: [
                "trigger": "hotkey",
                "duration_bucket": "30_119s",
                "audio_path": "/Users/jane/private.wav",
                "meeting_title": "Secret roadmap",
                "speaker_name": "Jane",
                "transcript_text": "private words",
            ]
        )
        assertTrue(
            waitUntil { AnalyticsReporterTestURLProtocol.requestCount() == 1 && loadBufferedAnalyticsCaptures(from: fixture.bufferURL).first?.attemptCount == 1 },
            "failed delivery should leave one persisted retry record"
        )

        let captures = loadBufferedAnalyticsCaptures(from: fixture.bufferURL)
        assertEqual(captures.count, 1, "one failed capture should remain buffered")
        assertEqual(captures.first?.properties["trigger"], "hotkey", "allowlisted properties should survive persistence")
        assertEqual(captures.first?.properties["duration_bucket"], "30_119s", "allowlisted buckets should survive persistence")
        for key in ["audio_path", "meeting_title", "speaker_name", "transcript_text"] {
            assertNil(captures.first?.properties[key], "\(key) should never be persisted")
        }

        let diskJSON = (try? String(contentsOf: fixture.bufferURL, encoding: .utf8)) ?? ""
        for secret in ["test-api-key", "posthog.example.com", "/Users/jane/private.wav", "Secret roadmap", "Jane", "private words"] {
            assertFalse(diskJSON.contains(secret), "retry buffer must not persist \(secret)")
        }
    }

    runSuite("AnalyticsReporter opt-out wipes the retry buffer and prevents delivery") {
        let fixture = makeAnalyticsReporterFixture(responses: [.networkFailure], observePreferenceChanges: true)
        defer { fixture.cleanup() }

        fixture.reporter.trackEvent("dictation_completed")
        assertTrue(
            waitUntil { AnalyticsReporterTestURLProtocol.requestCount() == 1 && loadBufferedAnalyticsCaptures(from: fixture.bufferURL).count == 1 },
            "failed delivery should create a retry file before opt-out"
        )
        assertNotNil(fixture.userDefaults.data(forKey: UsageHealthStore.storageKey), "observed reporter populated the ledger")

        AnalyticsPreferences.setEnabled(false, userDefaults: fixture.userDefaults)
        assertTrue(
            waitUntil { !FileManager.default.fileExists(atPath: fixture.bufferURL.path) },
            "analytics opt-out notification should delete the retry file"
        )
        assertTrue(waitUntil { fixture.userDefaults.data(forKey: UsageHealthStore.storageKey) == nil }, "opt-out clears the usage ledger")

        fixture.reporter.trackEvent("app_launched")
        assertTrue(
            waitUntil { !FileManager.default.fileExists(atPath: fixture.bufferURL.path) },
            "events after opt-out are not buffered"
        )
        assertEqual(AnalyticsReporterTestURLProtocol.requestCount(), 1, "opt-out should prevent new delivery attempts")
    }
}

private final class AnalyticsReporterFixture {
    let directory: URL
    let bufferURL: URL
    let userDefaults: UserDefaults
    let suiteName: String
    let reporter: AnalyticsReporter

    init(directory: URL, bufferURL: URL, userDefaults: UserDefaults, suiteName: String, reporter: AnalyticsReporter) {
        self.directory = directory
        self.bufferURL = bufferURL
        self.userDefaults = userDefaults
        self.suiteName = suiteName
        self.reporter = reporter
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
        userDefaults.removePersistentDomain(forName: suiteName)
    }
}

private enum AnalyticsReporterTestResponse {
    case status(Int)
    case networkFailure
}

private func makeAnalyticsReporterFixture(
    responses: [AnalyticsReporterTestResponse],
    observePreferenceChanges: Bool = false
) -> AnalyticsReporterFixture {
    // Each fixture posts to its own path, so a late request from an earlier
    // reporter can't take this fixture's scripted responses or counts.
    let route = "fixture-\(UUID().uuidString)"
    AnalyticsReporterTestURLProtocol.reset(responses: responses, route: route)

    let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("AnalyticsReporterTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let bufferURL = directory.appendingPathComponent(AnalyticsDeliveryBufferStore.fileName)
    let suiteName = "AnalyticsReporterTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)

    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AnalyticsReporterTestURLProtocol.self]
    let reporter = AnalyticsReporter(
        apiKey: "test-api-key",
        captureHost: "https://posthog.example.com/" + route,
        session: URLSession(configuration: configuration),
        bufferStore: AnalyticsDeliveryBufferStore(fileURL: bufferURL),
        userDefaults: defaults,
        currentDate: { Date(timeIntervalSince1970: 2_000) },
        retryDelay: { _ in 1 },
        persistDebounceInterval: 0.05,
        observePreferenceChanges: observePreferenceChanges,
        usageStore: observePreferenceChanges ? UsageHealthStore(userDefaults: defaults) : nil
    )
    return AnalyticsReporterFixture(directory: directory, bufferURL: bufferURL, userDefaults: defaults, suiteName: suiteName, reporter: reporter)
}

private struct AnalyticsReporterTestBufferFile: Decodable {
    let records: [PendingAnalyticsCapture]
}

private func loadBufferedAnalyticsCaptures(from url: URL) -> [PendingAnalyticsCapture] {
    guard let data = try? Data(contentsOf: url),
          let file = try? JSONDecoder().decode(AnalyticsReporterTestBufferFile.self, from: data) else {
        return []
    }
    return file.records
}

// Only a ceiling for a broken run; a passing wait returns as soon as the condition holds.
private func waitUntil(timeout: TimeInterval = 10, condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

private final class AnalyticsReporterTestURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var responses: [AnalyticsReporterTestResponse] = []
    private static var requests = 0
    /// Path segment of the newest fixture; requests without it are strays.
    private static var activeRoute: String?

    static func reset(responses: [AnalyticsReporterTestResponse], route: String) {
        lock.withLock {
            activeRoute = route
            self.responses = responses
            requests = 0
        }
    }

    static func requestCount() -> Int { lock.withLock { requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let response: AnalyticsReporterTestResponse? = Self.lock.withLock {
            guard let route = Self.activeRoute, request.url?.path.contains(route) == true else { return nil }
            Self.requests += 1
            return Self.responses.isEmpty ? .status(200) : Self.responses.removeFirst()
        }
        switch response {
        case .none, .networkFailure:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .status(let status):
            let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
