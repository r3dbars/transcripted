import Foundation
import XCTest
@testable import transcripted_mcp

final class AgentCaptureQueryTelemetryTests: XCTestCase {
    func testReporterBuildsPostHogCaptureWithoutPrivateFields() throws {
        let configuration = AgentCaptureQueryTelemetryConfiguration(
            apiKey: "phc_test",
            host: URL(string: "https://us.i.posthog.com")!,
            distinctID: "anonymous-device"
        )
        let reporter = AgentCaptureQueryTelemetry(configuration: configuration)
        let request = try XCTUnwrap(reporter.makeRequest(
            for: AgentCaptureQueryObservation(
                toolKind: "read",
                captureKind: "dictation",
                sourceCount: 1,
                resultCount: 3,
                latencyMilliseconds: 87,
                buildIdentity: AgentCaptureQueryBuildIdentity(
                    appVersion: "1.2.3",
                    buildChannel: "release",
                    buildRevision: "abc123def456"
                )
            ),
            now: Date(timeIntervalSince1970: 1_766_102_400)
        ))

        XCTAssertEqual(request.url?.absoluteString, "https://us.i.posthog.com/capture/")
        XCTAssertEqual(request.httpMethod, "POST")

        let body = try XCTUnwrap(request.httpBody)
        let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        XCTAssertEqual(object?["event"] as? String, "agent_capture_query_observed")

        let properties = try XCTUnwrap(object?["properties"] as? [String: Any])
        let geoIPDisabled = try XCTUnwrap(properties["$geoip_disable"] as? NSNumber)
        XCTAssertTrue(geoIPDisabled.boolValue)
        let stringProperties = properties.compactMapValues { $0 as? String }
        XCTAssertEqual(stringProperties["tool_kind"], "read")
        XCTAssertEqual(stringProperties["latency_bucket"], "lt_100ms")
        XCTAssertEqual(stringProperties["result_count_bucket"], "2_3")
        XCTAssertEqual(
            Set(properties.keys),
            AgentCaptureQueryTelemetryPolicy.allowedProperties.union(["distinct_id", "$geoip_disable"])
        )
    }

    func testConfigurationHonorsAppDefaultsOptOutBeforeHelperDefaults() throws {
        let appSupport = makeTempDir()
        defer { removeTempDir(appSupport) }

        let helperSuiteName = "AgentCaptureQueryTelemetryTests.helper.\(UUID().uuidString)"
        let appSuiteName = "AgentCaptureQueryTelemetryTests.app.\(UUID().uuidString)"
        let helperDefaults = try XCTUnwrap(UserDefaults(suiteName: helperSuiteName))
        let appDefaults = try XCTUnwrap(UserDefaults(suiteName: appSuiteName))
        defer {
            helperDefaults.removePersistentDomain(forName: helperSuiteName)
            appDefaults.removePersistentDomain(forName: appSuiteName)
        }

        helperDefaults.set(true, forKey: "observability-anonymous-analytics-enabled")
        appDefaults.set(false, forKey: "observability-anonymous-analytics-enabled")

        let disabled = AgentCaptureQueryTelemetryConfiguration.resolve(
            environment: [
                "POSTHOG_API_KEY": "phc_env",
                "POSTHOG_HOST": "https://us.i.posthog.com",
            ],
            userDefaults: helperDefaults,
            appUserDefaults: appDefaults,
            appSupportDirectory: appSupport,
            bundleInfo: [:]
        )

        XCTAssertNil(disabled, "the app's analytics switch off means the helper sends nothing")
    }
}
